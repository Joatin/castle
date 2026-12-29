#!/usr/bin/python3
# Managed by Ansible (castle, roles/agent_access). Flowion spec 311, ADR-0472.
#
# Trades a private key that never leaves this container for short-lived tokens,
# served to the agents container only (it listens on the private agentlink
# bridge, and this container's firewall admits that one address):
#
#   GET /google-token   Google access token for flowion-knight-agent, 1 hour
#   GET /grafana-token  JWT for grafana.flowion.io, 1 hour
#   GET /staff-assertion JWT for staff-mcp.flowion.io, 5 min, new each time
#   GET /incident-assertion JWT for incident-worker.flowion.io, 5 min, new each time
#   GET /github-token   flowion-knight App installation token, 1 hour (when set up)
#   GET /incident-github-token  the same App, only what the incident agent
#                       uses, 40 minutes or more left (when set up)
#   GET /appstore-token App Store Connect JWT, Developer role, 19 min (when set up)
#   GET /jwks           the PUBLIC key, for committing to the flowion repo
#   GET /healthz        "ok"
#
# Each token is cached and minted again when under 10 minutes remain (5 for
# Apple's, which may live 20 at most); the two assertions never are. Every
# request is logged with its path, outcome and status; a token never is.

import base64
import hashlib
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

CONFIG = json.load(open(os.environ.get("MINTER_CONFIG", "/etc/agent-minter/config.json")))
KEY_PATH = CONFIG["key_path"]
GITHUB_KEY_PATH = CONFIG["github_key_path"]
APPSTORE_KEY_PATH = CONFIG["appstore_key_path"]
REFRESH_BEFORE_S = 600


def log(**fields):
    fields = {"time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), **fields}
    print(json.dumps(fields), flush=True)


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def b64url_uint(n: int) -> str:
    return b64url(n.to_bytes((n.bit_length() + 7) // 8, "big"))


def load_or_create_key():
    """The minter's own key: made here on first start, mode 0600, never copied out."""
    if not os.path.exists(KEY_PATH):
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        pem = key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        fd = os.open(KEY_PATH, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(pem)
        log(event="key_created")
    with open(KEY_PATH, "rb") as f:
        return serialization.load_pem_private_key(f.read(), password=None)


KEY = load_or_create_key()
PUBLIC = KEY.public_key().public_numbers()
# RFC 7638 thumbprint: stable for this key, different for the next.
KID = b64url(
    hashlib.sha256(
        json.dumps(
            {"e": b64url_uint(PUBLIC.e), "kty": "RSA", "n": b64url_uint(PUBLIC.n)},
            separators=(",", ":"),
            sort_keys=True,
        ).encode()
    ).digest()
)
JWKS = {
    "keys": [
        {
            "kty": "RSA",
            "use": "sig",
            "alg": "RS256",
            "kid": KID,
            "n": b64url_uint(PUBLIC.n),
            "e": b64url_uint(PUBLIC.e),
        }
    ]
}


def sign_jwt(claims, key, kid=None):
    es256 = isinstance(key, ec.EllipticCurvePrivateKey)
    header = {"alg": "ES256" if es256 else "RS256", "typ": "JWT"}
    if kid:
        header["kid"] = kid
    signing_input = (
        b64url(json.dumps(header, separators=(",", ":")).encode())
        + "."
        + b64url(json.dumps(claims, separators=(",", ":")).encode())
    )
    if es256:
        # A JWT wants r and s as 32 bytes each, not the DER that sign() returns.
        r, s = decode_dss_signature(key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256())))
        signature = r.to_bytes(32, "big") + s.to_bytes(32, "big")
    else:
        signature = key.sign(signing_input.encode(), padding.PKCS1v15(), hashes.SHA256())
    return signing_input + "." + b64url(signature)


class UpstreamError(Exception):
    """A refusal from Google or GitHub: its status and message, never a token."""


def post_json(url, body, bearer=None, extra_headers=None):
    headers = {"Content-Type": "application/json", "Accept": "application/json"}
    if bearer:
        headers["Authorization"] = "Bearer " + bearer
    headers.update(extra_headers or {})
    request = urllib.request.Request(url, json.dumps(body).encode(), headers, method="POST")
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            return json.load(response)
    except urllib.error.HTTPError as e:
        try:
            detail = json.load(e)
            detail = detail.get("error_description") or detail.get("error") or detail.get("message") or detail
            if isinstance(detail, dict):
                detail = detail.get("message", "")
        except Exception:
            detail = ""
        raise UpstreamError(f"{url.split('?')[0]} answered {e.code}: {str(detail)[:300]}") from None


def mint_google():
    now = int(time.time())
    subject_token = sign_jwt(
        {
            "iss": CONFIG["issuer"],
            "sub": CONFIG["subject"],
            "aud": "https:" + CONFIG["google_audience"],
            "iat": now,
            "exp": now + 300,
        },
        KEY,
        KID,
    )
    federated = post_json(
        "https://sts.googleapis.com/v1/token",
        {
            "audience": CONFIG["google_audience"],
            "grantType": "urn:ietf:params:oauth:grant-type:token-exchange",
            "requestedTokenType": "urn:ietf:params:oauth:token-type:access_token",
            "subjectTokenType": "urn:ietf:params:oauth:token-type:jwt",
            "scope": "https://www.googleapis.com/auth/cloud-platform",
            "subjectToken": subject_token,
        },
    )["access_token"]
    # userinfo.email as well: without it GKE sees the account's number, not its
    # email, and its RBAC grants nothing.
    token = post_json(
        "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/"
        + CONFIG["google_service_account"]
        + ":generateAccessToken",
        {
            "lifetime": "3600s",
            "scope": [
                "https://www.googleapis.com/auth/cloud-platform",
                "https://www.googleapis.com/auth/userinfo.email",
            ],
        },
        bearer=federated,
    )["accessToken"]
    return token, now + 3600


def mint_grafana():
    now = int(time.time())
    token = sign_jwt(
        {
            "iss": CONFIG["issuer"],
            "aud": CONFIG["grafana_audience"],
            "sub": CONFIG["grafana_subject"],
            "email": CONFIG["grafana_email"],
            "iat": now,
            "exp": now + 3600,
        },
        KEY,
        KID,
    )
    return token, now + 3600


def mint_staff():
    """Traded at the staff service for a 1 hour token (flowion ADR-0487)."""
    now = int(time.time())
    token = sign_jwt(
        {
            "iss": CONFIG["issuer"],
            "aud": CONFIG["staff_audience"],
            "sub": CONFIG["staff_subject"],
            "iat": now,
            "exp": now + 300,
        },
        KEY,
        KID,
    )
    return token, now + 300


def mint_incident():
    """Claims one investigation for the AI worker (flowion ADR-0511)."""
    now = int(time.time())
    token = sign_jwt(
        {
            "iss": CONFIG["issuer"],
            "aud": CONFIG["incident_audience"],
            "sub": CONFIG["incident_subject"],
            "iat": now,
            "exp": now + 300,
        },
        KEY,
        KID,
    )
    return token, now + 300


def github_token(**limits):
    with open(GITHUB_KEY_PATH, "rb") as f:
        app_key = serialization.load_pem_private_key(f.read(), password=None)
    now = int(time.time())
    app_jwt = sign_jwt(
        {"iss": CONFIG["github_client_id"], "iat": now - 60, "exp": now + 540}, app_key
    )
    answer = post_json(
        f"https://api.github.com/app/installations/{CONFIG['github_installation_id']}/access_tokens",
        {"repositories": [CONFIG["github_repository"]], **limits},
        bearer=app_jwt,
        extra_headers={"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"},
    )
    # The token lives an hour; its expires_at says exactly when.
    return answer["token"], now + 3600


def mint_github():
    return github_token()


def mint_incident_github():
    """Handed to production with a claim, so it can do less than knight itself:
    no workflows, no starting CI. Flowion ADR-0512."""
    return github_token(
        permissions={"contents": "write", "pull_requests": "write", "actions": "read"}
    )


def github_enabled():
    return bool(CONFIG.get("github_client_id")) and os.path.exists(GITHUB_KEY_PATH)


def mint_appstore():
    """Signed here: Apple is never called, so a revoked key shows as Apple's 401."""
    with open(APPSTORE_KEY_PATH, "rb") as f:
        key = serialization.load_pem_private_key(f.read(), password=None)
    now = int(time.time())
    # Apple refuses more than 20 minutes, counted from iat and from its own
    # clock; a minute's margin on both allows for clocks that differ.
    token = sign_jwt(
        {
            "iss": CONFIG["appstore_issuer_id"],
            "iat": now - 30,
            "exp": now + 1140,
            "aud": "appstoreconnect-v1",
        },
        key,
        CONFIG["appstore_key_id"],
    )
    return token, now + 1140


def appstore_enabled():
    return (
        bool(CONFIG.get("appstore_key_id"))
        and bool(CONFIG.get("appstore_issuer_id"))
        and os.path.exists(APPSTORE_KEY_PATH)
    )


class Cached:
    def __init__(self, mint, refresh_before=REFRESH_BEFORE_S):
        self.mint = mint
        self.refresh_before = refresh_before
        self.lock = threading.Lock()
        self.token = None
        self.expires = 0

    def get(self):
        with self.lock:
            if self.token is None or self.expires - time.time() < self.refresh_before:
                self.token, self.expires = self.mint()
                return self.token, "minted"
            return self.token, "cached"


class Fresh:
    """Minted on every request: a 5 minute token is too short to keep."""

    def __init__(self, mint):
        self.mint = mint

    def get(self):
        return self.mint()[0], "minted"


TOKENS = {
    "/google-token": Cached(mint_google),
    "/grafana-token": Cached(mint_grafana),
    "/staff-assertion": Fresh(mint_staff),
    "/incident-assertion": Fresh(mint_incident),
    "/github-token": Cached(mint_github),
    # Outlives an investigation of 30 minutes, whenever it is handed out.
    "/incident-github-token": Cached(mint_incident_github, refresh_before=2400),
    "/appstore-token": Cached(mint_appstore, refresh_before=300),
}


class Handler(BaseHTTPRequestHandler):
    server_version = "agent-minter"
    sys_version = ""

    def reply(self, status, body, outcome):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        log(path=self.path, client=self.client_address[0], status=status, outcome=outcome)

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/healthz":
            return self.reply(200, "ok\n", "ok")
        if path == "/jwks":
            return self.reply(200, json.dumps(JWKS, indent=2) + "\n", "jwks")
        if path in ("/github-token", "/incident-github-token") and not github_enabled():
            return self.reply(404, "The GitHub App is not set up in the minter.\n", "github_not_set_up")
        if path == "/appstore-token" and not appstore_enabled():
            return self.reply(404, "The App Store Connect key is not set up in the minter.\n", "appstore_not_set_up")
        cached = TOKENS.get(path)
        if cached is None:
            return self.reply(404, "Not found.\n", "not_found")
        try:
            token, how = cached.get()
        except UpstreamError as e:
            return self.reply(502, f"{e}\n", f"refused: {e}")
        except Exception as e:  # noqa: BLE001 - reported, never a token
            return self.reply(500, f"{type(e).__name__}\n", f"error: {type(e).__name__}: {str(e)[:200]}")
        return self.reply(200, token, how)

    def log_message(self, *args):
        pass  # reply() logs, without the request line's noise


def main():
    host, port = CONFIG["listen"].rsplit(":", 1)
    server = ThreadingHTTPServer((host, int(port)), Handler)
    log(event="listening", listen=CONFIG["listen"], kid=KID, github=github_enabled(), appstore=appstore_enabled())
    server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())

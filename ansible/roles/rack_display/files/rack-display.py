#!/usr/bin/env python3
"""The rack display's collector and web server. Standard library only.

It asks production through two shared Grafana dashboards (Flowion ADR-0518),
whose links can run only the queries saved in them, and asks knight directly over
the rack's network. So production's numbers stay on the screen when knight is
down, and knight's state stays when the internet is down. The browser on this
machine reads /state and never sees a link.

Settings come from the environment (templates/rack-display.env.j2).
"""
import json
import os
import subprocess
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GRAFANA = os.environ.get("GRAFANA_URL", "").rstrip("/")
LIVE = os.environ.get("DASHBOARD_LIVE", "")
HISTORY = os.environ.get("DASHBOARD_HISTORY", "")
KNIGHT = os.environ.get("KNIGHT_ADDRESS", "")
FARM = os.environ.get("FARM_STATUS_URL", "")
WEB = os.environ.get("WEB_DIR", "/usr/local/share/rack-display")
PORT = int(os.environ.get("PORT", "8090"))

LIVE_EVERY, HISTORY_EVERY, KNIGHT_EVERY = 15, 600, 10
# Dashboard panels, by id. Ids 1, 6 and 7 are single values; the rest are series.
PANELS = {1: "alerts", 2: "api", 3: "cpu", 4: "memory", 5: "builds", 6: "rollouts", 7: "line"}

lock = threading.Lock()
state = {"panels": {}, "fetched": {}, "live_ok": 0, "knight": None, "farm": None, "knight_since": None}


def parse(frames):
    """{legend: [[ms, value], ...]} of a Grafana query answer."""
    series = {}
    for frame in frames:
        fields = frame["schema"]["fields"]
        values = frame["data"]["values"]
        if len(values) < 2:
            continue
        for field, column in list(zip(fields, values))[1:]:
            config = field.get("config") or {}
            name = config.get("displayNameFromDS") or field.get("name") or "value"
            series[name] = [[t, v] for t, v in zip(values[0], column) if v is not None]
    return series


def query(token, panel, points):
    body = json.dumps({"intervalMs": 15000, "maxDataPoints": points}).encode()
    request = urllib.request.Request(
        f"{GRAFANA}/api/public/dashboards/{token}/panels/{panel}/query",
        data=body, headers={"Content-Type": "application/json", "User-Agent": "rack-display"})
    with urllib.request.urlopen(request, timeout=12) as answer:
        results = json.load(answer)["results"]
    frames = []
    for result in results.values():
        if result.get("error"):
            raise ValueError("a query failed")
        frames += result.get("frames") or []
    return parse(frames)


def keep(name, token, panel, points):
    """Store one panel's answer. A failed panel keeps its old answer and its old
    time, and the page shows a dash once that is too old."""
    for attempt in (1, 2, 3):
        try:
            answer = query(token, panel, points)
            break
        except (OSError, ValueError, KeyError, TypeError) as error:
            if attempt < 3:
                time.sleep(attempt)
                continue
            # The type only: an HTTP error's text holds the address, and the link is in it.
            print(f"{name}: {type(error).__name__} {getattr(error, 'code', '')}", flush=True)
            return False
    with lock:
        state["panels"][name] = answer
        state["fetched"][name] = time.time()
    return True


def every(seconds, work):
    def loop():
        while True:
            started = time.monotonic()
            try:
                work()
            except Exception as error:  # a loop that dies leaves old numbers looking new
                print(f"{work.__name__}: {type(error).__name__}", flush=True)
            time.sleep(max(1, seconds - (time.monotonic() - started)))
    threading.Thread(target=loop, daemon=True).start()


def live():
    threads = []
    answers = []
    for panel, name in PANELS.items():
        thread = threading.Thread(target=lambda p=panel, n=name: answers.append(keep(n, LIVE, p, 180)))
        thread.start()
        threads.append(thread)
    for thread in threads:
        thread.join()
    if any(answers):
        with lock:
            state["live_ok"] = time.time()


def history():
    """Slow numbers, asked for every ten minutes, and again within a minute of a failure."""
    for name, panel in (("people", 1), ("uptime", 2)):
        if time.time() - state["fetched"].get(name, 0) > HISTORY_EVERY:
            keep(name, HISTORY, panel, 90)


def ping(address):
    for _ in range(2):
        if subprocess.run(["ping", "-c1", "-W2", address], capture_output=True).returncode == 0:
            return True
    return False


def farm_answers():
    try:
        with urllib.request.urlopen(FARM, timeout=5) as answer:
            return answer.status == 200
    except OSError:
        return False


def knight():
    up, farm = ping(KNIGHT), farm_answers()
    with lock:
        if up != state["knight"]:
            state["knight_since"] = time.time()
        state["knight"], state["farm"] = up, farm


class Handler(BaseHTTPRequestHandler):
    FILES = {"/": ("index.html", "text/html; charset=utf-8"),
             "/grotesk.woff2": ("grotesk.woff2", "font/woff2"),
             "/inter.woff2": ("inter.woff2", "font/woff2")}

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/state":
            with lock:
                body = json.dumps({**state, "now": time.time()}).encode()
            kind = "application/json"
        elif path in self.FILES:
            name, kind = self.FILES[path]
            try:
                with open(os.path.join(WEB, name), "rb") as source:
                    body = source.read()
            except OSError:
                return self.send_error(404)
        else:
            return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    if LIVE and HISTORY:
        every(LIVE_EVERY, live)
        every(60, history)
    if KNIGHT:
        every(KNIGHT_EVERY, knight)
    # Loopback only: the browser on this machine is the one reader.
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()

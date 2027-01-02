# Rack infrastructure

Ansible for the home rack. The first host is **knight** (i9-10900K, 32 GB) running **Debian 13 with Incus**.

This first version:

- upgrades Debian, installs host tools (SMART, sensors, NUT client and so on) and reports disk health
- sets the hostname, sets up your SSH key, sudo that always asks for a password, and higher inotify limits for Bazel
- installs Incus (with VM support) and initialises it with:
  - a btrfs storage pool on its own 360 GiB LVM volume on the NVMe, so every container gets a real disk limit
  - a second pool, `cache`, on the **whole** Kingston SATA SSD (894 GiB), reserved for the Bazel/NativeLink
    cache: `nativelink` gets one volume on it with no size limit, at `/var/cache/nativelink`
  - a default profile where containers get their own LAN address from UniFi via macvlan
- creates three unprivileged Debian 13 containers with Docker:

| Name | CPU | RAM | Disk |
|---|---|---|---|
| nativelink | 16 | 16 GiB | 32 GiB + the whole Kingston |
| agents | 20 | 12 GiB | 200 GiB |
| gha-flowion | 4 | 8 GiB | 64 GiB |
| gha-flowion-2 | 4 | 8 GiB | 64 GiB |
| nebula | 20 | 10 GiB | 32 GiB + 100 GiB data |

`ansible/host_vars/knight.yml` is the source of truth; these are ceilings, not reservations.

  Most of the CPU goes to `nativelink`, because it runs the build actions. The other two
  mostly wait for those actions and only run Bazel's client. The two CI runners
  (`knight` and `knight-2`) share one label and take any job.
- runs **NativeLink** in `nativelink`: cache, scheduler and worker in one process
  (`roles/nativelink`), on the Kingston. Build actions run in the same userland as
  Flowion's farm worker (`python:3.12-slim-bookworm` by digest plus Chrome's libraries),
  so an action behaves the same at home as on the farm.

The GitHub runner comes in a later step.

## 1. Install Debian on Knight

1. Install Debian 13 from the netinst ISO onto the 500 GB NVMe.
2. Hostname `knight`, domain `localdomain` (what the router hands out).
3. **Set a root password** and keep it in Dashlane. SSH never accepts it, but the emergency
   shell asks for it when boot fails early (a bad `/etc/fstab`, say). With root locked you
   would be stuck at the console.
4. Create your user (`joatin`, the `ansible_user` in `ansible/inventory.yml`).
5. Partitioning: **Guided – use entire disk and set up LVM** on the NVMe, and give guided
   partitioning only **~100 GB** of the volume group. The rest stays free for the Incus pool,
   which the playbook creates as its own LVM volume (`incus_pool_*` in `host_vars/knight.yml`).
6. In the software selection, pick only **SSH server** and **standard system utilities** (no desktop).
7. Reserve Knight's IP in UniFi.
8. Leave the SATA SSD out of the install. The playbook turns the whole disk into the `cache` pool,
   but only if it is blank: wipe it once with `sudo wipefs -a /dev/disk/by-id/ata-KINGSTON_…`.

## 2. Prepare your machine

```sh
# Ansible (macOS)
brew install ansible

# Give your key to the user on Knight (asks for the password once)
ssh-copy-id -i ~/.ssh/id_ed25519.pub joatin@knight.localdomain

# A root password means Debian does not install sudo: add it once (asks for the root password)
ssh -t joatin@knight.localdomain 'su - -c "apt-get install -y sudo && adduser joatin sudo"'
```

If you reinstalled Knight and SSH complains about a changed host key:

```sh
ssh-keygen -R knight.localdomain
```

## 3. Run it

```sh
cd ansible

# Can Ansible reach Knight?
ansible knight -m ping

# -K asks for your sudo password. Always needed: sudo is never passwordless.
ansible-playbook site.yml --check --diff -K
ansible-playbook site.yml -K

# Later runs
ansible-playbook site.yml
```

The playbook is safe to run again. It only creates what is missing and keeps CPU and memory limits in sync with `host_vars/knight.yml`.

## 4. Check the result

```sh
ssh -t joatin@knight.localdomain sudo incus list
ssh -t joatin@knight.localdomain sudo incus exec agents -- docker run --rm hello-world
```

The playbook prints each container's LAN address at the end. You can SSH straight into them as root with your key.

When key login works, set `ssh_disable_password_login: true` in `ansible/group_vars/all.yml` and run the playbook again.

## Using NativeLink from Bazel

NativeLink answers at `grpc://<nativelink's address>:50051`, instance `main` (the playbook
prints the address at the end; reserve it in UniFi). It is Flowion's only build farm
(Flowion's ADR-0509), and Flowion's `.bazelrc` holds this address:

```sh
bazelisk build --config=rbe //some:target    # `--config=knight` is the same thing
```

Health: `curl http://192.168.10.196:50051/status`. Logs: `sudo incus exec nativelink -- docker logs -f nativelink-nativelink-1`.
There is no authentication: everything that can reach port 50051 (the Rack network and the
admin Mac) may read and write the cache and submit actions. Knight's own worker registers on
loopback. Workers on other machines (`nativelink_remote_workers`, today Gambit) have a port of
their own, 50071, which asks for a certificate from the farm's own authority
(`roles/farm_certificates`, kept in `~/.config/castle/farm` on the Mac).

NativeLink 1.10.2 can lose track of its worker's memory until nothing fits and all of CI waits.
The config avoids the usual cause (`nativelink_worker_timeout_s`), and `nativelink-unjam.timer` in
the container looks every minute: it restarts NativeLink only when nothing runs, memory is missing
and an action has waited 5 minutes, or when the actions have taken all the memory and everything
has waited for it for 40% of the last 5 minutes. It also ends processes that outlived their action
(`nativelink-reap`). `journalctl -u nativelink-unjam` there says what it did.
After a change: `ansible/roles/nativelink/tests/nativelink-unjam.test.sh`.

## Agents

The `agents` container runs Claude Code as the user `agent` (`roles/agents`): Flowion cloned
in `~/git/flowion`, Bazel defaulting to knight's NativeLink (`build --config=knight`, each
Bazel server capped at 2 GiB), no permission prompts, and **Remote Control** so knight shows
up in the Claude app. Every session started there gets its own git worktree, up to 6 at once.
The agents push to `main` the way Flowion's agents do; CI's Build & Test stands between a
push and production. They hold no production credentials.

**One time, before the first run:** a fine-grained GitHub token for `flowionab/flowion` only
(Contents, Pull requests and Workflows: read and write; Actions: read, so agents can watch
CI; 90-day expiry), saved on the Mac:

```sh
mkdir -p ~/.config/castle && pbpaste > ~/.config/castle/agents-github-token && chmod 600 ~/.config/castle/agents-github-token
```

**One time, after the first run:** log the agent in to Claude and start Remote Control by hand
once, to answer its first-run questions (enable Remote Control, trust the folder). A
`setup-token` or API key cannot run Remote Control; it needs a real claude.ai login.

```sh
ssh -t joatin@knight.localdomain sudo incus exec agents -- su - agent
cd ~/git/flowion
claude              # /login, press c, open the URL on the Mac, paste the code back; then /exit
claude remote-control --name knight --spawn worktree --no-create-session-in-dir --capacity 6 --permission-mode bypassPermissions
                    # answer y and trust the folder; Ctrl-C once it says it is connected
```

Then run the playbook again: it starts `claude-remote-control.service` and keeps it running.
The login expires: `claude auth status --text` shows when (`Sign-in ends:`), and `/login` renews it.

## Updates and restarts

Nothing on knight is meant to run for months untouched. By itself:

| What | How | When |
|---|---|---|
| Claude Code on `agents` | `claude-upkeep.timer` in the container: `claude update` (channel **stable**, never below `agents_claude_minimum_version`), then a restart of Remote Control if the version or the unit changed | 04:00, 05:00, 06:00 |
| Containers | `rack-restarts.timer` on knight: restarts gha-flowion, gha-flowion-2, nativelink and agents once each has been up 7 days | 04:30, 05:30, 06:30 |
| Debian security updates | `unattended-upgrades`, on knight and in every container | daily |

Both restarts wait until nobody is working: no CI job, and no agent session with a running command
or a transcript written in the last 15 minutes (`agents-idle` in the container says who). A session
left open is fine: `app-sessions.timer` opens it again, but a command it was running is lost. A Claude Code
update waits at most 7 days, a container at most 14, then they go ahead.

Still by hand: knight's own reboot after a kernel update, **nebula** (a training run may take days)
and **agent-minter** (both updated by the playbook), and everything pinned to a checksum (Bazelisk,
yq, helm, kubectl, NativeLink, the GitHub runner, the collector).

`rack-freshness.timer` sends every container's uptime and how long the running Claude Code has been
behind stable; Flowion alerts on both (its `docs/runbooks/rack.md`).

`rack-sensors.service` sends the host's temperatures, the CPU's and GPU's power draw, the CPU's power
limit and how long heat has slowed it down, every 30 s. The limit itself is `cpu_power_limit_watts`
(host_vars), set at every boot by `cpu-power-limit.service`; the unit fails if the BIOS refuses it.

```sh
ssh root@192.168.10.80 'agents-idle; journalctl -u claude-upkeep -n 20'   # why no restart yet
sudo systemctl list-timers 'rack-*'; journalctl -u rack-restarts -n 20     # on knight
```

### Conversations after a restart

Every conversation started in the Claude app lives in one server. When that restarts, only its newest
one comes back, and the app calls the others "environment deleted". Nothing is lost on disk, so
`app-sessions.timer` looks every minute and resumes each in a process of its own
(`app-session@<uuid>.service`). It appears as a **new entry** in the app with its whole history, one a
minute, and keeps that address through later restarts. It says nothing by itself, and closes after a
week without a word. One archived in the app before the restart stays closed.

```sh
ssh root@192.168.10.80 'journalctl -u app-sessions -n 20; systemctl list-units "app-session@*"'
```

## The AI product owner

The owner decides on Flowion's ideas in the Claude app (`roles/agents`). GitHub issues are only the
agents' own record, so a no is remembered:

- **`product-owner.timer`**, 01:15: a session walks journeys and writes at most 3 features and 3
  fixes, none while 10 of that kind are open (Flowion's skill `propose`).
- **`product-owner-morning.timer`**, 07:30: one conversation in the app with everything undecided
  (skill `morning-proposals`) and one push. Nothing undecided, no conversation. A failed night or a
  build that was given up is told there too.
- **`proposal-listener.timer`**, every minute: the owner's go starts `proposal-session@<issue>.service`
  (skill `build-proposal`), **a conversation of its own in the app**. Two at work at once, and only
  with 3 GB of memory free. A finished one stays open for a day (150-200 MB each) and is opened again
  after a restart. A comment by the owner's account on the issue still works as a go.
- systemd has no terminal, so `proposal-session` gives Claude one: Remote Control outside server mode
  is interactive only.

```sh
ssh root@192.168.10.80 'journalctl -u proposal-listener -n 20; systemctl list-units "proposal-session@*"'
ssh root@192.168.10.80 'systemctl start --no-block product-owner'        # a night's run, now
ssh root@192.168.10.80 'systemctl restart --no-block product-owner-morning' # the conversation, now
ssh root@192.168.10.80 'systemctl disable --now product-owner.timer product-owner-morning.timer proposal-listener.timer'   # off
```

## Production access for the agents (Flowion ADR-0472)

`roles/agent_access` gives the agents short-lived production tokens without a
key they can read. The `agent` user is in the docker group, which is root in
the agents container, so a key file there would protect nothing. The key lives
in **agent-minter**, a small container of its own:

- **No SSH, no Docker, no admin key.** It is not in `containers`; reach it with
  `incus exec agent-minter -- ...` on knight. Its RSA key is made inside it on
  first start (`/var/lib/agent-minter/key.pem`, 0600) and never leaves.
- **Only the agents container can ask it.** Both are on `agentlink`, a private
  bridge (10.77.0.0/29) with no NAT and no route out, their addresses pinned and
  spoofing refused. The host drops everything from the bridge
  (`/etc/castle/agentlink.nft`). The minter's own firewall admits 10.77.0.3 on
  port 8080 and lets out only DNS, DHCP and HTTPS.
- **What it serves:** `/google-token` (flowion-knight-agent, 1 h; kubectl's
  kubeconfig asks for it), `/grafana-token` (1 h), `/staff-assertion` (5 min, new
  each time; traded at the staff service, flowion ADR-0487), `/incident-assertion`
  (5 min, new each time; claims an investigation, flowion ADR-0511), `/incident-github-token`
  (`flowion-knight` too, without workflows or starting CI; the launcher hands it to production with a claim, flowion ADR-0512), `/github-token` (knight's own
  App, once set up), `/appstore-token` (App Store Connect, 19 min, once set
  up), `/jwks` (the public key) and `/healthz`. Its log
  (`journalctl -u agent-minter`) has paths and outcomes, never a token.

**The incident agent's AI worker** (`roles/incident_worker`, flowion ADR-0511) runs
in the agents container as `incident-worker.service`: it asks production for an
investigation, pulls the image production names (only ours, by digest) and runs
one session in a read-only container that reaches the internet but not the home
network or agent-minter. Nothing connects in. `journalctl -u incident-worker`
says what it did, and the same lines are in Loki. While it is down, incidents
escalate without an AI investigation.

**Switching it on** is in the flowion repo: commit the public key the playbook
prints (also `curl http://agent-minter:8080/jwks` from the agents container)
identically as `infra/terraform/knight-agent-jwks.json` and
`infra/charts/backing/files/knight-agent-jwks.json`. Deleting both revokes it.

**knight's own GitHub identity:** the `flowion-knight` App (installed on
flowion only; Contents, Actions, Workflows and Pull requests write, Metadata
read, and no Administration, Secrets or Environments). Workflows and Actions
write are on purpose: the agents fix CI and run it (owner, 2026-12-21). So the
App can change CI, which deploys; what it cannot do is read the repository's
secrets or change who may do what. Its ids are in `host_vars/knight.yml`; its
private key lives only in the minter. git and gh in the agents container use
it, and the owner's token is gone from the container (since 2026-12-21).
To rotate the key: generate a new one, put it at
`~/.config/castle/flowion-knight-app.pem`, run the playbook, delete the file.

**Reading App Store Connect** (Flowion spec 313: TestFlight crashes and feedback,
build and release state): a team key named `knight-agent (Developer)` with the
Developer role only, which cannot submit an app. Never the fastlane key on the
owner's Mac, which can release. To set it up or rotate it: put its two ids in
`host_vars/knight.yml` (`agent_access_appstore_key_id`,
`agent_access_appstore_issuer_id`), the key at
`~/.config/castle/appstore-connect.p8`, run the playbook, delete the file. To
revoke it, revoke the key in App Store Connect.

## The build Mac (iOS for knight's agents)

Knight's agents run everything Linux can; iOS work (simulator tests, device builds, the
owner's phone) goes to a Mac through `mac` (`roles/agents/templates/mac.j2`). Today that Mac
is the owner's MacBook (`mac.yml -K`, `roles/mac_builder`); the Mac mini will replace it.

**How it works now (MacBook, live 2026-12-19):**

- A hidden standard user `agent` (no known password, SSH key only). sshd takes only `agent`,
  and knight's key may run only `/usr/local/libexec/flowion-mac-bridge` (forced command), only
  through the tunnel. The owner's home is 700.
- The Mac opens the tunnel (`io.castle.mac-bridge-tunnel`, `ssh -R 127.0.0.1:2222` to
  `tunnel@agents`), so the Rack never connects to the home network.
- `mac` pushes the agent's commit to `~agent/flowion.git`; the bridge runs Bazel in one of two
  queued slots (`~agent/ws/N`, each its own output base). On knight, `tools/bazel` sends an
  agent's `host-xcode` tests there by itself.
- Signing: `agent` has its own keychain (`flowion-signing`, also its default keychain) with the
  development identity (SHA-1 `2EEDB928…`) and Apple's WWDR G3 intermediate, plus the
  `match Development io.flowion.*` profiles copied from the owner. Re-import (a renewed
  certificate): `swift scripts/export-identity.swift <SHA-1> <path>`, then `mac.yml -K`.
- The phone: macOS shows a USB phone only to the user at the screen, and `agent` never is. So
  the bridge stages the app in `/Users/Shared/flowion-phone`, and one sudo rule lets `agent`
  run `flowion-phone-install`, which copies it out of the agent's reach, checks it (team
  `CT8989UG4A`, an `io.flowion` bundle id, no link leaving the bundle) and installs it with
  `devicectl` as the owner in the owner's session. That rule is the one door in the fence.

**The Mac mini plan.** A machine of its own, so the agent can *be* the user at the screen.
The role already does it; the mini is one inventory host (commented out in `inventory.yml`):

| Variable | MacBook | Mac mini | What it does |
|---|---|---|---|
| `mac_builder_phone_door` | `true` | `false` | the sudo door above; off, the bridge runs `devicectl` as the agent |
| `mac_builder_autologin` | `false` | `true` | the agent logs in at the screen after every boot |
| `mac_builder_power` | `false` | `true` | never sleep, restart after a power cut, wake on LAN |
| `mac_builder_state` | `present`, later `absent` | `present` | `absent` removes the tunnel, bridge, door, sshd drop-in, automatic login and the agent user |

1. **Automatic login needs FileVault off** (the owner's choice, 2026-12-20), and the role
   stops if it is on. macOS refuses
   automatic login on a FileVault Mac, and unlocking FileVault over SSH (macOS 26) leaves it
   at the login window, where the agent is not the user at the screen and cannot see the
   phone. So the trade is: FileVault off, and a stolen mini gives up its disk (the agent's
   development signing key, which is revocable, a checkout of Flowion, and a tunnel key that
   can only forward one port). No production credential is on it. The other way, FileVault on,
   needs a person to log the agent in by Screen Sharing after every restart, or keeps the
   sudo door.
2. **The agent's password stays one nobody keeps:** automatic login sets a new random one and
   writes it only to `/etc/kcpassword` (root, 600), the file macOS reads at boot.
3. **On the home network, like the MacBook,** not on the Rack: the tunnel keeps "the Rack
   never connects home", and the phone stays reachable on home Wi-Fi. Installs work wirelessly
   (the owner's phone on the MacBook, 2026-12-20): once paired, the phone needs no cable, so
   the mini can sit anywhere on the home network. Wired Ethernet still, for the tunnel.
4. **Pair once:** `mac pair` from knight, the owner taps Trust on the phone.
5. **Disk: 1 TB.** Each slot's output base grows to 20-45 GB; with the repository cache, Xcode,
   simulator runtimes and the agent's simulators, 512 GB fills, as the MacBook nearly did.
6. **Slots:** start at 2, then measure; an M4 Pro may take 3.
7. **The MacBook afterwards:** `mac_builder_state: absent` on its inventory line and one
   `mac.yml -K` run, so nothing keeps a door open on a personal machine.

Untested until the mini exists: automatic login, the no-door phone path, power settings and
`absent`. The MacBook's variables keep it exactly as it runs today.

## Telemetry (into production's Grafana)

The rack watches itself from the cloud (Flowion ADR-0471): `roles/rack_telemetry`
runs an OpenTelemetry collector on knight as root and pushes to
`rack-telemetry.flowion.io`, a write-only door. Production never connects in.

- **Sent:** host metrics, Incus's per-container metrics, the presence of
  `nativelink` and `Runner.Listener` per container, the host's journal, and named
  units of the containers' journals (`rack_telemetry_container_journals`), and a
  few of NativeLink's own metrics: the action cache's hits and misses, the queue,
  and actions by stage and result, as `rack_nativelink_*` (NativeLink pushes them
  to `127.0.0.1:4327` in its container; an Incus proxy device carries them to the
  collector). Never `claude-remote-control`: what agents type stays here.
- **Where to look:** Grafana, metrics `{deployment_environment="rack"}`, logs
  `{deployment_environment="rack"}` (service names are `rack-knight`,
  `rack-nativelink`, `rack-agents`, `rack-gha-flowion`). The door relabels
  everything as the rack's, whatever the collector sends.
- **The password** comes from Flowion's Secret Manager. Once, on this Mac:

  ```bash
  mkdir -p ~/.config/castle/rack-telemetry && gcloud secrets versions access latest --secret=RACK_TELEMETRY_PASSWORD --project=flowion-admin > ~/.config/castle/rack-telemetry/password && chmod 600 ~/.config/castle/rack-telemetry/password
  ```

  Without it the role does nothing and says so. Rotating it: Terraform replaces
  the password, copy it again, run `site.yml`.
- **An outage** of the door or the uplink queues to disk
  (`/var/lib/rack-telemetry`) and is sent when it is back.

## The rack display

A 7" screen run by **Pawn A2**, a Raspberry Pi 4 (`roles/rack_display`, `display.yml`). It asks
production and knight itself, so it keeps showing one when the other is down.

1. With Raspberry Pi Imager, write **Raspberry Pi OS Lite (64-bit)**, the Debian 13
   version, to a card of 16 GB or more. In its settings: hostname `pawn-a2`, user
   `joatin` with a password, SSH with your public key, and Wi-Fi if it gets no cable.
2. Put Pawn A2 on the **Rack** network in UniFi: from any other it cannot reach knight.
3. Put the two dashboard links in `~/.config/castle/rack-display/links` (see
   `roles/rack_display/defaults/main.yml`). They are secrets, never committed.
4. Run it: `cd ansible && ansible-playbook display.yml -K`

What the screen says, most important first: a critical alert (red), *Can't reach
Flowion* (no answer for 90 seconds; Grafana restarts take about a minute), *Knight is
down*, a running deploy (blue), *Nothing critical*. A number that is missing or too old
is a dash. Logs: `journalctl -u rack-display -u rack-screen` on Pawn A2. To take the
links back, turn off sharing on the two dashboards in Grafana.

Pawn A2 looks after itself (`roles/pi_base`). It restarts when frozen for 15 seconds,
updates at 04:00, starts the browser afresh after that, and restarts at 05:00 if an
update needs it. Its logs live in memory to spare the card, and go to Grafana with its
health through knight's telemetry door, with the same password: `job="rack-pawn-a2"`,
and `{service_name="rack-pawn-a2"}` in Loki. Flowion's `RackPawnA2Silent` says when it
has gone quiet.

## Gambit, the desk PC

Windows 11, used every day, so the code only adds what it lists and leaves the rest alone.
`ansible/host_vars/gambit.yml` holds the apps and the Windows settings (`roles/windows_desktop`).
While nobody uses it, it is a second worker in knight's build farm (`roles/farm_worker`).

**Once, on Gambit:**

1. In the BIOS, turn on virtualisation (SVM).
2. Copy `ansible/roles/windows_desktop/files/bootstrap.ps1` to it and run it in PowerShell
   as administrator: `Set-ExecutionPolicy -Scope Process Bypass; .\bootstrap.ps1`. It lets
   the admin Mac in over SSH, by key, and nobody else. It prints the account name: if it is
   not `joatin`, change `ansible_user` in `inventory.yml`.

**Once, in UniFi:** a fixed address for Gambit, and one policy: Gambit to `192.168.10.196`,
TCP 50071. Nothing else from home to the rack.

**Once, for knight:** `ansible-playbook site.yml -K` opens the farm's door for it. It restarts
NativeLink, so run it when no build is running.

**Then, and after every change,** logged in on Gambit:

```sh
cd ansible && ansible-playbook gambit.yml      # --tags desktop, --tags farm for one half
```

It never restarts Gambit: the first time it stops and asks for a restart, then run it again.
winget and WSL belong to a logged-in user, so those steps run in that session
(`run-in-session.ps1`); the rest goes over SSH.

**Git:** Gambit makes an SSH key of its own, used to reach GitHub and to sign commits. The run
prints it until GitHub has it. It has no passphrase, so whoever owns Gambit has it: remove it
at https://github.com/settings/keys to shut Gambit out.

**The Mac's shortcuts** (`mac-keys.ahk`): the Windows key is Cmd, left Alt is Option, Ctrl
stays Ctrl. Off in Minecraft and full-screen games, and in programs run as administrator.
Win+L still locks. Cmd+Space searches, so switch input language with Alt+Shift;
Ctrl+Option+arrow moves a window to the side. Some games' anti-cheat objects to
AutoHotkey: end the task `castle\mac-keys` in Task Scheduler before playing one.

**When it builds:** after 15 minutes without keyboard, mouse or gamepad, or as soon as the
screen is locked (Win+L), if no game or film fills the screen, no Minecraft is running, and the graphics card and
processor are nearly idle. The first touch ends it, and knight runs the unfinished actions
again. It starts at logon, so after a restart somebody has to log in. What it did:
`%LOCALAPPDATA%\castle\farm.log`. To keep it from building, disable the task
`castle\farm-idle` in Task Scheduler (a later run of `gambit.yml` turns it on again).

**What keeps it apart:** its worker is a sealed WSL distribution, `castle-farm`, made from the
image knight's own worker runs in. It sees no Windows drive and nothing can connect to it. It
still writes to the cache production ships from, so malware that owns Windows could reach a
release: accepted on 2027-01-02, to be looked at again before launch. To shut it out at once,
empty `nativelink_remote_workers` in `host_vars/knight.yml` and run `site.yml`.

After a change: `docker run --rm -v "$PWD/ansible/roles:/r:ro" mcr.microsoft.com/powershell pwsh /r/farm_worker/tests/farm-idle.test.ps1`.

## Security

- **Before the first run**, check `ssh_allowed_cidrs` in `group_vars/all.yml`: only the admin Mac
  (`192.168.1.83/32`, a fixed IP in UniFi). The playbook stops if your own address is not in the list.
- In UniFi, Knight and its containers live on the `Rack` network (VLAN 10, `192.168.10.0/24`) in a zone
  of their own: home ↔ Rack is blocked both ways, and one policy lets only the admin Mac in.
  The Mac needs **Private Wi-Fi address: Fixed**, or its address changes and it locks itself out.
- SSH: no root login, only the `ansible_user`, max 3 tries, no agent or X11 forwarding.
- Once key login works, set `ssh_disable_password_login: true` and run again.
- sudo always asks for a password (5 min cache). A stolen SSH key alone does not give root.
- The `ansible_user` is **not** in `incus-admin`: that group is root-equivalent. Use `sudo incus ...`.
- Host firewall drops all inbound except SSH from `ssh_allowed_cidrs` (and Tailscale if enabled).
  Containers use macvlan, so their traffic does not pass this firewall: filter it in UniFi.
- Security updates install automatically (unattended-upgrades).
- Locked out? Plug in a screen and keyboard and run `sudo nft delete table inet host_fw`.

## Good to know

- **macvlan:** containers are reachable from the whole LAN, but not from Knight itself. Use `incus exec` on Knight, or connect from another machine. If that becomes a problem, switch the profile to a bridge later.
- **Changing limits:** edit `host_vars/knight.yml` and re-run. CPU and memory change live. Disk size changes need `incus config device set <name> root size=...`.

## Settings

- `ansible/inventory.yml`: Knight's address and user
- `ansible/group_vars/all.yml`: timezone, SSH key, package lists
- `ansible/host_vars/knight.yml`: storage pool, network card, image and the container list

## Next steps

- The Mac mini as the build Mac (plan in "The build Mac")
- NUT client pointing at the UniFi UPS
- Snapshots and backups to the UNAS

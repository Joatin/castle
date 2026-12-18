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
| nativelink | 16 | 18 GiB | 32 GiB + the whole Kingston |
| agents | 4 | 8 GiB | 200 GiB |
| gha-flowion | 2 | 3 GiB | 64 GiB |

  Most of the CPU goes to `nativelink`, because it runs the build actions. The other two
  mostly wait for those actions and only run Bazel's client.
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
prints the address at the end; reserve it in UniFi). It speaks the same protocol as Flowion's
farm, so the farm's `rbe` config works with the address swapped:

```sh
bazelisk build --config=rbe \
  --remote_executor=grpc://192.168.10.196:50051 \
  --remote_cache=grpc://192.168.10.196:50051 \
  //some:target
```

Health: `curl http://192.168.10.196:50051/status`. Logs: `sudo incus exec nativelink -- docker logs -f nativelink-nativelink-1`.
There is no authentication: everything that can reach port 50051 (the Rack network and the
admin Mac) may read and write the cache and submit actions. The worker API is on loopback only,
so nothing on the network can register as a worker.

## Agents

The `agents` container runs Claude Code as the user `agent` (`roles/agents`): Flowion cloned
in `~/git/flowion`, Bazel defaulting to knight's NativeLink (`build --config=knight`, each
Bazel server capped at 2 GiB), no permission prompts, and **Remote Control** so knight shows
up in the Claude app. Every session started there gets its own git worktree, up to 6 at once.
The agents push to `main` the way Flowion's agents do; CI's Build & Test stands between a
push and production. They hold no production credentials.

**One time, before the first run:** a fine-grained GitHub token for `flowionab/flowion` only
(Contents, Pull requests and Workflows: read and write; 90-day expiry), saved on the Mac:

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
claude remote-control --name knight --spawn worktree --capacity 6 --permission-mode bypassPermissions
                    # answer y and trust the folder; Ctrl-C once it says it is connected
```

Then run the playbook again: it starts `claude-remote-control.service` and keeps it running.
The login expires: `claude auth status --text` shows when (`Sign-in ends:`), and `/login` renews it.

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

- GitHub Actions runner for Flowion in `gha-flowion`
- NUT client pointing at the UniFi UPS
- Snapshots and backups to the UNAS

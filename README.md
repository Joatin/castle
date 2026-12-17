# Rack infrastructure

Ansible for the home rack. The first host is **knight** (i9-10900K, 32 GB) running **Debian 13 with Incus**.

This first version:

- upgrades Debian, installs host tools (SMART, sensors, NUT client and so on) and reports disk health
- sets up your SSH key, passwordless sudo and higher inotify limits for Bazel
- installs Incus (with VM support) and initialises it with:
  - a btrfs storage pool (350 GiB loop file on the NVMe), so every container gets a real disk limit
  - a default profile where containers get their own LAN address from UniFi via macvlan
- creates three unprivileged Debian 13 containers with Docker:

| Name | CPU | RAM | Disk |
|---|---|---|---|
| nativelink | 4 | 6 GiB | 32 GiB |
| agents | 8 | 16 GiB | 200 GiB |
| gha-flowion | 4 | 6 GiB | 64 GiB |

NativeLink, the agents and the GitHub runner themselves come in the next step.

## 1. Install Debian on Knight

1. Install Debian 13 from the netinst ISO onto the 500 GB NVMe. Guided partitioning, whole disk, ext4 is fine.
2. Hostname `knight`. **Leave the root password empty**: the user you create then gets sudo automatically.
3. In the software selection, pick only **SSH server** and **standard system utilities** (no desktop).
4. Reserve Knight's IP in UniFi.
5. Leave the SATA SSD untouched for now. It becomes the NativeLink cache in a later step.

## 2. Prepare your machine

```sh
# Ansible (macOS)
brew install ansible

# Give your key to the user on Knight (asks for the password once)
ssh-copy-id admin@knight.lan
```

Change `ansible_user` in `ansible/inventory.yml` if your user is not called `admin`.

If you reinstalled Knight and SSH complains about a changed host key:

```sh
ssh-keygen -R knight.lan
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
ssh admin@knight.lan incus list
ssh admin@knight.lan incus exec agents -- docker run --rm hello-world
```

The playbook prints each container's LAN address at the end. You can SSH straight into them as root with your key.

When key login works, set `ssh_disable_password_login: true` in `ansible/group_vars/all.yml` and run the playbook again.

## Security

- **Before the first run**, set `ssh_allowed_cidrs` in `group_vars/all.yml` to the rack/admin VLAN
  and the network you run Ansible from. The playbook stops if your own address is not in the list.
- SSH: no root login, only the `admin` user, max 3 tries, no agent or X11 forwarding.
- Once key login works, set `ssh_disable_password_login: true` and run again.
- sudo always asks for a password (5 min cache). A stolen SSH key alone does not give root.
- `admin` is **not** in `incus-admin`: that group is root-equivalent. Use `sudo incus ...`.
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

- SATA SSD as a separate storage pool for the NativeLink cache
- NativeLink (cache, scheduler and worker) in `nativelink`
- GitHub Actions runner for Flowion in `gha-flowion`
- Agent environment in `agents`
- NUT client pointing at the UniFi UPS
- Snapshots and backups to the UNAS

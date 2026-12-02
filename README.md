# GNU/Linux Machine → Proxmox LXC Container Converter

Converts a running GNU/Linux machine or VM into a Proxmox LXC container by
pulling its filesystem over SSH and importing it with `pct create`.

Tested on **Proxmox VE 7 and 8 and 9**.

Original creator: https://github.com/my5t3ry/machine-to-proxmox-lxc-ct-converter
I updated it to work for the newer version of Proxmox with Claude AI.

---

## Prerequisites

| Requirement | Notes |
|---|---|
| Run on the Proxmox host as root | Requires `pct` (and `qm` for `--source-vmid`) |
| Root SSH access to the source | **Key-based recommended**: `ssh-copy-id root@<source>` from the Proxmox host. Password auth needs `sshpass`. |
| GNU `tar` + GNU `find` on the source | Standard on Debian/Ubuntu/RHEL. Alpine: `apk add tar findutils` |
| `zstd` (optional) | On both ends → fast multi-core transfer compression |

---

## Installation

```bash
git clone https://github.com/Intersepter/Proxmox-VM-to-LXC.git
cd Proxmox-VM-to-LXC
chmod +x convert.sh bashconvert
```

`convert.sh` (interactive) and `bashconvert` (CLI) share the logic in
`lib/vm2lxc-lib.sh`; keep the `lib/` folder next to them.

---

## What a conversion does

1. **Preflight, before anything is copied**: SSH login (retried on connection
   errors, never hangs at a password prompt), `no-lxc` tag on the source VM,
   source data size vs. `--root-size`, free space in `--tmpdir`, static-IP
   clash on the network, container ID free.
2. **Copy** the filesystem over SSH. Special files that an unprivileged
   container cannot hold (device nodes, sockets) are filtered *at the source*,
   including inside Docker image layers.
3. **`pct create --start 0`**, keeping the source's **MAC address** (so DHCP
   leases and reservations keep the same IP).
4. **Verify**: every path in the archive must exist in the new container.
   Files Proxmox manages itself (machine-id, getty@tty1, hostname, hosts, …)
   are allowed to differ. **On any failure the new container is destroyed**;
   the source is never modified.
5. **Start** — only when it cannot clash with the source: if the source still
   runs with the same MAC/IP, the CT is left stopped, or with `--stop-source`
   the source is shut down first (and a source VM's `onboot` is disabled).

---

## Usage

### Interactive (whiptail TUI)

```bash
./convert.sh
```

### Non-interactive (CLI)

```
./bashconvert --help

Required:
  -n|--name         <hostname>      LXC container hostname
  -t|--target       <address>       Source machine SSH address
  -i|--id           <ctid>          New Proxmox container ID
  -s|--root-size    <GB>            Root filesystem size in GB
  -a|--ip           <ip|dhcp>       Container IP or 'dhcp'
  -b|--bridge       <bridge>        Proxmox bridge (e.g. vmbr0)
  -m|--memory       <MB>            Memory in MB
  -d|--disk-storage <pool>          Proxmox storage pool

Container access:
  -p|--password     <password>      New root password (min. 5 chars). Omit to
                                    keep the source's accounts (key-only login)
  -K|--ssh-public-keys <file>       authorized_keys file to add for root

Source / SSH:
  -P|--port         <port>          SSH port (default: 22)
  -S|--ssh-password <password>      SSH password (omit for key-based auth)
  -I|--ssh-identity <keyfile>       SSH private key to use
     --source-vmid  <vmid>          Source is VM <vmid> on this node: honours the
                                    'no-lxc' tag, takes MAC + onboot from it
     --stop-source                  Shut the source down after copy+verify,
                                    then start the CT

Network:
  -c|--cidr         <prefix>        Subnet prefix (default: 24)
  -g|--gateway      <ip>            Gateway (required for static IP)
  -N|--nameserver   <ip>            DNS nameserver (default: 1.1.1.1)
     --hwaddr       <auto|random|MAC>  default auto = keep the source's MAC

Container:
  -C|--cores        <n>             CPU cores (default: 1)
  -o|--ostype       <type>          debian|ubuntu|centos|fedora|opensuse|
                                    archlinux|alpine|unmanaged (default: unmanaged)
  -u|--unprivileged                 Unprivileged container (recommended)
     --no-start                     Create and verify, but do not start

Transfer:
     --compress     <auto|none|gzip|zstd>  auto = zstd if on both ends, else none
     --tmpdir       <dir>           Archive staging dir (default: /var/tmp)
     --exclude-docker               Don't copy Docker/containerd/podman data
     --skip-size-check              Don't abort when the data looks too big

Verification:
     --no-verify                    Skip the post-create file check
     --verify-allow <glob>          Extra path allowed to be missing (repeatable)
     --keep-on-failure              Keep (stopped) CT if verification fails
```

Exit codes: `0` ok · `1` bad input / preflight refused · `2` copy failed ·
`3` `pct create`/start failed · `4` verification failed (rolled back).

**Proxmox VM → CT, same MAC/IP, key-only login, switch over automatically:**
```bash
./bashconvert -n n8n -t 192.168.1.50 -i 211 -s 16 -a dhcp -b vmbr0 \
  -m 2048 -C 2 -d local-lvm -o debian -u --source-vmid 109 --stop-source
```

**Static IP, SSH password auth, new root password:**
```bash
./bashconvert -n myserver -t 192.168.1.50 -i 200 -s 8 \
  -a 192.168.1.50 -c 24 -g 192.168.1.1 -b vmbr0 -m 512 -d local-lvm \
  -p mypassword -S sshpassword -o ubuntu -u
```

---

## What is not copied

| Not copied | Reason |
|---|---|
| Contents of `/proc /sys /dev /run /tmp /var/tmp /mnt /media` | Virtual / temporary. The directories themselves are kept (with their permissions). |
| Contents of every non-local mount (NFS, CIFS, tmpfs, Docker's live overlay mounts, …) | Not part of this machine's disk. Mount-point directories are kept. |
| Block/char device nodes, anywhere (also in Docker layers) | An unprivileged CT can't `mknod` them (`Cannot mknod`). Docker/the kernel recreate them. **Exception:** char `0:0` overlayfs whiteouts are kept, otherwise files deleted in image layers would reappear. |
| Unix sockets | Runtime-only; tar can't store them. |
| `/swapfile`, `/swap.img`, `lost+found`, `/var/lib/lxc`, `/var/lib/lxd`, `/snap`, `/var/snap`, apt package cache | Not usable / not needed in a CT |
| `/var/lib/docker`, `containerd`, `containers` | **Only with `--exclude-docker`.** By default Docker data (images, volumes) is copied. |

Earlier versions also excluded `*.log`, `*.gz`, `*.sql` everywhere, which
silently dropped database dumps and compressed files inside packages and
Docker layers. That has been removed.

---

## Problems seen in real conversions and how they are handled

| # | Problem | Handling |
|---|---|---|
| 1 | New MAC → DHCP gave a different IP | MAC kept by default (`--hwaddr auto`, from `qm config` or the source's default interface) |
| 2 | `Cannot mknod` for device files in Docker layers | Device nodes filtered at the source; whiteouts kept |
| 3 | False "missing files" for machine-id ×2, getty@tty1 | Proxmox-managed paths are allow-listed in the check; add more with `--verify-allow` |
| 4 | Root password "lost" | Without `-p` the source's `/etc/shadow` and `authorized_keys` are kept → key-only login keeps working |
| 5 | SSH refused because the host key wasn't on the source | Preflight fails fast with the `ssh-copy-id` command to run; nothing is created |
| 6 | Unix socket in a Docker layer reported missing | Sockets are never archived, so the check never expects them |
| 7 | Static IP already used by another host | Preflight ping/ARP check refuses clashing IPs (the source's own IP is fine) |
| 8 | 209 GB VM too big | Size check vs. `--root-size` and temp space before copying; VMs tagged `no-lxc` are refused |
| 9 | 45 min for 13 GB (single-core gzip) | No more single-threaded gzip: multi-core zstd when available, otherwise uncompressed |
| 10 | Agents broke off on login timeouts | `BatchMode` (no prompt hangs), SSH connect retries, keep-alives; any failure after `pct create` rolls back |

---

## Notes

- **Unprivileged containers** (`-u`) are recommended; they get
  `nesting=1,keyctl=1` so Docker works inside.
- Docker in an unprivileged CT on **ZFS** storage may fall back to the slow
  `vfs` storage driver; prefer an ext4/LVM-thin rootfs for Docker hosts.
- Copying a **live** system: files that change during the copy are taken as
  they are. For databases, stop the service (or its Docker containers) on the
  source before converting.
- Only `net0` of the source VM is mapped.

---

## Tests

```bash
sudo ./tests/run-tests.sh
```

Runs without Proxmox: `pct`, `qm`, `ssh`, `ping` and `ip` are stubbed
(`tests/stubs/`), and a fake source filesystem with Docker layers, device
nodes, sockets, whiteouts, hard links and mounts is converted end-to-end. The
`pct create` stub refuses device nodes exactly like an unprivileged extract.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `pct` not found | Run on the Proxmox host, not inside a VM or LXC |
| `Key-based SSH login ... failed` | `ssh-copy-id root@<source>` from the Proxmox host, or use `-S`/`-I` |
| `does not fit into --root-size` | Raise `-s`, or keep the machine as a VM and tag it `no-lxc` |
| `Not enough space in /var/tmp` | `--tmpdir /path/on/big/disk` or `--compress zstd` |
| `IP ... already in use` | Choose a free IP or `-a dhcp` |
| `Verification failed: N ... missing` | The listed paths did not survive `pct create`; CT was rolled back. If a path is expected to differ, add `--verify-allow 'path/glob'` |
| CT created but "NOT started" | Source still runs with the same MAC/IP. Stop it (and disable its onboot), then `pct start <id>`, or use `--stop-source` |
| Container won't start | `pct start <id> --debug` and `pct config <id>` |

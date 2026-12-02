#!/bin/bash
# shellcheck shell=bash
# -------------------------------------------------------------------------
# vm2lxc-lib.sh — shared conversion logic for convert.sh and bashconvert.
#
# Flow (vm2lxc_run):
#   1. validate options, make sure the CT id is free
#   2. source VM checks (no-lxc tag, MAC from qm config)       [--source-vmid]
#   3. SSH preflight + probe of the source (tools, size, MAC)
#   4. size / temp-space / IP-clash checks — abort BEFORE copying anything
#   5. stream the filesystem over SSH (special files filtered at the source)
#   6. pct create --start 0
#   7. verify every archived path exists in the new rootfs, else roll back
#   8. start the CT only when it cannot clash with the still-running source
#
# The source machine is never modified unless --stop-source is given.
# -------------------------------------------------------------------------

VM2LXC_VERSION="2.0.0"

# ---- defaults -----------------------------------------------------------
vm2lxc_defaults()
{
    id=""; name=""; target=""; port=22; ssh_user="root"
    ssh_password=""; ssh_identity=""
    rootsize=""; ip=""; cidr=24; gateway=""; bridge=""
    memory=""; cores=1; storage=""; nameserver="1.1.1.1"; ostype="unmanaged"
    password=""; ssh_public_keys=""; unprivileged=0
    hwaddr="auto"; source_vmid=""; compress="auto"; tmpdir="${TMPDIR:-/var/tmp}"
    stop_source=0; start_ct=1; verify=1; keep_on_failure=0
    exclude_docker=0; skip_size_check=0
    verify_allow=()
}

# Paths Proxmox itself creates/rewrites/removes inside a new container.
# They are allowed to be missing after `pct create` (problem #3).
VM2LXC_VERIFY_ALLOW_DEFAULT=(
    'etc/machine-id'
    'var/lib/dbus/machine-id'
    'etc/systemd/system/getty.target.wants/getty@tty*.service'
    'etc/systemd/system/multi-user.target.wants/getty@tty*.service'
    'etc/hostname'
    'etc/hosts'
    'etc/resolv.conf'
    'etc/network/interfaces'
    'etc/systemd/network/eth*.network'
    'etc/sysconfig/network'
    'etc/sysconfig/network-scripts/ifcfg-eth*'
    'etc/securetty'
    'etc/inittab'
    'dev/*'
)

# ---- logging ------------------------------------------------------------
vm2lxc_info() { printf '[vm2lxc] %s\n' "$*" >&2; }
vm2lxc_warn() { printf '[vm2lxc] WARNING: %s\n' "$*" >&2; }
vm2lxc_err()  { printf '[vm2lxc] ERROR: %s\n' "$*" >&2; }

# ---- validators ---------------------------------------------------------
vm2lxc_is_uint() { [[ $1 =~ ^[0-9]+$ ]]; }
vm2lxc_is_mac()  { [[ $1 =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]; }
vm2lxc_is_ipv4()
{
    [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do
        [ "$o" -le 255 ] || return 1
    done
}

# Prints one error per line; returns 1 if anything is wrong.
vm2lxc_validate()
{
    local -a e=()
    [ -z "$name" ]     && e+=("hostname (--name) is required")
    [ -z "$target" ]   && e+=("target address (--target) is required")
    [ -z "$bridge" ]   && e+=("bridge (--bridge) is required")
    [ -z "$storage" ]  && e+=("storage pool (--disk-storage) is required")
    [ -z "$ip" ]       && e+=("IP (--ip <address|dhcp>) is required")
    vm2lxc_is_uint "$id"       || e+=("container id must be a number (got '$id')")
    vm2lxc_is_uint "$rootsize" || e+=("root size must be a number of GB (got '$rootsize')")
    vm2lxc_is_uint "$memory"   || e+=("memory must be a number of MB (got '$memory')")
    vm2lxc_is_uint "$cores"    || e+=("cores must be a number (got '$cores')")
    vm2lxc_is_uint "$port"     || e+=("SSH port must be a number (got '$port')")
    if [ -n "$ip" ] && [ "$ip" != "dhcp" ]; then
        vm2lxc_is_ipv4 "$ip"      || e+=("invalid IP address '$ip'")
        vm2lxc_is_ipv4 "$gateway" || e+=("a valid --gateway is required for a static IP")
        { vm2lxc_is_uint "$cidr" && [ "$cidr" -le 32 ]; } || e+=("invalid CIDR prefix '$cidr'")
    fi
    if [ -n "$password" ] && [ "${#password}" -lt 5 ]; then
        e+=("container root password must be at least 5 characters")
    fi
    if [ -n "$ssh_public_keys" ] && [ ! -r "$ssh_public_keys" ]; then
        e+=("SSH public key file '$ssh_public_keys' is not readable")
    fi
    case "$hwaddr" in
        auto|random) ;;
        *) vm2lxc_is_mac "$hwaddr" || e+=("--hwaddr must be auto, random or a MAC address (got '$hwaddr')") ;;
    esac
    case "$compress" in
        auto|none|gzip|zstd) ;;
        *) e+=("--compress must be auto, none, gzip or zstd (got '$compress')") ;;
    esac
    if [ -n "$source_vmid" ] && ! vm2lxc_is_uint "$source_vmid"; then
        e+=("--source-vmid must be a number (got '$source_vmid')")
    fi
    if [ "$stop_source" = 1 ] && [ "$start_ct" = 0 ]; then
        e+=("--stop-source makes no sense together with --no-start")
    fi
    [ ${#e[@]} -eq 0 ] && return 0
    printf '%s\n' "${e[@]}"
    return 1
}

# ---- SSH ----------------------------------------------------------------
vm2lxc_ssh()
{
    local -a cmd=(ssh -p "$port"
        -o StrictHostKeyChecking=accept-new
        -o ConnectTimeout="${VM2LXC_SSH_CONNECT_TIMEOUT:-15}"
        -o ServerAliveInterval=30
        -o ServerAliveCountMax=10)
    [ -n "$ssh_identity" ] && cmd+=(-i "$ssh_identity")
    if [ -n "$ssh_password" ]; then
        SSHPASS="$ssh_password" sshpass -e "${cmd[@]}" "${ssh_user}@${target}" "$@"
    else
        # BatchMode: fail immediately instead of hanging at a password prompt
        "${cmd[@]}" -o BatchMode=yes "${ssh_user}@${target}" "$@"
    fi
}

# Retry only connection-level failures (ssh 255) — problem #10.
vm2lxc_ssh_retry()
{
    local n=1 rc max="${VM2LXC_SSH_RETRIES:-3}" delay="${VM2LXC_RETRY_DELAY:-5}"
    while :; do
        vm2lxc_ssh "$@"; rc=$?
        [ "$rc" -ne 255 ] && return "$rc"
        [ "$n" -ge "$max" ] && return "$rc"
        vm2lxc_warn "SSH connection failed (attempt $n/$max), retrying in $((n * delay))s..."
        sleep $((n * delay))
        n=$((n + 1))
    done
}

vm2lxc_ssh_hint()
{
    local rc=$1
    if [ -n "$ssh_password" ]; then
        case "$rc" in
            5) vm2lxc_err "SSH password for ${ssh_user}@${target} was rejected (or password login is disabled on the target)." ;;
            6) vm2lxc_err "SSH host key for ${target} is unknown/changed; check ~/.ssh/known_hosts." ;;
            *) vm2lxc_err "Cannot reach ${ssh_user}@${target}:${port} over SSH (exit $rc)." ;;
        esac
    else
        vm2lxc_err "Key-based SSH login to ${ssh_user}@${target}:${port} failed (exit $rc)."
        vm2lxc_err "Authorise this Proxmox host's key on the source first, e.g.:"
        vm2lxc_err "    ssh-copy-id -p ${port} ${ssh_user}@${target}"
        vm2lxc_err "(or pass --ssh-identity <keyfile> / --ssh-password <password>)"
    fi
}

# Remote probe script (POSIX sh, runs on the source).
vm2lxc_probe_script()
{
    cat <<'EOF'
echo "VM2LXC_PROBE=1"
if tar --version 2>/dev/null | grep -q 'GNU tar'; then echo gnu_tar=1; else echo gnu_tar=0; fi
if find --version 2>/dev/null | grep -q 'GNU'; then echo gnu_find=1; else echo gnu_find=0; fi
if command -v zstd >/dev/null 2>&1; then echo has_zstd=1; else echo has_zstd=0; fi
if [ "$(id -u)" = 0 ]; then echo is_root=1; else echo is_root=0; fi
echo "used_kb=$(df -P -k -t ext2 -t ext3 -t ext4 -t xfs -t btrfs -t zfs -t f2fs -t jfs -t reiserfs 2>/dev/null | awk 'NR>1 && !seen[$1]++ {s+=$3} END {print s+0}')"
dev=$(ip route show default 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}')
echo "iface=$dev"
if [ -n "$dev" ] && [ -r "/sys/class/net/$dev/address" ]; then echo "mac=$(cat "/sys/class/net/$dev/address")"; fi
EOF
}

# -------------------------------------------------------------------------
# vm2lxc_collectfs — runs on the SOURCE machine (sent via `declare -f`).
# POSIX sh; needs GNU find + GNU tar on the source.
#
#   $1 root (default /)   $2 compression none|gzip|zstd
#   $3 1 = drop docker/containerd/podman data   $4 mounts table
#
# What is NOT archived, and why:
#   * block devices and sockets anywhere (also inside Docker image layers):
#     an unprivileged CT cannot mknod devices ("Cannot mknod", problem #2)
#     and sockets are runtime-only files tar cannot store (problem #6).
#     Docker/the kernel recreate them at runtime.
#   * char devices — EXCEPT 0:0, which are overlayfs "whiteouts" (deleted
#     files in Docker layers). Those can be created in a user namespace and
#     dropping them would resurrect deleted files inside images.
#   * contents of /proc /sys /dev /run /tmp /var/tmp /mnt /media and of any
#     non-local mount (NFS, tmpfs, Docker's live overlay mounts, ...).
#     The mount-point directories themselves are kept.
# -------------------------------------------------------------------------
vm2lxc_collectfs()
{
    _root=${1:-/}; _comp=${2:-none}; _nodocker=${3:-0}; _mounts=${4:-}
    if [ -z "$_mounts" ] && [ "$_root" = "/" ]; then _mounts=/proc/mounts; fi
    cd "$_root" || { echo "vm2lxc: cannot cd to $_root" >&2; return 2; }

    case "$_comp" in
        none) _zc="cat" ;;
        zstd) _zc="zstd -q -T0 -3 -c" ;;
        gzip) if command -v pigz >/dev/null 2>&1; then _zc="pigz -1 -c"; else _zc="gzip -1 -c"; fi ;;
        *) echo "vm2lxc: unknown compression '$_comp'" >&2; return 2 ;;
    esac

    set --
    # keep the directory itself, drop what is inside
    for _p in ./proc ./sys ./dev ./run ./tmp ./var/tmp ./mnt ./media \
              ./var/cache/apt/archives ./var/lib/lxcfs; do
        set -- "$@" -path "$_p/*" -o
    done
    # drop completely
    for _p in ./lost+found ./swap.img ./swapfile ./var/lib/lxc ./var/lib/lxd \
              ./snap ./var/snap; do
        set -- "$@" -path "$_p" -o
    done
    if [ "$_nodocker" = 1 ]; then
        for _p in ./var/lib/docker ./var/lib/containerd ./var/lib/containers; do
            set -- "$@" -path "$_p/*" -o
        done
    fi
    if [ -n "$_mounts" ] && [ -r "$_mounts" ]; then
        while read -r _dev _mnt _fs _rest; do
            case "$_fs" in
                ext2|ext3|ext4|xfs|btrfs|zfs|f2fs|jfs|reiserfs|nilfs2|bcachefs) continue ;;
            esac
            # /proc/mounts escapes blanks as \040 — decode, then escape glob chars
            _mnt=$(printf '%s' "$_mnt" | sed 's/\\\([0-7][0-7][0-7]\)/\\0\1/g')
            _mnt=$(printf '%b' "$_mnt" | sed 's/[][*?\\]/\\&/g')
            [ "$_mnt" = "/" ] && continue
            set -- "$@" -path ".$_mnt/*" -o
        done < "$_mounts"
    fi

    _acl=""
    if tar --acls -cf /dev/null -T /dev/null 2>/dev/null; then _acl="--acls"; fi

    _rcf=$(mktemp) || return 2
    {
        find . \( "$@" -false \) -prune \
            -o -type b -o -type s \
            -o \( -type c ! -exec sh -c 'test "$(stat -c %t:%T "$1")" = "0:0"' _ {} \; \) \
            -o -print0 \
        | tar --null --no-recursion -T - -cf - \
              --numeric-owner --sparse --xattrs --xattrs-include='*' $_acl \
              --ignore-failed-read --warning=no-file-changed \
              --warning=no-file-removed --warning=no-file-ignored
        echo $? > "$_rcf"
    } | $_zc
    _zrc=$?
    _trc=$(cat "$_rcf"); rm -f "$_rcf"
    if [ "$_zrc" -ne 0 ]; then echo "vm2lxc: compressor failed ($_zrc)" >&2; return 3; fi
    case "$_trc" in
        0) ;;
        1) echo "vm2lxc: note: some files changed while being read (live system)" >&2 ;;
        *) echo "vm2lxc: tar failed ($_trc)" >&2; return 4 ;;
    esac
    return 0
}

# ---- Proxmox helpers ----------------------------------------------------
vm2lxc_ct_exists() { pct status "$1" >/dev/null 2>&1; }
vm2lxc_vm_exists() { command -v qm >/dev/null 2>&1 && qm status "$1" >/dev/null 2>&1; }

vm2lxc_vm_running()
{
    qm status "$1" 2>/dev/null | grep -q 'status: running'
}

# The MAC the source answers with for an IP, if it is in the neighbour table.
vm2lxc_neigh_mac()
{
    ip neigh show "$1" 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="lladdr") {print toupper($(i+1)); exit}}'
}

vm2lxc_ip_responds()
{
    ping -c 2 -W 1 "$1" >/dev/null 2>&1 && return 0
    [ -n "$(vm2lxc_neigh_mac "$1")" ]
}

vm2lxc_source_up()
{
    if [ -n "$source_vmid" ]; then
        vm2lxc_vm_running "$source_vmid"
    else
        ping -c 2 -W 1 "$target" >/dev/null 2>&1
    fi
}

vm2lxc_rollback()
{
    if [ "$keep_on_failure" = 1 ]; then
        vm2lxc_warn "--keep-on-failure: leaving CT $id in place for inspection (it is NOT started)."
        return 0
    fi
    vm2lxc_warn "Rolling back: destroying CT $id. The source machine was not touched."
    pct unmount "$id" >/dev/null 2>&1
    pct destroy "$id" >/dev/null 2>&1 || vm2lxc_err "pct destroy $id failed — remove it by hand."
}

vm2lxc_verify_allowed()
{
    local p=$1 pat
    for pat in "${VM2LXC_VERIFY_ALLOW_DEFAULT[@]}" "${verify_allow[@]}"; do
        pat=${pat#/}
        # shellcheck disable=SC2053  # glob match is intended
        [[ $p == $pat ]] && return 0
    done
    return 1
}

# Every path in the archive must exist in the new rootfs (problems #3, #6).
vm2lxc_verify()
{
    local archive=$1 out mnt listing p checked=0 missing=0 allowed=0
    out=$(pct mount "$id" 2>&1) || { vm2lxc_err "pct mount $id failed: $out"; return 1; }
    mnt=$(sed -n "s/.*mounted CT [0-9]* in '\(.*\)'.*/\1/p" <<<"$out")
    [ -z "$mnt" ] && mnt="/var/lib/lxc/$id/rootfs"

    listing=$(mktemp "${tmpdir}/vm2lxc-list-XXXXXX") || { pct unmount "$id"; return 1; }
    if ! tar -tf "$archive" --quoting-style=literal > "$listing"; then
        vm2lxc_err "Could not list archive $archive"
        rm -f "$listing"; pct unmount "$id" >/dev/null 2>&1
        return 1
    fi
    while IFS= read -r p; do
        p=${p#./}; p=${p%/}
        [ -z "$p" ] && continue
        if vm2lxc_verify_allowed "$p"; then allowed=$((allowed + 1)); continue; fi
        checked=$((checked + 1))
        if [ ! -e "$mnt/$p" ] && [ ! -L "$mnt/$p" ]; then
            missing=$((missing + 1))
            [ "$missing" -le 20 ] && vm2lxc_err "  missing in CT: /$p"
        fi
    done < "$listing"
    rm -f "$listing"
    pct unmount "$id" >/dev/null 2>&1

    if [ "$missing" -gt 0 ]; then
        [ "$missing" -gt 20 ] && vm2lxc_err "  ... and $((missing - 20)) more"
        vm2lxc_err "Verification failed: $missing of $checked archived paths are missing in CT $id."
        return 1
    fi
    vm2lxc_info "Verified: all $checked archived paths exist in CT $id ($allowed Proxmox-managed paths skipped)."
    return 0
}

vm2lxc_stop_source()
{
    local i
    if [ -n "$source_vmid" ]; then
        vm2lxc_info "Shutting down source VM $source_vmid (and disabling its onboot)..."
        qm set "$source_vmid" --onboot 0 >/dev/null 2>&1 || true
        qm shutdown "$source_vmid" --timeout 180 || true
    else
        vm2lxc_info "Powering off source ${target} over SSH..."
        vm2lxc_ssh 'poweroff || shutdown -h now' >/dev/null 2>&1 || true
    fi
    for ((i = 0; i < ${VM2LXC_STOP_WAIT:-90}; i++)); do
        vm2lxc_source_up || return 0
        sleep 2
    done
    vm2lxc_source_up && return 1
    return 0
}

# ---- main flow ----------------------------------------------------------
# Returns 0 on success. Exit codes: 1 bad input / preflight, 2 copy failed,
# 3 pct create failed, 4 verification failed (rolled back).
vm2lxc_run()
{
    local errors l
    if ! errors=$(vm2lxc_validate); then
        while IFS= read -r l; do vm2lxc_err "$l"; done <<<"$errors"
        return 1
    fi

    if vm2lxc_ct_exists "$id" || vm2lxc_vm_exists "$id"; then
        vm2lxc_err "ID $id is already in use on this Proxmox node."
        return 1
    fi

    # -- source VM (problem #8 no-lxc tag, problem #1 MAC) ----------------
    local vm_mac="" vm_onboot=0 cfg tags
    if [ -n "$source_vmid" ]; then
        if ! cfg=$(qm config "$source_vmid" 2>&1); then
            vm2lxc_err "qm config $source_vmid failed: $cfg"
            return 1
        fi
        tags=$(sed -n 's/^tags: //p' <<<"$cfg")
        if tr -s ';, ' '\n' <<<"$tags" | grep -qx 'no-lxc'; then
            vm2lxc_err "VM $source_vmid is tagged 'no-lxc' — it must stay a VM. Not converting."
            return 1
        fi
        vm_mac=$(sed -n 's/^net0: [a-z0-9]*=\([0-9A-Fa-f:]\{17\}\).*/\1/p' <<<"$cfg")
        grep -q '^onboot: 1' <<<"$cfg" && vm_onboot=1
    fi

    # -- SSH preflight (problems #5, #10) ---------------------------------
    if [ -n "$ssh_password" ] && ! command -v sshpass >/dev/null 2>&1; then
        vm2lxc_err "sshpass is required for --ssh-password (apt-get install sshpass)."
        return 1
    fi
    vm2lxc_info "Checking SSH access to ${ssh_user}@${target}:${port} ..."
    local probe rc
    probe=$(vm2lxc_ssh_retry "$(vm2lxc_probe_script)"); rc=$?
    if [ "$rc" -ne 0 ] || ! grep -q '^VM2LXC_PROBE=1' <<<"$probe"; then
        vm2lxc_ssh_hint "$rc"
        return 1
    fi
    local -A P=()
    local k v
    while IFS='=' read -r k v; do [ -n "$k" ] && P[$k]=$v; done <<<"$probe"
    if [ "${P[is_root]}" != 1 ]; then
        vm2lxc_err "Must log in as root on the source (logged in as '${ssh_user}' without root rights)."
        return 1
    fi
    if [ "${P[gnu_tar]}" != 1 ] || [ "${P[gnu_find]}" != 1 ]; then
        vm2lxc_err "The source needs GNU tar and GNU find (busybox/Alpine: apk add tar findutils)."
        return 1
    fi

    # -- MAC (problem #1) -------------------------------------------------
    local mac=""
    case "$hwaddr" in
        random) mac="" ;;
        auto)
            mac=${vm_mac:-${P[mac]}}
            if [ -z "$mac" ]; then
                vm2lxc_warn "Could not detect the source MAC; the CT gets a new one and DHCP may hand out a different IP."
            fi
            ;;
        *) mac=$hwaddr ;;
    esac
    mac=${mac^^}
    [ -n "$mac" ] && vm2lxc_info "Keeping MAC address $mac"

    # -- size checks (problems #8, #9) ------------------------------------
    local used_kb=${P[used_kb]:-0} need_gb avail_kb need_tmp_kb
    need_gb=$(( (used_kb * 11 / 10 + 1048575) / 1048576 ))
    vm2lxc_info "Source uses about $(( (used_kb + 1048575) / 1048576 )) GiB on local filesystems."
    if [ "$skip_size_check" != 1 ] && [ "$used_kb" -gt 0 ] && [ "$need_gb" -gt "$rootsize" ]; then
        vm2lxc_err "Source data (~${need_gb} GiB incl. 10% headroom) does not fit into --root-size ${rootsize} GiB."
        vm2lxc_err "Increase --root-size, or keep this machine as a VM (tag it 'no-lxc')."
        vm2lxc_err "(--skip-size-check overrides this; Docker/excluded paths may make the real size smaller.)"
        return 1
    fi

    local comp=$compress
    if [ "$comp" = auto ]; then
        if [ "${P[has_zstd]}" = 1 ] && command -v zstd >/dev/null 2>&1; then comp=zstd; else comp=none; fi
    fi
    if [ "$comp" = zstd ] && ! command -v zstd >/dev/null 2>&1; then
        vm2lxc_err "--compress zstd needs zstd on this Proxmox host."
        return 1
    fi
    vm2lxc_info "Transfer compression: $comp"

    mkdir -p "$tmpdir" || return 1
    avail_kb=$(df -P -k "$tmpdir" | awk 'NR==2 {print $4}')
    if [ "$comp" = none ]; then need_tmp_kb=$used_kb; else need_tmp_kb=$((used_kb * 7 / 10)); fi
    if [ "$skip_size_check" != 1 ] && [ -n "$avail_kb" ] && [ "$need_tmp_kb" -gt "$avail_kb" ]; then
        vm2lxc_err "Not enough space in $tmpdir for the archive (need ~$((need_tmp_kb / 1048576 + 1)) GiB, have $((avail_kb / 1048576)) GiB)."
        vm2lxc_err "Use --tmpdir <dir on a bigger disk> or --compress zstd."
        return 1
    fi

    # -- IP clash (problem #7) --------------------------------------------
    if [ "$ip" != "dhcp" ] && [ "$ip" != "$target" ] && vm2lxc_ip_responds "$ip"; then
        local owner
        owner=$(vm2lxc_neigh_mac "$ip")
        if [ -z "$mac" ] || [ "$owner" != "$mac" ]; then
            vm2lxc_err "IP $ip is already in use on the network${owner:+ (by $owner)} and it is not the source machine."
            vm2lxc_err "Pick a free address or use --ip dhcp."
            return 1
        fi
    fi

    # -- copy --------------------------------------------------------------
    local ext archive
    case "$comp" in none) ext=tar ;; gzip) ext=tar.gz ;; zstd) ext=tar.zst ;; esac
    archive=$(mktemp "${tmpdir}/lxc-convert-XXXXXX") || return 1
    mv "$archive" "$archive.$ext" && archive="$archive.$ext"
    # shellcheck disable=SC2064
    trap "rm -f '$archive'" EXIT

    local remote_cmd
    remote_cmd="$(declare -f vm2lxc_collectfs); vm2lxc_collectfs $(printf '%q ' \
        "${VM2LXC_REMOTE_ROOT:-/}" "$comp" "$exclude_docker" "${VM2LXC_REMOTE_MOUNTS:-}")"
    vm2lxc_info "[1/3] Copying filesystem from ${target} (this can take a while)..."
    if command -v pv >/dev/null 2>&1 && [ -t 2 ]; then
        vm2lxc_ssh "$remote_cmd" | pv -b -r -t > "$archive"
        rc=${PIPESTATUS[0]}
    else
        vm2lxc_ssh "$remote_cmd" > "$archive"; rc=$?
    fi
    if [ "$rc" -ne 0 ] || [ ! -s "$archive" ]; then
        vm2lxc_err "Copying the filesystem failed (exit $rc). Nothing was created."
        rm -f "$archive"
        return 2
    fi
    vm2lxc_info "      Archive: $(du -sh "$archive" | cut -f1)"

    # -- create ------------------------------------------------------------
    local net="name=eth0,bridge=${bridge}"
    [ -n "$mac" ] && net+=",hwaddr=${mac}"
    if [ "$ip" = dhcp ]; then net+=",ip=dhcp"; else net+=",ip=${ip}/${cidr},gw=${gateway}"; fi
    local features="nesting=1"
    [ "$unprivileged" = 1 ] && features+=",keyctl=1"   # Docker in unprivileged CTs

    local -a create=(pct create "$id" "$archive"
        --description "Converted from ${target}${source_vmid:+ (VM $source_vmid)} by vm2lxc ${VM2LXC_VERSION}"
        --hostname "$name" --ostype "$ostype" --features "$features"
        --memory "$memory" --cores "$cores" --nameserver "$nameserver"
        --net0 "$net" --unprivileged "$unprivileged"
        --rootfs "${storage}:${rootsize}" --onboot "$vm_onboot" --start 0)
    # Without --password the source's /etc/shadow is kept; key-only login
    # works through the copied authorized_keys or --ssh-public-keys (#4).
    [ -n "$password" ] && create+=(--password "$password")
    [ -n "$ssh_public_keys" ] && create+=(--ssh-public-keys "$ssh_public_keys")

    vm2lxc_info "[2/3] Creating CT $id ($name)..."
    if ! "${create[@]}"; then
        vm2lxc_err "pct create failed. Check: journalctl -u pvedaemon / web UI Tasks."
        vm2lxc_ct_exists "$id" && vm2lxc_rollback
        return 3
    fi

    # -- verify ------------------------------------------------------------
    if [ "$verify" = 1 ]; then
        vm2lxc_info "[3/3] Verifying the container against the archive..."
        if ! vm2lxc_verify "$archive"; then
            vm2lxc_rollback
            return 4
        fi
    else
        vm2lxc_warn "[3/3] Verification skipped (--no-verify)."
    fi
    rm -f "$archive"

    # -- start -------------------------------------------------------------
    if [ "$start_ct" != 1 ]; then
        vm2lxc_info "CT $id created (not started: --no-start)."
        return 0
    fi
    local clash=0
    { [ -n "$mac" ] || [ "$ip" = "$target" ]; } && clash=1
    if [ "$clash" = 1 ] && vm2lxc_source_up; then
        if [ "$stop_source" = 1 ]; then
            if ! vm2lxc_stop_source; then
                vm2lxc_warn "Source is still up — not starting CT $id to avoid a MAC/IP clash."
                vm2lxc_warn "Stop the source, then: pct start $id"
                return 0
            fi
        else
            vm2lxc_warn "Source is still running with the same MAC/IP — CT $id was NOT started."
            vm2lxc_warn "Shut the source down (and disable its onboot), then: pct start $id"
            vm2lxc_warn "(or re-run with --stop-source to do this automatically)"
            return 0
        fi
    fi
    if pct start "$id"; then
        vm2lxc_info "CT $id ($name) is running. Connect: pct enter $id"
    else
        vm2lxc_err "CT $id was created and verified but failed to start: see pct start $id --debug"
        return 3
    fi
    return 0
}

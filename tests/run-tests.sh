#!/bin/bash
# -------------------------------------------------------------------------
# Test suite for the converter. Runs anywhere (no Proxmox needed): pct, qm,
# ssh, sshpass, ping and ip are replaced by stubs in tests/stubs, and the
# "source machine" is a fake root filesystem built below.
# Must run as root (creates device nodes in the fixture).
#
#   ./tests/run-tests.sh
# -------------------------------------------------------------------------
# shellcheck disable=SC2016,SC1091  # eval'd check expressions are single-quoted on purpose
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
WORK=$(mktemp -d "${TMPDIR:-/tmp}/vm2lxc-tests-XXXXXX")
trap 'rm -rf "$WORK"' EXIT

PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; }
check() { local desc=$1; shift; if "$@"; then pass "$desc"; else fail "$desc"; fi; }

if [ "$(id -u)" != 0 ]; then echo "tests must run as root (mknod)"; exit 1; fi

# ---- fake source machine -------------------------------------------------
SRC=$WORK/src
build_source()
{
    rm -rf "$SRC"; mkdir -p "$SRC"
    cd "$SRC" || exit 1
    mkdir -p etc/systemd/system/getty.target.wants var/lib/dbus proc/1 sys/kernel dev run/lock \
             tmp var/tmp srv/nfs/share media home/alice srv/data var/log \
             var/lib/docker/overlay2/layer1/diff/dev var/lib/docker/overlay2/layer1/diff/run \
             var/lib/docker/overlay2/layer1/diff/opt var/lib/docker/volumes/n8n_data/_data \
             var/lib/docker/overlay2/layer1/merged var/lib/lxc/old lost+found
    echo "root:x:0:0:root:/root:/bin/bash" > etc/passwd
    echo 'root:$6$hash:19000:0:99999:7:::' > etc/shadow
    echo "0123456789abcdef" > etc/machine-id
    echo "0123456789abcdef" > var/lib/dbus/machine-id
    ln -s /lib/systemd/system/getty@.service etc/systemd/system/getty.target.wants/getty@tty1.service
    echo oldname > etc/hostname
    echo "1 (init)" > proc/1/status
    echo x > sys/kernel/x
    echo "lock" > run/lock/foo
    echo "tmp" > tmp/junk
    echo "nfsdata" > srv/nfs/share/remote.txt
    echo "hello" > "home/alice/file with spaces.txt"
    echo "dump" > srv/data/db.sql
    echo "gz" | gzip > srv/data/archive.gz
    echo "log" > var/log/app.log
    echo "workflow" > var/lib/docker/volumes/n8n_data/_data/database.sqlite
    echo "bin" > var/lib/docker/overlay2/layer1/diff/opt/app
    echo "swap" > swapfile
    echo "lxc" > var/lib/lxc/old/config
    echo "x" > var/lib/docker/overlay2/layer1/merged/should-not-copy   # live overlay mount
    ln srv/data/db.sql srv/data/db-hardlink.sql
    ln -s ../data/db.sql srv/data/link.sql
    mkfifo srv/data/fifo
    # special files inside a Docker layer (problems #2 and #6)
    mknod var/lib/docker/overlay2/layer1/diff/dev/null c 1 3
    mknod var/lib/docker/overlay2/layer1/diff/dev/sda b 8 0
    mknod var/lib/docker/overlay2/layer1/diff/opt/deleted c 0 0      # overlayfs whiteout
    python3 -c "import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])" \
        var/lib/docker/overlay2/layer1/diff/run/app.sock
    chmod 1777 tmp
    cd - >/dev/null || exit 1

    # mount table as seen from the fake root
    cat > "$WORK/mounts" <<EOF
/dev/sda1 / ext4 rw 0 0
proc /proc proc rw 0 0
nas:/share /srv/nfs nfs4 rw 0 0
overlay /var/lib/docker/overlay2/layer1/merged overlay rw 0 0
EOF
}

# ---- 1. collectfs unit tests --------------------------------------------
echo "collectfs (runs on the source under dash = POSIX sh):"
build_source
# shellcheck source=../lib/vm2lxc-lib.sh
. "$REPO/lib/vm2lxc-lib.sh"
for comp in none gzip; do
    out=$WORK/c-$comp.tar
    err=$(dash -c "$(declare -f vm2lxc_collectfs); vm2lxc_collectfs '$SRC' $comp 0 '$WORK/mounts'" 2>&1 >"$out")
    rc=$?
    check "[$comp] exits 0" [ "$rc" -eq 0 ]
    [ -n "$err" ] && fail "[$comp] no stderr noise" "$err"
done
LIST=$(tar -tf "$WORK/c-gzip.tar")
LISTV=$(tar -tvf "$WORK/c-none.tar")
has()   { grep -qxF "$1" <<<"$LIST"; }
hasnt() { ! grep -qxF "$1" <<<"$LIST"; }
check "root entry ./ archived"                          has "./"
check "keeps data files (*.sql, *.gz, *.log)"           eval 'has ./srv/data/db.sql && has ./srv/data/archive.gz && has ./var/log/app.log'
check "keeps file names with spaces"                    has "./home/alice/file with spaces.txt"
check "keeps docker volumes (n8n data)"                 has "./var/lib/docker/volumes/n8n_data/_data/database.sqlite"
check "keeps docker layer files"                        has "./var/lib/docker/overlay2/layer1/diff/opt/app"
check "keeps overlay whiteout (char 0:0)"               has "./var/lib/docker/overlay2/layer1/diff/opt/deleted"
check "drops char device in docker layer (#2)"          hasnt "./var/lib/docker/overlay2/layer1/diff/dev/null"
check "drops block device in docker layer (#2)"         hasnt "./var/lib/docker/overlay2/layer1/diff/dev/sda"
check "drops unix socket (#6)"                          hasnt "./var/lib/docker/overlay2/layer1/diff/run/app.sock"
check "keeps fifo"                                      has "./srv/data/fifo"
check "keeps /proc /sys /dev /run /tmp dirs"            eval 'has ./proc/ && has ./sys/ && has ./dev/ && has ./run/ && has ./tmp/'
check "drops /proc /sys /run /tmp contents"             eval 'hasnt ./proc/1/status && hasnt ./sys/kernel/x && hasnt ./run/lock/foo && hasnt ./tmp/junk'
check "keeps NFS mount point, drops its contents"       eval 'has ./srv/nfs/ && hasnt ./srv/nfs/share/remote.txt'
check "drops live overlay mount contents"               hasnt "./var/lib/docker/overlay2/layer1/merged/should-not-copy"
check "drops swapfile, lost+found, /var/lib/lxc"        eval 'hasnt ./swapfile && hasnt ./lost+found/ && hasnt ./var/lib/lxc/'
check "hard link stored as link"                        grep -q 'db-hardlink.sql link to ./srv/data/db.sql\|db.sql link to ./srv/data/db-hardlink.sql' <<<"$LISTV"
check "symlink stored"                                  grep -q 'link.sql -> ../data/db.sql' <<<"$LISTV"
check "/tmp keeps sticky bit"                           grep -qE '^drwxrwxrwt .* \./tmp/$' <<<"$LISTV"
check "every directory listed once (no recursion dup)"  eval '[ "$(sort <<<"$LIST" | uniq -d | wc -l)" -eq 0 ]'

out=$(dash -c "$(declare -f vm2lxc_collectfs); vm2lxc_collectfs '$SRC' none 1 '$WORK/mounts'" | tar -tf -)
check "--exclude-docker drops docker data, keeps dir"   eval 'grep -qxF ./var/lib/docker/ <<<"$out" && ! grep -q volumes <<<"$out"'

# ---- 2. end-to-end with stubs -------------------------------------------
echo "end-to-end (bashconvert with stubbed pct/qm/ssh):"
export PATH="$HERE/stubs:$PATH"
export STUB_STATE VM2LXC_REMOTE_ROOT="$SRC" VM2LXC_REMOTE_MOUNTS="$WORK/mounts"
export VM2LXC_RETRY_DELAY=0 VM2LXC_STOP_WAIT=3 TMPDIR="$WORK/tmp"
mkdir -p "$TMPDIR"
VM_MAC="BC:24:11:AA:BB:CC"

reset_state()
{
    STUB_STATE=$WORK/state; rm -rf "$STUB_STATE"; mkdir -p "$STUB_STATE/ct" "$STUB_STATE/ping_up" "$STUB_STATE/neigh"
    cat > "$STUB_STATE/probe" <<EOF
VM2LXC_PROBE=1
gnu_tar=1
gnu_find=1
has_zstd=0
is_root=1
used_kb=${PROBE_USED_KB:-2097152}
iface=ens18
mac=${PROBE_MAC:-bc:24:11:aa:bb:cc}
EOF
    echo 109 > "$STUB_STATE/qm_vmid"
    printf 'name: n8n-secondary\nnet0: virtio=%s,bridge=vmbr0,firewall=1\nonboot: 1\ntags: %s\n' \
        "$VM_MAC" "${VM_TAGS:-docker;prod}" > "$STUB_STATE/qm_config"
    echo running > "$STUB_STATE/qm_status"
    touch "$STUB_STATE/ping_up/192.168.1.50"
    unset STUB_DROP
}
convert() { "$REPO/bashconvert" -n n8n -t 192.168.1.50 -i 211 -s 16 -b vmbr0 -m 2048 -d local-lvm -u "$@" 2>&1; }
arg()     { grep -qxF -- "$1" "$STUB_STATE/pct_create.args"; }
ct_exists() { [ -d "$STUB_STATE/ct/211" ]; }
ct_running() { [ -e "$STUB_STATE/ct/211/running" ]; }

# 2a happy path, VM still running -> created + verified but not started (#1)
reset_state
out=$(convert -a dhcp --source-vmid 109); rc=$?
check "happy path exits 0" [ "$rc" -eq 0 ]
[ "$rc" -ne 0 ] && echo "$out"
check "net0 keeps the VM's MAC (#1)"                   arg "name=eth0,bridge=vmbr0,hwaddr=$VM_MAC,ip=dhcp"
check "unprivileged gets nesting+keyctl for docker"    arg "nesting=1,keyctl=1"
check "inherits onboot from VM"                        eval 'grep -A1 -x -- --onboot "$STUB_STATE/pct_create.args" | grep -qx 1'
check "no --password => source shadow kept (#4)"       eval '! arg --password && grep -q "hash" "$STUB_STATE/ct/211/rootfs/etc/shadow"'
check "created with --start 0"                         eval 'grep -A1 -x -- --start "$STUB_STATE/pct_create.args" | grep -qx 0'
check "verify ignores Proxmox-managed files (#3)"      grep -q "Verified: all" <<<"$out"
check "docker data arrived in the CT"                  test -f "$STUB_STATE/ct/211/rootfs/var/lib/docker/volumes/n8n_data/_data/database.sqlite"
check "CT not started while source VM runs"            eval 'ct_exists && ! ct_running'
check "tells the user how to start"                    grep -q "pct start 211" <<<"$out"
check "temp archive removed"                           eval '[ -z "$(ls -A "$TMPDIR")" ]'

# 2b --stop-source shuts the VM down and starts the CT
reset_state
out=$(convert -a dhcp --source-vmid 109 --stop-source); rc=$?
check "--stop-source exits 0" [ "$rc" -eq 0 ]
check "--stop-source disables VM onboot + shuts down"  eval 'grep -q "qm set 109 --onboot 0" "$STUB_STATE/qm.log" && grep -q "qm shutdown 109" "$STUB_STATE/qm.log"'
check "--stop-source starts the CT"                    ct_running

# 2c source already off -> start right away
reset_state; echo stopped > "$STUB_STATE/qm_status"
out=$(convert -a dhcp --source-vmid 109); rc=$?
check "source off: CT started" eval '[ "$rc" -eq 0 ] && ct_running'

# 2d no MAC preservation, no clash -> start immediately, no hwaddr
reset_state
out=$(convert -a dhcp --hwaddr random); rc=$?
check "--hwaddr random: no hwaddr, CT started" eval '[ "$rc" -eq 0 ] && arg "name=eth0,bridge=vmbr0,ip=dhcp" && ct_running'

# 2e MAC from ssh probe when no --source-vmid
reset_state
out=$(convert -a dhcp --no-start); rc=$?
check "MAC auto-detected over SSH (no vmid)" eval '[ "$rc" -eq 0 ] && arg "name=eth0,bridge=vmbr0,hwaddr=$VM_MAC,ip=dhcp"'

# 2f no-lxc tag (#8)
VM_TAGS="no-lxc;big" reset_state
out=$(convert -a dhcp --source-vmid 109); rc=$?
check "no-lxc tag refuses before copying (#8)" eval '[ "$rc" -eq 1 ] && grep -q "no-lxc" <<<"$out" && [ ! -e "$STUB_STATE/ssh.log" ] && ! ct_exists'

# 2g too big (#8)
PROBE_USED_KB=$((209 * 1024 * 1024)) reset_state
out=$(convert -a dhcp --source-vmid 109); rc=$?
check "209 GB source vs 16 GB rootfs refused (#8)" eval '[ "$rc" -eq 1 ] && grep -q "does not fit" <<<"$out" && ! ct_exists'

# 2h IP clash (#7)
reset_state; touch "$STUB_STATE/ping_up/192.168.1.51"; echo "AA:AA:AA:00:00:01" > "$STUB_STATE/neigh/192.168.1.51"
out=$(convert -a 192.168.1.51 -g 192.168.1.1 --source-vmid 109); rc=$?
check "static IP used by another host refused (#7)" eval '[ "$rc" -eq 1 ] && grep -q "already in use" <<<"$out" && ! ct_exists'

# 2i static IP = source's own IP is fine
reset_state
out=$(convert -a 192.168.1.50 -g 192.168.1.1 --source-vmid 109); rc=$?
check "static IP equal to source IP accepted" eval '[ "$rc" -eq 0 ] && ct_exists && ! ct_running'

# 2j key auth fails -> clear hint, retries, nothing created (#5, #10)
reset_state; touch "$STUB_STATE/ssh_fail"
out=$(convert -a dhcp); rc=$?
check "SSH key failure explained (#5)"     eval '[ "$rc" -eq 1 ] && grep -q "ssh-copy-id" <<<"$out" && ! ct_exists'
check "SSH connect retried 3x (#10)"       eval '[ "$(wc -l < "$STUB_STATE/ssh.log")" -eq 3 ] || { cat "$STUB_STATE/ssh.log"; false; }'
check "key auth uses BatchMode (no hang)"  grep -q "BatchMode=yes" "$STUB_STATE/ssh.log"

# 2k password auth goes through sshpass -e (not on the command line)
reset_state
out=$(convert -a dhcp --hwaddr random -S s3cret -p newpass); rc=$?
check "password SSH + new root password" eval '[ "$rc" -eq 0 ] && arg --password && ! grep -q s3cret "$STUB_STATE/ssh.log"'

# 2l verification failure -> rollback
reset_state
out=$(STUB_DROP=srv/data/db.sql convert -a dhcp --source-vmid 109); rc=$?
check "missing file -> exit 4 + rollback" eval '[ "$rc" -eq 4 ] && grep -q "missing in CT: /srv/data/db.sql" <<<"$out" && ! ct_exists'
check "rollback used pct destroy"          grep -q "pct destroy 211" "$STUB_STATE/pct.log"

# 2m --verify-allow lets an expected difference through
reset_state
out=$(STUB_DROP=srv/data/db.sql convert -a dhcp --source-vmid 109 --verify-allow 'srv/data/db.sql'); rc=$?
check "--verify-allow accepts known differences" eval '[ "$rc" -eq 0 ] && ct_exists'

# 2n --keep-on-failure keeps the CT
reset_state
out=$(STUB_DROP=srv/data/db.sql convert -a dhcp --keep-on-failure); rc=$?
check "--keep-on-failure keeps CT, not started" eval '[ "$rc" -eq 4 ] && ct_exists && ! ct_running'

# 2o pct create failure -> rollback
reset_state; touch "$STUB_STATE/create_fail"
out=$(convert -a dhcp); rc=$?
check "pct create failure -> exit 3, cleaned up" eval '[ "$rc" -eq 3 ] && ! ct_exists'

# 2p CT id already taken
reset_state; mkdir -p "$STUB_STATE/ct/211"
out=$(convert -a dhcp); rc=$?
check "existing CT id refused" eval '[ "$rc" -eq 1 ] && grep -q "already in use" <<<"$out"'

# 2q input validation
reset_state
out=$("$REPO/bashconvert" -n x -t 1.2.3.4 -i abc -s 8 -a 1.2.3.4 -b vmbr0 -m 512 -d local-lvm --hwaddr nope -p abc 2>&1); rc=$?
check "validation catches bad id/gateway/mac/password" eval '[ "$rc" -eq 1 ] && grep -q "container id" <<<"$out" && grep -q gateway <<<"$out" && grep -q hwaddr <<<"$out" && grep -q "5 characters" <<<"$out"'

# 2r gzip transfer works end-to-end
reset_state
out=$(convert -a dhcp --hwaddr random --compress gzip); rc=$?
check "--compress gzip end-to-end" eval '[ "$rc" -eq 0 ] && ct_running'

# ---- 3. static checks ---------------------------------------------------
echo "static checks:"
for f in convert.sh bashconvert lib/vm2lxc-lib.sh; do
    check "bash -n $f" bash -n "$REPO/$f"
done
if command -v shellcheck >/dev/null 2>&1; then
    o=$(cd "$REPO" && shellcheck -x convert.sh bashconvert lib/vm2lxc-lib.sh tests/run-tests.sh 2>&1)
    if [ -z "$o" ]; then pass "shellcheck"; else fail "shellcheck" "$o"; fi
else
    echo "  skip shellcheck (not installed)"
fi

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]

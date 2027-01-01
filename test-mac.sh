#!/usr/bin/env bash
# Checks on a Mac that a VM boots to the GNOME desktop on the Mac's GPU:
# test-mac.sh [DISK]. Builds a fresh disk first, or tests a copy of DISK.
# It needs a real Mac: GitHub's runners cannot start a VM.
set -euo pipefail

[ $# = 0 ] || disk=$(realpath "$1")
cd "$(dirname "$0")"
tmp=$(mktemp -d /tmp/macaway-test.XXXXXX)
vm=
cleanup() {
    if [ -n "$vm" ]; then
        kill "$vm" 2>/dev/null || true
        wait "$vm" || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

bin=$(nix build --no-link --print-out-paths .)/bin
if [ -n "${disk:-}" ]; then
    /bin/cp -c "$disk" "$tmp/disk.img" # shares the blocks, so it needs no space
    swap_mib=0 # an old disk may not support it
else
    swap_mib=256
    nix run .#bootstrap-image -- "$tmp/disk.img"
fi

cd "$tmp" # for the sockets
echo "{\"disk\": \"disk.img\", \"swap_mib\": $swap_mib}" > vm.json
"$bin/macaway" vm.json > macaway.log 2>&1 &
vm=$!

fail() {
    echo "FAIL: $1" >&2
    cat macaway.log >&2
    exit 1
}

# vm-shell would start a VM of its own before this one answers.
for ((i = 0; ; i++)); do
    grep -q 'the VM is up' macaway.log && break
    kill -0 "$vm" 2>/dev/null && [ $i -lt 120 ] || fail "the VM does not boot"
    sleep 1
done

"$bin/vm-shell" bash -s <<'EOG' | tee guest.log
echo state=$(systemctl is-system-running --wait)
echo swap=$(swapon --show=NAME --noheadings) zswap=$(cat /sys/module/zswap/parameters/enabled)
started() { journalctl -b _UID=1000 --no-pager | grep -q 'GNOME Shell started'; }
for _ in $(seq 60); do started && break; sleep 1; done
started && echo gnome=started
sleep 5 # a shell that crashes at the start would be gone by now
echo wulkand=$(systemctl is-active wulkand) session=$(systemctl is-active macaway-session) restarts=$(systemctl show -P NRestarts macaway-session)
export XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-0
echo $(nix shell nixpkgs#mesa-demos -c timeout 60 eglinfo -B -p wayland | grep 'core profile \(renderer\|version\)')
[ "$(systemctl is-system-running)" = running ] || systemctl --failed --no-pager
EOG

expect() { grep -q "$1" guest.log || fail "no '$1'"; }
expect 'state=running'
[ $swap_mib = 0 ] || expect 'swap=/dev/vdb zswap=Y'
expect 'gnome=started'
expect 'wulkand=active session=active restarts=0'
expect 'renderer: zink .*Venus.*KOSMICKRISP'

kill "$vm"
code=0
wait "$vm" || code=$?
vm=
[ $code = 0 ] || fail "macaway exited with $code"
echo PASS

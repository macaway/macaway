#!/usr/bin/env bash
# Boots rootfs.img and checks CPUs, memory, root disk, network and vsock,
# then boots nixos.img and checks systemd and the network.
# Run with `make test` inside `nix develop`, or inside `nix develop .#kernel`
# to also check our kernel and the example module.
set -euo pipefail
cd "$(dirname "$0")"

tmp=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$tmp"' EXIT

socat -u UNIX-LISTEN:vsock-host.sock,unlink-early CREATE:"$tmp/from-guest" &

rm -f vsock-guest.sock
timeout 60 ./vm rootfs.img /bin/sh >"$tmp/out" 2>&1 <<'EOF' &
set -e
echo cpus=$(nproc)
grep MemTotal /proc/meminfo
grep ' / ' /proc/mounts
ip -4 addr show eth0
wget -q -O /dev/null https://dl-cdn.alpinelinux.org/alpine/ && echo net=ok
echo from-guest | socat -u - VSOCK-CONNECT:2:1024
echo from-guest-listener | socat -u - VSOCK-LISTEN:1025
echo done=ok
EOF
vm=$!

# The connection is closed without data until the guest listens.
reply=
for _ in $(seq 150); do
    reply=$(socat -u UNIX-CONNECT:vsock-guest.sock - 2>/dev/null) || true
    [ -n "$reply" ] && break
    sleep 0.2
done
wait $vm || true # the guest exit code does not reach the host
cat "$tmp/out"

expect() {
    grep -Eq "$1" "$2" || { echo "FAIL: no '$1' in ${2##*/}" >&2; exit 1; }
}
expect '^cpus=4' "$tmp/out"
expect '^MemTotal: +(39|40|41)[0-9]{5} kB' "$tmp/out"
expect '/dev/(vda|root) / ext4 rw' "$tmp/out"
expect 'inet [0-9]' "$tmp/out"
expect '^net=ok' "$tmp/out"
expect '^from-guest' "$tmp/from-guest"
[ "$reply" = from-guest-listener ] || { echo "FAIL: host to guest vsock: '$reply'" >&2; exit 1; }
expect '^done=ok' "$tmp/out"

load=
if [ -n "${KDIR:-}" ]; then
    make -C module
    load='echo kernel=$(uname -r); mkdir -p /mnt; mount -t virtiofs share /mnt && insmod /mnt/hello.ko; echo mod=$(dmesg | grep -c "hello from a module"); '
fi

# NixOS only takes input on its console, so type into a pseudo-terminal.
mkfifo "$tmp/in"
timeout 90 script -qfec './vm nixos.img /init' /dev/null <"$tmp/in" >"$tmp/nixos" 2>&1 &
exec 3>"$tmp/in"
for _ in $(seq 300); do
    grep -q 'automatic login' "$tmp/nixos" && break
    sleep 0.2
done
sleep 2
echo "$load"'echo state=$(systemctl is-system-running --wait); echo http=$(curl -so /dev/null -w %{http_code} https://cache.nixos.org/nix-cache-info); poweroff' >&3
wait $! || true
exec 3>&-
cat "$tmp/nixos"
expect 'state=running' "$tmp/nixos"
expect 'http=200' "$tmp/nixos"
if [ -n "$load" ]; then
    expect 'kernel=7\.4' "$tmp/nixos"
    expect 'mod=1' "$tmp/nixos"
fi
echo PASS

#!/usr/bin/env bash
# Builds a fresh test.img, boots it, and checks CPUs, memory, root disk, network,
# vsock, systemd, and that rebuilding the system inside the VM changes nothing.
# Run with `make test` inside `nix develop`, or inside `nix develop .#kernel`
# to also check our kernel and the example module.
set -euo pipefail
cd "$(dirname "$0")"

tmp=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$tmp" test.img' EXIT

disk=$(nix build --no-link --print-out-paths .#nixos-disk)
rm -f test.img
cp --no-preserve=mode "$disk" test.img
truncate -s 8G test.img

socat -u UNIX-LISTEN:vsock-host.sock,unlink-early CREATE:"$tmp/from-guest" &

# The guest only takes input on its console, so type into a pseudo-terminal.
mkfifo "$tmp/in"
rm -f vsock-guest.sock
timeout 300 script -qfec './vm test.img' /dev/null <"$tmp/in" >"$tmp/out" 2>&1 &
vm=$!
exec 3>"$tmp/in"
for _ in $(seq 300); do
    grep -q 'automatic login' "$tmp/out" && break
    sleep 0.2
done
sleep 2

if [ -n "${KDIR:-}" ]; then
    make -C module
    cat >&3 <<'EOG'
mkdir -p /mnt && mount -t virtiofs share /mnt && insmod /mnt/hello.ko
echo kernel=$(uname -r) mod=$(dmesg | grep -c "hello from a module")
EOG
fi

cat >&3 <<'EOG'
echo cpus=$(nproc)
grep MemTotal /proc/meminfo
echo root=$(findmnt -no FSTYPE /) size=$(df -BG --output=size / | tail -1)
echo owner=$(stat -c %u /etc/nixos /nix/var/nix/profiles | tr -d '\n')
echo http=$(curl -so /dev/null -w %{http_code} https://cache.nixos.org/nix-cache-info)
echo from-guest | socat -u - VSOCK-CONNECT:2:1024
echo from-guest-listener | socat -u - VSOCK-LISTEN:1025
before=$(readlink -f /run/current-system)
nixos-rebuild switch --flake /etc/nixos; echo switch=$?
after=$(readlink -f /run/current-system) generations=$(nixos-rebuild list-generations --json | grep -o '"generation"' | wc -l)
echo rebuild=$([ $before = $after ] && echo unchanged) generations=$generations
echo state=$(systemctl is-system-running --wait)
poweroff
EOG

# The connection is closed without data until the guest listens.
reply=
while kill -0 $vm 2>/dev/null; do
    reply=$(socat -u UNIX-CONNECT:vsock-guest.sock - 2>/dev/null) || true
    [ -n "$reply" ] && break
    sleep 0.5
done
wait $vm || true # the guest exit code does not reach the host
exec 3>&-
cat "$tmp/out"

expect() {
    grep -Eq "$1" "$2" || { echo "FAIL: no '$1' in ${2##*/}" >&2; exit 1; }
}
expect 'cpus=4' "$tmp/out"
expect 'MemTotal: +(39|40|41)[0-9]{5} kB' "$tmp/out"
expect 'root=xfs size= *8G' "$tmp/out"
expect 'owner=00' "$tmp/out"
expect 'http=200' "$tmp/out"
expect '^from-guest' "$tmp/from-guest"
[ "$reply" = from-guest-listener ] || { echo "FAIL: host to guest vsock: '$reply'" >&2; exit 1; }
expect 'switch=0' "$tmp/out"
expect 'rebuild=unchanged generations=1' "$tmp/out"
if grep -E 'will be (built|fetched)|downloading' "$tmp/out"; then
    echo "FAIL: the rebuild built or downloaded something" >&2
    exit 1
fi
expect 'state=running' "$tmp/out"
if [ -n "${KDIR:-}" ]; then
    expect 'kernel=7\.4\.[0-9]+ mod=1' "$tmp/out"
fi
echo PASS

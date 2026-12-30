#!/usr/bin/env bash
# Builds a fresh test.img, boots it, and checks CPUs, memory, root disk, network,
# vsock, vm-shell, sway, systemd, and that rebuilding the system inside the VM changes
# nothing. Run with `make test` inside `nix develop`, or inside
# `nix develop .#kernel` to also check our kernel, the example module, vm-usb
# with a simulated microphone, and wulkan with wulkan-host rendering on lavapipe.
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
rm -f vsock-guest.sock vsock-wulkan.sock vsock-ssh.sock
if [ -n "${KDIR:-}" ]; then
    export VM_POOL="$tmp/pool"
    mkdir "$VM_POOL"
    VK_DRIVER_FILES=$LAVAPIPE_ICD wulkan-host "$VM_POOL" >"$tmp/host" 2>&1 &
fi
timeout 300 script -qfec './vm test.img' /dev/null <"$tmp/in" >"$tmp/out" 2>&1 &
vm=$!
exec 3>"$tmp/in"
for _ in $(seq 300); do
    grep -q 'automatic login' "$tmp/out" && break
    sleep 0.2
done
sleep 2

ssh_reply=$(./vm-shell echo from-ssh)

if [ -n "${KDIR:-}" ]; then
    make -C module
    ./usb-test-microphone 1209:0001 &
    cat >&3 <<'EOG'
for _ in $(seq 30); do [ -e /proc/asound/card0/stream0 ] && break; sleep 1; done
# Each sample is one more than the last.
arecord -q -D hw:0 -f S16_LE -r 48000 -c 1 -d 2 -t raw | od -An -v -w2 -t d2 |
    awk 'NR > 1 && $1 != p + 1 && $1 != p - 65535 {bad++} {p = $1} END {print "mic=" NR " bad=" bad + 0}'
mkdir -p /mnt && mount -t virtiofs share /mnt && insmod /mnt/hello.ko
echo kernel=$(uname -r) mod=$(dmesg | grep -c "hello from a module")
for _ in $(seq 30); do [ -e /dev/dri/renderD128 ] && break; sleep 1; done
echo render=$(basename $(readlink -f /sys/class/drm/renderD128/device))
export VK_DRIVER_FILES=/run/opengl-driver/share/vulkan/icd.d/virtio_icd.aarch64.json
timeout 60 vulkaninfo --summary | grep deviceName
timeout 60 wulkan-dmabuf-test
unset VK_DRIVER_FILES
# zink only uses lavapipe if told so. The session restarts until it works.
systemctl edit --runtime --stdin weaselway-session <<< $'[Service]\nEnvironment=LIBGL_ALWAYS_SOFTWARE=1'
for _ in $(seq 60); do [ -S /run/user/1000/wayland-0 ] && break; sleep 1; done
echo desktop=$(systemctl is-active weaselway-session) wayland=$(ls /run/user/1000 | grep -x wayland-0)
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
export XDG_RUNTIME_DIR=/run/user/0
WLR_BACKENDS=headless WLR_RENDERER=pixman sway -c /dev/null >/tmp/sway.log 2>&1 &
sleep 3; echo outputs=$(swaymsg -s $XDG_RUNTIME_DIR/sway-ipc.*.sock -t get_outputs -r | grep -c '"HEADLESS'); kill %1
before=$(readlink -f /run/current-system)
nixos-rebuild switch --flake /etc/nixos --offline; echo switch=$?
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
[ -z "${KDIR:-}" ] || cat "$tmp/host"

expect() {
    grep -Eq "$1" "$2" || { echo "FAIL: no '$1' in ${2##*/}" >&2; exit 1; }
}
expect 'cpus=4' "$tmp/out"
expect 'MemTotal: +(39|40|41)[0-9]{5} kB' "$tmp/out"
expect 'root=xfs size= *8G' "$tmp/out"
expect 'owner=00' "$tmp/out"
expect 'http=200' "$tmp/out"
expect 'outputs=1' "$tmp/out"
expect '^from-guest' "$tmp/from-guest"
[ "$reply" = from-guest-listener ] || { echo "FAIL: host to guest vsock: '$reply'" >&2; exit 1; }
[ "$ssh_reply" = from-ssh ] || { echo "FAIL: vm-shell: '$ssh_reply'" >&2; exit 1; }
expect 'switch=0' "$tmp/out"
expect 'rebuild=unchanged generations=1' "$tmp/out"
if grep -E 'will be (built|fetched)|downloading' "$tmp/out"; then
    echo "FAIL: the rebuild built or downloaded something" >&2
    exit 1
fi
expect 'state=running' "$tmp/out"
if [ -n "${KDIR:-}" ]; then
    expect 'kernel=7\.4\.[0-9]+ mod=1' "$tmp/out"
    expect 'mic=96000 bad=0' "$tmp/out"
    expect 'render=wulkan' "$tmp/out"
    expect 'wulkan-host: connected' "$tmp/host"
    expect 'deviceName += Virtio-GPU Venus' "$tmp/out"
    [ "$(grep -Ec 'modifier 7[0-9a-f]{15} .*: ok' "$tmp/out")" = 6 ] ||
        { echo "FAIL: sharing tiled dma-bufs" >&2; exit 1; }
    [ "$(grep -Ec 'modifier 0000000000000000 .*: ok, mmap ok' "$tmp/out")" = 4 ] ||
        { echo "FAIL: sharing linear dma-bufs" >&2; exit 1; }
    expect 'desktop=active wayland=wayland-0' "$tmp/out"
fi
echo PASS

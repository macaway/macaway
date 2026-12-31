#!/usr/bin/env bash
# Builds a new disk for the VM, and its kernel as `Image` in the same directory:
# bootstrap-image.sh OUT.IMG
# The build runs in a temporary VM, see bootstrap-init.sh. The flake sets
# BOOTSTRAP_ROOT and REPO: nix run .#bootstrap-image -- OUT.IMG
set -euo pipefail

if [ $# != 1 ]; then
    echo "usage: bootstrap-image.sh OUT.IMG" >&2
    exit 2
fi
mkdir -p "$(dirname "$1")"
dir=$(cd "$(dirname "$1")" && pwd)
img=$dir/$(basename "$1")
for file in "$img" "$dir/Image"; do
    if [ -e "$file" ]; then
        echo "bootstrap-image.sh: $file exists. The disk and the kernel belong together, so use a new directory." >&2
        exit 1
    fi
done

tmp=$(mktemp -d "$dir/.bootstrap-XXXXXX")
vm=
cleanup() {
    if [ -n "$vm" ]; then
        kill "$vm" 2>/dev/null || true
        wait "$vm" 2>/dev/null || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

cd "$tmp" # for the sockets of `vm`
# A sparse file, which grows to about 20 GB.
mkfs.ext4 -q -d "$BOOTSTRAP_ROOT" build.img 60G
mkdir out

# VM_POOL is the one directory that the guest can write to. Through the pipe, the
# console leaves the terminal's settings alone, but libkrun adds a prefix to each line.
env -u VM_KERNEL VM_SHARE="$REPO" VM_POOL=out \
    vm --cpus "$(nproc --ignore=1)" --memory 8192 build.img </dev/null > >(sed -u 's/^\[[^ ]* ERROR init_or_kernel\] //') 2>&1 &
vm=$!
wait "$vm" || true # the guest's exit code does not reach the host
vm=

if [ ! -e out/done ]; then
    echo "bootstrap-image.sh: the build failed, see above" >&2
    exit 1
fi
chmod 644 out/nixos.img out/Image
truncate -s '>16G' out/nixos.img # room to grow, takes no space
mv -n out/Image "$dir/Image"
mv -n out/nixos.img "$img"
echo "built $img and $dir/Image"

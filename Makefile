# Run inside `nix develop`.
DISK_SIZE ?= 2G

all: vm rootfs.img

vm: vm.c
	$(CC) -O2 -Wall -Wextra -o $@ $< $$(pkg-config --cflags --libs libkrun)

# Preallocated ext4 image from the Alpine minirootfs. Existing images are kept;
# delete rootfs.img to start over. The first boot installs socat for vsock.
# A guest exit code does not reach the host, so debugfs checks the install.
# libkrun opens the console before it mounts the disk, so `tty` fails in the guest;
# console.sh reopens it in login shells.
rootfs.img: | vm
	rm -f $@.tmp
	fallocate -l $(DISK_SIZE) $@.tmp
	fakeroot sh -ec 'd=$$(mktemp -d); trap "rm -rf $$d" EXIT; tar -C $$d -xzf $(ALPINE_ROOTFS); chmod 755 $$d; echo "[ -t 0 ] && [ -t 1 ] && [ -t 2 ] && ! tty >/dev/null && exec <>/dev/console >&0 2>&1" > $$d/etc/profile.d/console.sh; mkfs.ext4 -q -E nodiscard -d $$d $@.tmp'
	./vm $@.tmp /sbin/apk add --no-cache socat
	e2fsck -p $@.tmp || [ $$? -eq 1 ]
	debugfs -R "stat /usr/bin/socat" $@.tmp 2>&1 | grep -q Inode:
	mv $@.tmp $@

# Preallocated copy of the flake's NixOS disk, grown to DISK_SIZE. Existing images
# are kept; delete nixos.img to pick up changes to nixos.nix.
nixos.img: DISK_SIZE = 4G
nixos.img:
	rm -f $@.tmp
	img=$$(nix build --no-link --print-out-paths .#nixos-disk) && cp --sparse=never --no-preserve=mode $$img $@.tmp
	fallocate -l $(DISK_SIZE) $@.tmp
	e2fsck -fp $@.tmp || [ $$? -eq 1 ]
	resize2fs $@.tmp
	mv $@.tmp $@

run: vm rootfs.img
	./vm rootfs.img

run-nixos: vm nixos.img
	./vm nixos.img /init

test: vm rootfs.img nixos.img
	./test.sh

.PHONY: all run run-nixos test

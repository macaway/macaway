# Run inside `nix develop`.
DISK_SIZE ?= 8G

all: vm nixos.img

vm: vm.c vm.entitlements
	$(CC) -O2 -Wall -Wextra -o $@ $< $$(pkg-config --cflags --libs libkrun)
ifeq ($(shell uname),Darwin)
	# Hypervisor.framework refuses binaries without this entitlement.
	/usr/bin/codesign --force --sign - --entitlements vm.entitlements $@
endif

# Preallocated copy of the flake's NixOS disk. An existing image is kept: update
# the system with nixos-rebuild inside the VM, or delete nixos.img to start over.
nixos.img:
	rm -f $@.tmp
	img=$$(nix build --no-link --print-out-paths .#nixos-disk) && cp --sparse=never --no-preserve=mode $$img $@.tmp
	fallocate -l $(DISK_SIZE) $@.tmp
	mv $@.tmp $@

run: vm nixos.img
	./vm nixos.img

test: vm
	./test.sh

.PHONY: all run test

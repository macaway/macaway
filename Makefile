# Run inside `nix develop`.
DISK_SIZE ?= 8G
# More options for `vm`, which `nix develop .#kernel` sets.
VM_FLAGS ?=

all: vm vm-usb nixos.img

vm: vm.c vm.entitlements
	$(CC) -O2 -Wall -Wextra -o $@ $< $$(pkg-config --cflags --libs libkrun)
ifeq ($(shell uname),Darwin)
	# Hypervisor.framework refuses binaries without this entitlement.
	codesign --force --sign - --entitlements vm.entitlements $@
endif

vm-usb: vm-usb.c
	$(CC) -O2 -Wall -Wextra -o $@ $< $$(pkg-config --cflags --libs libusb-1.0) -lpthread

# Preallocated copy of the flake's NixOS disk. An existing image is kept: update
# the system with nixos-rebuild inside the VM, or delete nixos.img to start over.
nixos.img:
	rm -f $@.tmp
	img=$$(nix build --no-link --print-out-paths .#nixos-disk) && cp --sparse=never --no-preserve=mode $$img $@.tmp
	fallocate -l $(DISK_SIZE) $@.tmp
	mv $@.tmp $@

run: all
	./vm --pool pool $(VM_FLAGS) nixos.img

test: vm
	./test.sh

# On a Mac, also outside `nix develop`. DISK=nixos.img tests a copy of that disk.
test-mac:
	./test-mac.sh $(DISK)

.PHONY: all run test test-mac

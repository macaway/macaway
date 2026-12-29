# workvm

A small NixOS 26.11 VM on [libkrun](https://github.com/libkrun/libkrun) for aarch64 Linux hosts with `/dev/kvm`. It has 4 CPUs, 4 GiB of memory, a preallocated XFS root disk, the console on your terminal, vsock, and networking through passt.

```sh
nix develop
make run    # builds vm and nixos.img, then boots it; `poweroff` quits
make test   # boots a fresh image (test.img) and checks it
```

The disk keeps its changes between runs. Delete `nixos.img` to start over, and set the size with `make DISK_SIZE=16G`. To grow an existing disk, run `fallocate -l 16G nixos.img` while the VM is off: the filesystem grows on the next boot.

## Change the system

The image holds a copy of this flake in `/etc/nixos`, so the VM can rebuild itself:

```sh
nixos-rebuild switch --flake /etc/nixos
```

Without changes, this builds and downloads nothing. Changes in the VM and changes on the host are separate: an existing `nixos.img` does not pick up edits to `nixos.nix` on the host.

The host provides the kernel (see below), so the NixOS `boot.kernel*` options have no effect. The VM runs `/init` on the disk as PID 1, which is a link to the current system profile.

About 40 seconds after boot, libkrun's kernel logs `irq 19: nobody cared` and `Disabling IRQ #19`. libkrun's clock emulation raises a spurious interrupt when the guest sets the clock. Only the clock's alarm interrupt is lost.

## Own kernel and modules

By default the VM boots libkrun's kernel (libkrunfw), which cannot load modules. The flake's `kernel` package is Linux 7.4 with module support and one small patch (`kernel-wait-for-console.patch`), which makes the kernel wait for the console before it starts init. `kernel.config` lists every option it turns on, on top of `allnoconfig` (everything off), and covers only libkrun's virtual devices and what NixOS needs.

```sh
nix develop .#kernel   # the first time builds the kernel
make -C module         # builds module/hello.ko on the host
make run               # boots our kernel
```

In the guest, mount `module/` (read-only) and load the module:

```sh
mkdir -p /mnt && mount -t virtiofs share /mnt
insmod /mnt/hello.ko   # dmesg shows "hello from a module"
rmmod hello
```

You can rebuild on the host while the VM runs, then `rmmod` and `insmod` again.

The shell sets `VM_KERNEL` (the kernel `Image` that `vm` boots), `VM_SHARE` (the directory `vm` shares with the guest), and `KDIR` (the kernel build directory for modules). To change kernel options, edit `kernel.config` and enter the shell again.

With this kernel, libkrun logs `unexpected dgram pkt: 3` when the guest connects to the host over vsock. libkrun sends an extra datagram that only its own patched kernel accepts. The connection works.

## vsock

libkrun maps each vsock port to a Unix socket in the directory where you start `vm`.

Guest to host, port 1024:

```sh
socat UNIX-LISTEN:vsock-host.sock -       # host, start first
socat - VSOCK-CONNECT:2:1024              # guest
```

Host to guest, port 1025:

```sh
socat - VSOCK-LISTEN:1025                 # guest, start first
socat - UNIX-CONNECT:vsock-guest.sock     # host
```

# workvm

A small Linux VM on [libkrun](https://github.com/libkrun/libkrun) for aarch64 Linux hosts with `/dev/kvm`, running Alpine or NixOS 26.11. It has 4 CPUs, 4 GiB of memory, a preallocated ext4 root disk, the console on your terminal, vsock, and networking through passt.

```sh
nix develop
make run         # Alpine: builds vm and rootfs.img, then opens a shell; `poweroff -f` quits
make run-nixos   # NixOS: builds vm and nixos.img, then boots it; `poweroff` quits
make test        # boots both and checks them
```

To run one command: `./vm rootfs.img /bin/uname -a`. Arguments cannot contain double quotes, and the guest exit code does not reach the host. For scripts, use stdin: `./vm rootfs.img /bin/sh < script.sh`.

The disk keeps its changes between runs. Delete `rootfs.img` to start over, and set the size with `make DISK_SIZE=8G`. The build installs `socat` in the guest, so it needs network access.

## NixOS

`nixos.nix` configures the guest, which logs in as root on the console. The flake builds it as a bare ext4 image:

```sh
nix build .#nixos-disk
```

The image in the nix store is read-only and only as large as its contents, so `make nixos.img` copies it and grows the copy to 4 GiB (`make nixos.img DISK_SIZE=16G` for more). An existing `nixos.img` is kept: delete it to apply changes to `nixos.nix`.

The host provides the kernel (see below), so the NixOS `boot.kernel*` options have no effect. `./vm nixos.img /init` runs the system's `/init` as PID 1.

About 40 seconds after boot the kernel logs `irq 19: nobody cared` and `Disabling IRQ #19`. libkrun's clock emulation raises a spurious interrupt when the guest sets the clock. Only the clock's alarm interrupt is lost.

## Own kernel and modules

By default the VM boots libkrun's kernel (libkrunfw), which cannot load modules. The flake's `kernel` package is Linux 7.4 with module support and one small patch (`kernel-wait-for-console.patch`), which makes the kernel wait for the console before it starts init. `kernel.config` lists every option it turns on, on top of `allnoconfig` (everything off), and covers only libkrun's virtual devices and what Alpine and NixOS need.

```sh
nix develop .#kernel   # the first time builds the kernel
make -C module         # builds module/hello.ko on the host
make run-nixos         # boots our kernel; `make run` does the same for Alpine
```

In the guest, mount `module/` (read-only) and load the module:

```sh
mkdir -p /mnt && mount -t virtiofs share /mnt
insmod /mnt/hello.ko   # dmesg shows "hello from a module"
rmmod hello
```

You can rebuild on the host while the VM runs, then `rmmod` and `insmod` again.

The shell sets `VM_KERNEL` (the kernel `Image` that `vm` boots), `VM_SHARE` (the directory `vm` shares with the guest), and `KDIR` (the kernel build directory for modules). To change kernel options, edit `kernel.config` and enter the shell again.

A NixOS image from before this kernel lacks `insmod`: delete `nixos.img` to rebuild it.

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

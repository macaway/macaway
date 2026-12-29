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

libkrun provides the kernel (libkrunfw, no modules), so the NixOS `boot.kernel*` options have no effect. `./vm nixos.img /init` runs the system's `/init` as PID 1.

About 40 seconds after boot the kernel logs `irq 19: nobody cared` and `Disabling IRQ #19`. libkrun's clock emulation raises a spurious interrupt when the guest sets the clock. Only the clock's alarm interrupt is lost.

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

# workvm

A small Alpine Linux VM on [libkrun](https://github.com/libkrun/libkrun) for aarch64 Linux hosts with `/dev/kvm`. It has 4 CPUs, 4 GiB of memory, a preallocated ext4 root disk, the console on your terminal, vsock, and networking through passt.

```sh
nix develop
make run     # builds vm and rootfs.img, then opens a shell; `poweroff -f` quits
make test    # boots the VM and checks CPUs, memory, disk, network and vsock
```

To run one command: `./vm rootfs.img /bin/uname -a`. Arguments cannot contain double quotes, and the guest exit code does not reach the host. For scripts, use stdin: `./vm rootfs.img /bin/sh < script.sh`.

The disk keeps its changes between runs. Delete `rootfs.img` to start over, and set the size with `make DISK_SIZE=8G`. The build installs `socat` in the guest, so it needs network access.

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

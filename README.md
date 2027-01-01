# macaway

A small NixOS 26.11 VM on [libkrun](https://github.com/libkrun/libkrun) for aarch64 Linux hosts with `/dev/kvm` and Macs with Apple Silicon. It has 4 CPUs, 4 GiB of memory, a preallocated ext4 root disk, the console on your terminal, vsock, and networking through passt (gvproxy on macOS).

```sh
nix develop
make run    # builds vm and nixos.img, then boots it; `poweroff` quits
make test   # boots a fresh image (test.img) and checks it
```

The disk keeps its changes between runs. Delete `nixos.img` to start over, and set the size with `make DISK_SIZE=16G`. To grow an existing disk, run `fallocate -l 16G nixos.img` while the VM is off: the filesystem grows on the next boot.

## Shells

`./vm-shell` opens a root shell in the VM. If the VM is not running, it starts it in the background, with the console in `vm.log`. You can open as many shells as you like, and closing them leaves the VM running.

```sh
./vm-shell                      # a shell
./vm-shell journalctl -b        # one command
./vm-shell -t htop              # one command that needs a terminal
./vm-shell poweroff             # stops the VM
```

It is SSH over vsock, through the socket `vsock-ssh.sock`. sshd does not listen on the network. It asks for no password, because only your user can open the socket. For `scp`, port forwarding, or an editor, add the VM to `~/.ssh/config`:

```
Host macaway
  User root
  ProxyCommand nc -U /path/to/workvm/vsock-ssh.sock
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
```

## USB devices

`vm-usb` gives a USB device of the host to the VM until you press Ctrl-C:

```sh
./vm-usb                        # lists the devices
sudo ./vm-usb 18d1:4eed         # VENDOR:PRODUCT
```

The host cannot use the device meanwhile. `sudo` is needed if a driver of the host holds the device, as for cameras and microphones. Start `vm-usb` once per device, in the directory of the VM.

libkrun has no USB controller, so the device goes through USB/IP (Linux's protocol for USB over a network) on vsock. `vm-usb` uses libusb on the host, and the guest's kernel has the other end. This needs our kernel, which has drivers for cameras, audio and Bluetooth adapters. For other devices, add their drivers to `kernel.config`.

For Bluetooth adapters, the image only has Realtek's firmware (as in the TP-Link UB500). Intel and MediaTek adapters need theirs added to `hardware.firmware`, and MediaTek's also need `CONFIG_BT_HCIBTUSB_MTK`.

## macOS

The disk and our kernel contain Linux programs, which Nix on a Mac cannot build by itself. This command builds them in a temporary VM:

```sh
nix run .#bootstrap-image -- new/nixos.img
```

It needs no other VM or image, but about 25 GB of free space next to the new disk while it runs. It never replaces files, and at the end, or after Ctrl-C, it deletes all but the new disk. The disk has 16 GB, and only the used part takes space on the Mac. The temporary VM is a small Linux with Nix and busybox (`bootstrap-init.sh`), which mounts this repository read-only.

On an aarch64 Linux machine, `nix build .#nixos-disk` builds the same disk.

The programs for the Mac are in the flake's default package:

```sh
nix build                          # macaway, vm, vm-shell, vm-usb, wulkan-host and macaway-viewer in result/bin
result/bin/macaway macaway.json    # or without the first step: nix run . -- macaway.json
```

They need no `nix develop`, and `vm`, `vm-shell` and `wulkan-host` work with the VM in the current directory. After you change their source, run `nix build` again. On Linux, the same package has all but `macaway` and `macaway-viewer`.

The GitHub workflow `.github/workflows/build.yml` builds the disk, the kernel and the Mac programs for each push to `main`, to check that they build. It keeps no files, and starts no VM, because GitHub's runners cannot do that.

`make test-mac` checks on a Mac that the VM works: it builds a fresh disk, boots it with `macaway`, and checks that GNOME starts and that OpenGL uses the Mac's GPU. The disk build takes about 20 minutes and 25 GB of free space. `make test-mac DISK=nixos.img` tests a copy of an existing disk instead, in less than a minute. The copy takes no space, and the disk itself does not change.

`nix develop` and `make run` also work on a Mac, with the memory for wulkan as a variable:

```sh
VM_POOL=pool make run
```

`VM_POOL` is the memory for wulkan, see below. It needs `libkrun-macos-dax.patch`, which the flake applies: libkrun 2.0.0 cannot map that memory into the guest on macOS without it.

The virtual CPUs, `wulkan-host` and `macaway-viewer` run at a higher priority than the Mac's other programs, so that a busy Mac does not slow the desktop down (`libkrun-macos-qos.patch` for the virtual CPUs). Leave one of the Mac's cores to macOS: with a virtual CPU for each core, the desktop stutters while all of them are busy. On an M1 Pro with 10 cores, 9 virtual CPUs have 98% of the throughput of 10.

libkrun handles up to 16 disk requests at the same time (`libkrun-parallel-disk-requests.patch`), through the Mac's file cache. Direct I/O is off, because a macOS bug makes it corrupt guest memory when it reads from a hole (a part without data) in the image ([UTM issue 4840](https://github.com/utmapp/UTM/issues/4840)). The swap file is the exception: it has no holes, and `vm` checks that.

Memory that the guest frees goes back to macOS within about 20 seconds: a virtio balloon device reports free blocks of 2 MiB, and libkrun replaces them with fresh memory. Files that the guest read stay in its cache, which counts as used, until a program needs the memory. To give that back as well, run `echo 3 > /proc/sys/vm/drop_caches` in the guest as root. After many small files are deleted, part of the memory stays in use, because few whole blocks are free. `--memory` is still the most that the guest can use.

`nix develop .#kernel` and `make test` are Linux-only so far. `make test-mac` is the test for a Mac.

### macaway

`macaway` starts the VM with `wulkan-host` (described below), and `vm-usb` for each USB device. It reads its settings from a JSON file:

```json
{
  "disk": "nixos.img",
  "cpus": 4,
  "memory_mib": 4096,
  "usb": ["2357:0604"]
}
```

- The disk and the VM's sockets are in the directory of the JSON file. All settings but `disk` are optional.
- `"nested_virt": true` lets the VM run virtual machines of its own with KVM. This needs an Apple M3 or newer. It is untested, because this project only had an M1 so far. If it works, the guest has `/dev/kvm`.
- `"swap_mib": 8192` gives the VM 8 GiB of swap, so that it can work with less `memory_mib`. `macaway` writes the file `swap.img` next to the disk, which takes its full size on the SSD from the start. The guest first compresses unused memory (zswap), and moves what stays unused to the file. The file bypasses the Mac's file cache, and Time Machine leaves it out. Like the disk, it is not encrypted by the VM. To remove the swap, remove the setting and delete the file. For `vm`, the option is `--swap FILE`.
- With USB devices, it asks for your `sudo` password once, at the start. A device can be plugged in later, or again.
- To see the desktop, run `result/bin/macaway-viewer macaway.json` once `macaway` says that the VM is up. The argument is the JSON file or its directory. Closing the viewer leaves the VM running.
- Ctrl-C shuts the VM down, a second Ctrl-C kills it.
- `macaway --kernel FILE macaway.json` starts another kernel than the one on the disk, to repair a VM whose new kernel does not boot. Save a kernel that works while the VM runs: `result/bin/vm-shell cat /run/booted-system/macaway-kernel/Image > good-kernel`. After you started it, go back to the last system with `nixos-rebuild switch --rollback` in the VM, and restart without `--kernel`. If the graphics module on the disk does not fit the kernel, the kernel refuses it, and there is no desktop, but `vm-shell` works. For `vm` and `vm-shell`, set `VM_KERNEL=FILE`.
- It runs `vm --no-terminal`, which drops the output of the VM's console. To see why a VM does not boot, start it with `make run`, as above.

`vm` starts gvproxy and stops it when the VM ends. Its log is `$TMPDIR/vm-gvproxy.log`.

## Change the system

This repository has two flakes:

- The macaway flake in the root has the programs for the host, the kernel, and the NixOS module `nixosModules.default` (`nixos.nix`), which has what every guest needs: the disk, network, vsock, USB, Bluetooth, and wulkan with the macaway session and its user (`macaway/`).
- The system flake in `system/` imports that module. `system/configuration.nix` has the rest: GNOME and its programs.

The patches of this project are in `patches/`, named after the program that they change. The changes to Mesa are commits in [our fork](https://github.com/macaway/mesa). `patches/weaselway/` has the copies from weaselway.

The image has `system/` as `/etc/nixos`. That flake takes the macaway flake from GitHub, and its `flake.lock` has the version that built the image. To change the system, edit `/etc/nixos/configuration.nix` in the VM and rebuild:

```sh
nixos-rebuild switch --flake /etc/nixos
```

Without changes, this builds and downloads nothing. To get the newest version of this repository, with the nixpkgs that it was tested with, run `nix flake update` in `/etc/nixos` first. To update only nixpkgs, run `nix flake update macaway/nixpkgs`.

To try changes to this repository, copy it into the VM and rebuild with it:

```sh
git archive HEAD | ./vm-shell 'mkdir -p /root/macaway && tar -x -C /root/macaway'
./vm-shell nixos-rebuild switch --flake /etc/nixos --override-input macaway path:/root/macaway
```

If your disk still has `/etc/nixos/macaway`, change the input in `/etc/nixos/flake.nix` to `github:macaway/macaway`, run `nix flake update`, and delete the directory.

Changes in the VM and changes on the host are separate: an existing `nixos.img` does not pick up edits to `system/` on the host.

The kernel is part of the system on the disk, so a rebuild updates it together with its modules, and the VM uses it from the next start. It comes from the macaway flake (see below), so the NixOS `boot.kernel*` options have no effect. `vm` reads it from the current system profile on the disk with `debugfs`, after `e2fsck` has replayed the filesystem's journal. The VM runs `/init` on the disk as PID 1, which is a link to the same profile.

The image has few programs. To run one without installing it, use for example `nix shell nixpkgs#socat`.

## Own kernel and modules

The VM boots the kernel on its disk, the flake's `kernel` package. It is Linux 7.4 with module support and one small patch (`kernel-wait-for-console.patch`), which makes the kernel wait for the console before it starts init. `kernel.config` lists every option it turns on, on top of `allnoconfig` (everything off), and covers only libkrun's virtual devices and what NixOS and wulkan need. Its memory pages have 16 KiB, as on macOS, so x86 programs do not run, and neither do arm64 programs that were built only for 4 KiB pages.

```sh
nix develop .#kernel   # the first time builds the kernel (the disk image needs it too)
make -C module         # builds module/hello.ko on the host
make run               # boots this kernel, not the one on the disk
```

In the guest, mount `module/` (read-only) and load the module:

```sh
mkdir -p /mnt && mount -t virtiofs share /mnt
insmod /mnt/hello.ko   # dmesg shows "hello from a module"
rmmod hello
```

You can rebuild on the host while the VM runs, then `rmmod` and `insmod` again.

The shell sets `VM_KERNEL` (the kernel that `vm` boots instead of the one on the disk), `VM_SHARE` (the directory `vm` shares with the guest), and `KDIR` (the kernel build directory for modules). To change kernel options, edit `kernel.config` and enter the shell again. The disk's `wulkan.ko` only fits the kernel on the disk, so rebuild the system as well if the options change kernel structures. A disk without a kernel, like that of `bootstrap-image`, boots libkrun's kernel (libkrunfw), which cannot load modules.

## wulkan

[wulkan](https://github.com/weaselway/wulkand) is a kernel module that offers the virtio_gpu interface and sends Mesa's Vulkan commands (Venus) over vsock to a program outside the VM, which renders them. In weaselway that program is `wulkan-host.exe` on Windows. `host/` is its port to Linux and macOS, which runs the commands with the host's Vulkan driver.

On a Mac (macOS 26):

```sh
nix develop
VM_POOL=pool make run                                 # host terminal 1
wulkan-host pool                                      # host terminal 2, also in `nix develop`
```

The driver there is KosmicKrisp (Mesa's Vulkan driver on Metal), so the guest renders on the Mac's GPU. The flake builds it from the branch `main` of [our Mesa fork](https://github.com/macaway/mesa), which is Mesa's main branch with our changes. One of them is an [open merge request](https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/44928) for transform feedback that raises the guest's OpenGL from 2.1 to 3.3. Another one adds buffer textures with three 32-bit components, which Metal does not have before the M6, and raises it to 4.6. The others fix aborts and wrong pictures. Their commit messages explain them.

On Linux:

```sh
nix develop .#kernel
make run                                              # host terminal 1
VK_DRIVER_FILES=$LAVAPIPE_ICD wulkan-host pool        # host terminal 2, also in `nix develop .#kernel`
```

In the guest:

```sh
export VK_DRIVER_FILES=/run/opengl-driver/share/vulkan/icd.d/virtio_icd.aarch64.json
nix shell nixpkgs#vulkan-tools -c vulkaninfo --summary    # "Virtio-GPU Venus (...)" with the host's GPU
nix run --inputs-from /etc/nixos macaway#wulkan-dmabuf-test    # two processes share images
```

`wulkan-host` needs `VK_EXT_external_memory_host` from the host's driver, to use memory that the guest can map. Mesa's Honeykrisp (the Apple GPU driver on Linux) lacks it, so the commands for Linux use lavapipe, which renders on the CPU. For OpenGL in the guest, set `MESA_LOADER_DRIVER_OVERRIDE=zink`, and with lavapipe also `LIBGL_ALWAYS_SOFTWARE=1`.

### Desktop

Once `wulkan-host` connects, the guest starts a GNOME session of the user `user` on the virtual display. If the session ends, it starts again, and `sudo` needs no password. After the Mac slept, `macaway` sets the guest's clock. On a Mac, `macaway-viewer` shows it:

```sh
macaway-viewer .    # host terminal 3, also in `nix develop`; the directory where the VM runs, or its JSON file
```

- The guest's display takes the size and refresh rate of the viewer's window.
- Hold right Command and right Shift for the viewer's hotkeys: H lists them, N adds a window that is another monitor for the guest, X removes it, Return toggles fullscreen, G releases or captures the keyboard and mouse, and A shows the frame rate and latency.
- The first argument is always the directory or the JSON file, and the options below follow it. `macaway-viewer . /f` starts in fullscreen, where the Mac's Dock and menu bar stay hidden. The window covers the screen like a game's, without a space of its own in Mission Control. The green button in the title bar only makes the window larger.
- While the mouse is in the window, the guest gets all shortcuts, also Command+Tab and those of Mission Control. The hot corners of the Mac still work. With `macaway-viewer . /f /mouse:relative`, the mouse stays in the guest, and the hot corners no longer react. The guest then gets the raw motion and wheel of the mouse, without the acceleration of macOS: one notch of the wheel is one notch in the guest. Scrolling on a trackpad or Magic Mouse keeps the acceleration. GNOME's own acceleration still applies until you run `gsettings set org.gnome.desktop.peripherals.mouse accel-profile flat` in the guest.
- In fullscreen, trackpad gestures with three or more fingers go to the guest: up opens GNOME's overview, and left or right changes the workspace. Meanwhile, the Mac's own gestures, its Dock, and its menu bar are off. To get them back, release the keyboard with right Command, right Shift, and G. `macaway-viewer . -sdl-touchpad-gestures` leaves the gestures to the Mac.
- `macaway-viewer . /f +sdl-touchpad-raw` sends every finger on the trackpad to the guest, so GNOME also moves the pointer and scrolls. This includes `/mouse:relative`.
- The clipboard and sound work in both systems. The guest gets the Mac's microphone with `macaway-viewer . /microphone`. To turn one of them off for the guest, set `macaway.forwardSound = false;` or `macaway.forwardMicrophone = false;` in `/etc/nixos/configuration.nix`.
- The Mac stays awake while a program in the guest asks for that, for example a video player.
- If the VM or `wulkan-host` restarts, the viewer connects again.

The viewer is the SDL client of [our FreeRDP fork](https://github.com/macaway/freerdp), which draws with Metal. The fork is based on [weaselway's](https://github.com/weaselway/freerdp). `sdl3-cocoa-relative-cursor.patch` lets SDL show the Mac's own cursor with `/mouse:relative`, and the viewer moves it to the guest's pointer. `sdl3-cocoa-fullscreen-notch.patch` keeps fullscreen below the notch of a MacBook. `macaway-viewer` passes its other arguments on to it, for example `/w:2560 /h:1440`. If the Mac's screen is in HDR mode, the guest's display supports HDR too. Turn it on in GNOME's Settings under Displays. With `/hdr:always`, it also works on other screens, tone mapped by the viewer.

The pictures reach the Mac's screen without a copy:

1. The shell draws into an image that `wulkan-host` places on an IOSurface (memory that macOS programs can share).
2. `macawayd/` in the guest sends the number of the image to the viewer over vsock (port 3389, the socket `vsock-rdp.sock`). It speaks RDP with some extra messages, and also carries input, the clipboard, and sound. It is weaselway's daemon without the parts that copy frames.
3. The viewer asks `wulkan-host` for the IOSurface of that number (socket `wulkan-surfaces.sock`), and draws its window with it.
4. The viewer reports the time of the screen's refreshes, and the guest's virtual display follows them. The shell gets the image back when the viewer no longer reads it.

macOS lets every program of the Mac open these IOSurfaces by their number, so other local programs could read the guest's screen.

`macaway/` has the session: a NixOS module, an overlay, and a start script, based on those of [weaselway](https://github.com/weaselway/weaselway). `patches/weaselway/` has weaselway's patches to the compositors (mutter, KWin, Hyprland). The patches are for the versions in the locked nixpkgs. If an update of nixpkgs breaks them, copy the matching ones from weaselway's `patches/`.

- The shell and OpenGL programs use zink (Mesa's OpenGL on Vulkan) on Venus. GTK programs use Venus directly.
- Programs pass their windows to the shell, and the shell its frames to the display, as dma-bufs (handles to GPU memory). The pictures stay in GPU memory.
- The VM's Mesa is the branch `mesa-26.3.3-macaway` of [our Mesa fork](https://github.com/macaway/mesa): the release that nixpkgs has, with fixes for zink and Venus. The commit messages explain them. The fork's [MACAWAY.md](https://github.com/macaway/mesa/blob/main/MACAWAY.md) describes how to change it, and how to follow new releases of Mesa.
- `mutter-background-monitors-changed.patch` redraws the workspace backgrounds in the overview when the window size changes.

To change the session, set `macaway.session` in `/etc/nixos/configuration.nix`, or start another one by hand as the user `user`:

```sh
mw-start-session stop
mw-start-session gnome-shell   # or gnome, plasma, kwin, custom
```

The session is the system service `macaway-session`, which starts when the display appears. The user may start and stop it without `sudo`.

`custom` starts the program `custom-macaway-session`, for example a script that ends in `exec sway`. Sway needs `programs.sway.enable`, and Plasma needs `services.desktopManager.plasma6.enable`.

To see whether it runs, use `systemctl status macaway-session` and `journalctl _UID=1000`. With lavapipe on the host, the session needs `LIBGL_ALWAYS_SOFTWARE=1`:

```sh
systemctl edit --runtime --stdin macaway-session <<< $'[Service]\nEnvironment=LIBGL_ALWAYS_SOFTWARE=1'
```

### How the host works

The host is virglrenderer's Venus renderer (the part of QEMU's virtio-gpu that runs Vulkan commands), from [our fork](https://github.com/macaway/virglrenderer). It is based on [weaselway's](https://github.com/weaselway/virglrenderer) and replaces its Windows code:

- Host-visible memory is allocated in the pool and imported with `VK_EXT_external_memory_host`. The guest mmaps the same range of the pool.
- Other memory is shared between guest processes as opaque file descriptors (`VK_KHR_external_memory_fd`), or on macOS as Metal heaps (`VK_EXT_external_memory_metal`).
- If all memory of the GPU is host-visible, the guest gets an additional memory type that is not. Otherwise everything would be in the pool, where KosmicKrisp cannot place images with optimal tiling.
- The guest's dma-buf and DRM format modifier extensions are implemented with these two. The modifier `0x7000000000000002` marks images that `card0` accepts for display. On macOS their memory is an IOSurface, which the viewer can open.

`virglrenderer-pipeline-failures.patch` (upstream merge request [!1706](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1706)) drops the draws of a pipeline that the Mac's driver cannot create. Without it, the program loses its GPU device.

The image builds `wulkan.ko` and the daemon `wulkand` for the flake's kernel, from [our fork](https://github.com/macaway/wulkand), which runs in this VM instead of WSL. On boot, the `wulkand` service loads the module and waits for a host on vsock port 6432. Once one connects, `/dev/dri/renderD128` and a virtual display (`card0`) appear. With libkrun's kernel the service is skipped.

`vm` provides the two things wulkand needs: port 6432 as the socket `vsock-wulkan.sock`, and with `VM_POOL` set, a directory shared with the guest as memory that both sides map (the "pool", a virtiofs DAX window). The pool is at most 4 GiB (`macaway.wulkan.poolSize`), shared by all guest programs. It uses the Mac's memory only for the parts that were used once. Every 10 seconds, `wulkan-host` logs how much of the pool is in use, and how much was ever used.

On a Mac, the pool is not a file on the disk (macOS can still swap it out, like all memory): `wulkan-host` creates it as shared memory, and libkrun maps this memory in place of the file in `VM_POOL`, which stays empty (`libkrun-macos-shared-memory.patch`). On Linux, use a directory on a tmpfs, for example `VM_POOL=/dev/shm/pool`.

To update wulkan or the renderer, push to its fork and run `nix flake update wulkan virglrenderer`. `virglrenderer-pipeline-failures.patch` may need changes then.

## vsock

libkrun maps each vsock port to a Unix socket in the directory where you start `vm`.

Guest to host, port 1024:

```sh
socat UNIX-LISTEN:vsock-host.sock -       # host, start first
socat - VSOCK-CONNECT:2:1024              # guest, in `nix shell nixpkgs#socat`
```

Host to guest, port 1025:

```sh
socat - VSOCK-LISTEN:1025                 # guest, start first
socat - UNIX-CONNECT:vsock-guest.sock     # host
```

## License

[MIT](LICENSE). The patches in `patches/` have the licenses of the programs that they change, and `module/hello.c` is GPL.

# What every guest of the VM needs: the flake's nixosModules.default.
# system.build.disk is a bare ext4 image of the system, without partitions.
{ self, wulkan }:
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:
let
  # Only the file that `vm` needs.
  kernelImage = pkgs.runCommand "macaway-kernel-image" { } ''
    install -Dm444 -t $out ${self.packages.aarch64-linux.kernel}/Image
  '';
in
{
  imports = [
    ./macaway/module.nix
    "${modulesPath}/profiles/minimal.nix"
  ];

  options.macaway.configPath = lib.mkOption {
    type = lib.types.path;
    default = ./system;
    description = ''
      Directory with the system's flake, for /etc/nixos on the disk image. The
      image also gets a flake.lock, which has the macaway flake that built it.
    '';
  };

  config = {
    nixpkgs.hostPlatform = "aarch64-linux";
    nixpkgs.overlays = [ self.overlays.default ];

    # `vm` on the host reads the kernel from the current system on the disk, and
    # starts /init, so there is no initrd or boot loader here.
    # That script expects /proc and /dev/fd, which an initrd would have made.
    system.systemBuilderCommands = ''
      ln -s ${kernelImage} $out/macaway-kernel
      substituteInPlace $out/init --replace-fail 'export HOME=/root' \
        '${pkgs.util-linux}/bin/mount -t proc proc /proc
      ${pkgs.coreutils}/bin/ln -sfn /proc/self/fd /dev/fd
      export HOME=/root'
    '';
    boot.kernel.enable = false;
    boot.initrd.enable = false;
    boot.loader.grub.enable = false;
    boot.modprobeConfig.enable = false;
    # /init links to the system profile, which nixos-rebuild updates.
    system.build.installBootLoader = "${pkgs.coreutils}/bin/true";

    fileSystems."/" = {
      device = "/dev/vda";
      fsType = "ext4";
      autoResize = true;
    };

    # The disk of `vm --swap`. Not in swapDevices, as the boot would wait for it
    # when the VM has none.
    services.udev.extraRules = ''
      SUBSYSTEM=="block", ATTR{serial}=="swap", TAG+="systemd", ENV{SYSTEMD_WANTS}+="macaway-swap.service"
    '';
    systemd.services.macaway-swap = {
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      # No --discard: it would make holes in the file on the host, see vm.c.
      script = ''
        ${pkgs.util-linux}/bin/mkswap /dev/disk/by-id/virtio-swap
        ${pkgs.util-linux}/bin/swapon /dev/disk/by-id/virtio-swap
      '';
    };

    # nixos-rebuild takes the system of this name from /etc/nixos/flake.nix.
    networking.hostName = lib.mkDefault "macaway";
    # dhcpcd sets up the network. GNOME would turn this on.
    networking.networkmanager.enable = false;
    # The iptables firewall needs xt_pkttype, which the libkrunfw kernel lacks.
    networking.nftables.enable = true;
    networking.dhcpcd.denyInterfaces = [ "dummy0" ];
    services.getty.autologinUser = "root";

    # For vm-shell: sshd only on vsock, not on the network. It asks for no
    # password, as only the host's user can open the socket of `vm`.
    services.openssh = {
      enable = true;
      startWhenNeeded = true;
      openFirewall = false;
      hostKeys = [
        {
          type = "ed25519";
          path = "/etc/ssh/ssh_host_ed25519_key";
        }
      ];
      settings = {
        PermitRootLogin = "yes";
        PermitEmptyPasswords = "yes";
      };
    };
    systemd.sockets.sshd.socketConfig.ListenStream = lib.mkForce "vsock::22";
    security.pam.services.sshd.rules.auth.vsock = {
      order = 0;
      control = "sufficient";
      modulePath = "${pkgs.linux-pam}/lib/security/pam_permit.so";
    };
    # systemd would listen on the same port, and on a socket for local users.
    systemd.generators.systemd-ssh-generator = "/dev/null";

    # For vm-usb: each connection is a USB device. The first line is its number and
    # speed, then follows USB/IP, which the kernel speaks on the socket itself.
    systemd.sockets.usb-attach = {
      wantedBy = [ "sockets.target" ];
      # libkrun's kernel has no USB.
      unitConfig.ConditionPathExists = "/sys/devices/platform/vhci_hcd.0";
      socketConfig = {
        ListenStream = "vsock::3240";
        Accept = true;
      };
    };
    systemd.services."usb-attach@" = {
      serviceConfig.StandardInput = "socket";
      script = ''
        cd /sys/devices/platform/vhci_hcd.0
        read -r devid speed
        hub=hs
        [ "$speed" -lt 5 ] || hub=ss
        while read -r type port state _ <&3; do
          # 004: free
          if [ "$type $state" = "$hub 004" ]; then
            echo "$((10#$port)) 0 $devid $speed" > attach
            exit
          fi
        done 3< status
        echo "no free USB port" >&2
        exit 1
      '';
    };

    # For adapters given to the VM with vm-usb. Of the common ones, only Realtek's
    # need firmware. All of linux-firmware is 1.9 GiB.
    hardware.bluetooth.enable = lib.mkDefault true;
    hardware.firmware = [
      (pkgs.runCommand "bluetooth-firmware" { } ''
        mkdir -p $out/lib/firmware
        cp -a ${pkgs.linux-firmware}/lib/firmware/rtl_bt $out/lib/firmware/
      '')
    ];

    environment.systemPackages = [ pkgs.kmod ];

    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];
    # Builds use only the CPU time that the desktop leaves.
    nix.daemonCPUSchedPolicy = lib.mkDefault "idle";
    # As root, nix would build without the daemon, for example in nixos-rebuild.
    environment.sessionVariables.NIX_REMOTE = "daemon";

    # The most that a kernel with 16 KiB pages takes. NixOS sets 33, for its own kernel.
    boot.kernel.sysctl."vm.mmap_rnd_bits" = 31;

    systemd.tmpfiles.rules = [
      # Give free memory back to the host in blocks of 2^7 pages (2 MiB), not 32 MiB.
      "w /sys/module/page_reporting/parameters/page_reporting_order - - - - 7"
      # NixOS only tells the kernel where the firmware is if boot.kernel.enable is set.
      "w /sys/module/firmware_class/parameters/path - - - - ${config.hardware.firmware}/lib/firmware"
    ];

    # nixos-rebuild inside the VM evaluates the flake, which needs this input.
    system.extraDependencies = [ wulkan.outPath ];

    # Register the store paths of the image in the Nix database on first boot.
    boot.postBootCommands = ''
      if [ -f /nix-path-registration ]; then
        ${config.nix.package}/bin/nix-store --load-db < /nix-path-registration &&
          rm /nix-path-registration
      fi
    '';

    # The image is only as large as its contents need: the filesystem grows to
    # the size of the disk on boot.
    system.build.disk =
      let
        inherit (config.system.build) toplevel;
        # With the source of this flake, so that the first rebuild needs no network.
        closure = pkgs.closureInfo {
          rootPaths = [
            toplevel
            self.outPath
          ];
        };
        lock = lib.importJSON ./flake.lock;
        github = {
          type = "github";
          owner = "macaway";
          repo = "macaway";
        };
        systemLock = lock // {
          nodes = lock.nodes // {
            root.inputs.macaway = "macaway";
            macaway = {
              inherit (lock.nodes.root) inputs;
              original = github;
              locked = {
                inherit (self) lastModified narHash;
              }
              # Uncommitted changes are only in the image's store.
              // (
                if self ? rev then
                  github // { inherit (self) rev; }
                else
                  {
                    type = "path";
                    path = self.outPath;
                  }
              );
            };
          };
        };
      in
      pkgs.runCommand "nixos.img"
        {
          nativeBuildInputs = [
            pkgs.e2fsprogs
            pkgs.fakeroot
          ];
        }
        ''
          # The kernel and /init mount to /dev and /proc before NixOS creates directories.
          mkdir -p root/dev root/proc root/etc root/nix/store root/nix/var/nix/profiles
          xargs -I {} cp -a --reflink=auto {} root/nix/store/ < ${closure}/store-paths
          cp ${closure}/registration root/nix-path-registration
          ln -s ${toplevel} root/nix/var/nix/profiles/system-1-link
          ln -s system-1-link root/nix/var/nix/profiles/system
          ln -s /nix/var/nix/profiles/system/init root/init
          cp -r ${config.macaway.configPath} root/etc/nixos
          chmod -R u+w root/etc/nixos
          cp ${(pkgs.formats.json { }).generate "flake.lock" systemLock} root/etc/nixos/flake.lock
          chmod u+w root/etc/nixos/flake.lock
          touch root/etc/NIXOS

          # Some room for the ext4 metadata and journal, and for the first boot.
          truncate -s $(($(du -sm root | cut -f1) * 12 / 10 + 200))M $out
          fakeroot mkfs.ext4 -q -L nixos -d root $out
        '';
  };
}

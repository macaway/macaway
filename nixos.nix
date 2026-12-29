# NixOS guest for the VM. system.build.disk is a bare XFS image of it, without partitions.
{
  config,
  pkgs,
  modulesPath,
  self,
  kernel,
  wulkan,
  weaselway,
  ...
}:
let
  # wulkan.ko for the flake's kernel, and its daemon.
  wulkanPackage = pkgs.stdenv.mkDerivation {
    name = "wulkan";
    src = wulkan;
    nativeBuildInputs = kernel.moduleBuildDependencies;
    # Upstream builds against WSL's older kernels. Linux 7.4 renamed parts of DRM.
    patches = [ ./wulkan-linux-7.4.patch ];
    buildPhase = ''
      make -C kmod KDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build
      make -C guest
    '';
    installPhase = ''
      install -Dm644 kmod/wulkan.ko $out/lib/wulkan.ko
      install -D guest/wulkand $out/bin/wulkand
    '';
  };
  # Two processes share images through dma-bufs, to check wulkan and its host.
  wulkanDmabufTest = pkgs.stdenv.mkDerivation {
    name = "wulkan-dmabuf-test";
    src = "${wulkan}/test";
    nativeBuildInputs = [ pkgs.glslang ];
    buildInputs = [
      pkgs.vulkan-headers
      pkgs.vulkan-loader
    ];
    buildFlags = [ "dmabuf" ];
    installPhase = "install -D dmabuf $out/bin/wulkan-dmabuf-test";
  };
  # wulkand names the pool after the Windows VM, which only matters on Windows.
  wslinfo = pkgs.writeShellScriptBin "wslinfo" "echo workvm";
in
{
  imports = [
    "${modulesPath}/profiles/minimal.nix"
    ./desktop.nix
  ];

  nixpkgs.hostPlatform = "aarch64-linux";
  system.stateVersion = "26.11";
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # The host passes the kernel (libkrunfw's, or the flake's `kernel`) and starts
  # /init on the disk, so there is no kernel, initrd or boot loader here.
  boot.kernel.enable = false;
  boot.initrd.enable = false;
  boot.loader.grub.enable = false;
  boot.modprobeConfig.enable = false;
  # /init links to the system profile, which nixos-rebuild updates.
  system.build.installBootLoader = "${pkgs.coreutils}/bin/true";

  fileSystems."/" = {
    device = "/dev/vda";
    fsType = "xfs";
    autoResize = true;
  };

  networking.hostName = "workvm";
  # The iptables firewall needs xt_pkttype, which the libkrunfw kernel lacks.
  networking.nftables.enable = true;
  networking.dhcpcd.denyInterfaces = [ "dummy0" ];
  services.getty.autologinUser = "root";
  environment.systemPackages = [
    pkgs.kmod
    pkgs.socat
    pkgs.vulkan-tools
    wulkanDmabufTest
  ];

  hardware.graphics.enable = true; # Mesa
  programs.sway.enable = true;

  # Waits for the host on vsock port 6432 and then brings up the DRM device.
  # The pool is a file on the virtiofs "wslg", see vm.c.
  systemd.services.wulkand = {
    wantedBy = [ "multi-user.target" ];
    # Only the flake's kernel can load modules.
    unitConfig.ConditionKernelVersion = ">=7.4";
    path = [ wslinfo ];
    serviceConfig = {
      ExecStartPre = pkgs.writeShellScript "load-wulkan" ''
        [ -e /sys/module/wulkan ] || ${pkgs.kmod}/bin/insmod ${wulkanPackage}/lib/wulkan.ko
      '';
      ExecStart = "${wulkanPackage}/bin/wulkand 2048"; # pool size in MiB
      Restart = "always";
      RestartSec = 1;
    };
  };
  # nixos-rebuild inside the VM evaluates the flake, which needs these inputs.
  system.extraDependencies = [
    wulkan.outPath
    weaselway.outPath
  ];

  # Register the store paths of the image in the Nix database on first boot.
  boot.postBootCommands = ''
    if [ -f /nix-path-registration ]; then
      ${config.nix.package}/bin/nix-store --load-db < /nix-path-registration &&
        rm /nix-path-registration
    fi
  '';

  # The image is only as large as its contents need: the filesystem grows to
  # the size of the disk on boot. /etc/nixos is a copy of this flake.
  system.build.disk =
    let
      inherit (config.system.build) toplevel;
      closure = pkgs.closureInfo { rootPaths = [ toplevel ]; };
    in
    pkgs.runCommand "nixos.img"
      {
        nativeBuildInputs = [
          pkgs.fakeroot
          pkgs.xfsprogs
        ];
      }
      ''
        mkdir -p root/etc root/nix/store root/nix/var/nix/profiles
        xargs -I {} cp -a --reflink=auto {} root/nix/store/ < ${closure}/store-paths
        cp ${closure}/registration root/nix-path-registration
        ln -s ${toplevel} root/nix/var/nix/profiles/system-1-link
        ln -s system-1-link root/nix/var/nix/profiles/system
        ln -s /nix/var/nix/profiles/system/init root/init
        cp -r ${self} root/etc/nixos
        chmod -R u+w root/etc/nixos
        touch root/etc/NIXOS

        # Some room for the XFS metadata and log, and for the first boot.
        truncate -s $(($(du -sm root | cut -f1) * 12 / 10 + 200))M $out
        fakeroot mkfs.xfs -q -L nixos -p root $out
      '';
}

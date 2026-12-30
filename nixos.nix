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
in
{
  imports = [
    "${modulesPath}/profiles/minimal.nix"
    ./weaselway/module.nix
    ./desktop.nix
  ];

  nixpkgs.hostPlatform = "aarch64-linux";
  nixpkgs.overlays = [ (import ./weaselway/overlay.nix { inherit weaselway wulkan kernel; }) ];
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

  programs.sway.enable = true;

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

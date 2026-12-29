# NixOS guest for the VM. system.build.disk is a bare ext4 image of it, without partitions.
{
  config,
  pkgs,
  modulesPath,
  ...
}:
{
  imports = [ "${modulesPath}/profiles/minimal.nix" ];

  nixpkgs.hostPlatform = "aarch64-linux";
  system.stateVersion = "26.11";

  # The host passes the kernel (libkrunfw's, or the flake's `kernel`) and starts
  # /init on the disk, so there is no kernel, initrd or boot loader here.
  boot.kernel.enable = false;
  boot.initrd.enable = false;
  boot.loader.grub.enable = false;
  boot.modprobeConfig.enable = false;

  fileSystems."/" = {
    device = "/dev/vda";
    fsType = "ext4";
  };

  networking.hostName = "workvm";
  # The iptables firewall needs xt_pkttype, which the libkrunfw kernel lacks.
  networking.nftables.enable = true;
  networking.dhcpcd.denyInterfaces = [ "dummy0" ];
  services.getty.autologinUser = "root";
  environment.systemPackages = [
    pkgs.kmod
    pkgs.socat
  ];

  # Register the store paths of the image in the Nix database on first boot.
  boot.postBootCommands = ''
    if [ -f /nix-path-registration ]; then
      ${config.nix.package}/bin/nix-store --load-db < /nix-path-registration &&
        ${config.nix.package}/bin/nix-env -p /nix/var/nix/profiles/system --set /run/current-system &&
        touch /etc/NIXOS &&
        rm /nix-path-registration
    fi
  '';

  system.build.disk = pkgs.callPackage "${modulesPath}/../lib/make-ext4-fs.nix" {
    storePaths = [ config.system.build.toplevel ];
    volumeLabel = "nixos";
    populateImageCommands = ''
      ln -s ${config.system.build.toplevel}/init files/init
    '';
  };
}

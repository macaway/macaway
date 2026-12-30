# The choices of this system: desktop, programs, and users. The macaway module
# has what every guest needs.
{
  pkgs,
  modulesPath,
  ...
}:
{
  imports = [ "${modulesPath}/profiles/minimal.nix" ];

  # The disk image gets this directory as /etc/nixos.
  macaway.configPath = ./.;

  networking.hostName = "macaway";
  system.stateVersion = "26.11";
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
  # Builds use only the CPU time that the desktop leaves.
  nix.daemonCPUSchedPolicy = "idle";
  # As root, nix would build without the daemon, for example in nixos-rebuild.
  environment.sessionVariables.NIX_REMOTE = "daemon";

  macaway = {
    enable = true;
    user = "user";
  };

  services.desktopManager.gnome.enable = true;
  services.gnome.core-apps.enable = false;
  services.gnome.gnome-initial-setup.enable = false;
  services.gnome.gnome-remote-desktop.enable = false;
  environment.gnome.excludePackages = [ pkgs.orca ];
  services.speechd.enable = false;
  programs.sway.enable = true;
  # dhcpcd sets up the network.
  networking.networkmanager.enable = false;

  # For adapters given to the VM with vm-usb. Of the common ones, only Realtek's
  # need firmware. All of linux-firmware is 1.9 GiB.
  hardware.bluetooth.enable = true;
  hardware.firmware = [
    (pkgs.runCommand "bluetooth-firmware" { } ''
      mkdir -p $out/lib/firmware
      cp -a ${pkgs.linux-firmware}/lib/firmware/rtl_bt $out/lib/firmware/
    '')
  ];

  environment.systemPackages = [
    pkgs.alsa-utils
    pkgs.gnome-console
    pkgs.mesa-demos
    pkgs.nautilus
    pkgs.socat
    pkgs.vulkan-tools
  ];

  users.users.user = {
    isNormalUser = true;
    uid = 1000;
    extraGroups = [ "wheel" ];
  };
  security.sudo.wheelNeedsPassword = false;
}

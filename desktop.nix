# The VM's desktop: GNOME, see weaselway/ for how it gets on the screen.
{
  config,
  pkgs,
  ...
}:
{
  weaselway = {
    enable = true;
    user = "user";
  };

  services.desktopManager.gnome.enable = true;
  services.gnome.core-apps.enable = false;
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
  # NixOS only tells the kernel where the firmware is if boot.kernel.enable is set.
  systemd.tmpfiles.rules = [
    "w /sys/module/firmware_class/parameters/path - - - - ${config.hardware.firmware}/lib/firmware"
  ];
  services.gnome.gnome-initial-setup.enable = false;
  services.gnome.gnome-remote-desktop.enable = false;
  environment.gnome.excludePackages = [ pkgs.orca ];
  services.speechd.enable = false;
  environment.systemPackages = [
    pkgs.gnome-console
    pkgs.nautilus
    pkgs.mesa-demos
  ];

  users.users.user = {
    isNormalUser = true;
    uid = 1000;
    extraGroups = [ "wheel" ];
  };
  security.sudo.wheelNeedsPassword = false;
}

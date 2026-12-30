# The VM's desktop: GNOME, see weaselway/ for how it gets on the screen.
{ pkgs, ... }:
{
  weaselway = {
    enable = true;
    user = "user";
  };

  services.desktopManager.gnome.enable = true;
  services.gnome.core-apps.enable = false;
  # The VM has no such hardware, and dhcpcd sets up the network.
  networking.networkmanager.enable = false;
  hardware.bluetooth.enable = false;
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

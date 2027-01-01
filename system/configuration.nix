# The system in the VM. Edit it and run `nixos-rebuild switch --flake /etc/nixos`.
# The macaway flake has what every VM needs: the user's rights, the network,
# Bluetooth, and the desktop on the Mac's GPU.
{ pkgs, ... }:

{
  macaway.enable = true;
  # Gets created, with sudo and without a password.
  macaway.user = "user";

  # GNOME, with only these of its programs.
  services.desktopManager.gnome.enable = true;
  services.gnome.core-apps.enable = false;
  environment.systemPackages = [
    pkgs.gnome-console
    pkgs.nautilus
  ];

  # No screen reader: the voices of speech-dispatcher are large. To get it back,
  # delete both lines.
  environment.gnome.excludePackages = [ pkgs.orca ];
  services.speechd.enable = false;

  # Leave this at the release that the disk was built with.
  system.stateVersion = "26.11";
}

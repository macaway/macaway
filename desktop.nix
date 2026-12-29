# GNOME on wulkan's virtual display, rendered by the host's GPU.
{
  lib,
  pkgs,
  weaselway,
  ...
}:
let
  # weaselway's patches for the version of the package in nixpkgs.
  weaselwayPatches =
    name: version: lib.filesystem.listFilesRecursive "${weaselway}/patches/${name}/${version}";
in
{
  # mutter: follow size changes of the display.
  nixpkgs.overlays = [
    (final: prev: {
      mutter = prev.mutter.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ weaselwayPatches "mutter" (lib.versions.major old.version);
      });
    })
  ];
  # Only the drivers that the VM uses. Not an overlay, which would rebuild every
  # program that links Mesa.
  hardware.graphics.package =
    (pkgs.mesa.override {
      galliumDrivers = [
        "zink"
        "llvmpipe"
      ];
      vulkanDrivers = [ "virtio" ];
    }).overrideAttrs
      (old: {
        patches =
          old.patches
          ++ weaselwayPatches "mesa" (lib.versions.majorMinor old.version)
          ++ [ ./mesa-zink-modifier-features.patch ];
        # For drivers that are not built.
        mesonFlags = old.mesonFlags ++ [
          (lib.mesonEnable "gallium-va" false)
          (lib.mesonEnable "intel-rt" false)
          (lib.mesonBool "teflon" false)
          (lib.mesonOption "tools" "")
        ];
      });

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

  # Venus for Vulkan, and OpenGL on top of it with zink. PAM gives these to the
  # session as well.
  environment.sessionVariables = {
    VK_DRIVER_FILES = "/run/opengl-driver/share/vulkan/icd.d/virtio_icd.aarch64.json";
    # Mesa's own choice for a virtio_gpu device is virgl.
    MESA_LOADER_DRIVER_OVERRIDE = "zink";
    GALLIUM_DRIVER = "zink";
    ZINK_DEBUG = "flushsync";
    LIBVA_DRIVER_NAME = "none";
  };

  # The display appears when wulkan-host connects.
  services.udev.extraRules = ''
    SUBSYSTEM=="drm", KERNELS=="wulkan.*", MODE="0666"
    SUBSYSTEM=="drm", KERNEL=="card0", KERNELS=="wulkan.*", TAG+="systemd", ENV{SYSTEMD_WANTS}="desktop.service"
  '';
  # What a display manager does: a login session on seat0, which gets the
  # display from logind. It runs on the first virtual terminal, which is the
  # active one after boot.
  systemd.services."autovt@tty1".enable = false;
  systemd.services.desktop = {
    description = "GNOME session";
    bindsTo = [ "dev-dri-card0.device" ];
    after = [
      "dev-dri-card0.device"
      "systemd-user-sessions.service"
    ];
    # A rebuild must not end the session.
    restartIfChanged = false;
    environment = {
      XDG_SESSION_TYPE = "wayland";
      XDG_SESSION_CLASS = "user";
      XDG_SEAT = "seat0";
      XDG_VTNR = "1";
      XDG_CURRENT_DESKTOP = "GNOME";
      DBUS_SESSION_BUS_ADDRESS = "unix:path=/run/user/1000/bus";
    };
    serviceConfig = {
      User = "user";
      PAMName = "login";
      TTYPath = "/dev/tty1";
      StandardInput = "tty";
      StandardOutput = "journal";
      UtmpIdentifier = "tty1";
      UtmpMode = "user";
      ExecStart = "${pkgs.gnome-session}/bin/gnome-session";
      # After a logout, and when a session starts while the last one still
      # stops the user's message bus.
      Restart = "always";
      RestartSec = 2;
    };
  };
}

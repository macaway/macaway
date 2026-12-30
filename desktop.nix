# GNOME on wulkan's virtual display, rendered by the host's GPU.
{
  lib,
  pkgs,
  wulkan,
  weaselway,
  ...
}:
let
  # Before 3.34.2, FreeRDP garbles sound in both directions.
  freerdp = pkgs.freerdp.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ "${weaselway}/nix/freerdp-dsp-ffmpeg-pcm-s16.patch" ];
  });
  # Tells the viewer on the host which texture is on the display, and passes
  # its input, clipboard and sound on.
  weaselwayd = pkgs.stdenv.mkDerivation {
    name = "weaselwayd";
    src = ./weaselwayd;
    nativeBuildInputs = [
      pkgs.pkg-config
      pkgs.wayland-scanner
    ];
    buildInputs = [
      pkgs.libdrm
      freerdp
      pkgs.glib
      pkgs.libpng
      pkgs.wayland
      pkgs.wayland-protocols
    ];
    enableParallelBuilding = true;
    doCheck = true;
    checkTarget = "check";
    nativeCheckInputs = [ pkgs.libdisplay-info ];
    makeFlags = [
      "WULKAN_INCLUDE=${wulkan}/proto"
      "PREFIX=${placeholder "out"}"
    ];
  };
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
    extraGroups = [
      "wheel"
      "input"
    ];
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

  # The viewer decides when the screen turns off.
  programs.dconf.profiles.user.databases = [
    { settings."org/gnome/desktop/session".idle-delay = lib.gvariant.mkUint32 0; }
  ];

  systemd.user.services.weaselwayd = {
    description = "Display server for the viewer on the host";
    wantedBy = [ "default.target" ];
    unitConfig = {
      ConditionUser = "user";
      StartLimitIntervalSec = 0;
    };
    serviceConfig = {
      ExecStart = "${weaselwayd}/bin/weaselwayd";
      Restart = "on-failure";
      RestartSec = 2;
    };
  };
  # Lets weaselwayd raise its priority.
  systemd.services."user@".serviceConfig.LimitNICE = "-11";
  # The sound devices that weaselwayd connects to the viewer.
  services.pipewire.configPackages = [
    (pkgs.writeTextDir "share/pipewire/pipewire.conf.d/10-weaselway-rdp-audio.conf" (
      builtins.readFile "${weaselway}/pipewire/pipewire.conf.d/10-weaselway-rdp-audio.conf"
    ))
  ];

  # The display appears when wulkan-host connects. weaselwayd makes the
  # viewer's input devices through uinput.
  services.udev.extraRules = ''
    KERNEL=="uinput", SUBSYSTEM=="misc", GROUP="input", MODE="0660"
    SUBSYSTEM=="drm", KERNELS=="wulkan.*", MODE="0666"
    SUBSYSTEM=="drm", KERNEL=="card0", KERNELS=="wulkan.*", TAG+="systemd"
    ACTION=="add", SUBSYSTEM=="drm", KERNEL=="card0", KERNELS=="wulkan.*", ENV{SYSTEMD_WANTS}="desktop.service"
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

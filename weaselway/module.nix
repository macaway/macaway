# The weaselway session, from weaselway's nix/module.nix without the parts for
# WSL and d3d12. Needs the overlay from ./overlay.nix.
{
  config,
  lib,
  pkgs,
  weaselway,
  ...
}:
let
  cfg = config.weaselway;
  gnome = config.services.desktopManager.gnome.enable;
  plasma = config.services.desktopManager.plasma6.enable;
  # wulkand names the pool after the Windows VM, which only matters on Windows.
  wslinfo = pkgs.writeShellScriptBin "wslinfo" "echo workvm";
in
{
  options.weaselway = {
    enable = lib.mkEnableOption "the desktop session on wulkan's virtual display";

    user = lib.mkOption {
      type = lib.types.str;
      description = "User whose session starts when the display appears.";
    };

    session = lib.mkOption {
      type = lib.types.enum [
        "gnome"
        "gnome-shell"
        "plasma"
        "kwin"
        "custom"
      ];
      default = "gnome";
      description = ''
        Session that starts with the display, and that `ww-start-session`
        starts when given none.
      '';
    };

    wulkan.poolSize = lib.mkOption {
      type = lib.types.ints.between 1 2048;
      default = 2048;
      description = "Size in MiB of the memory for buffers that the CPU can map.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion =
              lib.elem cfg.session [
                "gnome"
                "gnome-shell"
              ]
              -> gnome;
            message = "weaselway.session = \"${cfg.session}\" needs services.desktopManager.gnome.enable";
          }
          {
            assertion =
              lib.elem cfg.session [
                "plasma"
                "kwin"
              ]
              -> plasma;
            message = "weaselway.session = \"${cfg.session}\" needs services.desktopManager.plasma6.enable";
          }
        ];

        # Not a replacement for pkgs.mesa, which would rebuild every program
        # that links it.
        hardware.graphics = {
          enable = true;
          package = pkgs.weaselway-mesa-wulkan;
        };

        # Mesa on wulkan's device: Venus for Vulkan, and Zink on it for OpenGL.
        # PAM gives these to the session as well. Unlike on WSL, there is no
        # venus_implicit_fencing: with it, a client can draw into an image
        # that the compositor still reads, and windows flicker under load.
        environment.sessionVariables = {
          WEASELWAY_DEFAULT_SESSION = cfg.session;
          VK_DRIVER_FILES = "/run/opengl-driver/share/vulkan/icd.d/virtio_icd.aarch64.json";
          # Mesa's own choice for a virtio_gpu device is virgl.
          MESA_LOADER_DRIVER_OVERRIDE = "zink";
          GALLIUM_DRIVER = "zink";
          ZINK_DEBUG = "flushsync";
          LIBVA_DRIVER_NAME = "none";
        };

        # Waits for the host on vsock port 6432 and then brings up the DRM
        # device. The pool is a file on the virtiofs "wslg", see vm.c.
        systemd.services.wulkand = {
          description = "wulkan's connection to the host";
          wantedBy = [ "multi-user.target" ];
          # Only the flake's kernel can load modules.
          unitConfig.ConditionKernelVersion = ">=7.4";
          path = [ wslinfo ];
          serviceConfig = {
            ExecStartPre = pkgs.writeShellScript "load-wulkan" ''
              [ -e /sys/module/wulkan ] || ${pkgs.kmod}/bin/insmod ${pkgs.weaselway-wulkan}/lib/wulkan.ko
            '';
            ExecStart = "${pkgs.weaselway-wulkan}/bin/wulkand ${toString cfg.wulkan.poolSize}";
            Restart = "always";
            RestartSec = 1;
          };
        };

        # The display appears when wulkan-host connects. Only then, so that
        # `ww-start-session stop` lasts. weaselwayd makes the viewer's input
        # devices through uinput.
        services.udev.extraRules = ''
          KERNEL=="uinput", SUBSYSTEM=="misc", GROUP="input", MODE="0660"
          SUBSYSTEM=="drm", KERNELS=="wulkan.*", MODE="0666"
          SUBSYSTEM=="drm", KERNEL=="card[0-9]", KERNELS=="wulkan.*", TAG+="systemd"
          ACTION=="add", SUBSYSTEM=="drm", KERNEL=="card[0-9]", KERNELS=="wulkan.*", ENV{SYSTEMD_WANTS}="weaselway-autostart.service"
        '';
        systemd.services.weaselway-autostart = {
          description = "Start of the weaselway session";
          after = [ "systemd-user-sessions.service" ];
          serviceConfig = {
            Type = "oneshot";
            User = cfg.user;
            # A login shell, for the user's PATH.
            ExecStart = "${pkgs.runtimeShell} -lc ww-start-session";
          };
        };
        # The session's virtual terminal, which is the active one after boot.
        systemd.services."autovt@tty1".enable = false;

        users.users.${cfg.user}.extraGroups = [ "input" ];

        # Serves the compositor's frames, input and audio to the viewer. Waits
        # for a compositor and outlives it, so it runs with the user manager.
        systemd.user.services.weaselwayd = {
          description = "Weaselway display server for the viewer on the host";
          wantedBy = [ "default.target" ];
          unitConfig = {
            ConditionUser = cfg.user;
            StartLimitIntervalSec = 0;
          };
          serviceConfig = {
            ExecStart = lib.getExe' pkgs.weaselwayd "weaselwayd";
            Restart = "on-failure";
            RestartSec = 2;
          };
        };

        # Lets weaselwayd lower its nice value to -11, and KWin make its main
        # and commit threads realtime.
        systemd.services."user@".serviceConfig = {
          LimitNICE = "-11";
          LimitRTPRIO = 1;
        };

        # The host suspends the machine, not the VM.
        systemd.sleep.settings.Sleep = {
          AllowSuspend = "no";
          AllowHibernation = "no";
          AllowHybridSleep = "no";
          AllowSuspendThenHibernate = "no";
        };

        # PipeWire, with the protocol-simple servers weaselwayd connects to.
        services.pipewire = {
          enable = true;
          pulse.enable = true;
          configPackages = [
            (pkgs.writeTextDir "share/pipewire/pipewire.conf.d/10-weaselway-rdp-audio.conf" (
              builtins.readFile "${weaselway}/pipewire/pipewire.conf.d/10-weaselway-rdp-audio.conf"
            ))
          ];
        };

        environment.systemPackages = [ pkgs.weaselway-scripts ];
      }

      # The host decides when the screen turns off and locks.
      (lib.mkIf gnome {
        programs.dconf.profiles.user.databases = [
          { settings."org/gnome/desktop/session".idle-delay = lib.gvariant.mkUint32 0; }
        ];
      })
      (lib.mkIf plasma {
        environment.etc = {
          "xdg/powerdevilrc".text =
            lib.concatMapStrings
              (profile: ''
                [${profile}][Display]
                DimDisplayWhenIdle=false
                TurnOffDisplayWhenIdle=false

              '')
              [
                "AC"
                "Battery"
                "LowBattery"
              ];
          "xdg/kscreenlockerrc".text = ''
            [Daemon]
            Autolock=false
          '';
        };

        # Mesa ignores the variables above in a program with capabilities.
        security.wrappers.kwin_wayland.enable = lib.mkForce false;
        # The bare KWin shows no pointer without a "default" cursor theme.
        xdg.icons.fallbackCursorThemes = [ "Adwaita" ];
        environment.systemPackages = [ pkgs.adwaita-icon-theme ];
      })
      (lib.mkIf config.programs.hyprland.enable {
        security.wrappers.Hyprland.enable = lib.mkForce false;
      })
    ]
  );
}

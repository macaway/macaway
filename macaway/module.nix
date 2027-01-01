# The desktop session, based on weaselway's nix/module.nix. Needs the overlay
# from ./overlay.nix.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.macaway;
  gnome = config.services.desktopManager.gnome.enable;
  plasma = config.services.desktopManager.plasma6.enable;
in
{
  options.macaway = {
    enable = lib.mkEnableOption "the desktop session on wulkan's virtual display";

    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        User whose session starts when the display appears. Gets created, with
        sudo and without a password.
      '';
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
        Session that starts with the display, and that `mw-start-session`
        starts when given none.
      '';
    };

    forwardSound = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Play the guest's sound on the host. The guest has the audio device
        "Remote Desktop Audio" either way.
      '';
    };

    forwardMicrophone = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Give the guest the host's microphone while a viewer with `/microphone`
        is connected.
      '';
    };

    wulkan.poolSize = lib.mkOption {
      type = lib.types.ints.between 1 4096;
      default = 4096;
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
            message = "macaway.session = \"${cfg.session}\" needs services.desktopManager.gnome.enable";
          }
          {
            assertion =
              lib.elem cfg.session [
                "plasma"
                "kwin"
              ]
              -> plasma;
            message = "macaway.session = \"${cfg.session}\" needs services.desktopManager.plasma6.enable";
          }
        ];

        # Not a replacement for pkgs.mesa, which would rebuild every program
        # that links it.
        hardware.graphics = {
          enable = true;
          package = pkgs.macaway-mesa;
        };

        # Fonts, xdg-open and autostart, which display managers turn on.
        services.graphical-desktop.enable = true;

        # Mesa on wulkan's device: Venus for Vulkan, and Zink on it for OpenGL.
        # PAM gives these to the session as well. Do not set
        # venus_implicit_fencing: with it, a client can draw into an image
        # that the compositor still reads, and windows flicker under load.
        environment.sessionVariables = {
          MACAWAY_DEFAULT_SESSION = cfg.session;
          VK_DRIVER_FILES = "/run/opengl-driver/share/vulkan/icd.d/virtio_icd.aarch64.json";
          # Mesa's own choice for a virtio_gpu device is virgl.
          MESA_LOADER_DRIVER_OVERRIDE = "zink";
          GALLIUM_DRIVER = "zink";
          # GTK 4 draws with Vulkan, not with OpenGL on zink.
          GSK_RENDERER = "vulkan";
          ZINK_DEBUG = "flushsync";
          LIBVA_DRIVER_NAME = "none";
          # Venus reports a failed allocation only with this. Otherwise it
          # aborts the program when the pool is full.
          VN_PERF = "no_async_mem_alloc";
        };

        # Waits for the host on vsock port 6432 and then brings up the DRM
        # device. The pool is a file on the virtiofs "wulkan", see vm.c.
        systemd.services.wulkand = {
          description = "wulkan's connection to the host";
          wantedBy = [ "multi-user.target" ];
          # Only the flake's kernel can load modules.
          unitConfig.ConditionKernelVersion = ">=7.4";
          # A restart takes the display away, and with it the session.
          restartIfChanged = false;
          serviceConfig = {
            ExecStartPre = pkgs.writeShellScript "load-wulkan" ''
              [ -e /sys/module/wulkan ] || ${pkgs.kmod}/bin/insmod ${pkgs.macaway-wulkan}/lib/wulkan.ko
            '';
            ExecStart = "${pkgs.macaway-wulkan}/bin/wulkand ${toString cfg.wulkan.poolSize}";
            Restart = "always";
            RestartSec = 1;
          };
        };

        # The display appears when wulkan-host connects. Only then, so that
        # `mw-start-session stop` lasts. macawayd makes the viewer's input
        # devices through uinput.
        services.udev.extraRules = ''
          KERNEL=="uinput", SUBSYSTEM=="misc", GROUP="input", MODE="0660"
          SUBSYSTEM=="drm", KERNELS=="wulkan.*", MODE="0666"
          SUBSYSTEM=="drm", KERNEL=="card[0-9]", KERNELS=="wulkan.*", TAG+="systemd", ENV{SYSTEMD_ALIAS}="/dev/macaway"
          ACTION=="add", SUBSYSTEM=="drm", KERNEL=="card[0-9]", KERNELS=="wulkan.*", ENV{SYSTEMD_WANTS}="macaway-autostart.service"
        '';
        # Not the session itself: systemd would not start it while the session
        # of the last display is still stopping.
        systemd.services.macaway-autostart = {
          description = "Start of the macaway session";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${config.systemd.package}/bin/systemctl --no-block start macaway-session.service";
          };
        };
        systemd.services.macaway-session = {
          description = "Macaway session";
          after = [
            "systemd-user-sessions.service"
            "dev-macaway.device"
          ];
          # The session ends with its display.
          bindsTo = [ "dev-macaway.device" ];
          unitConfig.StartLimitIntervalSec = 0;
          restartIfChanged = false;
          environment = {
            # systemd's PATH for services would stay in front of the user's.
            PATH = lib.mkForce null;
            XDG_SESSION_TYPE = "wayland";
            XDG_SESSION_CLASS = "user";
            XDG_SEAT = "seat0";
            XDG_VTNR = "1";
          };
          serviceConfig = {
            User = cfg.user;
            PAMName = "login";
            # A login shell, for the user's PATH.
            ExecStart = "${pkgs.runtimeShell} -lc 'exec mw-start-session run'";
            # As a display manager would do after a logout.
            Restart = "always";
            RestartSec = 2;
            TimeoutStopSec = 10;
            TTYPath = "/dev/tty1";
            TTYReset = true;
            TTYVHangup = true;
            StandardInput = "tty";
            StandardOutput = "journal";
            StandardError = "journal";
            UtmpIdentifier = "tty1";
            UtmpMode = "user";
            # As on user@.service, for a bare KWin.
            LimitRTPRIO = 1;
          };
        };
        # For `mw-start-session`.
        security.polkit.enable = true;
        security.polkit.extraConfig = ''
          polkit.addRule(function(action, subject) {
            if (action.id == "org.freedesktop.systemd1.manage-units" &&
                action.lookup("unit") == "macaway-session.service" &&
                subject.user == "${cfg.user}")
              return polkit.Result.YES;
          });
        '';
        # The session's virtual terminal, which is the active one after boot.
        systemd.services."autovt@tty1".enable = false;

        users.users.${cfg.user} = {
          isNormalUser = true;
          uid = lib.mkDefault 1000;
          extraGroups = [
            "input"
            "wheel"
          ];
        };
        security.sudo.wheelNeedsPassword = lib.mkDefault false;

        # Serves the compositor's frames, input and audio to the viewer. Waits
        # for a compositor and outlives it, so it runs with the user manager.
        systemd.user.services.macawayd = {
          description = "Macaway display server for the viewer on the host";
          wantedBy = [ "default.target" ];
          unitConfig = {
            ConditionUser = cfg.user;
            StartLimitIntervalSec = 0;
          };
          serviceConfig = {
            ExecStart = toString (
              [ (lib.getExe' pkgs.macawayd "macawayd") ]
              ++ lib.optional (!cfg.forwardSound) "--no-sound"
              ++ lib.optional (!cfg.forwardMicrophone) "--no-microphone"
            );
            Restart = "on-failure";
            RestartSec = 2;
          };
        };

        # Lets macawayd lower its nice value to -11, and KWin make its main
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

        # PipeWire, with the protocol-simple servers macawayd connects to.
        services.pipewire = {
          enable = true;
          pulse.enable = true;
          configPackages = [
            (pkgs.writeTextDir "share/pipewire/pipewire.conf.d/10-macaway-rdp-audio.conf" (
              builtins.readFile ./10-macaway-rdp-audio.conf
            ))
          ];
        };

        environment.systemPackages = [ pkgs.macaway-scripts ];
      }

      (lib.mkIf gnome {
        # The user exists already, and macawayd replaces the remote desktop.
        services.gnome.gnome-initial-setup.enable = false;
        services.gnome.gnome-remote-desktop.enable = false;
        # The host decides when the screen turns off and locks.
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

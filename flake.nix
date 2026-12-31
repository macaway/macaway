{
  description = "NixOS VM on libkrun: host programs, and the NixOS module for the guest";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  # Sources of wulkan.ko and its daemon wulkand.
  inputs.wulkan = {
    url = "github:weaselway/wulkand";
    flake = false;
  };
  # The Venus renderer of wulkan-host, patched with the virglrenderer patches in patches/.
  inputs.virglrenderer = {
    url = "github:weaselway/virglrenderer";
    flake = false;
  };
  inputs.venus-protocol = {
    url = "git+https://gitlab.freedesktop.org/virgl/venus-protocol.git?ref=refs/tags/v1.1.3";
    flake = false;
  };

  # The viewer for the guest's desktop, patched with freerdp-macos-viewer.patch.
  inputs.freerdp = {
    url = "github:weaselway/freerdp?ref=weaselway/wulkan";
    flake = false;
  };

  outputs =
    {
      self,
      nixpkgs,
      wulkan,
      virglrenderer,
      venus-protocol,
      freerdp,
    }:
    let
      system = "aarch64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      # nixpkgs builds libkrun without virtio-blk and virtio-net.
      libkrun = pkgs.libkrun.override {
        withBlk = true;
        withNet = true;
      };
      # The system that the image contains, which is a flake of its own.
      system-flake = (import ./system/flake.nix).outputs { macaway = self; };
      nixos = system-flake.nixosConfigurations.macaway;

      # A minimal kernel for libkrun with module support, see kernel.config.
      upstream = pkgs.linuxKernel.kernels.linux_7_4;
      kernelConfig = pkgs.stdenv.mkDerivation {
        name = "macaway-kernel.config";
        inherit (upstream) src;
        nativeBuildInputs = [
          pkgs.flex
          pkgs.bison
        ];
        buildPhase = ''
          patchShebangs scripts
          make ARCH=arm64 KCONFIG_ALLCONFIG=${./kernel.config} allnoconfig
          # allnoconfig silently drops options with missing dependencies.
          if grep '^CONFIG_' ${./kernel.config} | grep -vxFf .config; then
            echo "the options above from kernel.config are not in .config"
            exit 1
          fi
        '';
        installPhase = "cp .config $out";
      };
      kernel =
        (pkgs.linuxManualConfig {
          inherit (upstream) version src;
          configfile = kernelConfig;
          kernelPatches = [
            {
              name = "wait-for-console";
              patch = ./patches/kernel-wait-for-console.patch;
            }
          ];
          # Tells nixpkgs to install the build directory for modules, without
          # reading the generated config file during evaluation.
          config.CONFIG_MODULES = "y";
        }).overrideAttrs
          (old: {
            # nixpkgs' install step fails if no kernel option is built as a module.
            postInstall = builtins.replaceStrings [ "xargs -d" ] [ "xargs -r -d" ] old.postInstall;
          });

      # Runs the guest's Vulkan commands on the host, see host/main.c.
      wulkan-host = pkgs: pkgs.stdenv.mkDerivation {
        name = "wulkan-host";
        src = ./host;
        nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.mako ])) ];
        buildInputs = [ pkgs.vulkan-loader ];
        makeFlags = [
          "VIRGLRENDERER=${
            pkgs.applyPatches {
              name = "virglrenderer-patched";
              src = virglrenderer;
              patches = [
                ./patches/virglrenderer-pool.patch
                ./patches/virglrenderer-pipeline-failures.patch
              ];
            }
          }"
          "VENUS_PROTOCOL=${venus-protocol}"
          "WULKAN=${wulkan}"
        ];
        enableParallelBuilding = true;
        doCheck = true;
        installPhase = "install -D build/wulkan-host $out/bin/wulkan-host";
      };

      # vm, vm-usb and vm-shell. `path` has the programs that they start.
      vm-tools =
        pkgs: args:
        pkgs.stdenv.mkDerivation {
          name = "vm-tools";
          src = nixpkgs.lib.fileset.toSource {
            root = ./.;
            fileset = nixpkgs.lib.fileset.unions [
              ./Makefile
              ./vm.c
              ./vm.entitlements
              ./vm-shell
              ./vm-usb.c
            ];
          };
          nativeBuildInputs = [
            pkgs.pkg-config
            pkgs.makeWrapper
          ]
          ++ nixpkgs.lib.optional pkgs.stdenv.hostPlatform.isDarwin pkgs.darwin.sigtool;
          buildInputs = [
            args.libkrun
            pkgs.libusb1
          ];
          env.NIX_LDFLAGS = args.ldflags or "";
          buildFlags = [
            "vm"
            "vm-usb"
          ];
          dontStrip = true; # would remove the entitlements
          installPhase = "install -Dt $out/bin vm vm-usb vm-shell";
          postFixup = ''
            for program in vm vm-shell; do
              wrapProgram $out/bin/$program --prefix PATH : ${nixpkgs.lib.makeBinPath args.path}
            done
          '';
        };

      # macOS host: runs the guest image, which needs Linux (or a Linux builder) to build.
      darwin = nixpkgs.legacyPackages.aarch64-darwin;
      # The guest kernel that libkrun loads. nixpkgs builds it only on Linux, so
      # compile the release's generated C file, which contains the kernel.
      darwin-libkrunfw = darwin.stdenv.mkDerivation {
        pname = "libkrunfw";
        version = "5.5.0";
        src = darwin.fetchurl {
          url = "https://github.com/libkrun/libkrunfw/releases/download/v5.5.0/libkrunfw-prebuilt-aarch64.tgz";
          hash = "sha256-W/rm7+5j298EqPrCpp13LZ+QCvL1TEQptKzf1thrmXk=";
        };
        buildPhase = ''
          $CC -fPIC -shared -DABI_VERSION=5 -install_name $out/lib/libkrunfw.5.dylib \
            -o libkrunfw.5.dylib kernel.c
        '';
        installPhase = "install -D libkrunfw.5.dylib $out/lib/libkrunfw.5.dylib";
      };
      # nixpkgs only has the EFI variant for macOS, which boots through firmware.
      # Build the normal one, as on Linux, from the same source.
      darwin-libkrun = (darwin.libkrun-efi.override { withGpu = false; }).overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./patches/libkrun-macos-dax.patch
          ./patches/libkrun-macos-qos.patch
          ./patches/libkrun-macos-shared-memory.patch
          ./patches/libkrun-parallel-disk-requests.patch
        ];
        makeFlags = [
          "PREFIX=${placeholder "out"}"
          "BLK=1"
          "NET=1"
        ];
        # Without EFI, the Makefile moves libkrun.dylib onto itself and fails.
        postPatch = old.postPatch + ''
          sed -i '/mv target\/release\/libkrun.dylib/d' Makefile
          # imago blocks all other disk requests during an fsync, which only needs the file open.
          substituteInPlace $cargoDepsCopy/source-registry-0/imago-*/src/file.rs --replace-fail \
            'libc::fsync(self.file.write()' 'libc::fsync(self.file.read()'
        '';
        postInstall = "";
      });

      # KosmicKrisp, Mesa's Vulkan driver on Metal, for wulkan-host. From Mesa's
      # main branch, because 26.3 has no geometry shaders, and with them zink
      # offers OpenGL 4.6 instead of 2.1.
      kosmickrisp =
        (darwin.mesa.override {
          galliumDrivers = [ ];
          vulkanLayers = [ ];
          eglPlatforms = [ "macos" ];
        }).overrideAttrs
          (old: {
            version = "27.0.0-devel-2026-12-22";
            src = darwin.fetchFromGitLab {
              domain = "gitlab.freedesktop.org";
              owner = "mesa";
              repo = "mesa";
              rev = "dda9bd997e49480f1cf7bbce4354b5796943f68e";
              hash = "sha256-XyWNJG1Fi78BdCRualb4K1jL+G6W3AuRqV+0sTAbUmQ=";
            };
            patches = [
              ./patches/mesa-kosmickrisp-transform-feedback.patch
              # Includes nixpkgs' patch for the clang-libdir option.
              ./patches/mesa-kosmickrisp-shared-images.patch
              ./patches/mesa-kosmickrisp-texture-import.patch
              ./patches/mesa-kosmickrisp-rgb32-texel-buffers.patch
              ./patches/mesa-kosmickrisp-deep-3d-images.patch
              ./patches/mesa-kosmickrisp-integer-targets.patch
              ./patches/mesa-kosmickrisp-restore-push-descriptors.patch
              ./patches/mesa-kosmickrisp-out-of-memory.patch
              ./patches/mesa-kosmickrisp-wrapping-integers.patch
            ];
            mesonFlags = old.mesonFlags ++ [
              "-Dopengl=false"
              "-Dglx=disabled"
            ];
            postFixup = "";
          });

      darwin-wulkan-host = darwin.symlinkJoin {
        name = "wulkan-host";
        paths = [ (wulkan-host darwin) ];
        nativeBuildInputs = [ darwin.makeWrapper ];
        # zink needs VK_EXT_custom_border_color.
        postBuild = ''
          wrapProgram $out/bin/wulkan-host \
            --set-default VK_DRIVER_FILES ${kosmickrisp}/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json \
            --set-default MESA_KK_EXPERIMENTAL custom_border
        '';
      };
      # libkrun loads libkrunfw by name at run time.
      darwin-ldflags = "-rpath ${darwin-libkrunfw}/lib";

      # SDL can only turn off the system's shortcuts (Command+Tab, Mission Control)
      # with a private function, which this define allows.
      sdl3 = darwin.sdl3.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./patches/sdl3-cocoa-relative-cursor.patch
          ./patches/sdl3-cocoa-fullscreen-notch.patch
        ];
        env = (old.env or { }) // {
          NIX_CFLAGS_COMPILE = "-DSDL_MAC_NO_SANDBOX";
        };
      });

      # The SDL client of FreeRDP, which draws the guest's frames with Metal.
      # Only the features that macawayd in the guest uses.
      sdl-freerdp = darwin.stdenv.mkDerivation {
        name = "sdl-freerdp";
        src = freerdp;
        patches = [ ./patches/freerdp-macos-viewer.patch ];
        nativeBuildInputs = [
          darwin.cmake
          darwin.ninja
          darwin.pkg-config
        ];
        buildInputs = [
          sdl3
          (darwin.sdl3-ttf.override { inherit sdl3; })
          darwin.openssl
          darwin.zlib
          darwin.cjson
          darwin.uriparser
        ];
        cmakeFlags = nixpkgs.lib.mapAttrsToList nixpkgs.lib.cmakeBool {
          BUILD_SHARED_LIBS = false;
          WITH_CLIENT_SDL = true;
          WITH_CLIENT_SDL3 = true;
          WITH_CLIENT_SDL2 = false;
          WITH_SDL_LINK_SHARED = true;
          WITH_CLIENT_MAC = false;
          WITH_X11 = false;
          WITH_SERVER = false;
          WITH_WINPR_TOOLS = false;
          WITH_MANPAGES = false;
          WITH_KRB5 = false;
          WITH_TIMEZONE_ICU = false;
          WITH_FFMPEG = false;
          WITH_SWSCALE = false;
          WITH_OPUS = false;
          WITH_CUPS = false;
          WITH_FUSE = false;
          WITH_WEBVIEW = false;
          WITH_PKCS11 = false;
          WITH_SMARTCARD_PCSC = false;
          WITH_SMARTCARD_EMULATE = false;
          CHANNEL_SMARTCARD = false;
          CHANNEL_URBDRC = false;
          USE_UNWIND = false;
        };
        # Static libraries for other programs, with broken pkg-config files.
        postInstall = "rm -r $out/lib $out/include";
      };
      # Shows the desktop of the VM started in the same directory. macawayd
      # asks for no login, but the client wants the arguments.
      viewer = darwin.writeShellScriptBin "viewer" ''
        exec ${sdl-freerdp}/bin/sdl-freerdp /v:"$PWD/vsock-rdp.sock" /u:dummy /d:dummy /p:dummy /sec:rdp \
          /dynamic-resolution /w:1280 /h:800 /audio-mode:redirect +sdl-allow-screensaver \
          +auto-reconnect /auto-reconnect-max-retries:1000 /timeout:1000 \
          /hotkey-mod:rwin+rshift +sdl-touchpad-gestures /log-level:warn "$@"
      '';

      shell = pkgs.mkShell {
        nativeBuildInputs = [
          pkgs.pkg-config
          pkgs.passt
          pkgs.socat
          pkgs.util-linux
          pkgs.netcat # nc for vm-shell, which macOS has
        ];
        buildInputs = [
          libkrun
          pkgs.libusb1
        ];
      };
    in
    {
      overlays.default = import ./macaway/overlay.nix { inherit wulkan kernel; };
      # Includes the overlay.
      nixosModules.default = nixpkgs.lib.modules.importApply ./nixos.nix { inherit self wulkan; };

      inherit (system-flake) nixosConfigurations;
      packages.${system} = {
        nixos-disk = nixos.config.system.build.disk;
        inherit kernel;
        wulkan-host = wulkan-host pkgs;
        # What a VM needs: copy both files next to each other.
        guest = pkgs.linkFarm "macaway-guest" {
          "nixos.img" = nixos.config.system.build.disk;
          "Image" = "${kernel}/Image";
        };
        # The programs for the host.
        default = pkgs.symlinkJoin {
          name = "macaway";
          paths = [
            (wulkan-host pkgs)
            (vm-tools pkgs {
              inherit libkrun;
              path = [
                pkgs.passt
                pkgs.netcat
                pkgs.openssh
              ];
            })
          ];
        };
      };
      packages.aarch64-darwin = {
        inherit kosmickrisp viewer;
        wulkan-host = darwin-wulkan-host;
        default = darwin.symlinkJoin {
          name = "macaway";
          paths = [
            (darwin.writeScriptBin "macaway" ("#!${darwin.python3}/bin/python3\n" + builtins.readFile ./macaway.py))
            viewer
            darwin-wulkan-host
            (vm-tools darwin {
              libkrun = darwin-libkrun;
              ldflags = darwin-ldflags;
              path = [ darwin.gvproxy ];
            })
          ];
          meta.mainProgram = "macaway";
        };
      };

      devShells.aarch64-darwin.default = darwin.mkShell {
        nativeBuildInputs = [
          darwin.pkg-config
          darwin.gvproxy
          darwin.socat
          darwin-wulkan-host
          viewer
        ];
        buildInputs = [
          darwin-libkrun
          darwin.libusb1
        ];
        NIX_LDFLAGS = darwin-ldflags;
      };

      devShells.${system} = {
        default = shell;
        # Boots our kernel and builds modules for it. The first use builds the kernel.
        kernel = shell.overrideAttrs (old: {
          # The module build warns if pahole is missing.
          nativeBuildInputs = old.nativeBuildInputs ++ [
            pkgs.pahole
            (wulkan-host pkgs)
          ];
          VM_KERNEL = "${kernel}/Image";
          VM_SHARE = "module";
          VM_POOL = "pool";
          # A software Vulkan driver for wulkan-host, see the README.
          LAVAPIPE_ICD = "${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.aarch64.json";
          KDIR = "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build";
        });
      };
    };
}

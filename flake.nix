{
  description = "Small NixOS VM on libkrun";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  # Sources of wulkan.ko and its daemon wulkand.
  inputs.wulkan = {
    url = "github:weaselway/wulkand";
    flake = false;
  };
  # Fixes for the guest's Mesa and mutter.
  inputs.weaselway = {
    url = "github:weaselway/weaselway?ref=weaselway/wulkan";
    flake = false;
  };
  # The Venus renderer of wulkan-host, patched with virglrenderer-pool.patch.
  inputs.virglrenderer = {
    url = "github:weaselway/virglrenderer";
    flake = false;
  };
  inputs.venus-protocol = {
    url = "git+https://gitlab.freedesktop.org/virgl/venus-protocol.git?ref=refs/tags/v1.1.3";
    flake = false;
  };

  outputs =
    {
      self,
      nixpkgs,
      wulkan,
      weaselway,
      virglrenderer,
      venus-protocol,
    }:
    let
      system = "aarch64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      # nixpkgs builds libkrun without virtio-blk and virtio-net.
      libkrun = pkgs.libkrun.override {
        withBlk = true;
        withNet = true;
      };
      nixos = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit self kernel wulkan weaselway; };
        modules = [ ./nixos.nix ];
      };

      # A minimal kernel for libkrun with module support, see kernel.config.
      upstream = pkgs.linuxKernel.kernels.linux_7_4;
      kernelConfig = pkgs.stdenv.mkDerivation {
        name = "workvm-kernel.config";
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
              patch = ./kernel-wait-for-console.patch;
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
              name = "virglrenderer-pool";
              src = virglrenderer;
              patches = [ ./virglrenderer-pool.patch ];
            }
          }"
          "VENUS_PROTOCOL=${venus-protocol}"
          "WULKAN=${wulkan}"
        ];
        enableParallelBuilding = true;
        doCheck = true;
        installPhase = "install -D build/wulkan-host $out/bin/wulkan-host";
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
        patches = (old.patches or [ ]) ++ [ ./libkrun-macos-dax.patch ];
        makeFlags = [
          "PREFIX=${placeholder "out"}"
          "BLK=1"
          "NET=1"
        ];
        # Without EFI, the Makefile moves libkrun.dylib onto itself and fails.
        postPatch = old.postPatch + ''
          sed -i '/mv target\/release\/libkrun.dylib/d' Makefile
        '';
        postInstall = "";
      });

      # KosmicKrisp, Mesa's Vulkan driver on Metal, for wulkan-host. From Mesa's
      # main branch, because 26.3 has no geometry shaders, and with them zink
      # offers OpenGL 3.3 instead of 2.1.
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
              ./mesa-kosmickrisp-transform-feedback.patch
              # Includes nixpkgs' patch for the clang-libdir option.
              ./mesa-kosmickrisp-shared-images.patch
              ./mesa-kosmickrisp-texture-import.patch
            ];
            mesonFlags = old.mesonFlags ++ [
              "-Dopengl=false"
              "-Dglx=disabled"
            ];
            postFixup = "";
          });

      shell = pkgs.mkShell {
        nativeBuildInputs = [
          pkgs.pkg-config
          pkgs.passt
          pkgs.socat
          pkgs.util-linux
        ];
        buildInputs = [ libkrun ];
      };
    in
    {
      nixosConfigurations.workvm = nixos;
      packages.${system} = {
        nixos-disk = nixos.config.system.build.disk;
        inherit kernel;
        wulkan-host = wulkan-host pkgs;
      };
      packages.aarch64-darwin = {
        inherit kosmickrisp;
        wulkan-host = wulkan-host darwin;
      };

      devShells.aarch64-darwin.default = darwin.mkShell {
        nativeBuildInputs = [
          darwin.pkg-config
          darwin.gvproxy
          darwin.socat
          (wulkan-host darwin)
        ];
        buildInputs = [ darwin-libkrun ];
        # libkrun loads libkrunfw by name at run time.
        NIX_LDFLAGS = "-rpath ${darwin-libkrunfw}/lib";
        VK_DRIVER_FILES = "${kosmickrisp}/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json";
        # zink needs VK_EXT_custom_border_color.
        MESA_KK_EXPERIMENTAL = "custom_border";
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

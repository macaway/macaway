{
  description = "Small Alpine or NixOS VM on libkrun";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { nixpkgs, ... }:
    let
      system = "aarch64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      # nixpkgs builds libkrun without virtio-blk and virtio-net.
      libkrun = pkgs.libkrun.override {
        withBlk = true;
        withNet = true;
      };
      nixos = nixpkgs.lib.nixosSystem { modules = [ ./nixos.nix ]; };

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

      shell = pkgs.mkShell {
        nativeBuildInputs = [
          pkgs.pkg-config
          pkgs.passt
          pkgs.e2fsprogs
          pkgs.fakeroot
          pkgs.socat
          pkgs.util-linux
        ];
        buildInputs = [ libkrun ];

        ALPINE_ROOTFS = pkgs.fetchurl {
          url = "https://dl-cdn.alpinelinux.org/alpine/v3.25/releases/aarch64/alpine-minirootfs-3.25.1-aarch64.tar.gz";
          sha256 = "ec3045bc27d4fdb0a6f4405f7f8a71058477832225c03f853f062e949d442964";
        };
      };
    in
    {
      nixosConfigurations.workvm = nixos;
      packages.${system} = {
        nixos-disk = nixos.config.system.build.disk;
        inherit kernel;
      };

      devShells.${system} = {
        default = shell;
        # Boots our kernel and builds modules for it. The first use builds the kernel.
        kernel = shell.overrideAttrs (old: {
          # The module build warns if pahole is missing.
          nativeBuildInputs = old.nativeBuildInputs ++ [ pkgs.pahole ];
          VM_KERNEL = "${kernel}/Image";
          VM_SHARE = "module";
          KDIR = "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build";
        });
      };
    };
}

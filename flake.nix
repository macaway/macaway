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
    in
    {
      nixosConfigurations.workvm = nixos;
      packages.${system}.nixos-disk = nixos.config.system.build.disk;

      devShells.${system}.default = pkgs.mkShell {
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
    };
}

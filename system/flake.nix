# The system in the VM. On its disk, this directory is /etc/nixos. The flake in
# the parent directory calls these outputs with itself as `macaway` to build the
# disk, and adds a flake.lock with the same version of itself (nixos.nix).
{
  description = "The NixOS system in the macaway VM";

  inputs.macaway.url = "github:macaway/macaway";

  outputs =
    { macaway, ... }:
    {
      nixosConfigurations.macaway = macaway.inputs.nixpkgs.lib.nixosSystem {
        modules = [
          macaway.nixosModules.default
          ./configuration.nix
        ];
      };
    };
}

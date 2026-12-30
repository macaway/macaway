# The system in the VM. On its disk, this directory is /etc/nixos, with a copy
# of the macaway flake in /etc/nixos/macaway. The flake in the parent directory
# calls these outputs with itself as `macaway` to build the disk.
{
  description = "The NixOS system in the macaway VM";

  inputs.macaway.url = "path:./macaway";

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

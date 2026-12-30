# The system in the VM. On its disk, this directory is /etc/nixos, with a copy
# of the workvm flake in /etc/nixos/workvm. The flake in the parent directory
# calls these outputs with itself as `workvm` to build the disk.
{
  description = "The NixOS system in the workvm VM";

  inputs.workvm.url = "path:./workvm";

  outputs =
    { workvm, ... }:
    {
      nixosConfigurations.workvm = workvm.inputs.nixpkgs.lib.nixosSystem {
        modules = [
          workvm.nixosModules.default
          ./configuration.nix
        ];
      };
    };
}

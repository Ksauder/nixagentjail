{
  description = "NixOS in MicroVMs";

  nixConfig = {
    extra-substituters = [ "https://microvm.cachix.org" ];
    extra-trusted-public-keys = [ "microvm.cachix.org-1:oXnBc6hRE3eX5rSYdRyMYXnfzcCxC7yKPTbZXALsqys=" ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, microvm }:
    let
      mkVm = import ./lib/mk-vm.nix { inherit nixpkgs microvm; };
      example = mkVm { hostSystem = "aarch64-darwin"; };
    in {
      lib = { inherit mkVm; };

      homeManagerModules.default = import ./modules/home-manager.nix { inherit mkVm; };

      packages.aarch64-darwin.default = example.package;
      nixosConfigurations.agentvm = example.nixos;
    };
}

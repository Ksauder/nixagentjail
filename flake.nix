{
  description = "Run AI coding agents in disposable NixOS MicroVMs on macOS and Linux";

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
      jailModule = import ./modules/jail.nix { inherit nixpkgs microvm; };

      # evaluates one jail; read `.package`, `.nixos` or `.runner` from the result
      mkJail = settings:
        (nixpkgs.lib.evalModules { modules = [ jailModule settings ]; }).config;

      presets.claude = import ./presets/claude.nix;

      systems = [ "aarch64-darwin" "aarch64-linux" "x86_64-linux" ];
      runclaude = system: mkJail {
        imports = [ presets.claude ];
        name = "runclaude";
        hostSystem = system;
      };
    in {
      lib = { inherit mkJail presets jailModule; };

      homeManagerModules.default = import ./modules/home-manager.nix { inherit jailModule; };

      packages = nixpkgs.lib.genAttrs systems (system:
        let jail = runclaude system;
        in { runclaude = jail.package; default = jail.package; });

      # the guest, for inspection: nix eval .#nixosConfigurations.runclaude-<system>.config...
      nixosConfigurations = nixpkgs.lib.listToAttrs (map (system: {
        name = "runclaude-${system}";
        value = (runclaude system).nixos;
      }) systems);
    };
}

{ mkVm }:
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.nixagentjail;

  vmType = lib.types.submodule ({ name, ... }: {
    imports = [ ../lib/options.nix ];
    config = {
      name = lib.mkDefault name;
      hostSystem = lib.mkDefault pkgs.stdenv.hostPlatform.system;
    };
  });
in
{
  options.programs.nixagentjail.vms = lib.mkOption {
    type = lib.types.attrsOf vmType;
    default = { };
    description = "MicroVMs to install as wrapper commands, keyed by command name.";
  };

  config.home.packages = lib.mapAttrsToList (_: vm: (mkVm vm).package) cfg.vms;
}

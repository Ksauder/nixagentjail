{ config, lib, ... }:
let
  inherit (lib) mkOption types;
in
{
  options = {
    name = mkOption {
      type = types.str;
      default = "agentvm";
      description = "VM hostname and name of the wrapper command.";
    };

    hostSystem = mkOption {
      type = types.str;
      example = "aarch64-darwin";
      description = "System the hypervisor runs on.";
    };

    guestSystem = mkOption {
      type = types.str;
      default = builtins.replaceStrings [ "darwin" ] [ "linux" ] config.hostSystem;
      defaultText = "hostSystem with darwin replaced by linux";
      description = "System of the NixOS guest. Must match the host CPU architecture.";
    };

    hypervisor = mkOption {
      type = types.str;
      default = "vfkit";
      description = "microvm.nix hypervisor backend.";
    };

    vcpu = mkOption {
      type = types.ints.positive;
      default = 2;
      description = "Number of virtual CPUs.";
    };

    mem = mkOption {
      type = types.ints.positive;
      default = 1024;
      description = "Memory in MiB.";
    };

    varSize = mkOption {
      type = types.ints.positive;
      default = 256;
      description = "Size in MiB of the persistent /var volume.";
    };

    shares = mkOption {
      type = types.listOf types.attrs;
      default = [ ];
      example = [ { tag = "work"; source = "/Users/me/work"; mountPoint = "/work"; } ];
      description = "Extra virtiofs shares, in microvm.shares format (proto defaults to virtiofs).";
    };

    stateDir = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Directory for var.img and the control socket. Defaults to $XDG_STATE_HOME/microvm/<name> at runtime.";
    };

    modules = mkOption {
      type = types.listOf types.deferredModule;
      default = [ ];
      description = "Extra NixOS modules for the guest.";
    };
  };
}

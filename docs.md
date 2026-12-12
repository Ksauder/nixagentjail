# nixagentjail

Run a NixOS guest in a [microvm.nix](https://github.com/microvm-nix/microvm.nix) MicroVM, launched from a single wrapper command on the host. On Apple Silicon the default hypervisor is `vfkit`.

## Layout

| File | Purpose |
| --- | --- |
| `flake.nix` | Exposes `lib.mkVm`, a Home Manager module, and an example VM. |
| `lib/options.nix` | The settings schema accepted by `mkVm` (and by each Home Manager VM entry). |
| `lib/mk-vm.nix` | Turns settings into a NixOS guest, the microvm runner, and a wrapper command. |
| `modules/home-manager.nix` | Home Manager module that installs one wrapper command per configured VM. |

## Prerequisites

- Nix with flakes enabled.
- The guest is `aarch64-linux`, so a Darwin host needs a Linux builder to build it (e.g. nix-darwin's `nix.linux-builder`, or a remote builder).
  - One way to do it with a self configured build machine: https://abhinavsarkar.net/notes/2026-microvm-nix/
- Optional: accept the flake's `nixConfig` so the `microvm.cachix.org` binary cache is used.

## Quick start: the example VM

The flake ships a VM named `agentvm` with default settings for `aarch64-darwin`.

```sh
nix build .#            # builds ./result/bin/agentvm
./result/bin/agentvm    # boots the VM (same as `agentvm run`)
```

Log in on the console as `root` with an empty password. From another terminal, shut it down with:

```sh
./result/bin/agentvm stop
```

Or run it directly without keeping a `result` link:

```sh
nix run .#
```

The guest NixOS configuration is also exposed as `nixosConfigurations.agentvm` for inspection, e.g.
`nix eval .#nixosConfigurations.agentvm.config.networking.hostName`.

## The wrapper command

`mkVm` produces a shell command named after the VM (`name`):

| Invocation | Action |
| --- | --- |
| `<name>` or `<name> run` | Boot the VM in the foreground. |
| `<name> stop` | Shut the VM down via its control socket. |

Before starting, the wrapper `cd`s into the VM's state directory, which holds:

- `var.img` — a persistent disk mounted at `/var` in the guest (created on first boot, `varSize` MiB).
- `control.socket` — used by `stop`.

The state directory is `stateDir` if set, otherwise `${XDG_STATE_HOME:-$HOME/.local/state}/microvm/<name>`. Delete `var.img` to reset the guest's persistent state.

The host's `/nix/store` is shared read-only into the guest over virtiofs, so the guest closure isn't copied into a disk image.

## Settings

All options are defined in `lib/options.nix`:

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `name` | string | `"agentvm"` | Guest hostname and wrapper command name. |
| `hostSystem` | string | *(required for `mkVm`)* | System the hypervisor runs on, e.g. `"aarch64-darwin"`. |
| `guestSystem` | string | `hostSystem` with `darwin` → `linux` | Guest system. Must match the host CPU architecture. |
| `hypervisor` | string | `"vfkit"` | microvm.nix hypervisor backend. |
| `vcpu` | positive int | `2` | Virtual CPUs. |
| `mem` | positive int | `1024` | Memory in MiB. |
| `varSize` | positive int | `256` | Size of the persistent `/var` volume in MiB. |
| `shares` | list of attrs | `[ ]` | Extra virtiofs shares in `microvm.shares` format; `proto` defaults to `"virtiofs"`. |
| `stateDir` | null or string | `null` | Where `var.img` and `control.socket` live. |
| `modules` | list of NixOS modules | `[ ]` | Extra NixOS modules for the guest. |

## Using `mkVm` from another flake

```nix
{
  inputs.nixagentjail.url = "github:<owner>/nixagentjail";

  outputs = { nixagentjail, ... }:
    let
      vm = nixagentjail.lib.mkVm {
        name = "devbox";
        hostSystem = "aarch64-darwin";
        vcpu = 4;
        mem = 4096;
        varSize = 2048;
        shares = [
          { tag = "work"; source = "/Users/me/work"; mountPoint = "/work"; }
        ];
        modules = [
          ({ pkgs, ... }: {
            environment.systemPackages = [ pkgs.git pkgs.ripgrep ];
          })
        ];
      };
    in {
      packages.aarch64-darwin.devbox = vm.package;
      nixosConfigurations.devbox = vm.nixos;
    };
}
```

`mkVm` returns an attrset:

- `package` — the wrapper command (`bin/<name>`).
- `runner` — the raw microvm.nix runner (`microvm-run`, `microvm-shutdown`, …).
- `nixos` — the guest's evaluated NixOS system.

## Using the Home Manager module

The module installs a wrapper command for every entry in `programs.nixagentjail.vms`. Each entry accepts the same settings as `mkVm`, except:

- `name` defaults to the attribute name.
- `hostSystem` defaults to the Home Manager `pkgs` system.

```nix
{
  inputs.nixagentjail.url = "github:<owner>/nixagentjail";

  # in your Home Manager configuration:
  imports = [ inputs.nixagentjail.homeManagerModules.default ];

  programs.nixagentjail.vms = {
    agentvm = { };
    devbox = {
      mem = 4096;
      shares = [ { tag = "work"; source = "/Users/me/work"; mountPoint = "/work"; } ];
      modules = [ ({ pkgs, ... }: { environment.systemPackages = [ pkgs.git ]; }) ];
    };
  };
}
```

After switching, `agentvm` and `devbox` are on your `PATH`; run `devbox` to boot and `devbox stop` to shut down.

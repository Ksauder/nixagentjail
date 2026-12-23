# nixagentjail

Run an AI coding agent (Claude Code by default) inside a disposable NixOS [microvm.nix](https://github.com/microvm-nix/microvm.nix) MicroVM, on an Apple Silicon Mac or a Linux machine. From a project directory, `runclaude` boots a VM that sees only that directory, runs the agent in it over SSH, and shuts the VM down when the agent exits.

The agent can read and write the project and anything you explicitly share in. The rest of your home directory, Keychain, SSH keys and host processes stay out of its reach. It has NAT network access to the internet (on Linux, also to services on the host's loopback, through qemu's user networking).

## Layout

| File | Purpose |
| --- | --- |
| `flake.nix` | Exposes `lib.mkJail`, `lib.presets`, `lib.jailModule`, a Home Manager module, and the `runclaude` package for `aarch64-darwin`, `aarch64-linux` and `x86_64-linux`. |
| `modules/jail.nix` | The jail module: its settings, and the launcher package built from them. |
| `modules/guest.nix` | The guest NixOS configuration shared by every jail (shares, networking, sshd, the `agent` user). |
| `modules/home-manager.nix` | Installs one launcher per entry in `programs.nixagentjail.jails`. |
| `presets/claude.nix` | Jail settings for Claude Code (`lib.presets.claude`). |

## Prerequisites

- Nix with flakes enabled.
- **macOS:** Apple Silicon. Jails run under `vfkit` with vmnet networking. You need a Linux builder for the `aarch64-linux` guest, e.g. nix-darwin's `nix.linux-builder` or a remote builder. One setup is described at https://abhinavsarkar.net/notes/2026-microvm-nix/.
- **Linux:** `aarch64` or `x86_64`, with read-write access to `/dev/kvm` (usually membership in the `kvm` group). Jails run under qemu with user-mode networking and unprivileged virtiofsd, so they need no root, bridges or daemons. The guest has the host's architecture.
- Optional: accept the flake's `nixConfig` to use the `microvm.cachix.org` binary cache.

## Quick start

```sh
nix build github:<owner>/nixagentjail#runclaude
cd ~/some/project
/path/to/result/bin/runclaude            # or `runclaude` once installed via Home Manager
```

Arguments go to the agent: `runclaude --resume` runs `claude --resume`.

**Authentication.** Host credentials aren't shared into the guest (on macOS they live in the Keychain anyway). Either:

- run `/login` in the first session. The credentials are saved in the guest's persistent `/var/lib/agent` and reused on later runs.
- or run `claude setup-token` on the host and export `CLAUDE_CODE_OAUTH_TOKEN` (or `ANTHROPIC_API_KEY`) before running `runclaude`.
- or put that token in the jail's secrets file, `~/.config/nixagentjail/runclaude.secrets` (see [Environment and secrets](#environment-and-secrets)):

  ```sh
  mkdir -p ~/.config/nixagentjail
  install -m 600 /dev/null ~/.config/nixagentjail/runclaude.secrets
  echo 'CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-...' >>~/.config/nixagentjail/runclaude.secrets
  ```

## What a launcher does

Each jail installs two commands, `<name>` and `<name>-shell`.

`<name>`:

1. Links the current directory to `<state>/workspace`. The guest mounts it at `/work`.
2. Generates an SSH key in `<state>/keys` on first use and shares its public half into the guest.
3. On Linux, starts one unprivileged `virtiofsd` per share (logging to `<state>/virtiofsd.log`), since qemu reaches virtiofs shares through it. vfkit serves shares itself.
4. Boots the VM in the background, logging the hypervisor to `<state>/vm.log`. The guest console goes to `<state>/console.log` on macOS and to `vm.log` on Linux.
5. Waits for SSH. On macOS it finds the guest's IP from its DHCP lease in `/var/db/dhcpd_leases` (matched by `mac`). On Linux it connects to `127.0.0.1:<sshPort>`, which qemu forwards to the guest.
6. Runs `cd /work && exec <command> <args...>` as user `agent` over `ssh -t`, so you get a real terminal with resize support. Variables in `passEnv` are forwarded if they're set on the host. The jail's `env` and [secrets file](#environment-and-secrets) are set too.
7. When the command exits, shuts the VM down (killing it if it hasn't stopped after 10 seconds) and stops the virtiofsd processes.

Only one session per jail can run at a time, because they all use the same disk images. `<name>` refuses to start while the VM is running. It tracks the hypervisor's PID in `<state>/vm.pid`.

`<name>-shell` opens a login shell as `agent` in `/work`. With arguments it runs them instead, e.g. `runclaude-shell systemctl status`.

- If a session is already running, it attaches to that VM. The VM keeps running when the shell exits, and `/work` is the directory that session mounted.
- Otherwise it boots the VM against the current directory itself, and stops it when the shell exits.

### State

`<state>` is `stateDir` if set, otherwise `${XDG_STATE_HOME:-$HOME/.local/state}/nixagentjail/<name>`. It holds:

- `var.img`: the guest's persistent `/var` (`varSize` MiB). The agent's home `/var/lib/agent`, with its logins, history and caches, lives here. Delete it to reset the jail.
- `nix-store.img`: the writable store overlay, if the preset adds one (the Claude preset does).
- `keys/`, `hostkeys/`, `workspace`, `vm.pid`, `control.socket`, the virtiofs sockets (Linux), and the logs.

### Environment and secrets

Sessions get variables from two places, applied in this order:

1. `env`, set in the jail's Nix config. It's built into the guest, so the values are in the world-readable Nix store and in your config's repo. Use it for settings, never secrets.

   ```nix
   env.CLAUDE_CODE_DISABLE_TELEMETRY = "1";
   ```

2. The secrets file, `secretsFile`, by default `${XDG_CONFIG_HOME:-$HOME/.config}/nixagentjail/<name>.secrets`. It's read on every launch, so its values never enter the Nix store, and changing it needs no rebuild. A missing file is skipped. Its variables override `env`.

   ```sh
   # comments and blank lines are ignored
   CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-...
   export GITHUB_TOKEN="ghp_..."
   ```

The secrets file format:

- One `KEY=value` per line. An optional `export ` prefix and one pair of matching quotes around the value are stripped. Nothing else is interpreted: the file is read as data, not sourced, so `$`, backticks and `\` are kept as written.
- A line that isn't `KEY=value` stops the launcher with its line number.
- A variable that's already exported in your shell overrides the file, e.g. `CLAUDE_CODE_OAUTH_TOKEN=other runclaude`.
- The values travel over SSH as `NIXAGENTJAIL_SECRET_<KEY>`, since sshd only accepts variable names fixed when the guest is built. Before running the command, the session renames them with `nixagentjail-env`, which also sets `env`, so the values never appear in a command line.

Keep the secrets file private (`chmod 600`). Anything in it can be read by the agent in the guest.

### What's in the guest

- The host's `/nix/store`, shared read-only over virtiofs. Building the launcher pulls in the guest closure, so nothing is copied into a disk image.
- `/work` (the project) and any extra `shares`, writable unless a share sets `readOnly = true`.
- NAT networking, key-only `sshd`, and terminfo for all terminals. On Linux, sshd is only reachable through the forwarded port on the host's loopback.
- A user `agent` with the UID set by `uid`. On macOS, files it writes in `/work` belong to you on the host when `uid` matches your host UID. On Linux, virtiofsd runs unprivileged as you, so whatever it creates on the host is yours. Keep `uid` equal to your host UID so permission checks in the guest match the host.

## Settings

Defined in `modules/jail.nix`:

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `name` | string | *(required; attribute name in Home Manager)* | Launcher name, guest hostname and state directory name. |
| `command` | string | *(required; the preset sets it)* | Guest shell command run in `/work`. The launcher's arguments are appended. |
| `hostSystem` | `"aarch64-darwin"`, `"aarch64-linux"` or `"x86_64-linux"` | *(required; HM `pkgs` system in Home Manager)* | System the launcher runs on. Picks the hypervisor: vfkit on macOS, qemu on Linux. |
| `guestSystem` | string | `hostSystem` with `darwin` → `linux` | Guest system. |
| `vcpu` | positive int | `2` | Virtual CPUs. |
| `mem` | positive int | `3072` | Memory in MiB. |
| `varSize` | positive int | `2048` | Size of the persistent `/var` volume in MiB. |
| `passEnv` | list of strings | `[ ]` | Host environment variables forwarded into sessions. |
| `env` | attrs of strings | `{ }` | Variables set in every session. Stored in the Nix store, so not for secrets. See [Environment and secrets](#environment-and-secrets). |
| `secretsFile` | null or string | `null` | Host file of `KEY=value` lines set in sessions, read on each launch. Defaults to `$XDG_CONFIG_HOME/nixagentjail/<name>.secrets`. Overrides `env`. |
| `uid` | positive int | `501` on macOS, `1000` on Linux | UID of the guest `agent` user. Set it to your host UID (`id -u`) so `/work` is writable. |
| `shares` | list of attrs | `[ ]` | Extra host directories to share in, in `microvm.shares` format. `proto` defaults to `"virtiofs"`. |
| `guestModules` | list of NixOS modules | `[ ]` | Extra NixOS configuration for the guest, e.g. tools for the agent. |
| `stateDir` | null or string | `null` | Overrides the state directory. |
| `mac` | string | derived from `name` | Guest NIC MAC address. On macOS it's used to find the DHCP lease, so it must be unique per jail. |
| `sshPort` | port | 20000–29999, derived from `name` | Linux only: loopback port forwarded to the guest's sshd. Must be free and unique per jail. |

The evaluated jail also has these read-only outputs:

- `package`: the launchers.
- `nixos`: the guest's evaluated NixOS system.
- `runner`: the unmodified microvm.nix runner.

## The Claude preset

`presets/claude.nix` sets (the scalars with `mkDefault`, so you can override them):

- `command = "claude"`, `mem = 4096`, `varSize = 4096`.
- `passEnv = [ "CLAUDE_CODE_OAUTH_TOKEN" "ANTHROPIC_API_KEY" ]`.
- Installs `claude-code` and `git`, allows the unfree `claude-code` package, and sets `DISABLE_AUTOUPDATER=1`. The guest store is read-only, so you update Claude by updating `nixpkgs` and rebuilding.
- Adds a writable overlay over the read-only store (`microvm.writableStoreOverlay`), backed by an 8 GiB `<state>/nix-store.img`, and enables flakes. The agent can run `nix build` in the guest without access to the host's nix-daemon.
- Makes zsh the `agent` user's login shell (used by `<name>-shell`). An empty `~/.zshrc` keeps zsh's first-run wizard from appearing.

Caveats:

- Every project appears as `/work` in the guest, so Claude stores the per-project history for all of them under that one path.
- On macOS, if your host UID isn't 501, set `uid`. On Linux, set it if yours isn't 1000.

## Home Manager

```nix
{
  inputs.nixagentjail.url = "github:<owner>/nixagentjail";

  # in your Home Manager configuration:
  imports = [ inputs.nixagentjail.homeManagerModules.default ];

  programs.nixagentjail.jails.runclaude = {
    imports = [ inputs.nixagentjail.lib.presets.claude ];
    mem = 8192;
    guestModules = [ ({ pkgs, ... }: {
      environment.systemPackages = [ pkgs.nodejs pkgs.python3 ];
    }) ];
  };
}
```

After switching, `runclaude` and `runclaude-shell` are on your `PATH`. Each entry is a full module, so it can use `imports`. `name` defaults to the attribute name, and `hostSystem` to the Home Manager `pkgs` system.

A jail for a different agent sets `command` itself instead of importing the Claude preset:

```nix
programs.nixagentjail.jails.runcodex = {
  command = "codex";
  # OPENAI_API_KEY=... goes in ~/.config/nixagentjail/runcodex.secrets
  guestModules = [ ({ pkgs, ... }: { environment.systemPackages = [ pkgs.codex pkgs.git ]; }) ];
};
```

## Without Home Manager

`lib.mkJail` evaluates one jail from its settings:

```nix
{
  inputs.nixagentjail.url = "github:<owner>/nixagentjail";

  outputs = { nixagentjail, ... }:
    let
      jail = nixagentjail.lib.mkJail {
        imports = [ nixagentjail.lib.presets.claude ];
        name = "runclaude";
        hostSystem = "x86_64-linux";
      };
    in {
      packages.x86_64-linux.runclaude = jail.package;
      nixosConfigurations.runclaude = jail.nixos;
    };
}
```

`lib.jailModule` is the module behind `mkJail`, for embedding jails in another module system.

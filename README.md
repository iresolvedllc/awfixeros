# awfixeros

Single-flake NixOS configuration ("the monolith") for one x86_64-linux laptop: OS modules, Home Manager setup, vendored package builds, encrypted secrets, and Grok plugins all live in this repository.

## Rebuild

```sh
git -C ~/awfixeros pull
sudo nixos-rebuild switch --flake ~/awfixeros#laptop
```

`.#nixos` is an alias of the same config kept for older muscle memory. The machine's hostname is `nixos`.

## Update pins

```sh
scripts/update-pins.py
```

The script finds every `packages/<name>/default.nix` and every `flake.nix`. It moves GitHub release, npm, redirect, `latest.json`, and apt-index pins to the newest matching release, refreshes hashes, then builds those packages and each NixOS configuration. Adding a package or a flake input does not require editing the script.

An apt pin is a comment `# update: apt <Packages URL>` above `version`. The index stanza is `Package: 1password` unless the comment adds a second word (`# update: apt <url> <package>`). A `~` in the Debian version is written as `-` so it matches the upstream tarball name. `packages/1password` tracks the Linux beta channel this way, including the bundled `1password-mcp`.

A pin stays where it is when a comment above it says `# update: skip`, when a flake URL contains a 40-character commit, or when the input tracks a branch. Branch inputs such as `nixpkgs` move with the `nfu` alias, or with `scripts/update-pins.py --inputs`. `mangowm` is marked skip for this script because the compositor in use is the local patch in `packages/mango`; `nfu` still moves that lock. A `# update: skip` in the first 20 lines of a `flake.nix` freezes that whole flake, so the mangowm skip sits below that window.

`scripts/update-pins.py --check` prints the plan and does not write or build.

A package whose upstream is not a GitHub/npm/apt source can ship an executable `update.py` next to its `default.nix`; the update script discovers and runs it. Discord Canary uses this for updates.discord.com: its pin lives in `packages/discord-canary/sources.json`, and `packages/discord-canary/update.py --check` reports whether a newer canary exists without writing. OpenCode Desktop uses it for opencode.ai's desktop update API: `packages/opencode-desktop/update.py` reads the linux-x64-appimage target's version, URL, and SHA-256 into `sources.json` the same way.

## Repository layout

| Path | Contents |
| --- | --- |
| [`flake.nix`](flake.nix) | Flake entry point: inputs, exported packages, dev shell, `nixosConfigurations.laptop` |
| [`hosts/laptop/`](hosts/laptop/) | Machine-specific config: hardware, memory/zram/swap, kernel, thermal |
| [`modules/`](modules/) | NixOS modules, imported via `modules/default.nix` |
| [`home-manager/`](home-manager/) | Per-user Home Manager modules for user `awfixer` |
| [`packages/`](packages/) | Vendored derivations built via `callPackage`. The Mango compositor in `packages/mango` is a local patch and is not bumped with upstream |
| [`secrets/secrets.yaml`](secrets/secrets.yaml) | sops-nix encrypted secrets |
| [`ai/`](ai/) | Grok plugin bundles, symlinked into `~/.grok/plugins/<name>` by Home Manager |
| [`docs/superpowers/`](docs/superpowers/) | Design docs, plans, and findings (mostly helium-devtools work) |

## Flake inputs

- **nixpkgs** — `nixos-unstable`, with `allowUnfree`
- **home-manager**, **sops-nix** — follow nixpkgs
- **nix-flatpak** — `v0.8.0` (Cohesion on Flathub, Orion GTK beta on its own remote)
- **mangowm** — NixOS and Home Manager modules. The running compositor is the local fork in `packages/mango`, not this input's package. `nfu` moves this lock; `update-pins.py` leaves it alone because of `# update: skip`
- **hermes-agent** — [Hermes Agent](https://github.com/NousResearch/hermes-agent) flake, pinned to `v1.0.7` (tag input; `update-pins.py` bumps it). Builds the CLI (`hermes-cli`) and Electron desktop (`hermes-desktop`), combined as `hermes-agent`

## System modules (`modules/`)

`environment.nix` is boot, locale, network, and daily packages. `programming.nix` is language toolchains. `hacking.nix` is scanners and packet tools. `privacy.nix` installs Tor Browser, Mullvad Browser, tor, torsocks, and Mullvad VPN with their daemons left off. `security.nix` is host hardening: AppArmor, auditd, USBGuard, fwupd, sudo, and kernel sysctls. The firewall drops inbound traffic and opens no ports. Those package modules are imported, so the tools stay on the system.

Also imported: Mango, Flatpak, firewall, systemd tweaks, 1Password, Chromium, Nix LD, users, services, and sops-nix secrets.

## Home Manager (`home-manager/`)

User-level apps and settings: Mango, Ghostty, Helium, Cursor, Kraken Desktop, Gloomberb, Hermes Agent (CLI + desktop), Spotifast, Penguin Mail, Wispr Flow, git/ssh, zsh, direnv, Bun, keyring, screenshots, plus XDG mime defaults (Helium for web links, OnlyOffice for MS Office formats).

## Exported packages

Build any of these without switching the whole system:

```sh
nix build .#kraken-desktop
```

| Output | What it is |
| --- | --- |
| `helium-browser` | Helium browser |
| `helium-devtools` | Python MCP server for debugging Helium (`packages/helium-devtools`, pytest suite included) |
| `gloomberb` | [Gloomberb](https://github.com/gloom-sh/gloomberb) binary wrapper |
| `hermes-agent` | Hermes Agent CLI/TUI and Electron desktop app (`hermes` + `hermes-desktop`) |
| `hermes-cli`, `hermes-desktop` | Granular upstream Hermes Agent CLI and desktop outputs |
| `discord-canary` | Vanilla Discord Canary (latest Linux x64 build from updates.discord.com) |
| `discord-phoenix` | Discord Phoenix, the Rust client (latest stable Linux x64 build) |
| `kraken-desktop` | Kraken Desktop |
| `spotifast` | Spotifast native Spotify client |
| `penguin-mail` | Penguin Mail (GTK4 / WebKitGTK) |
| `wispr-flow` | Wispr Flow voice dictation (AppImage, patched for NixOS) |
| `opencode-desktop` | OpenCode desktop (latest Linux x64 AppImage from opencode.ai) |
| `omnidiff` | Content-aware diff, used as `git diff` |
| `onepassword-beta` | 1Password Linux beta, including `1password-mcp` |
| `playwright-test`, `playwright-browsers`, `playwright-driver`, `prisma`, `prisma-engines` | System Playwright/Prisma binaries reused outside the OS config |

### Dev shell

```sh
nix develop ~/awfixeros
```

Provides Node.js, Playwright, Prisma engines, and PHP with Composer, and exports `PLAYWRIGHT_BROWSERS_PATH` / `PRISMA_SCHEMA_ENGINE_BINARY` so project-local npm/Bun installs use the system binaries instead of downloading their own.

## Secrets

Secrets are managed with [sops-nix](https://github.com/Mic92/sops-nix) using an age key:

- `~/.config/sops/age/keys.txt` — used by the `sops` CLI when editing
- `sops.age.keyFile` in `modules/sops.nix` — used by NixOS activation to decrypt

Edit with `sops secrets/secrets.yaml`. The age private key should be backed up in 1Password.

## Desktop

Mango is the Wayland session (`modules/mango.nix`, SDDM greeter). The compositor package is the local fork in `packages/mango`.

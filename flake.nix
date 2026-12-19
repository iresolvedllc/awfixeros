{
  description = "NixOS configuration with Mango";

  # Branch inputs move with `nfu`. Tag inputs such as nix-flatpak move with
  # scripts/update-pins.py. The mangowm marker stays on that input alone.
  # The same marker in the first 20 lines would freeze this whole flake.
  #
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-flatpak.url = "github:gmodena/nix-flatpak/?ref=v0.8.0";
    # Mango Wayland compositor (dwl-based). Provides nixosModules.mango and
    # hmModules.mango — https://mangowm.github.io/docs/installation#nixos
    # update: skip
    # The running compositor is the local patch in packages/mango.
    mangowm = {
      url = "github:mangowm/mango";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Latest nightly. Toolchain is modules/rust.nix; cargo config is
    # home-manager/rust.nix. Branch input: `nfu` advances the pin.
    # Nightly does not move on its own.
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Hermes Agent upstream flake: builds the CLI + Python runtime (default)
    # and the Electron desktop app (desktop). Pin a stable tag so
    # scripts/update-pins.py bumps it. Keep upstream's locked nixpkgs: v1.0.7
    # applies a patchelf 0.19.2 patch in nix/pm-packages.nix, and our nixpkgs
    # ships patchelf 0.15.2 where that patch does not apply.
    hermes-agent = {
      url = "github:NousResearch/hermes-agent/v1.0.7";
      inputs.home-manager.follows = "home-manager";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
      sops-nix,
      nix-flatpak,
      mangowm,
      rust-overlay,
      hermes-agent,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };

      # Located via mcp-nixos (unstable):
      #   playwright / playwright-driver / playwright-test
      #   prisma → prisma_7, prisma-engines → prisma-engines_7
      playwrightBrowsers = pkgs.playwright-driver.browsers;
      prismaEngines = pkgs.prisma-engines;

      # libinput 1.33.0 has a touchpad tap-state regression that aborts
      # libinput_dispatch() (SIGABRT) on former palms that hover — see
      # docs/superpowers/findings/2026-12-17-mango-sigabrt-after-gen377.md.
      # Fixed upstream in 1.33.1 (f3260513); once nixpkgs ships >= 1.33.1
      # this override becomes a no-op.
      libinputFixed =
        if pkgs.lib.versionAtLeast pkgs.libinput.version "1.33.1" then
          pkgs.libinput
        else
          pkgs.libinput.overrideAttrs (old: {
            version = "1.33.1";
            src = pkgs.fetchFromGitLab {
              domain = "gitlab.freedesktop.org";
              owner = "libinput";
              repo = "libinput";
              tag = "1.33.1";
              hash = "sha256-LwAxnx+/nnWavsEXnmYxHkxHukm/wvupmS5enK2ShaA=";
            };
          });
      # Rebuild only mango's dependency chain against fixed libinput. Avoid a
      # global nixpkgs overlay here: that would rebuild unrelated consumers
      # (weston, hyprland, xf86-input-libinput) for a compositor-local fix.
      wlrootsFixed = pkgs.wlroots_0_20.override { libinput = libinputFixed; };
      scenefxFixed = pkgs.scenefx.override { wlroots_0_20 = wlrootsFixed; };

      # Local mango fork (packages/mango) — adds the built-in floating bar.
      # Built with the same cached nixpkgs deps as pkgs.mango (wlroots_0_20,
      # scenefx 0.5) so only mango itself compiles; systemd enables the bar's
      # SNI tray (meson `tray` is auto, needs libsystemd pkg-config).
      mangoLatest = pkgs.callPackage ./packages/mango/nix {
        systemd = pkgs.systemd;
        libinput = libinputFixed;
        wlroots_0_20 = wlrootsFixed;
        scenefx = scenefxFixed;
      };
      # Locally-built Prisma 8 engines (see ~/.local/prisma). Prefer these over
      # nixpkgs prisma-engines_7 so the CLI does not fetch linux-nixos binaries.
      localPrismaHome = "/home/awfixer/.local/prisma";
      localSchemaEngine = "${localPrismaHome}/bin/schema-engine";
      localPrismaFmt = "${localPrismaHome}/bin/prisma-fmt";

      # Shared env so project-local npm/bun playwright & prisma use system bins.
      playwrightPrismaHook = ''
        export PLAYWRIGHT_BROWSERS_PATH="${playwrightBrowsers}"
        export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
        export PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=true
        export PRISMA_HOME="${localPrismaHome}"
        if [ -x "${localSchemaEngine}" ]; then
          export PRISMA_SCHEMA_ENGINE_BINARY="${localSchemaEngine}"
        else
          export PRISMA_SCHEMA_ENGINE_BINARY="${prismaEngines}/bin/schema-engine"
        fi
        if [ -x "${localPrismaFmt}" ]; then
          export PRISMA_FMT_BINARY="${localPrismaFmt}"
        fi
        export PRISMA_ENGINES_CHECKSUM_IGNORE_MISSING=1
        export PATH="${localPrismaHome}/bin:$HOME/.local/bin:$PATH"
      '';

      nixosConfigurations =
        let
          # Host lives under ./hosts/laptop (hardware + zram/swap are pure).
          laptop = nixpkgs.lib.nixosSystem {
            system = "x86_64-linux";
            specialArgs = {
              inherit nix-flatpak mangoLatest rust-overlay;
              hermesAgent = hermes-agent;
            };
            modules = [
              ./hosts/laptop
              home-manager.nixosModules.home-manager
              sops-nix.nixosModules.sops
              nix-flatpak.nixosModules.nix-flatpak
              mangowm.nixosModules.mango
              ./modules
              (
                { ... }:
                {
                  home-manager = {
                    useGlobalPkgs = true;
                    useUserPackages = true;
                    backupFileExtension = "backup";
                    # Flake inputs needed inside home-manager modules
                    extraSpecialArgs = { inherit mangowm mangoLatest; };
                    users.awfixer = import ./home-manager;
                  };
                }
              )
            ];
          };
        in
        {
          inherit laptop;
          # Back-compat for `.#nixos` / older aliases
          nixos = laptop;
        };
    in
    {
      packages = {
        ${system} = {
          helium-browser = pkgs.callPackage ./packages/helium { };
          helium-devtools = pkgs.callPackage ./packages/helium-devtools { };
          gloomberb = pkgs.callPackage ./packages/gloomberb { };
          grok-build-desktop = pkgs.callPackage ./packages/grok-build-desktop { };
          grok-bot = pkgs.callPackage ./packages/grok-bot { };
          opencode-desktop = pkgs.callPackage ./packages/opencode-desktop { };
          discord-canary = pkgs.callPackage ./packages/discord-canary { };
          discord-phoenix = pkgs.callPackage ./packages/discord-phoenix { };
          kraken-desktop = pkgs.callPackage ./packages/kraken { };
          spotifast = pkgs.callPackage ./packages/spotifast { };
          penguin-mail = pkgs.callPackage ./packages/penguin-mail { };
          wispr-flow = pkgs.callPackage ./packages/wispr-flow { };
          omnidiff = pkgs.callPackage ./packages/omnidiff { };
          # Hermes Agent: local aggregate package exposes both the `hermes`
          # CLI and the `hermes-desktop` Electron app. The granular upstream
          # outputs are exported too.
          hermes-agent = pkgs.callPackage ./packages/hermes-agent {
            hermesFlake = hermes-agent;
          };
          hermes-cli = hermes-agent.packages.${system}.default;
          hermes-desktop = hermes-agent.packages.${system}.desktop;
          onepassword-beta = pkgs.callPackage ./packages/1password {
            _1password-gui = pkgs._1password-gui;
          };

          # Playwright / Prisma system binaries (for reuse outside the OS config)
          playwright-test = pkgs.playwright-test;
          playwright-browsers = playwrightBrowsers;
          playwright-driver = pkgs.playwright-driver;
          prisma = pkgs.prisma;
          prisma-engines = prismaEngines;
        };
      };

      inherit nixosConfigurations;

      # `nix develop ~/awfixeros` — sources hooks so system engines/browsers win
      devShells.${system}.default = pkgs.mkShell {
        name = "playwright-prisma";
        packages = with pkgs; [
          nodejs_latest
          playwright-test
          prisma
          prisma-engines
          # PHP + Composer for PHP projects (nix develop provides the runtime)
          php
          phpPackages.composer
        ];
        # prisma-engines setup-hook exports PRISMA_SCHEMA_ENGINE_BINARY in pure
        # nix builds; shellHook covers interactive + npm-local CLI usage.
        shellHook = playwrightPrismaHook + ''
          echo "playwright browsers → $PLAYWRIGHT_BROWSERS_PATH"
          echo "prisma schema-engine → $PRISMA_SCHEMA_ENGINE_BINARY"
          echo "prisma fmt → ''${PRISMA_FMT_BINARY:-unset}"
        '';
      };
    };
}

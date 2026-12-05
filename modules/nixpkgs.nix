{ config, lib, pkgs, ... }:

{
  nixpkgs.overlays = [
    (final: prev: {
      helium-browser = final.callPackage ../packages/helium { };
      helium-devtools = final.callPackage ../packages/helium-devtools { };
      gloomberb = final.callPackage ../packages/gloomberb { };
      grok-build-desktop = final.callPackage ../packages/grok-build-desktop { };
      grok-bot = final.callPackage ../packages/grok-bot { };
      kraken-desktop = final.callPackage ../packages/kraken { };
      macbook-thermal = final.callPackage ../packages/macbook-thermal { };
      spotifast = final.callPackage ../packages/spotifast { };
      penguin-mail = final.callPackage ../packages/penguin-mail { };
      omnidiff = final.callPackage ../packages/omnidiff { };
      # Beta desktop app + bundled 1password-mcp. prev, not final, or this
      # overlay recurses through the replacement below.
      onepassword-beta = final.callPackage ../packages/1password {
        _1password-gui = prev._1password-gui;
      };
      _1password-gui = final.onepassword-beta;
    })
  ];

  # 8 GiB machine: never parallel-build (multiple rustc/llvm jobs → instant OOM).
  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    max-jobs = 1;
    cores = 2;
    # Leave free space / breathing room for the session during store GC pressure.
    min-free = 512 * 1024 * 1024; # 512 MiB
    max-free = 3 * 1024 * 1024 * 1024; # 3 GiB target after GC
  };

  nixpkgs.config.allowUnfree = true;
}

{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    mbx = {
      url = "github:jdx/mr-boxington";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      flake-parts,
      nixpkgs,
      mbx,
      rust-overlay,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      # The two home-manager modules: porthole-daemon for the macOS side,
      # porthole-remote for NixOS remotes. `self` is passed so each module
      # can default its package to this flake's build.
      flake.homeModules = {
        porthole-daemon = import ./nix/home-darwin.nix self;
        porthole-remote = import ./nix/home-remote.nix self;
      };

      perSystem =
        { system, ... }:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ (import rust-overlay) ];
          };
          mbxPackage = mbx.packages.${system}.mbx;

          rust = pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml;

          # Build with the devshell's toolchain so what we ship is what
          # we test.
          rustPlatform = pkgs.makeRustPlatform {
            cargo = rust;
            rustc = rust;
          };

          # daemon = true  → the full build (macOS local host).
          # daemon = false → remote client only: the `daemon` cargo
          # feature is disabled and tokio is never compiled.
          mkPorthole =
            {
              daemon ? true,
            }:
            rustPlatform.buildRustPackage {
              pname = "porthole";
              version = "0.0.0";
              src = ./.;
              # Deps are vendored from the lockfile's own checksums
              # (importCargoLock); no cargoHash dance while every dep
              # comes from crates.io.
              cargoLock.lockFile = ./Cargo.lock;
              buildNoDefaultFeatures = !daemon;
              # Tests are the smoke rigs in scripts/, not cargo test.
              doCheck = false;
              # buildRustPackage overrides the release profile with env
              # (notably panic=unwind); pin ours back.
              CARGO_PROFILE_RELEASE_OPT_LEVEL = "z";
              CARGO_PROFILE_RELEASE_LTO = "fat";
              CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "1";
              CARGO_PROFILE_RELEASE_PANIC = "abort";
              CARGO_PROFILE_RELEASE_STRIP = "true";
              postInstall = ''
                # stdenv's strip phase doesn't fire for us; do it.
                strip $out/bin/porthole
                ln -s $out/bin/porthole $out/bin/ph
                # The herdr plugin manifest. `herdr plugin link
                # <this dir>` reads herdr-plugin.toml from it.
                mkdir -p $out/share/porthole
                cp ${./herdr-plugin.toml} $out/share/porthole/herdr-plugin.toml
              ''
              + pkgs.lib.optionalString (!daemon) ''
                # Busybox-style argv[0] dispatch makes these shims:
                # `open` for macOS-style callers and $BROWSER, `pbcopy`
                # and `pbpaste` for the clipboard bridge (both
                # directions), `lemonade` so Neovim's clipboard probe
                # — executable('lemonade') is the only one with no
                # display-server gate — finds the bridge with zero
                # editor configuration.
                ln -s $out/bin/porthole $out/bin/open
                ln -s $out/bin/porthole $out/bin/pbcopy
                ln -s $out/bin/porthole $out/bin/pbpaste
                ln -s $out/bin/porthole $out/bin/lemonade
              '';
              meta.mainProgram = "porthole";
            };
        in
        {
          formatter = pkgs.nixfmt-tree;

          packages = {
            default = mkPorthole { };
            porthole = mkPorthole { };
            porthole-remote = mkPorthole { daemon = false; };
          };

          devShells.default = pkgs.mkShell {
            packages = with pkgs; [
              rust
              # Test tooling: drive daemon sockets directly (nc -U).
              # Declared here because the system netcat variant is a lottery.
              netcat
              # smoke-e2e runs a user-mode sshd.
              openssh
              # `porthole status`/`tunnel kill` list mux forwards via
              # lsof on the ssh master's pid.
              lsof
              # Task runner + GitHub Actions hygiene tooling. CI runs
              # both of these in the security workflow.
              just
              pinact
              zizmor
              mbxPackage
            ];

            shellHook = ''
              export PATH="${mbxPackage}/libexec/mbx:$PATH"
            '';
          };
        };
    };
}

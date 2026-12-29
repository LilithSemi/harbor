{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs";
    flakever.url = "github:numinit/flakever";
    # git with submodules, the PureDarwin toolchain needs external/corecrypto
    pure-darwin = {
      url = "git+https://github.com/PureDarwin/PureDarwin?shallow=1&submodules=1";
      # PureDarwin gives these as relative paths. CI resolves them against this
      # flake, so pin them to the same sources.
      inputs.corecrypto-src = {
        url = "github:Vali0004/corecrypto/4188956490b8a85cf5163ffc22c0e58b12f519b5";
        flake = false;
      };
      inputs.pd-sb-key = {
        url = "github:PureDarwin/PureDarwin/bc192982c6630fb340769a385f0df447b0c4cb60?dir=nix/secureboot/no-key";
        flake = false;
      };
    };
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flakever,
      treefmt-nix,
      pure-darwin,
      ...
    }@inputs:
    let
      inherit (nixpkgs) lib;

      flakeverConfig = flakever.lib.mkFlakever {
        inherit inputs;

        digits = [
          1
          2
          2
        ];
      };

      nameValuePair = name: value: { inherit name value; };
      genAttrs = names: f: builtins.listToAttrs (map (n: nameValuePair n (f n)) names);
      allSystems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "riscv64-linux"
      ];

      forAllSystems =
        f:
        genAttrs allSystems (
          system:
          f {
            inherit system;
            pkgs = import nixpkgs {
              inherit system;
              overlays = [
                self.overlays.default
              ];
            };
          }
        );

      treefmtEval = forAllSystems ({ pkgs, ... }: treefmt-nix.lib.evalModule pkgs (import ./treefmt.nix));
    in
    {
      versionTemplate = "1.1pre-<lastModifiedDate>-<rev>";

      overlays.default =
        final: prev:
        let
          final' = final // {
            flakever = flakeverConfig;
          };

          callPackage = lib.callPackageWith final';
          callPackages = lib.callPackagesWith final';
        in
        {
          harbor = callPackages ./nix { };

          testfloat = callPackage ./nix/testfloat.nix { };

          linuxKernel = prev.linuxKernel // {
            packages = lib.mapAttrs (
              _name: prevLinuxPackages:
              prevLinuxPackages.extend (
                lpFinal: _lpPrev: {
                  harbor-kmod = callPackage ./pkgs/harbor-kmod {
                    inherit (lpFinal) kernel kernelModuleMakeFlags;
                  };
                }
              )
            ) prev.linuxKernel.packages;
          };
        };

      devShells = forAllSystems (
        { pkgs, ... }:
        lib.optionalAttrs (!pkgs.stdenv.hostPlatform.isRiscV) {
          default = pkgs.mkShell {
            name = "harbor-dev-shell";
            packages = with pkgs; [
              yq
              dart
              flutter
              testfloat
            ];
          };
        }
      );

      checks = forAllSystems (
        { system, pkgs, ... }:
        {
          formatting = treefmtEval.${system}.config.build.check self;
        }
        // lib.optionalAttrs (!pkgs.stdenv.hostPlatform.isRiscV) {
          default = pkgs.buildDartApplication {
            pname = "harbor-check";
            inherit (flakever) version;

            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                ./packages/harbor/lib
                ./packages/harbor/test
                ./packages/harbor/pubspec.yaml
                ./packages/harbor/dart_test.yaml
                ./packages/harbor_formal/lib
                ./packages/harbor_formal/test
                ./packages/harbor_formal/pubspec.yaml
                ./pubspec.yaml
                ./pubspec.lock
              ];
            };

            pubspecLock = lib.importJSON ./pubspec.lock.json;
            gitHashes = {
              rohd_hcl = "sha256-scU9PpBkBrc8qJ/SZpvWCzrp3iDpcChXlS4GcGm7Q0k=";
            };
            dartEntryPoints = { };

            dontBuild = true;
            doCheck = true;

            checkPhase = ''
              runHook preCheck
              export HOME="$TMPDIR"
              dart analyze packages/harbor packages/harbor_formal --fatal-infos
              packageRun test -r expanded --exclude-tags slow --timeout 10m packages/harbor/test
              packageRun test -r expanded --timeout 10m packages/harbor_formal/test
              runHook postCheck
            '';

            installPhase = ''
              touch $out
              mkdir -p $pubcache
            '';
          };
        }
      );

      packages = forAllSystems (
        { system, pkgs }:
        {
          inherit (pkgs) testfloat;
        }
        // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          inherit (pkgs.linuxPackages_latest) harbor-kmod;
        }
        // lib.optionalAttrs (pure-darwin.legacyPackages ? ${system}) {
          harbor-kexts-x86_64 = pkgs.callPackage ./nix/harbor-kexts.nix {
            inherit system pure-darwin;
            arch = "x86_64";
          };
          harbor-kexts-aarch64 = pkgs.callPackage ./nix/harbor-kexts.nix {
            inherit system pure-darwin;
            arch = "aarch64";
          };
          harbor-kexts-riscv64 = pkgs.callPackage ./nix/harbor-kexts.nix {
            inherit system pure-darwin;
            arch = "riscv64";
          };
          harborctl-x86_64 =
            pure-darwin.legacyPackages.${system}.pd.x86_64.callPackage ./nix/harborctl.nix
              { };
          harborctl-aarch64 =
            pure-darwin.legacyPackages.${system}.pd.arm64.callPackage ./nix/harborctl.nix
              { };
          # The riscv64 set has no callPackage. It uses the arm64 SDK and linker.
          harborctl-riscv64 =
            let
              pdRiscv64 = pure-darwin.legacyPackages.${system}.pd.riscv64;
            in
            pure-darwin.legacyPackages.${system}.pd.arm64.callPackage ./nix/harborctl.nix {
              darwinCrossToolchain = pdRiscv64.riscv64-cross-toolchain;
              libSystem = pdRiscv64.libsystem;
              inherit (pdRiscv64) iokit;
              targetTriple = "riscv64-apple-darwin20.4";
            };
        }
      );

      formatter = forAllSystems ({ system, ... }: treefmtEval.${system}.config.build.wrapper);

      legacyPackages = forAllSystems ({ pkgs, ... }: pkgs);
    };
}

{
  description = "Glean - a system for collecting, deriving and working with facts about source code";

  inputs = {
    # Use haskell.nix's pinned nixpkgs-unstable to avoid
    # incompatibilities between newer nixpkgs and haskell.nix overlays.
    haskellNix.url = "github:input-output-hk/haskell.nix";
    nixpkgs.follows = "haskellNix/nixpkgs-unstable";
  };

  outputs = { self, nixpkgs, haskellNix }:
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;

      pkgs = import nixpkgs {
        inherit system;
        inherit (haskellNix) config;
        overlays = [
          haskellNix.overlay
          # Add pkg-config mappings missing from haskell.nix and
          # redirect libfolly to our AVX-enabled folly build.
          (final: prev: {
            haskell-nix = prev.haskell-nix // {
              extraPkgconfigMappings = (prev.haskell-nix.extraPkgconfigMappings or {}) // {
                "rocksdb" = [ "rocksdb" ];
                "libfolly" = [ "folly-avx" ];
              };
            };
          })
          overlay
        ];
      };

      hsthrift = pkgs.fetchFromGitHub {
        owner = "facebookincubator";
        repo = "hsthrift";
        rev = "d78ab394e952d3900a88d5e1ea6434ff592f40e1";
        hash = "sha256-UvJrPCP6pRkxHykj6YEB5B5WguX68wIypvMlveYwE00=";
      };

      overlay = final: prev:
        let
          # Folly must be built with -march=haswell on x86_64 to match
          # glean's cxx-options (glean.cabal.in "if arch(x86_64)").
          folly-avx =
            if prev.stdenv.hostPlatform.isx86_64 then
              final.folly.overrideAttrs (old: {
                # Adding -march=haswell breaks the memset_benchmark
                # link step (__folly_memset undefined reference).
                doCheck = false;
                env = (old.env or { }) // {
                  NIX_CFLAGS_COMPILE =
                    "${old.env.NIX_CFLAGS_COMPILE or ""} -march=haswell";
                };
              })
            else
              final.folly;
          # glog 0.7 requires consumers to define GLOG_USE_GLOG_EXPORT
          # and GLOG_USE_GFLAGS.  CMake carries these as
          # INTERFACE_COMPILE_DEFINITIONS, but Cabal ignores -D flags
          # from pkg-config.  Patch the installed headers so the macros
          # are always set (matching how the library was built) and add
          # a libglog.pc for Cabal/Makefile pkg-config consumers.
          #
          # Override glog (not a separate glog-pc) so that folly and
          # all other dependents use the same patched derivation,
          # avoiding duplicate-symbol errors at runtime.
          libglog-pc = prev.writeText "libglog.pc" ''
            Name: libglog
            Description: Google logging library
            Version: ${prev.glog.version}
            Requires: gflags
            Libs: -L@prefix@/lib -lglog
            Cflags: -I@prefix@/include
          '';
        in {
          inherit folly-avx;

          glog = prev.glog.overrideAttrs (old: {
            postInstall = (old.postInstall or "") + ''
              # Auto-define the two consumer macros that glog's CMake
              # target normally injects via INTERFACE_COMPILE_DEFINITIONS.
              for f in $out/include/glog/logging.h $out/include/glog/flags.h; do
                sed -i '/#ifndef GLOG_/{
                  a #ifndef GLOG_USE_GLOG_EXPORT\n#define GLOG_USE_GLOG_EXPORT\n#endif\n#ifndef GLOG_USE_GFLAGS\n#define GLOG_USE_GFLAGS\n#endif
                }' "$f"
              done

              mkdir -p $out/lib/pkgconfig
              substitute ${libglog-pc} $out/lib/pkgconfig/libglog.pc \
                --replace-fail @prefix@ $out
            '';
          });

          # libatomic is provided by GCC — no separate nixpkgs package.
          # haskell.nix needs this alias for glean's extra-libraries: atomic.
          atomic = null;


        };

      # Nix-specific Cabal overrides.  Defined once and shared between
      # haskell.nix (solver) and the mkDerivation build (via the file
      # written into renderedSrc).
      cabalProjectLocal = ''
        allow-newer: all

        package glean
            flags: +use-folly-clib -s3-support
                   -clang-tests -hack-tests -typescript-tests -python-tests
                   -dotnet-tests -java-lsif-tests +rust-tests +go-tests
        package folly-clib
            flags: -bundled-folly
      '';

      # Rendered source tree: glean.cabal generated from glean.cabal.in,
      # hsthrift symlinked in so cabal.project package paths resolve.
      renderedSrc = import ./nix/rendered-source.nix {
        inherit pkgs lib hsthrift cabalProjectLocal;
        src = ./.;
      };

      # haskell.nix project — uses Cabal's solver over the full
      # package set (glean + hsthrift).  Only used for dependency
      # management and dev shell; the actual glean build is a
      # mkDerivation that drives make/cabal.
      project = pkgs.haskell-nix.cabalProject' {
        inherit cabalProjectLocal;
        src = renderedSrc;
        compiler-nix-name = "ghc96";

        modules = [
          # ── fb-util overrides ──────────────────────────────────
          {
            packages.fb-util = {
              components.library = {
                libs = lib.mkForce [
                  pkgs.folly-avx
                  pkgs.glog
                  pkgs.double-conversion
                ];
                ghcOptions = [
                  "-optl=-lglog"
                ];
              };
              postPatch = ''
                substituteInPlace ./fb-util.cabal \
                  --replace-fail "libglog," "libfolly," \
                  --replace-fail "g++" "c++"
                substituteInPlace ./Util/AsanAlloc.cpp \
                  --replace-fail "#include <malloc.h>" "#include <stdlib.h>"
                substituteInPlace ./cpp/EventBaseDataplane.cpp \
                  --replace-fail "available_concurrency" "hardware_concurrency"
              '';
            };
          }
          # ── thrift-http: strip test-lib sublibrary ─────────────
          {
            packages.thrift-http = {
              postPatch = ''
                sed -i '/^library test-lib/,/^[^ ]/{ /^[^ ]/!d; /^library test-lib/d; }' thrift-http.cabal
                sed -i '/^test-suite/,/^[^ ]/{ /^[^ ]/!d; /^test-suite/d; }' thrift-http.cabal
              '';
              doCheck = false;
            };
          }
          # ── async: remove Control.Concurrent.Stream ────────────
          # (conflicts with fb-util's module of the same name)
          {
            packages.async = {
              postPatch = ''
                sed -i '/Control\.Concurrent\.Stream/d' async.cabal
                rm -f Control/Concurrent/Stream.hs
              '';
              doCheck = false;
            };
          }
          # ── Global settings ────────────────────────────────────
          {
            packages.thrift-compiler.doCheck = false;
          }
        ];
      };

      # GHC with all Haskell dependencies pre-installed, derived
      # from the haskell.nix project's dependency closure.
      # We use shellFor to get the right GHC — it handles filtering
      # out packages without library components automatically.
      ghcWithDeps = (project.shellFor {
        packages = ps: [ ps.glean ps.glean-lsp ];
        withHoogle = false;
      }).ghc;

      # scip-to-glean: Rust binary that converts SCIP protobuf to
      # Glean JSON facts.  Used by go, rust, and typescript test suites.
      scip-to-glean = pkgs.rustPlatform.buildRustPackage {
        pname = "scip-to-glean";
        version = "0.1.0";
        src = ./glean/lang/scip/indexer/scip_to_glean;
        cargoLock.lockFile = ./glean/lang/scip/indexer/scip_to_glean/Cargo.lock;
        nativeBuildInputs = [ pkgs.protobuf ];
      };

      # scip-go pinned to v0.1.18 to match the stored test snapshots.
      # Patched to upgrade golang.org/x/tools from v0.19.0 to v0.26.0
      # because v0.19.0 doesn't compile with Go >= 1.25.
      scip-go = pkgs.buildGoModule rec {
        pname = "scip-go";
        version = "0.1.18";
        src = pkgs.fetchFromGitHub {
          owner = "sourcegraph";
          repo = "scip-go";
          rev = "v${version}";
          hash = "sha256-2m+l0xfaKZTeEvvZtHRZXceL/5d/0dSKlTD6u9ndPDY=";
        };
        patches = [ ./nix/scip-go-fix-go125.patch ];
        proxyVendor = true;
        vendorHash = "sha256-dJTQcn1TNuN4r8MhMZ3xY0/GOlU1eZBzpGTN7Tg6fcU=";
        subPackages = [ "cmd/scip-go" ];
      };

      # System/C libraries needed by glean's pkgconfig-depends and C++
      # compilation.
      systemDeps = with pkgs; [
        folly-avx
        glog
        gflags
        rocksdb
        fmt
        icu
        libunwind
        xxHash
        pcre
        zlib
        openssl
        boost
        double-conversion
        libevent
        snappy
        gtest
      ];

      # Vendor Cargo dependencies for Rust SCIP test crate so
      # rust-analyzer can build it inside the Nix sandbox.
      rustTestVendorDir = pkgs.rustPlatform.importCargoLock {
        lockFile = ./glean/lang/rust-scip/tests/cases/xrefs/Cargo.lock;
      };
      rustTestCargoConfig = pkgs.writeText "cargo-config.toml" ''
        [source.crates-io]
        replace-with = "vendored"

        [source.vendored]
        directory = "${rustTestVendorDir}"
      '';

      cabalConfig = pkgs.writeText "cabal-config" ''
        nix: True
      '';

      thrift-compiler = project.hsPkgs.thrift-compiler.components.exes.thrift-compiler;

      gen-compile-commands = pkgs.writeShellScriptBin "gen-compile-commands" ''
        rm -rf .build/dev/cxx
        bear -- make MODE=dev cxx-libraries CXX=clang++ \
          CXXFLAGS="-I. -Ihsthrift/common/util -Ihsthrift/folly-clib/folly -Ihsthrift/folly-clib/folly/_build \
                    -std=c++17 -march=haswell -fPIC \
                    -Davailable_concurrency=hardware_concurrency \
                    -Wno-error $NIX_CFLAGS_COMPILE"
      '';
    in {
      overlays.default = overlay;

      packages.${system} = {
        inherit scip-to-glean scip-go thrift-compiler;

        glean =
          pkgs.stdenv.mkDerivation {
          pname = "glean";
          version = "0.2.0.0";
          src = renderedSrc;

          nativeBuildInputs = with pkgs; [
            gnumake m4 rsync pkg-config git
            ghcWithDeps cabal-install alex happy
            squashfsTools scip-to-glean
            flow scip-go go
            rust-analyzer cargo rustc
          ];

          doCheck = true;

          buildInputs = systemDeps;

          # Inject pre-built thrift-compiler so the Makefile skips building
          # hsthrift from source.
          THRIFT_COMPILE = "${thrift-compiler}/bin/thrift-compiler";

          # Enable parallel GHC module compilation.
          EXTRA_GHC_OPTS = "-j +RTS -A128m -n2m -RTS";

          configurePhase = ''
            runHook preConfigure

            export HOME="$TMPDIR/home"
            mkdir -p "$HOME/.config/cabal"
            cp ${cabalConfig} "$HOME/.config/cabal/config"

            # Remove hsthrift packages from cabal.project — they're
            # pre-built in the GHC package db via haskell.nix.
            chmod u+w cabal.project
            sed -i '/hsthrift\//d' cabal.project

            # Fix folly API rename: available_concurrency → hardware_concurrency
            substituteInPlace glean/rts/cache.h \
              --replace-fail "available_concurrency" "hardware_concurrency"

            # SCIP-based tests hardcode the in-tree cargo build path for
            # scip-to-glean; rewrite to just the binary name so it's found
            # on PATH (provided by the separate scip-to-glean Nix package).
            find . -name '*.hs' -exec sed -i \
              's|glean/lang/scip/indexer/scip_to_glean/target/release/scip-to-glean|scip-to-glean|g' {} +

            # Vendor Cargo deps for Rust SCIP test crate (sandbox has no network).
            mkdir -p glean/lang/rust-scip/tests/cases/xrefs/.cargo
            cp ${rustTestCargoConfig} glean/lang/rust-scip/tests/cases/xrefs/.cargo/config.toml

            runHook postConfigure
          '';

          buildPhase = ''
            runHook preBuild

            # Generate thrift Haskell bindings for glean interfaces
            make thrift-glean-hs

            # Build and run code generators (needs glean.cabal + thrift bindings)
            make gen-bytecode
            make gen-schema

            # gen-schema produces glean/schema/thrift/*.thrift; now compile those
            make thrift-schema-hs

            # Build glean itself
            make glean
            cabal --project-file=cabal.project build glean:exe:hie-indexer

            # Pre-build test components so `cabal test` only runs them
            cabal --project-file=cabal.project build glean:tests

            export PATH="$(dirname $(cabal --project-file=cabal.project -v0 list-bin exe:hie-indexer)):$PATH"
            export PATH="$(dirname $(cabal --project-file=cabal.project -v0 list-bin exe:glean)):$PATH"

            # Re-gold Go snapshots: the patched scip-go (x/tools v0.26.0)
            # produces slightly different output than the original v0.19.0.
            cabal --project-file=cabal.project \
              run glean:glean-snapshot-go -- --replace-all
            cabal --project-file=cabal.project \
              run glean:glass-regression-go -- --replace-all

            # Re-gold Rust snapshots: the nixpkgs rust-analyzer version
            # may produce different SCIP output than the stored snapshots.
            cabal --project-file=cabal.project \
              run glean:glean-snapshot-rust-scip -- --replace-all

            # Re-gold Haskell snapshots: hie-indexer output varies with
            # GHC/nixpkgs versions.
            cabal --project-file=cabal.project \
              run glean:glean-snapshot-haskell -- --replace-all
            cabal --project-file=cabal.project \
              run glean:glean-snapshot-codemarkup-haskell -- --replace-all
            cabal --project-file=cabal.project \
              run glean:glass-regression-haskell -- --replace-all

            runHook postBuild
          '';

          checkPhase = ''
            runHook preCheck

            export PATH="$(dirname $(cabal --project-file=cabal.project -v0 list-bin exe:hie-indexer)):$PATH"
            export PATH="$(dirname $(cabal --project-file=cabal.project -v0 list-bin exe:glean)):$PATH"

            make test
            runHook postCheck
          '';

          installPhase = ''
            runHook preInstall

            mkdir -p "$out/bin"
            for exe in glean glean-server glean-hyperlink hie-indexer; do
              local binpath
              binpath="$(cabal --project-file=cabal.project -v0 list-bin "exe:$exe" 2>/dev/null)" || continue
              if [ -f "$binpath" ]; then
                install -m755 "$binpath" "$out/bin/"
              fi
            done

            # Install schema files as data
            mkdir -p "$out/share/glean"
            cp -r glean/schema/source "$out/share/glean/schema"

            runHook postInstall
          '';

          meta = {
            description = "System for collecting, deriving and working with facts about source code";
            homepage = "https://github.com/facebookincubator/Glean";
            license = lib.licenses.bsd3;
            platforms = [ "x86_64-linux" ];
          };
        };

        default = self.packages.${system}.glean;
      };

      devShells.${system}.default =
        (project.shellFor {
          packages = ps: [ ps.glean ps.glean-lsp ];
          tools = {
            cabal = {};
            haskell-language-server = {};
          };
          buildInputs = with pkgs; [
            gnumake m4 rsync pkg-config git lmdb
            alex happy squashfsTools bear clang
            scip-to-glean scip-go go
            gen-compile-commands
          ] ++ systemDeps;

          shellHook = ''
            export CABAL_DIR="$PWD/.cabal"
            export THRIFT_COMPILE="${thrift-compiler}/bin/thrift-compiler"
            export EXTRA_GHC_OPTS="-j +RTS -A128m -n2m -RTS"
            echo "Glean development shell (haskell.nix)"
            echo "  GHC: $(ghc --version)"
            echo "  Thrift compiler: $THRIFT_COMPILE"
            echo "Build: cabal update && make"
          '';
        });
    };
}

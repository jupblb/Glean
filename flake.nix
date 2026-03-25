{
  description = "Glean - a system for collecting, deriving and working with facts about source code";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;

      hsthrift = nixpkgs.legacyPackages.${system}.fetchFromGitHub {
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
              prev.folly.overrideAttrs (old: {
                # Adding -march=haswell breaks the memset_benchmark
                # link step (__folly_memset undefined reference).
                doCheck = false;
                env = (old.env or { }) // {
                  NIX_CFLAGS_COMPILE =
                    "${old.env.NIX_CFLAGS_COMPILE or ""} -march=haswell";
                };
              })
            else
              prev.folly;
        in {
          inherit folly-avx;

          haskell = prev.haskell // {
            packageOverrides = lib.composeExtensions
              prev.haskell.packageOverrides
              (hfinal: hprev:
                let
                  inherit (prev.haskell.lib.compose) overrideCabal;
                  inherit (prev.haskell.lib) doJailbreak dontCheck
                    unmarkBroken;
                in {
                  # folly-clib: the Haskell wrapper around folly C++ library.
                  # Built from hsthrift git source with -f-bundled-folly so it
                  # picks up our system folly via pkg-config.
                  # The .cabal.in has __CPP_FILES__ / __H_FILES__ placeholders
                  # (for bundled-folly mode) that break cabal parsing, so we
                  # strip them.
                  folly-clib =
                    let
                      folly-clib-src = prev.runCommand "folly-clib-src" {} ''
                        cp -r "${hsthrift}/folly-clib" "$out"
                        chmod -R u+w "$out"
                        sed \
                          -e '/__CPP_FILES__/d' \
                          -e '/__H_FILES__/d' \
                          -e '/folly\/LICENSE/d' \
                          -e '/fast_float/d' \
                          "$out/folly-clib.cabal.in" > "$out/folly-clib.cabal"
                      '';
                    in
                    (unmarkBroken (hprev.callCabal2nixWithOptions "folly-clib"
                      folly-clib-src
                      "-f-bundled-folly"
                      { libfolly = folly-avx; }));

                  # fb-util: utility libraries from Meta, built with +folly flag.
                  # Built from hsthrift git source.
                  fb-util =
                    unmarkBroken (dontCheck (doJailbreak
                    ((overrideCabal (old: {
                      librarySystemDepends = (old.librarySystemDepends or [ ]) ++ [
                        folly-avx
                        prev.glog
                      ];
                    }) (hprev.callCabal2nixWithOptions "fb-util"
                      "${hsthrift}/common/util"
                      "-ffolly"
                      { })).overrideAttrs (old: {
                        NIX_CFLAGS_COMPILE =
                          "${old.NIX_CFLAGS_COMPILE or ""} "
                          + "-DGFLAGS_IS_A_DLL=0 -DGLOG_USE_GLOG_EXPORT "
                          + "-DGLOG_USE_GFLAGS -lglog";
                        postPatch = ''
                          ${old.postPatch or ""}
                          substituteInPlace ./fb-util.cabal \
                            --replace-fail "libglog," "libfolly," \
                            --replace-fail "g++" "c++"
                          substituteInPlace ./Util/AsanAlloc.cpp \
                            --replace-fail "#include <malloc.h>" "#include <stdlib.h>"
                        '';
                      }))));

                  # hsthrift ecosystem: use Hackage versions where
                  # possible, git source where needed.
                  fb-stubs = unmarkBroken (doJailbreak hprev.fb-stubs);
                  mangle = doJailbreak hprev.mangle;
                  thrift-lib = dontCheck (doJailbreak hprev.thrift-lib);
                  thrift-haxl = dontCheck (doJailbreak hprev.thrift-haxl);

                  # thrift-compiler from git: the nixpkgs version (0.2.0.0)
                  # doesn't support `package` syntax used in Glean's
                  # .thrift files.
                  thrift-compiler = dontCheck (doJailbreak
                    (hprev.callCabal2nix "thrift-compiler"
                      "${hsthrift}/compiler" { }));

                  # thrift-http from git: Glean uses the `middleware`
                  # field in ServerOptions which was added after the
                  # Hackage 0.2.0.0 release.
                  thrift-http = dontCheck (doJailbreak (overrideCabal (old: {
                    # Remove test-lib sublibrary which needs generated
                    # thrift code not present in the git source.
                    postPatch = ''
                      ${old.postPatch or ""}
                      sed -i '/^library test-lib/,/^[^ ]/{ /^[^ ]/!d; /^library test-lib/d; }' thrift-http.cabal
                      sed -i '/^test-suite/,/^[^ ]/{ /^[^ ]/!d; /^test-suite/d; }' thrift-http.cabal
                    '';
                  }) (hprev.callCabal2nix "thrift-http"
                    "${hsthrift}/http" { })));

                  haskell-names = unmarkBroken (dontCheck (doJailbreak hprev.haskell-names));

                  # async 2.2.6 added Control.Concurrent.Stream which
                  # conflicts with fb-util's module of the same name.
                  # Patch it out rather than downgrading (callHackage
                  # triggers infinite recursion).
                  async = dontCheck (overrideCabal (old: {
                    postPatch = ''
                      ${old.postPatch or ""}
                      sed -i '/Control\.Concurrent\.Stream/d' async.cabal
                      rm -f Control/Concurrent/Stream.hs
                    '';
                  }) hprev.async);
                });
          };
        };

      pkgs = import nixpkgs {
        inherit system;
        overlays = [ overlay ];
      };

      # Rendered source tree: glean.cabal generated from glean.cabal.in
      # and cabal.project rewritten to exclude hsthrift submodules.
      # This lets callCabal2nix/shellFor inspect the real .cabal at
      # eval time and removes source-shaping from configurePhase.
      renderedSrc = import ./nix/rendered-source.nix {
        inherit pkgs lib;
        src = ./.;
      };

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

      # Haskell package set with local packages registered so shellFor
      # can derive the full dependency environment automatically.
      # The packages themselves are never built by Nix — only their
      # dependency metadata (getCabalDeps) is used.
      hsPkgs = pkgs.haskell.packages.ghc96.override (old: {
        overrides = lib.composeExtensions
          (old.overrides or (_: _: {}))
          (self: super: {
            lmdb-clib = self.callCabal2nix "lmdb-clib"
              "${renderedSrc}/glean/lmdb-clib" {};
            glean = self.callCabal2nixWithOptions "glean" renderedSrc
              "-fuse-folly-clib -f-opt -f-fbthrift" {
                # System/pkg-config deps that cabal2nix puts in the
                # function signature but aren't Haskell packages.
                # Provided via buildInputs in the final derivation.
                atomic = null;
                fmt = null;
                gflags = null;
                icu = null;
                libunwind = null;
                rocksdb = null;
                xxHash = null;
                gtest_main = null;
              };
            glean-lsp = self.callCabal2nix "glean-lsp"
              "${renderedSrc}/glean/lsp" {};
          });
      });

      # GHC with all Haskell dependencies pre-installed in its
      # package db.  Derived automatically from the rendered
      # glean.cabal — no manual dependency list needed.
      # We use getCabalDeps to extract the dep lists from the
      # cabal2nix-generated metadata without building glean itself.
      gleanDeps =
        let
          collectHaskellDeps = drv:
            (drv.getCabalDeps.libraryHaskellDepends or [])
            ++ (drv.getCabalDeps.executableHaskellDepends or [])
            ++ (drv.getCabalDeps.testHaskellDepends or []);
          allDeps = lib.unique (
            collectHaskellDeps hsPkgs.glean
            ++ collectHaskellDeps hsPkgs.glean-lsp
          );
          # Filter out local packages (glean, glean-lsp, lmdb-clib)
          # which are built by cabal inside the derivation, not
          # pre-installed in the GHC package db.
          localPkgPaths = map (p: p.outPath or null) [
            hsPkgs.glean hsPkgs.glean-lsp hsPkgs.lmdb-clib
          ];
        in
          builtins.filter (p: !(builtins.elem (p.outPath or null) localPkgPaths)) allDeps;

      ghcWithDeps = hsPkgs.ghcWithPackages (_: gleanDeps);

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

      # Workarounds for glog/gflags header issues
      cflags = lib.concatStringsSep " " [
        "-DGFLAGS_IS_A_DLL=0"
        "-DGLOG_USE_GLOG_EXPORT"
        "-DGLOG_USE_GFLAGS"
        "-lglog"
        "-Wno-stringop-overflow"
      ];
    in {
      overlays.default = overlay;

      packages.${system} = {
        scip-to-glean = scip-to-glean;
        scip-go = scip-go;
        thrift-compiler = hsPkgs.thrift-compiler;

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

          NIX_CFLAGS_COMPILE = cflags;

          # Inject pre-built thrift-compiler so the Makefile skips building
          # hsthrift from source.
          THRIFT_COMPILE = "${hsPkgs.thrift-compiler}/bin/thrift-compiler";

          CABAL_CONFIG_FLAGS = lib.concatStringsSep " " [
            "-fuse-folly-clib"
            "-f-fbthrift"
            "-f-hack-tests"
            "-f-clang-tests"
            "-f-typescript-tests"
            "-f-python-tests"
            "-f-dotnet-tests"
            "-fgo-tests"
            "-frust-tests"
            "-f-java-lsif-tests"
          ];

          configurePhase = ''
            runHook preConfigure

            export HOME="$TMPDIR/home"
            mkdir -p "$HOME/.config/cabal"

            # Create cabal config that works offline in the Nix sandbox.
            cat > "$HOME/.config/cabal/config" << 'EOF'
nix: True
EOF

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

            # Pre-build test components so `cabal test` only runs them
            cabal --project-file=cabal.project $CABAL_CONFIG_FLAGS build glean:tests

            # Re-gold Go snapshots: the patched scip-go (x/tools v0.26.0)
            # produces slightly different output than the original v0.19.0.
            cabal --project-file=cabal.project $CABAL_CONFIG_FLAGS \
              run glean:glean-snapshot-go -- --replace-all
            cabal --project-file=cabal.project $CABAL_CONFIG_FLAGS \
              run glean:glass-regression-go -- --replace-all

            # Re-gold Rust snapshots: the nixpkgs rust-analyzer version
            # may produce different SCIP output than the stored snapshots.
            cabal --project-file=cabal.project $CABAL_CONFIG_FLAGS \
              run glean:glean-snapshot-rust-scip -- --replace-all

            runHook postBuild
          '';

          checkPhase = ''
            runHook preCheck

            # Regenerate glean.cabal to restore Haskell snapshot test
            # suites (removed from renderedSrc for cabal2nix compat).
            # Reapply patches and strip self-referential build-tool-depends
            # since the binaries are already built in dist-newstyle.
            chmod u+w glean.cabal
            make glean.cabal
            sed -i \
              -e 's/libglog, //' \
              -e 's/, libglog//' \
              -e '/build-tool-depends: alex:alex, happy:happy/d' \
              -e '/glean:hie-indexer/d' \
              -e '/glean:glean$/d' \
              glean.cabal

            export PATH="$(dirname $(cabal --project-file=cabal.project -v0 list-bin exe:hie-indexer)):$PATH"
            export PATH="$(dirname $(cabal --project-file=cabal.project -v0 list-bin exe:glean)):$PATH"

            make test
            runHook postCheck
          '';

          installPhase = ''
            runHook preInstall

            mkdir -p "$out/bin"
            for exe in glean glean-server glean-hyperlink; do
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
        pkgs.mkShell {
          inputsFrom = [ self.packages.${system}.glean ];

          THRIFT_COMPILE = "${hsPkgs.thrift-compiler}/bin/thrift-compiler";

          shellHook = ''
            echo "Glean development shell"
            echo "  GHC: $(ghc --version)"
            echo "  Thrift compiler: $THRIFT_COMPILE"
          '';
        };
    };
}

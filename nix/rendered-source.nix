# Produces a copy of the Glean source tree with glean.cabal rendered
# (from glean.cabal.in via m4) and cabal.project rewritten to exclude
# hsthrift submodule packages.  This lets Nix tooling (callCabal2nix,
# shellFor) inspect the real .cabal file at evaluation time, and
# removes the need for source-shaping in the build's configurePhase.
{ pkgs, lib, src }:

let
  # Vendor Cargo dependencies for Rust SCIP test crate so
  # rust-analyzer can build it inside the Nix sandbox.
  rustTestVendorDir = pkgs.rustPlatform.importCargoLock {
    lockFile = src + "/glean/lang/rust-scip/tests/cases/xrefs/Cargo.lock";
  };
  rustTestCargoConfig = pkgs.writeText "cargo-config.toml" ''
    [source.crates-io]
    replace-with = "vendored"

    [source.vendored]
    directory = "${rustTestVendorDir}"
  '';
in

pkgs.runCommand "glean-rendered-src" {
  nativeBuildInputs = with pkgs; [ gnumake m4 ];
} ''
  cp -r ${lib.cleanSource src} $out
  chmod -R u+w $out
  cd $out

  # Remove hsthrift submodule packages from cabal.project — we
  # provide them as pre-built Haskell packages via the Nix overlay.
  sed -i '/hsthrift\//d' cabal.project

  # Nix-specific overrides in cabal.project.local
  cat > cabal.project.local <<'EOF'
tests: True
allow-newer: all

-- Glean package flags:
--   -opt: disable optimisation for faster dev builds
--   -fbthrift: use HTTP transport instead of fbthrift
--   +use-folly-clib: use the bundled folly Cabal package
--   -clang-tests: requires clang indexer (not packaged)
--   -hack-tests: requires hhvm (not in nixpkgs)
--   -typescript-tests: requires lsif-tsc (not packaged)
--   -python-tests: requires python-scip (not packaged)
--   -dotnet-tests: requires dotnet-scip (not packaged)
--   -java-lsif-tests: requires lsif-java (not packaged)
--   +rust-tests: rust-analyzer is available in nixpkgs
--   +go-tests: scip-go is built from source in flake.nix
package glean
    flags: -opt -fbthrift +use-folly-clib
           -clang-tests -hack-tests -typescript-tests -python-tests
           -dotnet-tests -java-lsif-tests +rust-tests +go-tests
package lmdb-clib
    flags: -opt
EOF

  # Generate glean.cabal from glean.cabal.in via m4
  make glean.cabal

  # Patch the generated glean.cabal:
  # 1. glog doesn't ship pkg-config files in nixpkgs (uses CMake
  #    config), so strip it from pkgconfig-depends. The library
  #    is linked via NIX_CFLAGS_COMPILE=-lglog instead.
  # 2. Strip build-tool-depends for alex/happy since they're on
  #    PATH and cabal's nix mode can't resolve them offline.
  chmod u+w glean.cabal
  substituteInPlace glean.cabal \
    --replace-fail "libglog," "" \
    --replace-fail "build-tool-depends: alex:alex, happy:happy" ""

  # SCIP-based tests hardcode the in-tree cargo build path for
  # scip-to-glean; rewrite to just the binary name so it's found on
  # PATH (provided by the separate scip-to-glean Nix derivation).
  find . -name '*.hs' -exec sed -i \
    's|glean/lang/scip/indexer/scip_to_glean/target/release/scip-to-glean|scip-to-glean|g' {} +

  mkdir -p $out/glean/lang/rust-scip/tests/cases/xrefs/.cargo
  cp ${rustTestCargoConfig} $out/glean/lang/rust-scip/tests/cases/xrefs/.cargo/config.toml

  # Remove Haskell snapshot tests from the main build — they need
  # hie-indexer and glean binaries on PATH which aren't available
  # during the main build's checkPhase.  They run separately via
  # `nix flake check` (see checks.haskell-snapshots in flake.nix).
  sed -i '/^test-suite glean-snapshot-haskell$/,/^$/d' glean.cabal
  sed -i '/^test-suite glean-snapshot-codemarkup-haskell$/,/^$/d' glean.cabal
  sed -i '/^test-suite glass-regression-haskell$/,/^$/d' glean.cabal

  chmod u-w glean.cabal
''

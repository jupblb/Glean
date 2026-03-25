# Produces a copy of the Glean source tree with glean.cabal rendered
# (from glean.cabal.in via m4) and hsthrift symlinked in.  This lets
# haskell.nix (and Cabal's solver) see all packages — both Glean and
# hsthrift — via the existing cabal.project package list.
{ pkgs, lib, src, hsthrift }:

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

  # folly-clib ships only a .cabal.in with __CPP_FILES__ / __H_FILES__
  # placeholders (for bundled-folly mode) that break Cabal parsing.
  # Generate a usable .cabal by stripping them.
  folly-clib-src = pkgs.runCommand "folly-clib-src" {} ''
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

pkgs.runCommand "glean-rendered-src" {
  nativeBuildInputs = with pkgs; [ gnumake m4 ];
} ''
  cp -r ${lib.cleanSource src} $out
  chmod -R u+w $out
  cd $out

  # Copy hsthrift into the source tree so cabal.project's
  # hsthrift/... package paths resolve.  We copy rather than
  # symlink because haskell.nix's source filtering doesn't
  # follow symlinks to external store paths.
  cp -r ${hsthrift} $out/hsthrift
  chmod -R u+w $out/hsthrift
  # Override folly-clib with our patched version (usable .cabal)
  rm -rf $out/hsthrift/folly-clib
  cp -r ${folly-clib-src} $out/hsthrift/folly-clib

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
    flags: -opt -fbthrift +use-folly-clib -s3-support
           -clang-tests -hack-tests -typescript-tests -python-tests
           -dotnet-tests -java-lsif-tests +rust-tests +go-tests
package lmdb-clib
    flags: -opt
package folly-clib
    flags: -bundled-folly
package fb-util
    flags: +folly

EOF

  # Remove hsthrift packages that should come from Hackage instead of
  # git (the git source is missing generated thrift bindings).
  # Keep only: fb-util, folly-clib, thrift-compiler, thrift-http
  sed -i \
    -e '/hsthrift\/common\/github/d' \
    -e '/hsthrift\/common\/mangle/d' \
    -e '/hsthrift\/lib/d' \
    -e '/hsthrift\/haxl/d' \
    -e '/hsthrift\/tests/d' \
    cabal.project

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

  # Remove Haskell snapshot tests — they need specific hie-indexer
  # output that may differ across GHC/nixpkgs versions.
  sed -i '/^test-suite glean-snapshot-haskell$/,/^$/d' glean.cabal
  sed -i '/^test-suite glean-snapshot-codemarkup-haskell$/,/^$/d' glean.cabal
  sed -i '/^test-suite glass-regression-haskell$/,/^$/d' glean.cabal

  # Fix folly API rename: available_concurrency → hardware_concurrency
  substituteInPlace glean/rts/cache.h \
    --replace-fail "available_concurrency" "hardware_concurrency"

  # SCIP-based tests hardcode the in-tree cargo build path for
  # scip-to-glean; rewrite to just the binary name so it's found on
  # PATH (provided by the separate scip-to-glean Nix derivation).
  find . -name '*.hs' -exec sed -i \
    's|glean/lang/scip/indexer/scip_to_glean/target/release/scip-to-glean|scip-to-glean|g' {} +

  mkdir -p $out/glean/lang/rust-scip/tests/cases/xrefs/.cargo
  cp ${rustTestCargoConfig} $out/glean/lang/rust-scip/tests/cases/xrefs/.cargo/config.toml

  chmod u-w glean.cabal
''

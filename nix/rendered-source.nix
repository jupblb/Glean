# Produces a copy of the Glean source tree with glean.cabal rendered
# (from glean.cabal.in via m4) and cabal.project rewritten to exclude
# hsthrift submodule packages.  This lets Nix tooling (callCabal2nix,
# shellFor) inspect the real .cabal file at evaluation time, and
# removes the need for source-shaping in the build's configurePhase.
{ pkgs, lib, src }:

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
tests: False
allow-newer: all

package glean
    flags: -opt -fbthrift +use-folly-clib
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
    --replace-fail "build-tool-depends: alex:alex, happy:happy" "" \
    --replace-fail "pkgconfig-depends: gtest_main" ""
  chmod u-w glean.cabal
''

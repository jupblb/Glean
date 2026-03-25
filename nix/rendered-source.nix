# Produces a copy of the Glean source tree with glean.cabal rendered
# (from glean.cabal.in via m4) and hsthrift symlinked in.  This lets
# haskell.nix (and Cabal's solver) see all packages — both Glean and
# hsthrift — via the existing cabal.project package list.
{ pkgs, lib, src, hsthrift, cabalProjectLocal }:

let
  cabalProjectLocalFile = pkgs.writeText "cabal.project.local" cabalProjectLocal;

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
  # Bind Thrift HTTP server to all interfaces (IPv4+IPv6) instead of
  # IPv6-only ("!6"), so hie-indexer can connect via localhost in the
  # Nix sandbox where localhost resolves to 127.0.0.1.
  substituteInPlace $out/hsthrift/http/Thrift/Server/HTTP.hs \
    --replace-fail '"!6"' '"*"'

  # Write cabal.project.local so the mkDerivation build sees the
  # same Nix-specific flags that haskell.nix uses for solving.
  cp ${cabalProjectLocalFile} cabal.project.local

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
  # Strip self-referential build-tool-depends (binaries are on PATH).
  sed -i \
    -e '/glean:hie-indexer/d' \
    -e '/glean:glean$/d' \
    glean.cabal

  chmod u-w glean.cabal
''

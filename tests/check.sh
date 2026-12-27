#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
metadata="$tmp/metadata.json"
cp -R tests/cargo "$tmp/edited"
printf '\n// bin-only change\n' >> "$tmp/edited/crates/answer/src/main.rs"
nix shell nixpkgs#cargo nixpkgs#rustc -c cargo metadata \
  --manifest-path tests/cargo/Cargo.toml --locked --offline --format-version 1 > "$metadata"
GLAZE_EDITED="$tmp/edited" GLAZE_METADATA="$metadata" nix build --no-link --impure --expr '
  let
    glaze = (builtins.getFlake (toString ./.)).lib;
    pkgs = (builtins.getFlake "nixpkgs").legacyPackages.${builtins.currentSystem};
    cargoMetadata = builtins.fromJSON (builtins.readFile (builtins.getEnv "GLAZE_METADATA"));
    editedSrc = builtins.toPath (builtins.getEnv "GLAZE_EDITED");
  in import ./tests { inherit pkgs glaze cargoMetadata editedSrc; }'

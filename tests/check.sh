#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
metadata=$(mktemp)
trap 'rm -f "$metadata"' EXIT
nix shell nixpkgs#cargo nixpkgs#rustc -c cargo metadata \
  --manifest-path tests/cargo/Cargo.toml --locked --offline --format-version 1 > "$metadata"
GLAZE_METADATA="$metadata" nix build --no-link --impure --expr '
  let
    glaze = (builtins.getFlake (toString ./.)).lib;
    pkgs = (builtins.getFlake "nixpkgs").legacyPackages.${builtins.currentSystem};
    cargoMetadata = builtins.fromJSON (builtins.readFile (builtins.getEnv "GLAZE_METADATA"));
  in import ./tests { inherit pkgs glaze cargoMetadata; }'

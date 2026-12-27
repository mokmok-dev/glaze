#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
IMPL="${GLAZE_IMPL:-$REPO}"
PINNED='(builtins.getFlake (toString ./examples/cargo-workspace)).inputs.nixpkgs'
PKGS_PATH="$(nix eval --impure --raw --expr "$PINNED.outPath")"
EXPR_PREFIX="let
  pkgs = import $PKGS_PATH { system = builtins.currentSystem; };
  glaze = (import $IMPL/flake.nix).outputs {};
  src = /. + builtins.getEnv \"GLAZE_SRC\";
  ws = glaze.lib.mkWorkspace { inherit pkgs src; features = builtins.fromJSON (builtins.getEnv \"GLAZE_FEATURES\"); };
in "

iso_nix() {
  local store="$1"
  shift
  nix --store "$store" --offline \
    --extra-experimental-features "ca-derivations dynamic-derivations recursive-nix" \
    --extra-system-features recursive-nix \
    --option allow-import-from-derivation false "$@"
}

iso_build() {
  local store="$1" src="$2" features="$3" value="$4"
  shift 4
  export GLAZE_SRC="$src" GLAZE_FEATURES="$features"
  iso_nix "$store" build --impure --no-link --print-out-paths "$@" --expr "$EXPR_PREFIX$value"
}

iso_eval() {
  local store="$1" src="$2" features="$3" value="$4" mode="${5:-json}"
  export GLAZE_SRC="$src" GLAZE_FEATURES="$features"
  iso_nix "$store" eval --impure "--$mode" --expr "$EXPR_PREFIX$value"
}

setup_store() {
  local store="$1" src="$2" with_vendor="$3"
  local tools="(with pkgs; [ nix cargo rustc rustfmt clippy stdenvNoCC stdenv.cc coreutils ])"
  if [[ "$with_vendor" == 1 ]]; then
    tools+=" ++ [ (pkgs.rustPlatform.importCargoLock { lockFileContents = builtins.readFile (src + \"/Cargo.lock\"); allowBuiltinFetchGit = true; }) ]"
  fi
  local expr="let
    pkgs = import $PKGS_PATH { system = builtins.currentSystem; };
    src = /. + builtins.getEnv \"GLAZE_SRC\";
  in $tools"
  local paths
  paths=$(export GLAZE_SRC="$src"; nix build --impure --no-link --print-out-paths --expr "$expr")
  nix copy --quiet --no-check-sigs --to "$store" $paths
}

store_path() {
  printf '%s/%s' "$1" "${2#/}"
}

now_ms() {
  echo $(( $(date +%s%N) / 1000000 ))
}

json_strings() {
  local out='[' item
  for item in "$@"; do
    out+="\"$item\","
  done
  out="${out%,}]"
  printf '%s' "$out"
}

changed_keys() {
  BEFORE="$1" AFTER="$2" nix eval --impure --json --expr '
    let
      a = builtins.fromJSON (builtins.readFile (builtins.getEnv "BEFORE"));
      b = builtins.fromJSON (builtins.readFile (builtins.getEnv "AFTER"));
    in builtins.filter (k: a.${k} != b.${k}) (builtins.attrNames a)'
}

changed_count() {
  BEFORE="$1" AFTER="$2" nix eval --impure --json --expr '
    let
      a = builtins.fromJSON (builtins.readFile (builtins.getEnv "BEFORE"));
      b = builtins.fromJSON (builtins.readFile (builtins.getEnv "AFTER"));
    in builtins.length (builtins.filter (k: a.${k} != b.${k}) (builtins.attrNames a))'
}

merge_plans() {
  local store="$1" link="$2" out="$3"
  local actual entry target
  actual="$(store_path "$store" "$link")"
  local -a files=()
  for entry in "$actual"/*; do
    target="$(readlink "$entry")"
    files+=("$(store_path "$store" "$target")")
  done
  local paths
  paths="$(json_strings "${files[@]}")"
  PLAN_PATHS="$paths" nix eval --impure --json --expr '
    let
      paths = builtins.fromJSON (builtins.getEnv "PLAN_PATHS");
    in builtins.foldl'\'' (acc: path: acc // (builtins.fromJSON (builtins.readFile path)).drvs) { } paths' > "$out"
}

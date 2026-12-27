#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

external=0
if [[ $# -ge 1 ]]; then
  external=1
  input="$1"
fi
work="$(mktemp -d /tmp/glaze-dynamic-XXXXXX)"
cleanup() {
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work" 2>/dev/null || true
}
trap cleanup EXIT
store="$work/store"
src="$work/workspace"
if [[ $external == 1 ]]; then
  cp -a "$input" "$src"
  rm -rf "$src/target" "$src/result"
  setup_store "$store" "$src" 1
else
  cp -a "$REPO/examples/cargo-workspace" "$src"
  rm -rf "$src/target" "$src/result"
  setup_store "$store" "$src" 0
fi

features='[]'
plan_link='pkgs.linkFarm "glaze-plans" (builtins.map (name: { inherit name; path = ws.plans.${name}; }) (builtins.attrNames ws.plans))'
packages_expr='builtins.mapAttrs (_: p: p.drvPath) ws.packages'
checks_expr='builtins.mapAttrs (_: p: p.drvPath) ws.checks'
PLAN_FILE=''

plan() {
  local label="$1" start link out count
  start="$(now_ms)"
  link="$(iso_build "$store" "$src" "$features" "$plan_link")"
  out="$work/plan-${label// /-}.json"
  merge_plans "$store" "$link" "$out"
  count="$(PLAN="$out" nix eval --impure --json --expr 'builtins.length (builtins.attrNames (builtins.fromJSON (builtins.readFile (builtins.getEnv "PLAN"))))')"
  echo "$label: $count public plans, $(( $(now_ms) - start ))ms including evaluation"
  PLAN_FILE="$out"
}

hello() {
  local out target
  out="$(iso_build "$store" "$src" "$features" 'ws.packages.hello-bin')"
  target="$(store_path "$store" "$(readlink "$(store_path "$store" "$out")")")"
  "$target/bin/hello" Glaze
}

if [[ $external == 1 ]]; then
  iso_build "$store" "$src" "$features" '
    assert ws.direct.demo == [ ];
    assert builtins.attrNames ws.checks == [ "demo-clippy" "demo-rustfmt" ];
    pkgs.runCommand "external-test" { check = ws.checks.demo-clippy; }
      "test $(${ws.packages.demo}/bin/demo) = 42; touch $out"' > /dev/null
  exit 0
fi

cargo_bin="$(nix eval --impure --raw --expr "let pkgs = import $PKGS_PATH { system = builtins.currentSystem; }; in pkgs.cargo.outPath")/bin/cargo"
rustc_bin="$(nix eval --impure --raw --expr "let pkgs = import $PKGS_PATH { system = builtins.currentSystem; }; in pkgs.rustc.outPath")/bin/rustc"
lock() {
  (cd "$src" && RUSTC="$rustc_bin" "$cargo_bin" generate-lockfile --offline)
}

iso_build "$store" "$src" "$features" 'import ./tests { inherit pkgs; glaze = glaze.lib; }' > /dev/null

side="$src/crates/side"
mkdir -p "$side/src"
cat > "$side/src/lib.rs" <<'RS'
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
RS
cat > "$side/Cargo.toml" <<'TOML'
[package]
name = "side"
version = "1.0.0"
edition = "2021"
TOML
cat >> "$src/crates/hello/Cargo.toml" <<'TOML'

[dependencies.side]
path = "../side"
optional = true
TOML
main="$src/crates/hello/src/main.rs"
sed -i 's/fn main() {/fn main() {\n    #[cfg(feature = "side")]\n    print!("{} ", side::VERSION);/' "$main"
lock
cp "$src/Cargo.lock" "$work/lock-before"

plan cold
cold="$PLAN_FILE"
[[ "$(hello)" == 'Hello, Glaze!' ]]
plan warm
cmp -s "$cold" "$PLAN_FILE"
iso_eval "$store" "$src" "$features" "$packages_expr" json > "$work/packages-before.json"
iso_eval "$store" "$src" "$features" "$checks_expr" json > "$work/checks-before.json"

sed -i 's/println!("{}"/println!("CLI: {}"/' "$main"
plan 'bin edit'
[[ "$(changed_keys "$cold" "$PLAN_FILE")" == '["hello-bin","hello-bin-clippy","hello-bin-rustfmt"]' ]]
iso_eval "$store" "$src" "$features" "$packages_expr" json > "$work/packages-after.json"
iso_eval "$store" "$src" "$features" "$checks_expr" json > "$work/checks-after.json"
[[ "$(changed_keys "$work/packages-before.json" "$work/packages-after.json")" == '["hello-bin"]' ]]
[[ "$(changed_keys "$work/checks-before.json" "$work/checks-after.json")" == '["hello-bin-clippy","hello-bin-rustfmt"]' ]]
[[ "$(hello)" == 'CLI: Hello, Glaze!' ]]
edited="$PLAN_FILE"

sed -i 's/1.0.0/1.0.1/' "$side/Cargo.toml"
lock
! cmp -s "$work/lock-before" "$src/Cargo.lock"
plan 'inactive dependency update'
[[ "$(changed_keys "$edited" "$PLAN_FILE")" == '["side","side-clippy","side-rustfmt"]' ]]
[[ "$(hello)" == 'CLI: Hello, Glaze!' ]]
bumped="$PLAN_FILE"

features='["hello/side"]'
plan 'feature enabled'
[[ "$(changed_keys "$bumped" "$PLAN_FILE")" == '["hello-bin","hello-bin-clippy","hello-lib","hello-lib-clippy"]' ]]
[[ "$(hello)" == '1.0.1 CLI: Hello, Glaze!' ]]

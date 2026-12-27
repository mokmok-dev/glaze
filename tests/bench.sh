#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

n="${1:-100}"
work="$(mktemp -d /tmp/glaze-bench-XXXXXX)"
cleanup() {
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work" 2>/dev/null || true
}
trap cleanup EXIT
store="$work/store"
src="$work/workspace"
mkdir -p "$src/crates"
cat > "$src/Cargo.toml" <<'TOML'
[workspace]
members = ["crates/*"]
resolver = "2"

[workspace.package]
version = "0.1.0"
edition = "2021"
TOML
mkdir -p "$src/crates/core/src"
cat > "$src/crates/core/Cargo.toml" <<'TOML'
[package]
name = "core"
version.workspace = true
edition.workspace = true
TOML
printf 'pub fn base() -> u32 { 1 }\n' > "$src/crates/core/src/lib.rs"
{
  printf 'version = 3\n\n'
  printf '[[package]]\nname = "core"\nversion = "0.1.0"\n\n'
} > "$src/Cargo.lock"
for ((i = 0; i < n; i++)); do
  dir="$src/crates/c$i"
  mkdir -p "$dir/src"
  cat > "$dir/Cargo.toml" <<TOML
[package]
name = "c$i"
version.workspace = true
edition.workspace = true

[dependencies]
core = { path = "../core" }
TOML
  printf 'pub fn value() -> u32 { core::base() + %d }\n' "$i" > "$dir/src/lib.rs"
  cat >> "$src/Cargo.lock" <<TOML
[[package]]
name = "c$i"
version = "0.1.0"
dependencies = [
 "core",
]

TOML
done
setup_store "$store" "$src" 0

features='[]'
leaf="c$((n - 1))"
plan_link='pkgs.linkFarm "glaze-plans" (builtins.map (name: { inherit name; path = ws.plans.${name}; }) (builtins.attrNames ws.plans))'
all_expr='pkgs.linkFarm "all" (builtins.map (name: { inherit name; path = ws.packages.${name}; }) (builtins.attrNames ws.packages))'
packages_expr='builtins.mapAttrs (_: p: p.drvPath) ws.packages'
checks_expr='builtins.mapAttrs (_: p: p.drvPath) ws.checks'
count_keys() {
  FILE="$1" nix eval --impure --json --expr '
    let m = builtins.fromJSON (builtins.readFile (builtins.getEnv "FILE"));
    in builtins.length (builtins.attrNames m)'
}

start="$(now_ms)"
if ! iso_build "$store" "$src" "$features" "$all_expr" > /dev/null 2> "$work/full.log"; then
  cat "$work/full.log" >&2
  exit 1
fi
full_ms=$(( $(now_ms) - start ))

link="$(iso_build "$store" "$src" "$features" "$plan_link" 2> "$work/plan-before.log")"
merge_plans "$store" "$link" "$work/plan-before.json"
iso_eval "$store" "$src" "$features" "$packages_expr" json > "$work/packages-before.json"
iso_eval "$store" "$src" "$features" "$checks_expr" json > "$work/checks-before.json"

leaf_src="$src/crates/$leaf/src/lib.rs"
printf '// edit\n' >> "$leaf_src"
iso_eval "$store" "$src" "$features" "$packages_expr" json > "$work/packages-after.json"
iso_eval "$store" "$src" "$features" "$checks_expr" json > "$work/checks-after.json"

start="$(now_ms)"
if ! iso_build "$store" "$src" "$features" "ws.packages.$leaf" > /dev/null 2> "$work/inc.log"; then
  cat "$work/inc.log" >&2
  exit 1
fi
inc_ms=$(( $(now_ms) - start ))

printf '// edit2\n' >> "$leaf_src"
start="$(now_ms)"
link="$(iso_build "$store" "$src" "$features" "$plan_link" 2> "$work/plan-after.log")"
plan_ms=$(( $(now_ms) - start ))
merge_plans "$store" "$link" "$work/plan-after.json"

packages_total="$(count_keys "$work/packages-before.json")"
checks_total="$(count_keys "$work/checks-before.json")"
packages_changed="$(changed_count "$work/packages-before.json" "$work/packages-after.json")"
checks_changed="$(changed_count "$work/checks-before.json" "$work/checks-after.json")"
plan_total="$(count_keys "$work/plan-before.json")"
plan_changed="$(changed_count "$work/plan-before.json" "$work/plan-after.json")"

printf 'targets: %s packages, %s checks\n' "$packages_total" "$checks_total"
printf 'full build: %sms\n' "$full_ms"
printf 'incremental build after editing %s: %sms\n' "$leaf" "$inc_ms"
printf 'planner rebuild after edit: %sms\n' "$plan_ms"
printf 'changed package derivations: %s/%s\n' "$packages_changed" "$packages_total"
printf 'changed check derivations: %s/%s\n' "$checks_changed" "$checks_total"
printf 'changed unit plan entries: %s/%s\n' "$plan_changed" "$plan_total"
printf 'cache invalidation reduction: %sx packages, %sx checks\n' \
  "$((packages_total / packages_changed))" "$((checks_total / checks_changed))"

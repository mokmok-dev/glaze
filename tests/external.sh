#!/usr/bin/env bash
# Git → crates.io, plus a registry proc macro re-exported by another crate.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/repo/lib/src" "$tmp/app/src"
git init -q "$tmp/repo"
cat > "$tmp/repo/lib/Cargo.toml" <<'TOML'
[package]
name = "format-num"
version = "0.1.0"
edition = "2021"
[features]
formatting = []
[dependencies]
number-formatter = { package = "itoa", version = "=1.0.18" }
TOML
echo '#[cfg(feature = "formatting")]
pub fn number() -> String { number_formatter::Buffer::new().format(42).to_owned() }' > "$tmp/repo/lib/src/lib.rs"
git -C "$tmp/repo" add .
git -C "$tmp/repo" -c user.name=Glaze -c user.email=test@example.org commit -qm initial
cat > "$tmp/app/Cargo.toml" <<TOML
[package]
name = "demo"
version = "0.1.0"
edition = "2021"
[dependencies]
fmt = { package = "format-num", git = "file://$tmp/repo", features = ["formatting"] }
serde = { version = "=1.0.228", features = ["derive"] }
TOML
cat > "$tmp/app/src/main.rs" <<'RS'
#[derive(serde::Serialize)]
struct Item(String);

fn main() {
    println!("{}", Item(fmt::number()).0);
}
RS
nix shell --inputs-from ./examples/cargo-workspace nixpkgs#cargo nixpkgs#rustc -c cargo generate-lockfile --manifest-path "$tmp/app/Cargo.toml"
# Moving the branch after resolution must not change the selected source.
echo 'compile_error!("unpinned Git source");' > "$tmp/repo/lib/src/lib.rs"
git -C "$tmp/repo" -c user.name=Glaze -c user.email=test@example.org commit -qam moved
bash tests/check.sh "$tmp/app"

#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec nix shell --inputs-from ./examples/cargo-workspace nixpkgs#python3 -c python3 tests/dynamic.py "$@"

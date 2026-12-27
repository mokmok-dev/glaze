# Testing Glaze

Run from the repository root:

```sh
bash tests/check.sh
bash tests/external.sh
```

The tests require Linux with unprivileged user namespaces and about 3 GiB of free temporary space. [dynamic.py](dynamic.py) copies the toolchain pinned by the example flake into a temporary Nix store. It enables `ca-derivations`, `dynamic-derivations` and `recursive-nix` for that store only, with Import From Derivation disabled. It does not change the system daemon configuration.

## Workspace and cache tests

`check.sh` covers explicit dependency graphs, Cargo manifest and metadata inputs, missing dependencies, cycles, separate library and binary targets, build dependencies, generated Rust code, procedural macros, Clippy and rustfmt.

The test edits a copy of the example workspace, checks the CLI output and compares the generated `.drv` paths in `ws.plan`. Comparing output hashes alone could hide redundant compilation.

| Change | Public derivations that change |
| --- | --- |
| Repeat the same build | None |
| Edit `hello/src/main.rs` | `hello-bin` and its two checks |
| Update the inactive optional dependency `side` and the lockfile | `side` and its two checks |
| Enable `hello/side` without editing sources or the lockfile | `hello-lib`, `hello-bin` and their Clippy checks |

Each timing covers `nix build` through reading `ws.plan`, including evaluation and any required Cargo resolution and planning. It excludes toolchain setup and Rust compilation. Timings are informational, not pass/fail thresholds.

## External dependencies

`external.sh` requires network access. It moves a temporary Git repository's branch after creating `Cargo.lock` and verifies that Glaze still builds the pinned commit. The fixture also exercises a renamed crates.io dependency (`itoa`) reached through Git and a derive macro re-exported by `serde`.

# Testing Glaze

Run from the repository root:

```sh
nix run ./tests
nix run ./tests#external
```

The tests require Linux with unprivileged user namespaces and about 3 GiB of free temporary space. The runner built by [runner.nix](runner.nix) copies the pinned toolchain into a temporary Nix store. It enables `ca-derivations`, `dynamic-derivations` and `recursive-nix` for that store only, with Import From Derivation disabled. It does not change the system daemon configuration. The runner and build helper are native binaries compiled by Nix with `rustc` from `.nix` sources; all repository logic and tests are Nix expressions.

## Workspace and cache tests

[tests/default.nix](default.nix) covers explicit dependency graphs, Cargo manifest and metadata inputs, missing dependencies, cycles, separate library and binary targets, build dependencies, generated Rust code, procedural macros, Clippy and rustfmt.

[tests/dynamic.nix](dynamic.nix) builds the static fixture workspaces under `tests/dynamic/`, checks their CLI output and compares the generated `.drv` paths in `ws.plan`. Comparing output hashes alone could hide redundant compilation.

| Change | Public derivations that change |
| --- | --- |
| Repeat the same build | None |
| Edit `hello/src/main.rs` | `hello-bin` and its two checks |
| Update the inactive optional dependency `side` and the lockfile | `side` and its two checks |
| Enable `hello/side` without editing sources or the lockfile | `hello-lib`, `hello-bin` and their Clippy checks |

## External dependencies

[tests/external.nix](external.nix) requires network access to fetch crates.io packages. It builds a workspace whose `Cargo.lock` pins a commit in the committed bare Git repository fixture `tests/external/repo`. The fixture also exercises a renamed crates.io dependency (`itoa`) reached through Git and a derive macro re-exported by `serde`.

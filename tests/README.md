# Testing Glaze

Run from the repository root:

```sh
nix run ./tests
nix run ./tests#external
nix run ./tests#bench -- 100
```

The tests require Linux with unprivileged user namespaces, about 3 GiB of free temporary space, and network access for `external`. The runner built by [runner.nix](runner.nix) copies the pinned toolchain into a temporary Nix store. It enables `ca-derivations`, `dynamic-derivations` and `recursive-nix` for that store only, with Import From Derivation disabled. It does not change the system daemon configuration. The runner and build helper are native binaries compiled by Nix with `rustc` from `.nix` sources; all repository logic and tests are Nix expressions.

## Workspace and cache tests

[tests/default.nix](default.nix) covers Cargo manifest discovery, local dependency queries, missing dependencies, cycles, separate library and binary targets, build dependencies, generated Rust code, procedural macros, Clippy and rustfmt.

[tests/dynamic.nix](dynamic.nix) builds the static fixture workspaces under `tests/dynamic/`, checks the CLI output, compares package and check `.drv` paths, and compares the `.drv` paths inside the per-target planner JSON. Comparing output hashes alone could hide redundant compilation.

| Change | Package derivations that change | Planner entries that change |
| --- | --- | --- |
| Repeat the same build | None | None |
| Edit `hello/src/main.rs` | `hello-bin` | `hello-bin`, `hello-bin-clippy`, `hello-bin-rustfmt` |
| Update the inactive optional dependency `side` and the lockfile | All wrappers; unit entries change for `side` | `side`, `side-clippy`, `side-rustfmt` |
| Enable `hello/side` without editing sources or the lockfile | All wrappers | `hello-lib`, `hello-bin`, `hello-lib-clippy`, `hello-bin-clippy` |

Manifest, lockfile and feature edits change the shared unit graph, so every target planner reruns. Their unit derivation paths remain stable for unaffected units. Source edits change only the affected target planner and its reverse dependencies. A deep chain builds planners sequentially on a cold cache, so the per-target planners trade some cold-build time for incremental isolation.

## Benchmark

`nix run ./tests#bench -- 100` generates a workspace with one core library and `N` leaf crates, builds all packages, edits one leaf, and measures the incremental rebuild, planner rebuild, and cache-key churn. The default `N` is 100.

On the development machine, `nix run ./tests#bench -- 100` reported:

```text
targets: 101 packages, 202 checks
full build: 8925ms
incremental build after editing c99: 530ms
planner rebuild after edit: 651ms
changed package derivations: 1/101
changed check derivations: 2/202
changed unit plan entries: 3/303
cache invalidation reduction: 101x packages, 101x checks
```

The incremental wall time is limited by Nix evaluation (about 0.5 seconds per invocation) because each leaf crate compiles in about 50 milliseconds. The 101x factor is the reduction in changed derivations and compiled units. With realistic crate compile times, the wall-time speedup approaches the compile-work ratio.

## External dependencies

[tests/external.nix](external.nix) requires network access to fetch crates.io packages. It builds a workspace whose `Cargo.lock` pins a commit in the committed bare Git repository fixture `tests/external/repo`. The fixture also exercises a renamed crates.io dependency (`itoa`) reached through Git and a derive macro re-exported by `serde`.

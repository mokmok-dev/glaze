# Glaze

Glaze builds Rust workspaces one Cargo compilation unit at a time using [Nix Dynamic Derivations](https://nix.dev/manual/nix/latest/development/experimental-features.html#xp-feature-dynamic-derivations). Cargo resolves dependencies and features. Nix schedules the builds and caches each unit separately.

Glaze has **no flake inputs** and its derivations add no interpreter dependency beyond Nix and the Rust toolchain. You supply nixpkgs and the Rust toolchain. You don't need to commit `metadata.json` or enable Import From Derivation (IFD). Each target gets its own planner, so editing one source file leaves the cache keys of unrelated targets unchanged.

## Requirements

Glaze uses experimental Nix features and Cargo's unstable unit graph. It has been tested on x86_64 Linux with Nix 2.35.2 and Cargo 1.99.

Add the following to `nix.conf`:

```ini
extra-experimental-features = nix-command flakes dynamic-derivations ca-derivations recursive-nix
extra-system-features = recursive-nix
```

On multi-user installations, configure the daemon and builders as well as the client. To try Glaze without changing your daemon configuration, run `nix run ./tests` from this repository. See [Testing](tests/README.md) for prerequisites.

## Quick start

Add `inputs.glaze.url = "github:mokmok-dev/glaze";` to your flake. In a [flake-parts](https://flake.parts/) configuration, expose the workspace packages and checks from `perSystem`:

```nix
perSystem = { pkgs, ... }:
  let
    ws = inputs.glaze.lib.mkWorkspace {
      inherit pkgs;
      src = ./.;
    };
  in {
    packages = ws.packages;
    checks = ws.checks;
  };
```

Commit `Cargo.lock` and `flake.lock` to pin Rust dependencies and flake inputs. For a complete working flake, see [examples/cargo-workspace](examples/cargo-workspace).

```sh
cd examples/cargo-workspace
nix run . -- Glaze          # Hello, Glaze!
nix build .#hello-lib
nix build .#hello-bin
nix build .#checks.x86_64-linux.hello-bin-clippy
nix flake check
```

`ws.plans` maps each public target to its planner derivation. The JSON output of `ws.plans.<name>` contains a `drvs` map from target and check names to generated `.drv` paths.

## What gets rebuilt?

The example's `hello` package contains both `src/lib.rs` and `src/main.rs`. Glaze exposes them separately: `hello-bin` depends on `hello-lib`, which depends on `greeting`.

| Package | Checks | Artifact |
| --- | --- | --- |
| `hello-lib` | `hello-lib-clippy`, `hello-lib-rustfmt` | `lib/libhello.rlib` |
| `hello-bin` | `hello-bin-clippy`, `hello-bin-rustfmt` | `bin/hello` |
| `greeting` | `greeting-clippy`, `greeting-rustfmt` | `lib/libgreeting.rlib` |

Editing only `main.rs` changes the binary and its two checks, not the library or its consumers. Other files shared by both targets can invalidate both. Build scripts conservatively receive the entire package because they can read files outside their entry point.

Clippy reuses compiled dependencies and treats warnings as errors. rustfmt runs with `--check` and needs no compiled dependencies. Glaze does not generate checks for third-party crates.

A lockfile, manifest or feature change changes the shared unit graph, so every target planner reruns without recompiling unaffected units. Source edits to one target rerun only that target's planner and its reverse dependencies, so unrelated `ws.packages.<name>.drvPath` values stay unchanged. Compare the generated paths inside `ws.plans.<name>` to inspect unit-level cache keys. Reuse depends on the corresponding outputs remaining in the Nix store or a binary cache.

## How it works

```mermaid
flowchart TD
    flake["flake.nix"]
    flake --> graphNix["graph.nix<br/>ws.direct / ws.deps / ws.rdeps"]
    flake --> workspace["workspace.nix<br/>mkWorkspace"]
    inputs["Cargo.toml + Cargo.lock"] --> workspace

    workspace --> cargo["cargo.nix<br/>local target discovery"]
    cargo --> graphNix
    workspace --> graphNix

    workspace --> units["units.nix<br/>Cargo metadata + unit graph"]
    units --> unitGraph["ws.unitGraph"]

    workspace --> planNix["plan.nix<br/>base and target planners<br/>restricted recursive Nix"]
    units --> planNix
    planNix --> plans["ws.plans<br/>per-target planner JSON"]
    planNix --> drvs["unit derivations"]
    drvs -->|builder| driver["driver.nix<br/>normal sandbox"]
    plans --> outputOf["builtins.outputOf"]
    drvs --> outputOf
    outputOf --> packages["ws.packages<br/>ws.checks"]
```

1. **Discover targets.** At evaluation time, Glaze reads workspace and path-dependency manifests to expose public targets and local dependency queries. `ws.direct` lists direct local dependencies. `ws.deps "hello-bin"` and `ws.rdeps "greeting"` return sorted transitive closures including the starting target. These queries include inactive optional path dependencies. Cargo dependencies from registries and Git do not appear in the evaluation-time graph.
2. **Resolve compilation units.** nixpkgs vendors locked registry and Git sources. [units.nix](units.nix) converts `cargo metadata` and `cargo build --workspace --release --unit-graph` output against manifests and empty entry points, using `--frozen` when a lockfile is present. The native helper compiled by [driver.nix](driver.nix) runs Cargo and captures its output. Editing Rust source contents does not invalidate this step. `ws.unitGraph` exposes the resolved units as a JSON derivation.
3. **Generate derivations.** [plan.nix](plan.nix) runs in a restricted recursive Nix environment. One base planner creates derivations for third-party units. Each public target has a planner that creates only its own build, Clippy and rustfmt derivations and reads dependency `.drv` files produced by other planners or the base planner. Editing an unrelated target leaves a planner's inputs unchanged.
4. **Build on demand.** `builtins.outputOf` requests the output of a generated derivation. The helper from [driver.nix](driver.nix) executes one unit in a normal sandbox. Build scripts and procedural macros do not receive recursive Nix access.

Cargo's unit graph requires `-Z unstable-options`. Glaze sets `RUSTC_BOOTSTRAP=1` only for the Cargo planning process, not for compilation or build scripts.

## Benchmark

`nix run ./tests#bench -- 100` generates a workspace with one core library and 100 leaf crates, builds all packages, edits one leaf, and measures the rebuild:

```sh
nix run ./tests#bench -- 100
```

On the development machine, editing one leaf changed 1 of 101 package derivations, 2 of 202 check derivations, and 3 of 303 unit plan entries, and rebuilt the leaf package in 0.53 seconds. See [Testing](tests/README.md) for the full output and the evaluation-time floor that limits wall-clock speedup for tiny crates.

## Configuration

`mkWorkspace` defaults to `pkgs.rustc`, `pkgs.cargo`, `pkgs.clippy`, `pkgs.rustfmt` and `pkgs.nix`. Glaze compiles its build helper with the selected `rustc`. You can supply a different toolchain, for example from [rust-overlay](https://github.com/oxalica/rust-overlay):

```nix
let
  toolchain = pkgs.rust-bin.stable.latest.minimal.override {
    extensions = [ "clippy" "rustfmt" ];
  };
in inputs.glaze.lib.mkWorkspace {
  inherit pkgs;
  src = ./.;
  rustc = toolchain;
  cargo = toolchain;
  clippy = toolchain;
  rustfmt = toolchain;
  features = [ "my-app/json" ];
  noDefaultFeatures = true;
}
```

- Registry downloads use locked checksums. Git dependencies use locked revisions and must be accessible to Nix during evaluation. `extraRegistries` follows the nixpkgs `importCargoLock` interface.
- `src` must contain `Cargo.toml` and, when third-party dependencies are used, `Cargo.lock`. Cargo runs with `--frozen` when the lockfile is present, so a stale lockfile fails the units derivation.

## Limitations

Glaze supports native Rust libraries, binaries, procedural macros and build scripts. Build scripts have separate compile and run units, with support for `OUT_DIR`, `rustc-cfg`, `rustc-check-cfg`, `rustc-env` and basic linker directives. Cross-compilation, `links` / `DEP_*` propagation, arbitrary native build tools, path patches through `[patch]`, and full Cargo profile and directive compatibility are not yet supported. Each target planner is a separate derivation, so cold builds of deep dependency chains add planner startup overhead compared with a single global plan.

Nix 2.35 may print `Ignoring dynamic derivation ... while querying missing paths`. This warning concerns the preliminary missing-path query, not execution of the build.

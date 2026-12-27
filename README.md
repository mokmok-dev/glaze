# Glaze

Glaze builds Rust workspaces one Cargo compilation unit at a time using [Nix Dynamic Derivations](https://nix.dev/manual/nix/latest/development/experimental-features.html#xp-feature-dynamic-derivations). Cargo resolves dependencies and features. Nix schedules the builds and caches each unit separately.

Glaze has **no flake inputs** and no interpreter or wrapper-script dependencies. You supply nixpkgs and the Rust toolchain. You don't need to commit `metadata.json` or enable Import From Derivation (IFD).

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
    packages = ws.packages // { inherit (ws) plan; };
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
nix build .#plan            # result contains a JSON map of names to .drv paths
```

## What gets rebuilt?

The example's `hello` package contains both `src/lib.rs` and `src/main.rs`. Glaze exposes them separately: `hello-bin` depends on `hello-lib`, which depends on `greeting`.

| Package | Checks | Artifact |
| --- | --- | --- |
| `hello-lib` | `hello-lib-clippy`, `hello-lib-rustfmt` | `lib/libhello.rlib` |
| `hello-bin` | `hello-bin-clippy`, `hello-bin-rustfmt` | `bin/hello` |
| `greeting` | `greeting-clippy`, `greeting-rustfmt` | `lib/libgreeting.rlib` |

Editing only `main.rs` changes the binary and its two checks, not the library or its consumers. Other files shared by both targets can invalidate both. Build scripts conservatively receive the entire package because they can read files outside their entry point.

Clippy reuses compiled dependencies and treats warnings as errors. rustfmt runs with `--check` and needs no compiled dependencies. Glaze does not generate checks for third-party crates.

A lockfile or feature change can rerun the planner without recompiling unaffected units. To inspect cache keys, compare the generated paths **inside `ws.plan`**, not `ws.packages.<name>.drvPath`. The latter identifies a wrapper that references the workspace plan. Reuse depends on the corresponding outputs remaining in the Nix store or a binary cache.

## How it works

1. **Discover targets.** At evaluation time, Glaze reads manifests and the lockfile to expose public targets and dependency queries. `ws.direct` lists direct dependencies. `ws.deps "hello-bin"` and `ws.rdeps "greeting"` return sorted transitive closures including the starting target. These queries can include inactive optional dependencies.
2. **Resolve compilation units.** nixpkgs vendors locked registry and Git sources. [units.nix](units.nix) converts `cargo metadata` and `cargo build --workspace --release --unit-graph` output into Glaze's unit table against manifests and empty entry points, using `--frozen` when a lockfile is present. The native helper compiled by [driver.nix](driver.nix) runs Cargo and captures its output. Editing Rust source contents does not invalidate this step. `ws.unitGraph` exposes the resolved units as a JSON derivation.
3. **Generate derivations.** [plan.nix](plan.nix) runs once in a restricted recursive Nix environment. Nix creates the derivations for the units Cargo selected. Each unit references its own sources, tools and dependencies rather than the entire workspace plan.
4. **Build on demand.** `builtins.outputOf` requests the output of a generated derivation. The helper from [driver.nix](driver.nix) executes one unit in a normal sandbox. Build scripts and procedural macros do not receive recursive Nix access.

Cargo's unit graph requires `-Z unstable-options`. Glaze sets `RUSTC_BOOTSTRAP=1` only for the Cargo planning process, not for compilation or build scripts.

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

- `cargoToml` and `cargoLock` override the default file paths. Parsed attribute sets are also accepted with `src`; a parsed lockfile must match the file on disk.
- `cargoMetadata` optionally accepts a JSON file or parsed attribute set for target discovery. Cargo's unit graph still determines the actual build.
- Registry downloads use locked checksums. Git dependencies use locked revisions and must be accessible to Nix during evaluation. `extraRegistries` follows the nixpkgs `importCargoLock` interface.

### Explicit targets

To skip Cargo resolution, declare the targets directly. Glaze uses the same dynamic build pipeline. For graph queries alone, use `inputs.glaze.lib.graph targets`.

```nix
inputs.glaze.lib.mkWorkspace {
  inherit pkgs;
  targets = {
    greeting.src = ./greeting/src;
    hello = { type = "bin"; src = ./hello/src; deps = [ "greeting" ]; };
  };
}
```

## Limitations

Glaze supports native Rust libraries, binaries, procedural macros and build scripts. Build scripts have separate compile and run units, with support for `OUT_DIR`, `rustc-cfg`, `rustc-check-cfg`, `rustc-env` and basic linker directives. Cross-compilation, `links` / `DEP_*` propagation, arbitrary native build tools and full Cargo profile and directive compatibility are not yet supported.

Nix 2.35 may print `Ignoring dynamic derivation ... while querying missing paths`. This warning concerns the preliminary missing-path query, not execution of the build.

{ pkgs, nixpkgs, repo, mode ? "workspace", extraTools ? [ ] }:
let
  inherit (pkgs) lib;
  discard = builtins.unsafeDiscardStringContext;
  tools = [
    pkgs.nix
    pkgs.cargo
    pkgs.rustc
    pkgs.rustfmt
    pkgs.clippy
    pkgs.stdenvNoCC
    pkgs.stdenv.cc
    pkgs.coreutils
  ] ++ extraTools;
  toolList = lib.concatMapStringsSep ", " (p: builtins.toJSON (discard "${p}")) tools;
  nixBin = discard "${pkgs.nix}/bin/nix";
  nixpkgsPath = discard "${nixpkgs}";
  repoPath = discard "${repo}";
  rustSource = builtins.toFile "glaze-test-runner-source" (
    ''
      const NIX: &str = "${nixBin}";
      const PKGS: &str = "${nixpkgsPath}";
      const REPO: &str = "${repoPath}";
      const MODE: &str = "${mode}";
      const TOOLS: &[&str] = &[${toolList}];
    '' + ''
      use std::env;
      use std::fs;
      use std::io::Write;
      use std::path::Path;
      use std::process::{self, Command};
      use std::time::Instant;

      fn run_success(command: &mut Command, what: &str) -> Result<String, String> {
          let output = command
              .output()
              .map_err(|error| format!("failed to run {what}: {error}"))?;
          if !output.status.success() {
              let _ = std::io::stderr().write_all(&output.stderr);
              return Err(format!("{what} exited with {}", output.status));
          }
          Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
      }

      fn write(path: &Path, content: &str) -> Result<(), String> {
          if let Some(parent) = path.parent() {
              fs::create_dir_all(parent)
                  .map_err(|error| format!("create {}: {error}", parent.display()))?;
          }
          fs::write(path, content)
              .map_err(|error| format!("write {}: {error}", path.display()))
      }

      fn append(path: &Path, content: &str) -> Result<(), String> {
          let mut existing = fs::read_to_string(path)
              .map_err(|error| format!("read {}: {error}", path.display()))?;
          existing.push_str(content);
          fs::write(path, existing).map_err(|error| format!("write {}: {error}", path.display()))
      }

      fn isolated_nix(store: &str, args: &[&str]) -> Command {
          let mut command = Command::new(NIX);
          command.args([
              "--store", store, "--offline",
              "--extra-experimental-features", "ca-derivations dynamic-derivations recursive-nix",
              "--extra-system-features", "recursive-nix",
              "--option", "allow-import-from-derivation", "false",
          ]);
          command.args(args);
          command
      }

      fn bench_expr(body: &str) -> String {
          format!(
              r#"let
              pkgs = import {PKGS} {{ system = builtins.currentSystem; }};
              glaze = (import {REPO}/flake.nix).outputs {{}};
              src = /. + builtins.getEnv "GLAZE_SRC";
              ws = glaze.lib.mkWorkspace {{ inherit pkgs src; }};
            in {body}"#
          )
      }

      fn bench_build(store: &str, src: &str, body: &str) -> Result<String, String> {
          let expr = bench_expr(body);
          let mut command = isolated_nix(store, &[
              "build", "--impure", "--no-link", "--print-out-paths", "--expr", &expr,
          ]);
          command.env("GLAZE_SRC", src);
          run_success(&mut command, "bench build")
      }

      fn bench_eval(store: &str, src: &str, body: &str) -> Result<String, String> {
          let expr = bench_expr(body);
          let mut command = isolated_nix(store, &[
              "eval", "--impure", "--json", "--expr", &expr,
          ]);
          command.env("GLAZE_SRC", src);
          run_success(&mut command, "bench eval")
      }

      fn plan_paths(store: &Path, link: &str) -> Result<Vec<String>, String> {
          let actual = store.join(link.trim_start_matches('/'));
          let entries = fs::read_dir(&actual)
              .map_err(|error| format!("read {}: {error}", actual.display()))?;
          let mut paths = Vec::new();
          for entry in entries {
              let entry = entry.map_err(|error| format!("read plan entry: {error}"))?;
              let target = fs::read_link(entry.path())
                  .map_err(|error| format!("readlink {}: {error}", entry.path().display()))?;
              let physical = if target.is_absolute() {
                  store.join(target.to_string_lossy().trim_start_matches('/'))
              } else {
                  actual.join(target)
              };
              paths.push(physical.to_string_lossy().into_owned());
          }
          Ok(paths)
      }

      fn merge_plans(store: &Path, link: &str, out: &Path) -> Result<(), String> {
          let paths = plan_paths(store, link)?;
          let list = paths
              .iter()
              .map(|path| format!("\"{path}\""))
              .collect::<Vec<_>>()
              .join(",");
          let expr = r#"let paths = builtins.fromJSON (builtins.getEnv "PLAN_PATHS"); in builtins.foldl' (acc: path: acc // ((builtins.fromJSON (builtins.readFile path)).drvs or { })) { } paths"#;
          let mut command = Command::new(NIX);
          command.args([
              "--extra-experimental-features", "nix-command flakes",
              "eval", "--impure", "--json", "--expr", expr,
          ]).env("PLAN_PATHS", format!("[{list}]"));
          let data = run_success(&mut command, "merge plans")?;
          fs::write(out, data).map_err(|error| format!("write {}: {error}", out.display()))
      }

      fn count_keys(file: &Path) -> Result<u32, String> {
          let expr = r#"let m = builtins.fromJSON (builtins.readFile (builtins.getEnv "FILE")); in builtins.length (builtins.attrNames m)"#;
          let mut command = Command::new(NIX);
          command.args([
              "--extra-experimental-features", "nix-command flakes",
              "eval", "--impure", "--json", "--expr", expr,
          ]).env("FILE", file);
          let text = run_success(&mut command, "count keys")?;
          text.parse().map_err(|error| format!("parse count {text:?}: {error}"))
      }

      fn changed_count(before: &Path, after: &Path) -> Result<u32, String> {
          let expr = r#"let a = builtins.fromJSON (builtins.readFile (builtins.getEnv "BEFORE")); b = builtins.fromJSON (builtins.readFile (builtins.getEnv "AFTER")); in builtins.length (builtins.filter (k: a.''${k} != b.''${k}) (builtins.attrNames a))"#;
          let mut command = Command::new(NIX);
          command.args([
              "--extra-experimental-features", "nix-command flakes",
              "eval", "--impure", "--json", "--expr", expr,
          ]).env("BEFORE", before).env("AFTER", after);
          let text = run_success(&mut command, "changed count")?;
          text.parse().map_err(|error| format!("parse count {text:?}: {error}"))
      }

      fn bench(temp: &Path, store: &Path, store_text: &str, n: usize) -> Result<(), String> {
          if n == 0 {
              return Err("bench requires at least one leaf crate".to_string());
          }
          let src = temp.join("workspace");
          let src_text = src.to_string_lossy().into_owned();
          write(&src.join("Cargo.toml"), r#"[workspace]
members = ["crates/*"]
resolver = "2"

[workspace.package]
version = "0.1.0"
edition = "2021"
"#)?;
          write(&src.join("crates/core/Cargo.toml"), r#"[package]
name = "core"
version.workspace = true
edition.workspace = true
"#)?;
          write(&src.join("crates/core/src/lib.rs"), "pub fn base() -> u32 { 1 }\n")?;
          let mut lock = String::from("version = 3\n\n[[package]]\nname = \"core\"\nversion = \"0.1.0\"\n\n");
          for i in 0..n {
              let dir = src.join(format!("crates/c{i}"));
              write(&dir.join("Cargo.toml"), &format!(
                  "[package]\nname = \"c{i}\"\nversion.workspace = true\nedition.workspace = true\n\n[dependencies]\ncore = {{ path = \"../core\" }}\n"
              ))?;
              write(&dir.join("src/lib.rs"), &format!(
                  "pub fn value() -> u32 {{ core::base() + {i} }}\n"
              ))?;
              lock.push_str(&format!(
                  "[[package]]\nname = \"c{i}\"\nversion = \"0.1.0\"\ndependencies = [\n \"core\",\n]\n\n"
              ));
          }
          write(&src.join("Cargo.lock"), &lock)?;
          let all_body = "pkgs.linkFarm \"all\" (builtins.map (name: { inherit name; path = ws.packages.''${name}; }) (builtins.attrNames ws.packages))";
          let plan_body = "pkgs.linkFarm \"glaze-plans\" (builtins.map (name: { inherit name; path = ws.plans.''${name}; }) (builtins.attrNames ws.plans))";
          let packages_body = "builtins.mapAttrs (_: p: p.drvPath) ws.packages";
          let checks_body = "builtins.mapAttrs (_: p: p.drvPath) ws.checks";

          let start = Instant::now();
          bench_build(store_text, &src_text, all_body)?;
          let full_ms = start.elapsed().as_millis();

          let link = bench_build(store_text, &src_text, plan_body)?;
          let plan_before = temp.join("plan-before.json");
          merge_plans(store, &link, &plan_before)?;
          let packages_before = temp.join("packages-before.json");
          write(&packages_before, &bench_eval(store_text, &src_text, packages_body)?)?;
          let checks_before = temp.join("checks-before.json");
          write(&checks_before, &bench_eval(store_text, &src_text, checks_body)?)?;

          let leaf = n - 1;
          let leaf_src = src.join(format!("crates/c{leaf}/src/lib.rs"));
          append(&leaf_src, "// edit\n")?;
          let packages_after = temp.join("packages-after.json");
          write(&packages_after, &bench_eval(store_text, &src_text, packages_body)?)?;
          let checks_after = temp.join("checks-after.json");
          write(&checks_after, &bench_eval(store_text, &src_text, checks_body)?)?;

          let start = Instant::now();
          bench_build(store_text, &src_text, &format!("ws.packages.c{leaf}"))?;
          let inc_ms = start.elapsed().as_millis();

          append(&leaf_src, "// edit2\n")?;
          let start = Instant::now();
          let link = bench_build(store_text, &src_text, plan_body)?;
          let plan_ms = start.elapsed().as_millis();
          let plan_after = temp.join("plan-after.json");
          merge_plans(store, &link, &plan_after)?;

          let packages_total = count_keys(&packages_before)?;
          let checks_total = count_keys(&checks_before)?;
          let packages_changed = changed_count(&packages_before, &packages_after)?;
          let checks_changed = changed_count(&checks_before, &checks_after)?;
          let plan_total = count_keys(&plan_before)?;
          let plan_changed = changed_count(&plan_before, &plan_after)?;
          println!("targets: {packages_total} packages, {checks_total} checks");
          println!("full build: {full_ms}ms");
          println!("incremental build after editing c{leaf}: {inc_ms}ms");
          println!("planner rebuild after edit: {plan_ms}ms");
          println!("changed package derivations: {packages_changed}/{packages_total}");
          println!("changed check derivations: {checks_changed}/{checks_total}");
          println!("changed unit plan entries: {plan_changed}/{plan_total}");
          println!(
              "cache invalidation reduction: {}x packages, {}x checks",
              packages_total / packages_changed.max(1),
              checks_total / checks_changed.max(1),
          );
          Ok(())
      }

      fn execute() -> Result<(), String> {
          let args: Vec<String> = env::args().collect();
          let first = args.get(1).map(String::as_str);
          let mode = match first {
              Some("workspace") | Some("external") | Some("bench") => first.unwrap(),
              _ => MODE,
          };
          let n = if mode == "bench" {
              args.iter()
                  .skip(1)
                  .filter_map(|arg| arg.parse::<usize>().ok())
                  .next()
                  .unwrap_or(100)
          } else {
              0
          };
          let temp = env::temp_dir().join(format!("glaze-test-{}", process::id()));
          if temp.exists() {
              let _ = fs::remove_dir_all(&temp);
          }
          fs::create_dir_all(&temp).map_err(|error| format!("create temp: {error}"))?;
          let store = temp.join("store");
          let store_text = store.to_string_lossy().into_owned();
          let result = (|| -> Result<(), String> {
              let mut copy = Command::new(NIX);
              copy.args([
                  "--extra-experimental-features", "nix-command flakes",
                  "copy", "--quiet", "--no-check-sigs", "--to", &store_text,
              ]);
              for path in TOOLS {
                  copy.arg(path);
              }
              run_success(&mut copy, "nix copy toolchain")?;
              if mode == "bench" {
                  return bench(&temp, &store, &store_text, n);
              }
              let expr = if mode == "external" {
                  format!(
                      r#"let pkgs = import {PKGS} {{ system = builtins.currentSystem; }};
                      glaze = (import {REPO}/flake.nix).outputs {{}};
                      in import {REPO}/tests/external.nix {{ inherit pkgs; glaze = glaze.lib; }}"#
                  )
              } else {
                  format!(
                      r#"let pkgs = import {PKGS} {{ system = builtins.currentSystem; }};
                      glaze = (import {REPO}/flake.nix).outputs {{}};
                      in import {REPO}/tests {{ inherit pkgs; glaze = glaze.lib; }}"#
                  )
              };
              let mut command = isolated_nix(&store_text, &[
                  "build", "--impure", "--no-link", "--print-out-paths", "--expr", &expr,
              ]);
              let output = run_success(&mut command, "isolated test build")?;
              println!("{mode}: {output}");
              Ok(())
          })();
          let _ = fs::remove_dir_all(&temp);
          result
      }

      fn main() {
          if let Err(message) = execute() {
              eprintln!("glaze-test: {message}");
              process::exit(1);
          }
      }
    ''
  );
in derivation {
  name = "glaze-test-${mode}";
  system = pkgs.stdenv.buildPlatform.system;
  builder = "${pkgs.rustc}/bin/rustc";
  args = [ "--edition" "2021" "-O" rustSource "-o" (builtins.placeholder "out") ];
  PATH = "${pkgs.stdenv.cc}/bin:${pkgs.coreutils}/bin";
  GLAZE_DEPS = lib.concatStringsSep " " (map (p: "${p}") (tools ++ [ nixpkgs repo ]));
}

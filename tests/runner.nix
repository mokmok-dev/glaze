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
  rustSource = builtins.toFile "glaze-test-runner.rs" (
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
      use std::process::{self, Command};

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

      fn execute() -> Result<(), String> {
          let args: Vec<String> = env::args().collect();
          let mode = args.get(1).map(String::as_str).unwrap_or(MODE);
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
              let output = run_success(
                  Command::new(NIX).args([
                      "--store", &store_text, "--offline",
                      "--extra-experimental-features", "ca-derivations dynamic-derivations recursive-nix",
                      "--extra-system-features", "recursive-nix",
                      "--option", "allow-import-from-derivation", "false",
                      "build", "--impure", "--no-link", "--print-out-paths", "--expr", &expr,
                  ]),
                  "isolated test build",
              )?;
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

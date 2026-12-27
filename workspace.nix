{
  pkgs, rustc ? pkgs.rustc, targets ? null,
  clippy ? pkgs.clippy, rustfmt ? pkgs.rustfmt,
  src ? if builtins.isPath cargoToml then builtins.dirOf cargoToml else throw "glaze: specify src",
  cargoToml ? null,
  cargoLock ? if builtins.pathExists (src + "/Cargo.lock") then src + "/Cargo.lock" else null,
  cargoMetadata ? null,
}:
let
  definitions = if targets != null then targets else import ./cargo.nix {
    inherit (pkgs) lib;
    inherit src cargoLock cargoMetadata;
    cargoToml = if cargoToml == null then src + "/Cargo.toml" else cargoToml;
  };
  graph = import ./graph.nix definitions;
  crateName = name: definitions.${name}.crateName or name;
  crates = builtins.mapAttrs (name: target:
    let
      isBin = (target.type or "lib") == "bin";
      kind = if isBin then "bin" else "rlib";
      root = target.root or (if isBin then "main.rs" else "lib.rs");
      output = if isBin then "bin/${crateName name}" else "lib/lib${crateName name}.rlib";
      libraries = builtins.filter (dep: dep != name) (graph.deps name);
      flags = [
        "--crate-name" (crateName name) "--crate-type" kind "--edition" (target.edition or "2021")
        "-C" "opt-level=3" "-C" "metadata=${name}"
      ] ++ builtins.concatMap (feature: [ "--cfg" "feature=${builtins.toJSON feature}" ]) (target.features or [ ])
        ++ builtins.concatMap (dep: [ "--extern" "${target.aliases.${dep} or (crateName dep)}=${packages.${dep}}/lib/lib${crateName dep}.rlib" ]) graph.direct.${name}
        ++ builtins.concatMap (dep: [ "-L" "dependency=${packages.${dep}}/lib" ]) libraries;
      # Copy just this crate, not the enclosing flake store path.
      src = builtins.path {
        path = target.src;
        name = "source";
        filter = path: _: !(builtins.elem path (target.exclude or [ ]));
      };
      check = tool: command: pkgs.runCommand "glaze-${name}-${tool}" { } ''
        cd ${src}
        ${command}
        touch "$out"
      '';
      package = pkgs.stdenv.mkDerivation {
        inherit src;
        name = "glaze-${name}";
        nativeBuildInputs = [ rustc ];
        strictDeps = true;
        dontConfigure = true;
        buildPhase = ''
          rustc ${pkgs.lib.escapeShellArgs flags} --remap-path-prefix="$PWD"=. \
            -o "$TMPDIR/${name}.artifact" ${pkgs.lib.escapeShellArg root}
        '';
        installPhase = ''
          install -Dm${if isBin then "755" else "644"} "$TMPDIR/${name}.artifact" "$out/${output}"
        '';
      };
    in {
      inherit package;
      checks = {
        "${name}-clippy" = check "clippy" ''
          ${clippy}/bin/clippy-driver --sysroot "$(${rustc}/bin/rustc --print sysroot)" \
            ${pkgs.lib.escapeShellArgs flags} -D warnings --emit=metadata \
            -o "$TMPDIR/check.rmeta" ${pkgs.lib.escapeShellArg root}
        '';
        "${name}-rustfmt" = check "rustfmt" ''
          ${rustfmt}/bin/rustfmt --check --edition ${pkgs.lib.escapeShellArg (target.edition or "2021")} \
            ${pkgs.lib.escapeShellArg root}
        '';
      };
    }
  ) definitions;
  packages = builtins.mapAttrs (_: crate: crate.package) crates;
  checks = pkgs.lib.concatMapAttrs (_: crate: crate.checks) crates;
in
graph // { inherit packages checks; }

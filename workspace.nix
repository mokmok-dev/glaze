{
  pkgs, rustc ? pkgs.rustc, targets ? null,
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
  packages = builtins.mapAttrs (name: target:
    let
      isBin = (target.type or "lib") == "bin";
      kind = if isBin then "bin" else "rlib";
      root = target.root or (if isBin then "main.rs" else "lib.rs");
      output = if isBin then "bin/${name}" else "lib/lib${name}.rlib";
      libraries = builtins.filter (dep: dep != name) (graph.deps name);
      flags = [
        "--crate-name" (target.crateName or name) "--crate-type" kind "--edition" (target.edition or "2021")
        "-C" "opt-level=3" "-C" "metadata=${name}"
      ] ++ builtins.concatMap (feature: [ "--cfg" "feature=${builtins.toJSON feature}" ]) (target.features or [ ])
        ++ builtins.concatMap (dep: [ "--extern" "${target.aliases.${dep} or dep}=${packages.${dep}}/lib/lib${dep}.rlib" ]) graph.direct.${name}
        ++ builtins.concatMap (dep: [ "-L" "dependency=${packages.${dep}}/lib" ]) libraries;
    in pkgs.stdenv.mkDerivation {
      name = "glaze-${name}";
      # Copy just this crate, not the enclosing flake store path.
      src = builtins.path { path = target.src; name = "source"; };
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
    }
  ) definitions;
in
graph // { inherit packages; }

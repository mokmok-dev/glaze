{
  pkgs, rustc ? pkgs.rustc, cargo ? pkgs.cargo, clippy ? pkgs.clippy,
  rustfmt ? pkgs.rustfmt, nix ? pkgs.nix,
  src,
  extraRegistries ? { },
  features ? [ ], noDefaultFeatures ? false,
}:
let
  inherit (pkgs) lib;
  definitions = import ./cargo.nix { inherit lib src; };
  graph = import ./graph.nix definitions;
  public = definitions;
  byPackage = builtins.groupBy (t: t.package) (builtins.attrValues public);
  clean = path: _: !(builtins.elem (builtins.baseNameOf path) [ ".git" "target" "result" ]);
  directories = lib.unique (map (t: toString (src + "/${t.directory}")) (builtins.attrValues public));
  sources = builtins.mapAttrs (name: t:
    let
      dir = src + "/${t.directory}";
      otherRoots = map (p: toString (dir + "/${p}")) (builtins.filter (p: p != builtins.head t.roots)
        (map (other: builtins.head other.roots) byPackage.${t.package}));
      copy = extra: builtins.path {
        path = dir;
        name = "source";
        filter = path: type: clean path type && extra path type &&
          (type != "directory" || !(builtins.elem path directories));
      };
    in {
      source = copy (path: _: !(builtins.elem path otherRoots) && builtins.baseNameOf path != "Cargo.lock");
      package = t.package;
      target = t.crateName or name;
      kind = t.type or "lib";
    } // lib.optionalAttrs (t.build or false) {
      # Build scripts may inspect the entire package, not just their Rust root.
      buildSource = copy (_: _: true);
    }
  ) public;
  manifests = builtins.path {
    path = src;
    name = "cargo-manifests";
    filter = path: type: if type == "directory" then clean path type else builtins.baseNameOf path == "Cargo.toml";
  };
  roots = lib.unique (builtins.concatMap (t: map (path: "${t.directory}/${path}") t.roots) (builtins.attrValues public));
  lockFile = if builtins.pathExists (src + "/Cargo.lock") then src + "/Cargo.lock" else null;
  vendor = pkgs.rustPlatform.importCargoLock {
    lockFileContents = builtins.readFile lockFile;
    allowBuiltinFetchGit = true;
    inherit extraRegistries;
  };
  driver = pkgs.runCommand "glaze-driver" {
    nativeBuildInputs = [ rustc pkgs.stdenv.cc ];
  } ''
    mkdir -p "$out/bin"
    rustc --edition 2021 -O ${./driver.rs} -o "$out/bin/glaze-driver"
  '';
  tools = { inherit rustc clippy rustfmt driver; inherit (pkgs) coreutils; cc = pkgs.stdenv.cc; };
  cargoFlags = lib.concatMapStringsSep " " lib.escapeShellArg
    (lib.optional noDefaultFeatures "--no-default-features"
      ++ lib.optionals (features != [ ]) [ "--features" (lib.concatStringsSep "," features) ]);
  units = pkgs.runCommand "glaze-cargo-units.json" {
    nativeBuildInputs = [ cargo rustc ];
    entries = builtins.concatStringsSep "\n" roots;
    inherit cargoFlags;
  } ''
    cp -R ${manifests} workspace
    chmod -R u+w workspace
    cd workspace
    cp -f ${src + "/Cargo.toml"} Cargo.toml
    export CARGO_HOME="$TMPDIR/cargo-home"
    ${if lockFile == null then "" else ''
      cp ${vendor}/Cargo.lock Cargo.lock
      cp -R ${vendor}/.cargo .
      ln -s ${vendor} cargo-vendor-dir
    ''}
    while IFS= read -r entry; do
      [ -z "$entry" ] && continue
      case "$entry" in
        /*|Cargo.toml|Cargo.lock|..|../*|*/..|*/../*)
          echo "glaze: invalid workspace entry $entry" >&2
          exit 1
          ;;
      esac
      mkdir -p "$(dirname "$entry")"
      : > "$entry"
    done <<< "$entries"
    policy=offline
    [ -f Cargo.lock ] && policy=frozen
    cargo metadata --$policy --format-version 1 $cargoFlags > metadata.json
    RUSTC_BOOTSTRAP=1 cargo build --workspace --release --$policy -Z unstable-options --unit-graph $cargoFlags > unit-graph.json
    GLAZE_METADATA="$PWD/metadata.json" \
    GLAZE_GRAPH="$PWD/unit-graph.json" \
    GLAZE_WORKSPACE="$PWD" \
    GLAZE_VENDOR="${if lockFile == null then "" else "${vendor}"}" \
      ${nix}/bin/nix-instantiate --eval --strict --json --option allow-import-from-derivation false ${./units.nix} > "$out"
  '';
  planDrv = name: extra: pkgs.runCommand "glaze-plan-${name}.json" ({
    requiredSystemFeatures = [ "recursive-nix" ];
    toolPaths = builtins.toJSON tools;
    extension = pkgs.stdenv.hostPlatform.extensions.sharedLibrary;
    host = pkgs.stdenv.hostPlatform.rust.rustcTarget;
    unitFile = units;
  } // extra) ''
    NIX_CONFIG="extra-experimental-features = ca-derivations dynamic-derivations recursive-nix" \
      ${nix}/bin/nix-instantiate --eval --strict --json --read-write-mode \
      --option allow-import-from-derivation false ${./plan.nix} > "$out"
  '';
  basePlan = planDrv "base" { mode = "external"; };
  planners = builtins.listToAttrs (map (name:
    let
      t = sources.${name};
      closure = builtins.filter (k: public ? ${k}) (graph.deps name);
      deps = builtins.filter (k: k != name) graph.direct.${name};
    in lib.nameValuePair name (planDrv name {
      mode = "target";
      rootKey = name;
      rootIdentity = builtins.toJSON [ t.package t.target (if t.kind == "bin" then "bin" else "lib") ];
      basePlanFile = basePlan;
      passAsFile = [ "sourcesJson" "depPlansJson" ];
      sourcesJson = builtins.toJSON (builtins.listToAttrs (map (k: lib.nameValuePair k sources.${k}) closure));
      depPlansJson = builtins.toJSON (builtins.listToAttrs (map (k: lib.nameValuePair k "${planners.${k}}") deps));
    })
  ) (builtins.attrNames public));
  expose = planFor: key:
    let
      system = pkgs.stdenv.buildPlatform.system;
      generator = derivation {
        inherit system;
        name = "glaze-${key}.drv";
        __contentAddressed = true;
        outputHashMode = "text";
        outputHashAlgo = "sha256";
        builder = "${pkgs.bashNonInteractive}/bin/bash";
        args = [ "-c" ''
          ${nix}/bin/nix-instantiate --eval --raw --expr '
            let
              p = builtins.fromJSON (builtins.readFile (builtins.getEnv "GLAZE_PLAN"));
              drvs = p.drvs or { };
              key = builtins.getEnv "GLAZE_KEY";
            in
              if drvs ? ''${key} then builtins.readFile drvs.''${key}
              else throw "glaze: no active Cargo unit for ''${key}; check required features"
          ' > "$out"
        '' ];
        GLAZE_PLAN = planFor;
        GLAZE_KEY = key;
      };
      result = if builtins ? outputOf then builtins.outputOf generator.outPath "out"
        else throw "glaze: enable dynamic-derivations, ca-derivations and recursive-nix (see README)";
    in derivation {
      inherit system;
      name = "glaze-${key}";
      __contentAddressed = true;
      builder = "${pkgs.coreutils}/bin/ln";
      args = [ "-s" result (builtins.placeholder "out") ];
    };
  packages = builtins.mapAttrs (key: _: expose planners.${key} key) public;
  checks = lib.concatMapAttrs (key: _: {
    "${key}-clippy" = expose planners.${key} "${key}-clippy";
    "${key}-rustfmt" = expose planners.${key} "${key}-rustfmt";
  }) public;
in graph // { inherit packages checks; plans = planners; unitGraph = units; }

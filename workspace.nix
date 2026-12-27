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
  tools = { inherit rustc clippy rustfmt; inherit (pkgs) coreutils python3; cc = pkgs.stdenv.cc; };
  units = pkgs.runCommand "glaze-cargo-units.json" {
    nativeBuildInputs = [ cargo rustc pkgs.python3 ];
    entries = builtins.toJSON roots;
    featureArgs = builtins.toJSON (lib.optional noDefaultFeatures "--no-default-features"
      ++ lib.optionals (features != [ ]) [ "--features" (lib.concatStringsSep "," features) ]);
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
    python3 ${./units.py} > "$out"
  '';
  planDrv = name: extra: pkgs.runCommand "glaze-plan-${name}.json" ({
    requiredSystemFeatures = [ "recursive-nix" ];
    toolPaths = builtins.toJSON tools;
    compiler = builtins.path { path = ./compile.py; name = "compile.py"; };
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
      deps = builtins.filter (k: k != name) closure;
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
        builder = "${pkgs.python3}/bin/python3";
        args = [ "-c" ''
          import json, sys
          with open(sys.argv[1]) as plan:
              drvs = json.load(plan)["drvs"]
          drv = drvs.get(sys.argv[2])
          if not drv:
              sys.exit(f'glaze: no active Cargo unit for {sys.argv[2]}; check required features')
          with open(drv, 'rb') as src, open(sys.argv[3], 'wb') as out:
              out.write(src.read())
        '' planFor key (builtins.placeholder "out") ];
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

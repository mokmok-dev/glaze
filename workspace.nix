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
  driver = import ./driver.nix { inherit pkgs rustc; };
  tools = { inherit rustc clippy rustfmt driver; inherit (pkgs) coreutils; cc = pkgs.stdenv.cc; };
  featureArgs = lib.optional noDefaultFeatures "--no-default-features"
    ++ lib.optionals (features != [ ]) [ "--features" (lib.concatStringsSep "," features) ];
  units = derivation {
    name = "glaze-cargo-units.json";
    system = pkgs.stdenv.buildPlatform.system;
    builder = driver;
    args = [ "units" "${./units.nix}" "${nix}/bin/nix-instantiate" ];
    PATH = "${cargo}/bin:${rustc}/bin:${pkgs.stdenv.cc}/bin:${pkgs.coreutils}/bin";
    GLAZE_MANIFESTS = "${manifests}";
    GLAZE_MANIFEST = "${src + "/Cargo.toml"}";
    GLAZE_LOCK = if lockFile == null then "" else "${lockFile}";
    GLAZE_VENDOR = if lockFile == null then "" else "${vendor}";
    GLAZE_ROOTS = lib.concatStringsSep "\n" roots;
    GLAZE_FEATURE_ARGS = lib.concatStringsSep "\n" featureArgs;
  };
  planDrv = name: extra: derivation ({
    name = "glaze-plan-${name}.json";
    system = pkgs.stdenv.buildPlatform.system;
    requiredSystemFeatures = [ "recursive-nix" ];
    builder = driver;
    args = [
      "capture"
      "${nix}/bin/nix-instantiate"
      "--eval" "--strict" "--json" "--read-write-mode"
      "--option" "allow-import-from-derivation" "false"
      "${./plan.nix}"
    ];
    NIX_CONFIG = "extra-experimental-features = ca-derivations dynamic-derivations recursive-nix";
    toolPaths = builtins.toJSON tools;
    extension = pkgs.stdenv.hostPlatform.extensions.sharedLibrary;
    host = pkgs.stdenv.hostPlatform.rust.rustcTarget;
    unitFile = "${units}";
  } // extra);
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
        builder = driver;
        args = [
          "capture" "${nix}/bin/nix-instantiate"
          "--eval" "--raw" "--strict"
          "--option" "allow-import-from-derivation" "false"
          "--expr" ''
            let
              p = builtins.fromJSON (builtins.readFile (builtins.getEnv "GLAZE_PLAN"));
              drvs = p.drvs or { };
              key = builtins.getEnv "GLAZE_KEY";
            in
              if drvs ? ''${key} then builtins.readFile drvs.''${key}
              else throw "glaze: no active Cargo unit for ''${key}; check required features"
          ''
        ];
        GLAZE_PLAN = "${planFor}";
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

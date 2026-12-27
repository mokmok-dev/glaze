{
  pkgs, rustc ? pkgs.rustc, cargo ? pkgs.cargo, clippy ? pkgs.clippy,
  rustfmt ? pkgs.rustfmt, nix ? pkgs.nix, targets ? null,
  src ? if builtins.isPath cargoToml then builtins.dirOf cargoToml else throw "glaze: specify src",
  cargoToml ? null,
  cargoLock ? if builtins.pathExists (src + "/Cargo.lock") then src + "/Cargo.lock" else null,
  cargoMetadata ? null, extraRegistries ? { },
  features ? [ ], noDefaultFeatures ? false,
}:
let
  inherit (pkgs) lib;
  manual = targets != null;
  definitions = if manual then targets else import ./cargo.nix {
    inherit lib src cargoLock cargoMetadata;
    cargoToml = if cargoToml == null then src + "/Cargo.toml" else cargoToml;
  };
  graph = import ./graph.nix definitions;
  public = lib.filterAttrs (_: t: !(t.external or false)) definitions;
  byPackage = builtins.groupBy (t: t.package) (builtins.attrValues public);
  clean = path: _: !(builtins.elem (builtins.baseNameOf path) [ ".git" "target" "result" ]);
  directories = lib.unique (map (t: toString (src + "/${t.directory}")) (builtins.attrValues public));
  sources = builtins.mapAttrs (name: t:
    let
      dir = if manual then t.src else src + "/${t.directory}";
      otherRoots = if manual then t.exclude or [ ] else
        map (p: toString (dir + "/${p}")) (builtins.filter (p: p != builtins.head t.roots)
          (map (other: builtins.head other.roots) byPackage.${t.package}));
      copy = extra: builtins.path {
        path = dir;
        name = "source";
        filter = path: type: clean path type && extra path type &&
          (manual || type != "directory" || !(builtins.elem path directories));
      };
      bin = (t.type or "lib") == "bin";
    in {
      source = copy (path: _: !(builtins.elem path otherRoots) && builtins.baseNameOf path != "Cargo.lock");
      package = if manual then name else t.package;
      target = t.crateName or name;
      kind = t.type or "lib";
    } // (if manual then {
      root = t.root or (if bin then "main.rs" else "lib.rs");
      edition = t.edition or "2021";
      features = t.features or [ ];
      deps = map (dep: { id = dep; alias = t.aliases.${dep} or (definitions.${dep}.crateName or dep); }) graph.direct.${name};
    } else lib.optionalAttrs (builtins.length t.roots > 1) {
      # Build scripts may inspect the entire package, not just their Rust root.
      buildSource = copy (_: _: true);
    })
  ) public;
  manifest = if cargoToml == null then src + "/Cargo.toml"
    else if !builtins.isAttrs cargoToml then cargoToml
    else if builtins.pathExists (src + "/Cargo.toml") && builtins.fromTOML (builtins.readFile (src + "/Cargo.toml")) == cargoToml
    then src + "/Cargo.toml"
    else (pkgs.formats.toml { }).generate "Cargo.toml" cargoToml;
  manifests = builtins.path {
    path = src;
    name = "cargo-manifests";
    filter = path: type: if type == "directory" then clean path type else builtins.baseNameOf path == "Cargo.toml";
  };
  roots = lib.unique (builtins.concatMap (t: map (path: "${t.directory}/${path}") t.roots) (builtins.attrValues public));
  lockFile = if !builtins.isAttrs cargoLock then cargoLock
    else if builtins.fromTOML (builtins.readFile (src + "/Cargo.lock")) == cargoLock then src + "/Cargo.lock"
    else throw "glaze: provide a Cargo.lock path matching the parsed lockfile";
  vendor = pkgs.rustPlatform.importCargoLock {
    lockFileContents = builtins.readFile lockFile;
    allowBuiltinFetchGit = true;
    inherit extraRegistries;
  };
  driver = import ./driver.nix { inherit pkgs rustc; };
  tools = { inherit rustc clippy rustfmt driver; inherit (pkgs) coreutils; cc = pkgs.stdenv.cc; };
  cargoFlags = lib.optional noDefaultFeatures "--no-default-features"
    ++ lib.optionals (features != [ ]) [ "--features" (lib.concatStringsSep "," features) ];
  units = derivation {
    name = "glaze-cargo-units.json";
    system = pkgs.stdenv.buildPlatform.system;
    builder = driver;
    args = [ "units" "${./units.nix}" "${nix}/bin/nix-instantiate" ];
    PATH = "${cargo}/bin:${rustc}/bin:${pkgs.stdenv.cc}/bin:${pkgs.coreutils}/bin";
    GLAZE_MANIFESTS = "${manifests}";
    GLAZE_MANIFEST = "${manifest}";
    GLAZE_LOCK = if cargoLock == null then "" else "${lockFile}";
    GLAZE_VENDOR = if cargoLock == null then "" else "${vendor}";
    GLAZE_ROOTS = lib.concatStringsSep "\n" roots;
    GLAZE_FEATURE_ARGS = lib.concatStringsSep "\n" cargoFlags;
  };
  # One recursive evaluation creates the complete DAG. It only instantiates
  # derivations; untrusted build scripts run later in ordinary sandboxes.
  plan = derivation {
    name = "glaze-plan.json";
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
    toolPaths = builtins.toJSON tools;
    sourcesJson = builtins.toJSON sources;
    passAsFile = [ "sourcesJson" ];
    unitFile = if manual then "" else "${units}";
    extension = pkgs.stdenv.hostPlatform.extensions.sharedLibrary;
    host = pkgs.stdenv.hostPlatform.rust.rustcTarget;
  };
  expose = key:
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
              plan = builtins.fromJSON (builtins.readFile (builtins.getEnv "GLAZE_PLAN"));
              key = builtins.getEnv "GLAZE_KEY";
            in
              if plan ? ''${key} then builtins.readFile plan.''${key}
              else throw "glaze: no active Cargo unit for ''${key}; check required features"
          ''
        ];
        GLAZE_PLAN = "${plan}";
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
  packages = builtins.mapAttrs (key: _: expose key) public;
  checks = lib.concatMapAttrs (key: _: {
    "${key}-clippy" = expose "${key}-clippy";
    "${key}-rustfmt" = expose "${key}-rustfmt";
  }) public;
in graph // { inherit packages checks plan; } // lib.optionalAttrs (!manual) { unitGraph = units; }

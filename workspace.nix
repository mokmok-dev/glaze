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
    cp -f ${manifest} Cargo.toml
    export CARGO_HOME="$TMPDIR/cargo-home"
    ${if cargoLock == null then "" else ''
      cp ${vendor}/Cargo.lock Cargo.lock
      cp -R ${vendor}/.cargo .
      ln -s ${vendor} cargo-vendor-dir
    ''}
    python3 ${./units.py} > "$out"
  '';
  # One recursive evaluation creates the complete DAG. It only instantiates
  # derivations; untrusted build scripts run later in ordinary sandboxes.
  plan = pkgs.runCommand "glaze-plan.json" {
    requiredSystemFeatures = [ "recursive-nix" ];
    toolPaths = builtins.toJSON tools;
    sourcesJson = builtins.toJSON sources;
    passAsFile = [ "sourcesJson" ];
    unitFile = if manual then "" else units;
    compiler = builtins.path { path = ./compile.py; name = "compile.py"; };
    extension = pkgs.stdenv.hostPlatform.extensions.sharedLibrary;
    host = pkgs.stdenv.hostPlatform.rust.rustcTarget;
  } ''
    ${nix}/bin/nix-instantiate --eval --strict --json --read-write-mode \
      --option allow-import-from-derivation false ${./plan.nix} > "$out"
  '';
  expose = key:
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
              drv = json.load(plan).get(sys.argv[2])
          if not drv:
              sys.exit(f'glaze: no active Cargo unit for {sys.argv[2]}; check required features')
          with open(drv, 'rb') as src, open(sys.argv[3], 'wb') as out:
              out.write(src.read())
        '' plan key (builtins.placeholder "out") ];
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

{ lib, src, cargoToml, cargoLock, cargoMetadata }:
let
  read = parser: input:
    if builtins.isAttrs input then input else parser (builtins.readFile input);
  toml = read builtins.fromTOML;
  manifest = toml cargoToml;
  workspace = manifest.workspace or { };
  lock = if cargoLock == null then null else toml cargoLock;
  metadata = if cargoMetadata == null then null else read builtins.fromJSON cargoMetadata;
  crate = builtins.replaceStrings [ "-" ] [ "_" ];
  fail = msg: throw "glaze: Cargo: ${msg}";
  unique = label: items:
    builtins.mapAttrs (name: matches:
      if builtins.length matches == 1 then builtins.head matches
      else fail "ambiguous ${label} '${name}'"
    ) (builtins.groupBy (item: item.name) items);

  # Rebase paths recorded by cargo metadata on the caller's checkout.
  relative = base: path:
    if path == base then "."
    else if lib.hasPrefix "${base}/" path then lib.removePrefix "${base}/" path
    else fail "${path} is outside ${base}";
  expand = pattern:
    if lib.hasSuffix "/*" pattern then
      let dir = src + "/${lib.removeSuffix "/*" pattern}"; in
      builtins.filter (p: builtins.pathExists (p + "/Cargo.toml"))
        (map (name: dir + "/${name}") (builtins.attrNames (builtins.readDir dir)))
    else if lib.hasInfix "*" pattern then fail "unsupported member glob ${pattern}"
    else [ (src + "/${pattern}") ];
  excluded = builtins.concatMap expand (workspace.exclude or [ ]);
  members = builtins.filter (dir: !(builtins.elem dir excluded))
    (builtins.concatMap expand (workspace.members or [ ]));
  dependency = dir: alias: spec:
    let
      inherited = spec.workspace or false;
      value = if inherited then workspace.dependencies.${alias} else spec;
      base = if inherited then src else dir;
    in if value.optional or false then fail "optional dependency ${alias} requires resolved cargo metadata"
    else {
      name = value.package or alias;
      path = if value ? path then base + "/${value.path}" else null;
    };
  load = dir:
    let m = if dir == src then manifest else toml (dir + "/Cargo.toml"); in {
      key = toString dir;
      inherit dir m;
      dependencies = builtins.mapAttrs (dependency dir) (m.dependencies or { });
    };
  local = builtins.genericClosure {
    startSet = map load (lib.optional (manifest ? package) src ++ members);
    operator = item: map (dep: load dep.path)
      (builtins.filter (dep: dep.path != null) (builtins.attrValues item.dependencies));
  };
  field = pkg: key: fallback:
    let value = pkg.${key} or fallback; in
    if value.workspace or false then workspace.package.${key} else value;
  fromManifest = { dir, m, dependencies, ... }:
    let
      pkg = m.package;
      defaultLib = builtins.pathExists (dir + "/src/lib.rs") && (pkg.autolib or true);
      defaultBin = builtins.pathExists (dir + "/src/main.rs") && (pkg.autobins or true);
    in if m ? target then fail "${pkg.name}: target-specific dependencies are unsupported"
    else {
      inherit (pkg) name;
      inherit dir dependencies;
      edition = field pkg "edition" "2015";
      version = field pkg "version" "0.0.0";
      build = (pkg.build or (builtins.pathExists (dir + "/build.rs"))) != false;
      library = if m ? lib || defaultLib then m.lib or { } else null;
      bins = m.bin or (lib.optional defaultBin { });
    };

  nodes = if metadata.resolve or null == null then { } else
    builtins.listToAttrs (map (n: lib.nameValuePair n.id n) metadata.resolve.nodes);
  ids = builtins.listToAttrs (map (p: lib.nameValuePair p.id p.name) metadata.packages);
  fromMetadata = pkg:
    let
      base = builtins.dirOf pkg.manifest_path;
      dir = src + "/${relative metadata.workspace_root base}";
      select = kind: builtins.filter (t: builtins.elem kind t.kind) pkg.targets;
      convert = t: { inherit (t) name; path = relative base t.src_path; };
      libs = select "lib" ++ select "rlib";
      normal = dep: builtins.any (k:
        if k.kind != null then false
        else if k.target != null then fail "${pkg.name}: target-specific dependencies are unsupported"
        else true
      ) dep.dep_kinds;
      resolved = builtins.filter normal nodes.${pkg.id}.deps;
      fallback = builtins.filter (d: d.kind == null) pkg.dependencies;
    in {
      inherit (pkg) name version edition;
      features = nodes.${pkg.id}.features or [ ];
      inherit dir;
      build = select "custom-build" != [ ] || select "proc-macro" != [ ];
      library = if libs == [ ] then null else convert (builtins.head libs);
      bins = map convert (select "bin");
      dependencies = builtins.listToAttrs (if nodes ? ${pkg.id} then
        map (d: lib.nameValuePair d.name { name = ids.${d.pkg}; }) resolved
      else map (d:
        if d.optional || d.target != null then fail "${pkg.name}: supply resolved metadata for conditional dependencies"
        else lib.nameValuePair (if d.rename == null then d.name else d.rename) { inherit (d) name; }
      ) fallback);
    };
  packages = unique "package" (if metadata == null then map fromManifest local
    else map fromMetadata (builtins.filter (p: p.source == null) metadata.packages));

  # A lockfile lists dev/build edges too. Check normal edges, never add the others.
  checkLock = pkg:
    let
      entries = builtins.filter (p: p.name == pkg.name && p.version == pkg.version && !(p ? source)) lock.package;
      edges = (builtins.head entries).dependencies or [ ];
      present = dep:
        let version = packages.${dep.name}.version or null; in
        builtins.any (edge: edge == dep.name || (version != null && edge == "${dep.name} ${version}")) edges;
    in if lock == null then true
       else if entries == [ ] || !(builtins.all present (builtins.attrValues pkg.dependencies))
       then fail "Cargo.lock is stale for ${pkg.name} ${pkg.version}" else true;
  libName = pkg: crate (pkg.library.name or pkg.name);
  mixed = pkg: pkg.library != null && pkg.bins != [ ];
  libKey = pkg: libName pkg + lib.optionalString (mixed pkg) "-lib";
  generate = pkg:
    let
      externs = lib.mapAttrs' (alias: dep:
        let other = packages.${dep.name} or (fail "${pkg.name}: '${dep.name}' needs a local path dependency");
            name = libName other;
        in if other.library == null then fail "${dep.name} has no library"
           else lib.nameValuePair (libKey other) (if alias == dep.name then name else crate alias)
      ) pkg.dependencies;
      make = type: spec:
        let
          isLib = type == "lib";
          name = crate (spec.name or pkg.name);
          key = if isLib then libKey pkg else name + lib.optionalString (mixed pkg) "-bin";
          path = spec.path or (if isLib then "src/lib.rs" else "src/main.rs");
          aliases = externs // lib.optionalAttrs (!isLib && pkg.library != null) { ${libKey pkg} = libName pkg; };
          # Keep shared modules but omit the other targets' entry points.
          roots = lib.optional (pkg.library != null) (pkg.library.path or "src/lib.rs")
            ++ map (bin: bin.path or "src/main.rs") pkg.bins;
        in {
          name = key;
          value = {
            inherit type aliases;
            inherit (pkg) edition;
            features = pkg.features or [ ];
            crateName = name;
            src = pkg.dir + "/${builtins.dirOf path}";
            root = builtins.baseNameOf path;
            exclude = map (p: toString (pkg.dir + "/${p}")) (builtins.filter (p: p != path) roots);
            deps = builtins.attrNames aliases;
          };
        };
    in assert checkLock pkg;
       if pkg.build || (pkg.library.proc-macro or false) then fail "${pkg.name}: build scripts and proc macros are unsupported"
       else if pkg.library == null && pkg.bins == [ ] then fail "no Rust targets in ${pkg.name}"
       else lib.optional (pkg.library != null) (make "lib" pkg.library) ++ map (make "bin") pkg.bins;
  targets = builtins.concatMap generate (builtins.attrValues packages);
in
if targets == [ ] then fail "no workspace targets found"
else builtins.mapAttrs (_: entry: entry.value) (unique "target" targets)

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
    in {
      name = value.package or alias;
      path = if value ? path then base + "/${value.path}" else null;
    };
  load = dir:
    let m = if dir == src then manifest else toml (dir + "/Cargo.toml"); in {
      key = toString dir;
      inherit dir m;
      dependencies = builtins.mapAttrs (dependency dir)
        ((m.build-dependencies or { }) // (m.dependencies or { }));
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
      binDir = dir + "/src/bin";
      bins = lib.optional (builtins.pathExists (dir + "/src/main.rs")) { name = pkg.name; path = "src/main.rs"; }
        ++ lib.optionals (builtins.pathExists binDir) (builtins.concatMap (file:
          if lib.hasSuffix ".rs" file then [ { name = lib.removeSuffix ".rs" file; path = "src/bin/${file}"; } ]
          else lib.optional (builtins.pathExists (binDir + "/${file}/main.rs")) {
            name = file; path = "src/bin/${file}/main.rs";
          }
        ) (builtins.attrNames (builtins.readDir binDir)));
    in {
      inherit (pkg) name;
      inherit dir dependencies;
      buildRoot = if builtins.isString (pkg.build or false) then pkg.build else "build.rs";
      version = field pkg "version" "0.0.0";
      build = (pkg.build or (builtins.pathExists (dir + "/build.rs"))) != false;
      library = if m ? lib || defaultLib then m.lib or { } else null;
      bins = m.bin or (lib.optionals (pkg.autobins or true) bins);
    };

  nodes = if metadata.resolve or null == null then { } else
    builtins.listToAttrs (map (n: lib.nameValuePair n.id n) metadata.resolve.nodes);
  byId = builtins.listToAttrs (map (p: lib.nameValuePair p.id p) metadata.packages);
  packageKey = p: if p.source == null then p.name else p.id;
  normal = dep: builtins.any (k: k.kind != "dev") dep.dep_kinds;
  resolvedDeps = id: builtins.filter normal (nodes.${id}.deps or [ ]);
  # This is the query graph. Cargo independently selects active compile units.
  reachable = builtins.genericClosure {
    startSet = map (p: { key = p.id; }) (builtins.filter (p: p.source == null) metadata.packages);
    operator = node: map (dep: { key = dep.pkg; }) (resolvedDeps node.key);
  };
  fromMetadata = pkg:
    let
      base = builtins.dirOf pkg.manifest_path;
      external = pkg.source != null;
      dir = src + "/${relative metadata.workspace_root base}";
      select = kind: builtins.filter (t: builtins.elem kind t.kind) pkg.targets;
      convert = t: { inherit (t) name; path = relative base t.src_path; };
      libs = select "lib" ++ select "rlib" ++ select "proc-macro";
      resolved = resolvedDeps pkg.id;
      fallback = builtins.filter (d: d.kind != "dev") pkg.dependencies;
    in {
      inherit (pkg) name version source;
      inherit external;
      key = packageKey pkg;
      inherit dir;
      build = select "custom-build" != [ ];
      buildRoot = (convert (builtins.head (select "custom-build"))).path;
      library = if libs == [ ] then null else convert (builtins.head libs);
      bins = if external then [ ] else map convert (select "bin");
      dependencies = builtins.listToAttrs (if nodes ? ${pkg.id} then
        map (d: lib.nameValuePair d.name { name = packageKey byId.${d.pkg}; }) resolved
      else map (d:
        if d.optional || d.target != null then fail "${pkg.name}: supply resolved metadata for conditional dependencies"
        else lib.nameValuePair (if d.rename == null then d.name else d.rename) { inherit (d) name; }
      ) fallback);
    };
  packages = if metadata == null then import ./resolve-lock.nix {
    inherit lib lock locked;
    localPackages = unique "package" (map fromManifest local);
  } else builtins.listToAttrs (map (node:
      let pkg = fromMetadata byId.${node.key}; in lib.nameValuePair pkg.key pkg
    ) reachable);
  lockKey = pkg: builtins.toJSON [ pkg.name pkg.version (pkg.source or null) ];
  lockIndex = builtins.groupBy lockKey lock.package;
  locked = pkg:
    let matches = lockIndex.${lockKey pkg} or [ ];
    in if lock == null then fail "${pkg.name} requires Cargo.lock"
       else if builtins.length matches != 1 then fail "Cargo.lock is stale for ${pkg.name} ${pkg.version}"
       else builtins.head matches;

  # Verify the declared edges without promoting dev dependencies to targets.
  checkLock = pkg:
    let
      entry = locked pkg;
      edges = entry.dependencies or [ ];
      present = dep:
        let
          other = packages.${dep.name} or (fail "${dep.name}: supply cargo metadata --locked --format-version 1");
          versioned = "${other.name} ${other.version}";
          source = if other.external or false then builtins.head (lib.splitString "#" other.source) else "";
        in builtins.any (edge: edge == other.name || edge == versioned || edge == "${versioned} (${source})") edges;
    in if lock == null && !(pkg.external or false) then true
       else if !(builtins.seq entry (builtins.all present (builtins.attrValues pkg.dependencies)))
       then fail "Cargo.lock is stale for ${pkg.name} ${pkg.version}" else true;
  libName = pkg: crate (pkg.library.name or pkg.name);
  mixed = pkg: pkg.library != null && pkg.bins != [ ];
  libKey = pkg: if pkg.external or false then
    "${libName pkg}-dep-${builtins.substring 0 16 (builtins.hashString "sha256" pkg.key)}"
    else libName pkg + lib.optionalString (mixed pkg) "-lib";
  generate = pkg:
    let
      dependencies = map (dep:
        let other = packages.${dep.name} or (fail "${pkg.name}: unknown dependency '${dep.name}'");
        in if other.library == null then fail "${dep.name} has no library" else libKey other
      ) (builtins.attrValues pkg.dependencies);
      make = type: spec:
        let
          isLib = type == "lib";
          name = crate (spec.name or pkg.name);
          key = if isLib then libKey pkg else name + lib.optionalString (mixed pkg) "-bin";
          path = spec.path or (if isLib then "src/lib.rs" else "src/main.rs");
        in {
          name = key;
          value = {
            inherit type;
            crateName = name;
            package = pkg.name;
            external = pkg.external or false;
            deps = lib.unique (dependencies ++ lib.optional (!isLib && pkg.library != null) (libKey pkg));
            directory = relative (toString src) (toString pkg.dir);
            roots = [ path ] ++ lib.optional (pkg.build or false) pkg.buildRoot;
          };
        };
    in assert checkLock pkg;
       if pkg.library == null && pkg.bins == [ ] then fail "no Rust targets in ${pkg.name}"
       else lib.optional (pkg.library != null) (make "lib" pkg.library) ++ map (make "bin") pkg.bins;
  targets = builtins.concatMap generate (builtins.attrValues packages);
in
if targets == [ ] then fail "no workspace targets found"
else builtins.mapAttrs (_: entry: entry.value) (unique "target" targets)

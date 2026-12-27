{ lib, src }:
let
  inherit (builtins) attrNames attrValues concatMap elem filter foldl' groupBy head isAttrs isString length map pathExists readDir readFile;
  crate = builtins.replaceStrings [ "-" ] [ "_" ];
  fail = msg: throw "glaze: Cargo: ${msg}";
  unique = label: items:
    builtins.mapAttrs (name: matches:
      if length matches == 1 then head matches
      else fail "ambiguous ${label} '${name}'"
    ) (groupBy (item: item.name) items);

  manifest = builtins.fromTOML (readFile (src + "/Cargo.toml"));
  workspace = manifest.workspace or { };
  relative = base: path:
    if path == base then "."
    else if lib.hasPrefix "${base}/" path then lib.removePrefix "${base}/" path
    else fail "${path} is outside ${base}";
  expand = pattern:
    if lib.hasSuffix "/*" pattern then
      let dir = src + "/${lib.removeSuffix "/*" pattern}"; in
      filter (p: pathExists (p + "/Cargo.toml"))
        (map (name: dir + "/${name}") (attrNames (readDir dir)))
    else if lib.hasInfix "*" pattern then fail "unsupported member glob ${pattern}"
    else [ (src + "/${pattern}") ];
  excluded = concatMap expand (workspace.exclude or [ ]);
  members = filter (dir: !(elem dir excluded)) (concatMap expand (workspace.members or [ ]));

  # Merge normal, build, and target-specific dependency tables for the local graph.
  dependencySpecs = m:
    let
      targeted = key:
        foldl' (acc: t: acc // (t.${key} or { })) { } (attrValues (m.target or { }));
    in (m.dependencies or { }) // (m.build-dependencies or { })
      // targeted "dependencies" // targeted "build-dependencies";
  depValue = base: alias: value:
    if isAttrs value then {
      name = value.package or alias;
      path = if value ? path then base + "/${value.path}" else null;
    } else { name = alias; path = null; };
  dependency = dir: alias: spec:
    if !(isAttrs spec) then { name = alias; path = null; }
    else if spec.workspace or false then depValue src alias workspace.dependencies.${alias}
    else depValue dir alias spec;
  load = dir:
    let m = if dir == src then manifest else builtins.fromTOML (readFile (dir + "/Cargo.toml")); in {
      key = toString dir;
      inherit dir m;
      dependencies = builtins.mapAttrs (dependency dir) (dependencySpecs m);
    };
  local = builtins.genericClosure {
    startSet = map load (lib.optional (manifest ? package) src ++ members);
    operator = item: map (dep: load dep.path)
      (filter (dep: dep.path != null) (attrValues item.dependencies));
  };
  fromManifest = { dir, m, dependencies, ... }:
    let
      pkg = m.package;
      defaultLib = pathExists (dir + "/src/lib.rs") && (pkg.autolib or true);
      binDir = dir + "/src/bin";
      bins = lib.optional (pathExists (dir + "/src/main.rs")) { name = pkg.name; path = "src/main.rs"; }
        ++ lib.optionals (pathExists binDir) (concatMap (file:
          if lib.hasSuffix ".rs" file then [ { name = lib.removeSuffix ".rs" file; path = "src/bin/${file}"; } ]
          else lib.optional (pathExists (binDir + "/${file}/main.rs")) {
            name = file; path = "src/bin/${file}/main.rs";
          }
        ) (attrNames (readDir binDir)));
    in {
      inherit (pkg) name;
      inherit dir dependencies;
      buildRoot = if isString (pkg.build or false) then pkg.build else "build.rs";
      build = (pkg.build or (pathExists (dir + "/build.rs"))) != false;
      library = if m ? lib || defaultLib then m.lib or { } else null;
      bins = m.bin or (lib.optionals (pkg.autobins or true) bins);
    };
  byName = unique "package" (map fromManifest local);
  libName = pkg: crate (pkg.library.name or pkg.name);
  mixed = pkg: pkg.library != null && pkg.bins != [ ];
  libKey = pkg: libName pkg + lib.optionalString (mixed pkg) "-lib";
  localDeps = pkg:
    lib.unique (filter (x: x != null) (map (dep:
      if dep.path == null then null
      else
        let other = byName.${dep.name} or (fail "${pkg.name}: path dependency '${dep.name}' not found"); in
        if other.library == null then fail "${dep.name} has no library" else libKey other
    ) (attrValues pkg.dependencies)));
  make = type: pkg: deps: spec:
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
        inherit (pkg) build buildRoot;
        deps = lib.unique (deps ++ lib.optional (!isLib && pkg.library != null) (libKey pkg));
        directory = relative (toString src) (toString pkg.dir);
        roots = [ path ] ++ lib.optional pkg.build pkg.buildRoot;
      };
    };
  generate = pkg:
    let deps = localDeps pkg; in
    lib.optional (pkg.library != null) (make "lib" pkg deps pkg.library)
    ++ map (make "bin" pkg deps) pkg.bins;
  targets = concatMap generate (attrValues byName);
in
if targets == [ ] then fail "no workspace targets found"
else builtins.mapAttrs (_: entry: entry.value) (unique "target" targets)

# Evaluated by nix-instantiate inside a restricted recursive store.
let
  inherit (builtins) attrNames attrValues concatMap filter fromJSON getEnv listToAttrs map mapAttrs readFile sort lessThan storePath;
  tools = mapAttrs (_: storePath) (fromJSON (getEnv "toolPaths"));
  mode = getEnv "mode";
  units = fromJSON (builtins.unsafeDiscardStringContext (readFile (getEnv "unitFile")));
  isScript = u: builtins.elem u.kind [ "custom-build" "run-custom-build" ];
  local = u: u.source == null;
  lookup = field: values: listToAttrs (map (key: {
    name = field values.${key}; value = key;
  }) (attrNames values));
  identity = u: builtins.toJSON [ u.package (builtins.replaceStrings [ "-" ] [ "_" ] u.target)
    (if u.kind == "bin" then "bin" else "lib") ];
  fingerprint = u: builtins.substring 0 16 (builtins.hashString "sha256" (builtins.toJSON {
    inherit (u) package target kind features;
    version = u.version or "0.0.0";
    opt = u.opt or "3";
    debug = u.debug or false;
  }));
  sources = if mode == "target" then fromJSON (readFile (getEnv "sourcesJsonPath")) else { };
  public = lookup identity sources;
  packages = lookup (s: s.package) sources;
  keyOf = id: u:
    if local u && !(isScript u) then public.${identity u}
    else "${u.package}-${u.kind}-${fingerprint u}";
  sourceFor = id: u:
    if !local u then storePath u.source
    else if isScript u then storePath sources.${packages.${u.package}}.buildSource
    else storePath sources.${keyOf id u}.source;
  outOf = drv: builtins.outputOf (builtins.storePath drv) "out";
  outText = x: if builtins.isAttrs x then x.outPath else x;
  depPlans = if mode == "target" then fromJSON (builtins.unsafeDiscardStringContext (readFile (getEnv "depPlansJsonPath"))) else { };
  depIndex = listToAttrs (concatMap (path:
    let p = (fromJSON (builtins.unsafeDiscardStringContext (readFile path))).public; in
    if p == null then [ ] else [ { name = builtins.toJSON [ p.identity p.features ]; value = p.drv; } ]
  ) (attrValues depPlans));
  base = if mode == "target" then fromJSON (builtins.unsafeDiscardStringContext (readFile (getEnv "basePlanFile"))) else { };
  pathFor = id:
    let u = units.${id}; key = builtins.toJSON [ (identity u) u.features ]; in
    if mode != "target" then builds.${id}
    else if !local u then outOf (base.${id} or (throw "glaze: external unit ${id} missing from base plan"))
    else if isScript u then builds.${id}
    else if depIndex ? ${key} then outOf depIndex.${key}
    else builds.${id};
  make = action: id: u:
    let
      format = action == "rustfmt";
      key = keyOf id u + (if action == "build" then "" else "-${action}");
      deps = if format then [ ] else u.deps;
      libraries = builtins.genericClosure {
        startSet = map (d: { key = d.id; }) deps;
        operator = node: let unit = units.${node.key}; in
          if isScript unit || unit.kind == "proc-macro" then [ ] else map (d: { key = d.id; }) unit.deps;
      };
      inputs = map (d: {
        inherit (d) alias;
        inherit (units.${d.id}) kind target;
        path = outText (pathFor d.id);
      }) deps;
      spec = if format then {
        inherit action;
        inherit (u) edition root;
      } else {
        inherit action inputs;
        inherit (u) package target kind root edition features;
        version = u.version or "0.0.0";
        external = !(local u);
        declaredFeatures = u.declaredFeatures or u.features;
        opt = u.opt or "3";
        debug = u.debug or false;
        metadata = fingerprint u;
        extension = getEnv "extension";
        host = getEnv "host";
        libraries = sort lessThan (map (n: "${outText (pathFor n.key)}/lib")
          (filter (n: !(isScript units.${n.key})) libraries));
      };
    in derivation {
      name = "glaze-${key}";
      system = getEnv "system";
      builder = "${tools.python3}/bin/python3";
      args = [ (storePath (getEnv "compiler")) ];
      src = sourceFor id u;
      unit = builtins.toJSON spec;
      PATH = if format then "${tools.rustfmt}/bin" else
        "${tools.rustc}/bin:${tools.cc}/bin:${tools.coreutils}/bin"
        + (if action == "clippy" then ":${tools.clippy}/bin" else "");
    };
  builds = mapAttrs (id: u: make "build" id u) units;
in
if mode == "external" then
  listToAttrs (map (id: { name = id; value = builds.${id}.drvPath; })
    (filter (id: !local units.${id}) (attrNames units)))
else
  let
    rootIds = sort lessThan (filter (id:
      let u = units.${id}; in local u && (u.public or false) && identity u == getEnv "rootIdentity"
    ) (attrNames units));
    rootKey = getEnv "rootKey";
  in if rootIds == [ ] then { drvs = { }; public = null; } else
    let
      rootId = builtins.head rootIds;
      rootUnit = units.${rootId};
    in {
      drvs = {
        "${rootKey}" = builds.${rootId}.drvPath;
        "${rootKey}-clippy" = (make "clippy" rootId rootUnit).drvPath;
        "${rootKey}-rustfmt" = (make "rustfmt" rootId rootUnit).drvPath;
      };
      public = {
        identity = identity rootUnit;
        inherit (rootUnit) features;
        drv = builds.${rootId}.drvPath;
      };
    }

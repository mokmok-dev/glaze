# Evaluated by nix-instantiate inside a restricted recursive store.
let
  inherit (builtins) attrNames attrValues concatMap concatStringsSep filter fromJSON getEnv listToAttrs map mapAttrs readFile sort lessThan storePath;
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
    if p == null then [ ] else [ {
      name = builtins.toJSON [ p.identity p.features p.version p.opt p.debug ];
      value = p.drv;
    } ]
  ) (attrValues depPlans));
  base = if mode == "target" then fromJSON (builtins.unsafeDiscardStringContext (readFile (getEnv "basePlanFile"))) else { };
  pathFor = id:
    let u = units.${id};
        key = builtins.toJSON [ (identity u) u.features (u.version or "0.0.0") (toString (u.opt or "3")) (u.debug or false) ]; in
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
      env = if format then {
        GLAZE_ACTION = action;
        GLAZE_EDITION = u.edition;
        GLAZE_ROOT = u.root;
      } else {
        GLAZE_ACTION = action;
        GLAZE_KIND = u.kind;
        GLAZE_PACKAGE = u.package;
        GLAZE_TARGET = u.target;
        GLAZE_VERSION = u.version or "0.0.0";
        GLAZE_EDITION = u.edition;
        GLAZE_ROOT = u.root;
        GLAZE_OPT = toString (u.opt or "3");
        GLAZE_DEBUG = if u.debug or false then "true" else "false";
        GLAZE_EXTERNAL = if local u then "false" else "true";
        GLAZE_METADATA = fingerprint u;
        GLAZE_EXTENSION = getEnv "extension";
        GLAZE_HOST = getEnv "host";
        GLAZE_DECLARED_FEATURES = concatStringsSep "\n" (u.declaredFeatures or u.features);
        GLAZE_FEATURES = concatStringsSep "\n" u.features;
        GLAZE_INPUTS = concatStringsSep "\n" (map (d: concatStringsSep "\t" [
          d.alias (units.${d.id}.kind) (units.${d.id}.target) (outText (pathFor d.id))
        ]) deps);
        GLAZE_LIBRARIES = concatStringsSep "\n" (sort lessThan (map (n: "${outText (pathFor n.key)}/lib")
          (filter (n: !(isScript units.${n.key})) libraries)));
      };
    in derivation ({
      name = "glaze-${key}";
      system = getEnv "system";
      builder = "${tools.driver}/bin/glaze-driver";
      src = sourceFor id u;
      PATH = if format then "${tools.rustfmt}/bin" else
        "${tools.rustc}/bin:${tools.cc}/bin:${tools.coreutils}/bin"
        + (if action == "clippy" then ":${tools.clippy}/bin" else "");
    } // env);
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
        version = rootUnit.version or "0.0.0";
        opt = toString (rootUnit.opt or "3");
        debug = rootUnit.debug or false;
        drv = builds.${rootId}.drvPath;
      };
    }

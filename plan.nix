# Evaluated by nix-instantiate inside the planner's restricted recursive store.
# Only Nix creates .drv files and computes their output paths.
let
  inherit (builtins) attrNames attrValues concatStringsSep filter fromJSON getEnv listToAttrs map mapAttrs readFile sort storePath lessThan;
  tools = mapAttrs (_: storePath) (fromJSON (getEnv "toolPaths"));
  sources = fromJSON (readFile (getEnv "sourcesJsonPath"));
  manual = getEnv "unitFile" == "";
  # Drop the file-wide union of vendor references, then attach exactly the
  # corresponding per-unit source with storePath in sourceFor.
  units = if manual then sources else fromJSON (builtins.unsafeDiscardStringContext (readFile (getEnv "unitFile")));
  isScript = u: builtins.elem u.kind [ "custom-build" "run-custom-build" ];
  local = u: manual || u.source == null;
  lookup = field: values: builtins.listToAttrs (map (key: {
    name = field values.${key}; value = key;
  }) (attrNames values));
  identity = u: builtins.toJSON [ u.package (builtins.replaceStrings [ "-" ] [ "_" ] u.target)
    (if u.kind == "bin" then "bin" else "lib") ];
  public = lookup identity sources;
  packages = lookup (s: s.package) sources;
  keyOf = id: u:
    if local u && !(isScript u) then public.${identity u}
    else "${u.package}-${u.kind}-${fingerprint u}";
  fingerprint = u: builtins.substring 0 16 (builtins.hashString "sha256" (builtins.toJSON {
    inherit (u) package target kind features;
    version = u.version or "0.0.0";
    opt = u.opt or "3";
    debug = u.debug or false;
  }));
  sourceFor = id: u:
    if !local u then storePath u.source
    else if isScript u then storePath sources.${packages.${u.package}}.buildSource
    else storePath sources.${keyOf id u}.source;
  outText = x: if builtins.isAttrs x then x.outPath else x;
  make = action: id: u:
    let
      format = action == "rustfmt";
      key = keyOf id u + (if action == "build" then "" else "-${action}");
      deps = if format then [ ] else u.deps;
      libraries = builtins.genericClosure {
        startSet = map (d: { key = d.id; }) deps;
        operator = node: let unit = units.${node.key}; in
          if isScript unit || unit.kind == "proc-macro" then [ ]
          else map (d: { key = d.id; }) unit.deps;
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
          d.alias (units.${d.id}.kind) (units.${d.id}.target) (outText (builds.${d.id}))
        ]) deps);
        GLAZE_LIBRARIES = concatStringsSep "\n" (sort lessThan (map (n: "${outText (builds.${n.key})}/lib")
          (filter (n: !(isScript units.${n.key})) libraries)));
      };
    in derivation ({
      name = "glaze-${key}";
      system = getEnv "system";
      builder = tools.driver;
      args = [ "compile" ];
      src = sourceFor id u;
      PATH = if format then "${tools.rustfmt}/bin" else
        "${tools.rustc}/bin:${tools.cc}/bin:${tools.coreutils}/bin"
        + (if action == "clippy" then ":${tools.clippy}/bin" else "");
    } // env);
  builds = mapAttrs (make "build") units;
  outputs = builtins.concatMap (id:
    let u = units.${id}; in
    if !(local u) || isScript u || !(u.public or true) then [ ] else
      map (action: {
        name = keyOf id u + (if action == "build" then "" else "-${action}");
        value = (if action == "build" then builds.${id} else make action id u).drvPath;
      }) [ "build" "clippy" "rustfmt" ]
  ) (attrNames units);
in builtins.listToAttrs outputs

let
  inherit (builtins) attrNames elem elemAt filter fromJSON genList getEnv head length listToAttrs map readFile sort stringLength substring unsafeDiscardStringContext lessThan;
  meta = fromJSON (unsafeDiscardStringContext (readFile (getEnv "GLAZE_METADATA")));
  graph = fromJSON (unsafeDiscardStringContext (readFile (getEnv "GLAZE_GRAPH")));
  workspace = getEnv "GLAZE_WORKSPACE";
  vendor = getEnv "GLAZE_VENDOR";
  fail = msg: throw "glaze: ${msg}";
  hasPrefix = prefix: s: substring 0 (stringLength prefix) s == prefix;
  packageById = listToAttrs (map (p: { name = p.id; value = p; }) meta.packages);
  memberSet = listToAttrs (map (id: { name = id; value = true; }) meta.workspace_members);
  rootSet = listToAttrs (map (i: { name = toString i; value = true; }) (graph.roots or [ ]));
  rebase = dir:
    let prefix = "${workspace}/cargo-vendor-dir/"; in
    if vendor != "" && hasPrefix prefix dir then
      "${vendor}/${substring (stringLength prefix) (stringLength dir) dir}"
    else dir;
  supported = [ "lib" "bin" "proc-macro" "custom-build" "run-custom-build" ];
  unitAt = index:
    let
      unit = elemAt graph.units index;
      pkg = packageById.${unit.pkg_id} or (fail "package ${unit.pkg_id} missing from cargo metadata");
      target = unit.target;
      rawKind = head target.kind;
      kind =
        if length target.kind != 1 then fail "unsupported Cargo target kinds for ${pkg.name}"
        else if unit.mode == "run-custom-build" then "run-custom-build"
        else if unit.mode != "build" then fail "unsupported Cargo mode ${unit.mode}"
        else if rawKind == "rlib" then "lib"
        else rawKind;
      dir = rebase (builtins.dirOf pkg.manifest_path);
      src = rebase target.src_path;
      prefix = "${dir}/";
      root =
        if src == dir then "."
        else if hasPrefix prefix src then substring (stringLength prefix) (stringLength src) src
        else fail "${src} is outside ${dir}";
      profile = unit.profile;
    in
    if !(elem kind supported) then fail "unsupported crate type ${kind}"
    else {
      name = toString index;
      value = {
        package = pkg.name;
        version = pkg.version;
        target = target.name;
        inherit kind root;
        edition = target.edition;
        features = sort lessThan unit.features;
        declaredFeatures = sort lessThan (attrNames pkg.features);
        source = if pkg.source == null then null else dir;
        opt = toString profile.opt_level;
        debug = profile.debug_assertions;
        public = rootSet ? ${toString index} || !(memberSet ? ${pkg.id});
        deps = map (d: { id = toString d.index; alias = d.extern_crate_name; }) unit.dependencies;
      };
    };
in
if graph.version != 1 then fail "unsupported Cargo unit graph version ${toString graph.version}"
else listToAttrs (genList unitAt (length graph.units))

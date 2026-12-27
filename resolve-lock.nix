# Evaluation-time query graph only. Cargo's unit graph determines what builds.
{ lib, lock, locked, localPackages }:
let
  fail = msg: throw "glaze: Cargo: ${msg}";
  key = p: if p ? source then builtins.toJSON [ p.name p.version p.source ] else p.name;
  labels = p:
    let nv = "${p.name} ${p.version}"; in
    [ p.name nv ] ++ lib.optional (p ? source) "${nv} (${builtins.head (lib.splitString "#" p.source)})";
  index = builtins.groupBy (x: x.label) (builtins.concatMap (p:
    map (label: { inherit label p; }) (labels p)
  ) lock.package);
  resolve = edge:
    let matches = index.${edge} or [ ]; in
    if builtins.length matches == 1 then (builtins.head matches).p
    else fail "ambiguous or missing Cargo.lock edge '${edge}'";
  children = p: map resolve (p.dependencies or [ ]);
  direct = pkg: dep:
    if dep.path != null then dep.name
    else if lock == null then fail "${dep.name} requires Cargo.lock"
    else let matches = builtins.filter (p: p.name == dep.name) (children (locked pkg)); in
      if builtins.length matches == 1 then key (builtins.head matches)
      else fail "cannot select '${dep.name}' for ${pkg.name}; check Cargo.lock or supply cargoMetadata";
  locals = builtins.mapAttrs (_: pkg: pkg // {
    dependencies = builtins.mapAttrs (_: dep: { name = direct pkg dep; }) pkg.dependencies;
  }) localPackages;
  roots = builtins.concatMap (pkg: map (dep: dep.name) (builtins.attrValues pkg.dependencies))
    (builtins.attrValues locals);
  entries = builtins.listToAttrs (map (p: lib.nameValuePair (key p) p) lock.package);
  external = builtins.genericClosure {
    startSet = map (key: { inherit key; }) (builtins.filter (k: !(locals ? ${k})) roots);
    operator = node: map (p: { key = key p; }) (builtins.filter (p: p ? source) (children entries.${node.key}));
  };
  make = node:
    let p = entries.${node.key}; in lib.nameValuePair node.key {
      inherit (node) key;
      inherit (p) name version source;
      external = true;
      library = { };
      bins = [ ];
      dependencies = builtins.listToAttrs (map (child:
        lib.nameValuePair (key child) { name = key child; }
      ) (children p));
    };
in locals // builtins.listToAttrs (map make external)

targets:
let
  names = builtins.attrNames targets;
  direct = builtins.mapAttrs (name: target:
    let edges = target.deps or [ ]; in
    if builtins.match "[a-zA-Z_][a-zA-Z0-9_-]*" name == null
      || builtins.match "[a-zA-Z_][a-zA-Z0-9_]*" (target.crateName or name) == null then
      throw "glaze: invalid crate name '${name}'"
    else if !(builtins.elem (target.type or "lib") [ "lib" "bin" ]) then
      throw "glaze: invalid type for '${name}'"
    else map (dep:
      if !(builtins.hasAttr dep targets) then throw "glaze: ${name}: unknown dependency '${dep}'"
      else if (targets.${dep}.type or "lib") != "lib" then throw "glaze: ${name}: '${dep}' is not a library"
      else dep
    ) edges
  ) targets;

  # Finish each vertex once; an edge back into the active path is a cycle.
  visit = path: done: name:
    if done ? ${name} then done
    else if builtins.elem name path then
      throw "glaze: dependency cycle: ${builtins.concatStringsSep " -> " (path ++ [ name ])}"
    else (builtins.foldl' (visit (path ++ [ name ])) done direct.${name}) // { ${name} = true; };
  checked = builtins.foldl' (visit [ ]) { } names;

  reverse = builtins.groupBy (edge: edge.to) (builtins.concatMap (from:
    map (to: { inherit from to; }) direct.${from}
  ) names);
  closure = next: root:
    if !(targets ? ${root}) then throw "glaze: unknown target '${root}'"
    else builtins.sort builtins.lessThan (map (node: node.key) (builtins.genericClosure {
      startSet = [ { key = root; } ];
      operator = node: map (key: { inherit key; }) (next node.key);
    }));
in
builtins.deepSeq direct (builtins.seq checked {
  inherit direct;
  deps = closure (name: direct.${name});
  rdeps = closure (name: map (edge: edge.from) (reverse.${name} or [ ]));
})

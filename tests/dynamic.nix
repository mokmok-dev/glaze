{ pkgs, glaze }:
let
  support = import ./support.nix { inherit pkgs; };
  inherit (support) expect planDiff dependsOn;
  make = src: extra: glaze.mkWorkspace ({ inherit pkgs src; } // extra);
  base = make ./dynamic/base { };
  edited = make ./dynamic/bin-edit { };
  bumped = make ./dynamic/side-bump { };
  featured = make ./dynamic/side-bump { features = [ "hello/side" ]; };
  drvPaths = set: builtins.mapAttrs (_: p: p.drvPath) set;
  changed = before: after:
    let
      diff = builtins.filter (k: before.${k} != after.${k}) (builtins.attrNames before);
    in
    assert builtins.attrNames before == builtins.attrNames after;
    diff;
in
assert changed (drvPaths base.packages) (drvPaths edited.packages) == [ "hello-bin" ];
assert changed (drvPaths base.checks) (drvPaths edited.checks) == [
  "hello-bin-clippy" "hello-bin-rustfmt"
];
dependsOn "glaze-dynamic-test" [
  (expect "hello-base" "Hello, Glaze!" "${base.packages.hello-bin}/bin/hello" [ "Glaze" ])
  (expect "hello-edit" "CLI: Hello, Glaze!" "${edited.packages.hello-bin}/bin/hello" [ "Glaze" ])
  (expect "hello-bump" "CLI: Hello, Glaze!" "${bumped.packages.hello-bin}/bin/hello" [ "Glaze" ])
  (expect "hello-feature" "1.0.1 CLI: Hello, Glaze!" "${featured.packages.hello-bin}/bin/hello" [ "Glaze" ])
  (planDiff "plan-bin-edit" base.plans edited.plans [
    "hello-bin" "hello-bin-clippy" "hello-bin-rustfmt"
  ])
  (planDiff "plan-side-bump" edited.plans bumped.plans [
    "side" "side-clippy" "side-rustfmt"
  ])
  (planDiff "plan-feature" bumped.plans featured.plans [
    "hello-bin" "hello-bin-clippy" "hello-lib" "hello-lib-clippy"
  ])
]

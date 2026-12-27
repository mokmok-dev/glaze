{ pkgs, glaze }:
let
  support = import ./support.nix { inherit pkgs; };
  inherit (support) expect dependsOn;
  cargo = glaze.mkWorkspace { inherit pkgs; src = ./cargo; };
  units = glaze.mkWorkspace { inherit pkgs; src = ./units; };
  dynamic = import ./dynamic.nix { inherit pkgs glaze; };
  invalid = ts: !(builtins.tryEval (glaze.graph ts)).success;
in
assert cargo.direct == {
  demo = [ "my_answer-lib" ];
  my_answer-bin = [ "my_answer-lib" ];
  my_answer-lib = [ ];
};
assert cargo.deps "my_answer-bin" == [ "my_answer-bin" "my_answer-lib" ];
assert cargo.rdeps "my_answer-lib" == [ "demo" "my_answer-bin" "my_answer-lib" ];
assert builtins.attrNames cargo.checks == [
  "demo-clippy" "demo-rustfmt" "my_answer-bin-clippy" "my_answer-bin-rustfmt"
  "my_answer-lib-clippy" "my_answer-lib-rustfmt"
];
assert builtins.attrNames cargo.plans == [ "demo" "my_answer-bin" "my_answer-lib" ];
assert invalid { a.deps = [ "b" ]; b.deps = [ "a" ]; };
assert invalid { a.deps = [ "missing" ]; };
assert invalid { app.type = "bin"; bad.deps = [ "app" ]; };
assert (glaze.graph {
  base = { };
  left = { deps = [ "base" ]; };
  right = { deps = [ "base" ]; };
  app = { type = "bin"; deps = [ "left" "right" ]; };
}).deps "app" == [ "app" "base" "left" "right" ];
dependsOn "glaze-test" (
  map (check: "${check}") [
    cargo.checks.my_answer-bin-clippy cargo.checks.my_answer-bin-rustfmt
    cargo.checks.my_answer-lib-clippy cargo.checks.my_answer-lib-rustfmt
  ] ++ map (check: "${check}") (builtins.attrValues units.checks) ++ [
    "${dynamic}"
    (expect "my-answer-bin" "42" "${cargo.packages.my_answer-bin}/bin/my_answer" [ ])
    (expect "demo" "42" "${cargo.packages.demo}/bin/demo" [ ])
    (expect "units-app" "answer=42" "${units.packages.app}/bin/app" [ ])
  ]
)

{ pkgs, glaze }:
let
  cargo = glaze.mkWorkspace { inherit pkgs; src = ./cargo; };
  units = glaze.mkWorkspace { inherit pkgs; src = ./units; };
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
pkgs.runCommand "glaze-test" {
  checks = builtins.attrValues cargo.checks ++ builtins.attrValues units.checks;
} ''
  test "$(${cargo.packages.my_answer-bin}/bin/my_answer)" = 42
  test "$(${cargo.packages.demo}/bin/demo)" = 42
  test "$(${units.packages.app}/bin/app)" = answer=42
  touch "$out"
''

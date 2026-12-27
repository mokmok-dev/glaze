{ pkgs, glaze, cargoMetadata }:
let
  make = src: glaze.mkWorkspace {
    inherit pkgs;
    targets = {
      base = { inherit src; };
      left = { src = ./left; deps = [ "base" ]; };
      right = { src = ./right; deps = [ "base" ]; };
      app = { type = "bin"; src = ./app; deps = [ "left" "right" ]; };
      other.src = ./other;
    };
  };
  ws = make ./base;
  changed = make ./changed;
  cargo = glaze.mkWorkspace { inherit pkgs; src = ./cargo; };
  explicit = glaze.mkWorkspace { inherit pkgs; cargoToml = ./cargo/Cargo.toml; };
  resolved = glaze.mkWorkspace { inherit pkgs cargoMetadata; src = ./cargo; };
  stale = glaze.mkWorkspace { inherit pkgs; src = ./cargo; cargoLock.package = [ ]; };
  units = glaze.mkWorkspace { inherit pkgs; src = ./units; };
  invalid = ts: !(builtins.tryEval (glaze.graph ts)).success;
in
assert cargo.direct == {
  demo = [ "my_answer-lib" ];
  my_answer-bin = [ "my_answer-lib" ];
  my_answer-lib = [ ];
};
assert cargo.plan.drvPath == explicit.plan.drvPath;
assert cargo.plan.drvPath == resolved.plan.drvPath;
assert !(builtins.tryEval stale.direct).success;
assert ws.deps "app" == [ "app" "base" "left" "right" ];
assert ws.rdeps "left" == [ "app" "left" ];
assert builtins.attrNames cargo.checks == [
  "demo-clippy" "demo-rustfmt" "my_answer-bin-clippy" "my_answer-bin-rustfmt"
  "my_answer-lib-clippy" "my_answer-lib-rustfmt"
];
assert invalid { a.deps = [ "b" ]; b.deps = [ "a" ]; };
assert invalid { a.deps = [ "missing" ]; };
assert invalid { app.type = "bin"; bad.deps = [ "app" ]; };
pkgs.runCommand "glaze-test" {
  checks = [ cargo.checks.my_answer-bin-clippy cargo.checks.my_answer-bin-rustfmt
             cargo.checks.my_answer-lib-clippy cargo.checks.my_answer-lib-rustfmt ]
    ++ builtins.attrValues units.checks;
} ''
  test "$(${cargo.packages.my_answer-bin}/bin/my_answer)" = 42
  test "$(${cargo.packages.demo}/bin/demo)" = 42
  test "$(${ws.packages.app}/bin/app)" = 42
  test "$(${changed.packages.app}/bin/app)" = 44
  test "$(${units.packages.app}/bin/app)" = answer=42
  ${pkgs.python3}/bin/python3 - <<'PY'
  import json
  before = json.load(open('${ws.plan}'))
  after = json.load(open('${changed.plan}'))
  assert {k for k in before if before[k] != after[k]} == {
      'base', 'left', 'right', 'app', 'base-rustfmt',
      'base-clippy', 'left-clippy', 'right-clippy', 'app-clippy',
  }
  PY
  touch "$out"
''

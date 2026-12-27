{ pkgs, glaze, cargoMetadata ? null }:
let
  targets = {
    base.src = ./base;
    left = { src = ./left; deps = [ "base" ]; };
    right = { src = ./right; deps = [ "base" ]; };
    app = { type = "bin"; src = ./app; deps = [ "left" "right" ]; };
    other.src = ./other;
  };
  make = src: glaze.mkWorkspace {
    inherit pkgs;
    rustc = pkgs.rustc;
    targets = targets // { base.src = src; };
  };
  ws = make ./base;
  changed = make ./changed;
  cargo = glaze.mkWorkspace { inherit pkgs; src = ./cargo; };
  explicit = glaze.mkWorkspace { inherit pkgs; cargoToml = ./cargo/Cargo.toml; };
  resolved = glaze.mkWorkspace { inherit pkgs cargoMetadata; src = ./cargo; };
  stale = glaze.mkWorkspace { inherit pkgs; src = ./cargo; cargoLock.package = [ ]; };
  invalid = ts: !(builtins.tryEval (glaze.graph ts)).success;
  rebuilt = builtins.filter (name: ws.packages.${name}.drvPath != changed.packages.${name}.drvPath)
    (builtins.attrNames targets);
in
assert cargo.direct == { demo = [ "my_answer" ]; my_answer = [ ]; };
assert cargo.packages.demo.drvPath == explicit.packages.demo.drvPath;
assert cargo.packages.demo.drvPath == resolved.packages.demo.drvPath;
assert !(builtins.tryEval stale.direct).success;
assert ws.deps "app" == [ "app" "base" "left" "right" ];
assert ws.rdeps "left" == [ "app" "left" ];
assert rebuilt == ws.rdeps "base";
assert invalid { a.deps = [ "b" ]; b.deps = [ "a" ]; };
assert invalid { a.deps = [ "missing" ]; };
assert invalid (targets // { bad.deps = [ "app" ]; });
pkgs.runCommand "glaze-test" { } ''
  test "$(${cargo.packages.demo}/bin/demo)" = 42
  test "$(${ws.packages.app}/bin/app)" = 42
  test "$(${changed.packages.app}/bin/app)" = 44
  touch "$out"
''

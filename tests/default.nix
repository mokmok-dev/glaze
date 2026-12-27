{ pkgs, glaze, cargoMetadata ? null, editedSrc ? null }:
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
  edited = glaze.mkWorkspace { inherit pkgs; src = editedSrc; };
  changedKeys = field: builtins.filter (name:
    cargo.${field}.${name}.drvPath != edited.${field}.${name}.drvPath
  ) (builtins.attrNames cargo.${field});
  invalid = ts: !(builtins.tryEval (glaze.graph ts)).success;
  rebuilt = builtins.filter (name: ws.packages.${name}.drvPath != changed.packages.${name}.drvPath)
    (builtins.attrNames targets);
in
assert cargo.direct == {
  demo = [ "my_answer-lib" ];
  my_answer-bin = [ "my_answer-lib" ];
  my_answer-lib = [ ];
};
assert editedSrc == null || changedKeys "packages" == [ "my_answer-bin" ];
assert editedSrc == null || changedKeys "checks" == [ "my_answer-bin-clippy" "my_answer-bin-rustfmt" ];
assert cargo.packages.demo.drvPath == explicit.packages.demo.drvPath;
assert cargo.packages.demo.drvPath == resolved.packages.demo.drvPath;
assert !(builtins.tryEval stale.direct).success;
assert ws.deps "app" == [ "app" "base" "left" "right" ];
assert ws.rdeps "left" == [ "app" "left" ];
assert rebuilt == ws.rdeps "base";
assert builtins.attrNames cargo.checks == [
  "demo-clippy" "demo-rustfmt" "my_answer-bin-clippy" "my_answer-bin-rustfmt"
  "my_answer-lib-clippy" "my_answer-lib-rustfmt"
];
assert ws.checks.app-clippy.drvPath != changed.checks.app-clippy.drvPath;
assert ws.checks.other-clippy.drvPath == changed.checks.other-clippy.drvPath;
assert ws.checks.app-rustfmt.drvPath == changed.checks.app-rustfmt.drvPath;
assert ws.checks.base-rustfmt.drvPath != changed.checks.base-rustfmt.drvPath;
assert invalid { a.deps = [ "b" ]; b.deps = [ "a" ]; };
assert invalid { a.deps = [ "missing" ]; };
assert invalid (targets // { bad.deps = [ "app" ]; });
pkgs.runCommand "glaze-test" {
  checks = [ cargo.checks.my_answer-bin-clippy cargo.checks.my_answer-bin-rustfmt
             cargo.checks.my_answer-lib-clippy cargo.checks.my_answer-lib-rustfmt ];
} ''
  test "$(${cargo.packages.my_answer-bin}/bin/my_answer)" = 42
  test "$(${cargo.packages.demo}/bin/demo)" = 42
  test "$(${ws.packages.app}/bin/app)" = 42
  test "$(${changed.packages.app}/bin/app)" = 44
  touch "$out"
''

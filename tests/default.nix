{ pkgs, glaze, cargoMetadata ? ./cargo/metadata.json }:
let
  support = import ./support.nix { inherit pkgs; };
  inherit (support) expect planDiff dependsOn;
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
  dynamic = import ./dynamic.nix { inherit pkgs glaze; };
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
dependsOn "glaze-test" (
  map (check: "${check}") [
    cargo.checks.my_answer-bin-clippy cargo.checks.my_answer-bin-rustfmt
    cargo.checks.my_answer-lib-clippy cargo.checks.my_answer-lib-rustfmt
  ] ++ map (check: "${check}") (builtins.attrValues units.checks) ++ [
    "${dynamic}"
    (expect "my-answer-bin" "42" "${cargo.packages.my_answer-bin}/bin/my_answer" [ ])
    (expect "demo" "42" "${cargo.packages.demo}/bin/demo" [ ])
    (expect "app" "42" "${ws.packages.app}/bin/app" [ ])
    (expect "changed-app" "44" "${changed.packages.app}/bin/app" [ ])
    (expect "units-app" "answer=42" "${units.packages.app}/bin/app" [ ])
    (planDiff "plan-diff" ws.plan changed.plan [
      "app" "app-clippy" "base" "base-clippy" "base-rustfmt"
      "left" "left-clippy" "right" "right-clippy"
    ])
  ]
)

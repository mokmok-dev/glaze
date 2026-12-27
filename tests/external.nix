{ pkgs, glaze }:
let
  support = import ./support.nix { inherit pkgs; };
  inherit (support) expect dependsOn;
  ws = glaze.mkWorkspace { inherit pkgs; src = ./external/demo; };
  gitFixture = builtins.path { path = ./external/repo; name = "glaze-git-fixture"; };
in
assert builtins.pathExists gitFixture;
assert builtins.length ws.direct.demo == 2;
assert builtins.any (pkgs.lib.hasPrefix "itoa-dep-") (ws.deps "demo");
assert builtins.attrNames ws.checks == [ "demo-clippy" "demo-rustfmt" ];
dependsOn "glaze-external-test" [
  "${ws.checks.demo-clippy}"
  (expect "external-demo" "42" "${ws.packages.demo}/bin/demo" [ ])
]

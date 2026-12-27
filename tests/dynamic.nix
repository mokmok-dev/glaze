{ pkgs, glaze }:
let
  support = import ./support.nix { inherit pkgs; };
  inherit (support) expect planDiff dependsOn;
  make = src: extra: glaze.mkWorkspace ({ inherit pkgs src; } // extra);
  base = make ./dynamic/base { };
  edited = make ./dynamic/bin-edit { };
  bumped = make ./dynamic/side-bump { };
  featured = make ./dynamic/side-bump { features = [ "hello/side" ]; };
in dependsOn "glaze-dynamic-test" [
  (expect "hello-base" "Hello, Glaze!" "${base.packages.hello-bin}/bin/hello" [ "Glaze" ])
  (expect "hello-edit" "CLI: Hello, Glaze!" "${edited.packages.hello-bin}/bin/hello" [ "Glaze" ])
  (expect "hello-bump" "CLI: Hello, Glaze!" "${bumped.packages.hello-bin}/bin/hello" [ "Glaze" ])
  (expect "hello-feature" "1.0.1 CLI: Hello, Glaze!" "${featured.packages.hello-bin}/bin/hello" [ "Glaze" ])
  (planDiff "plan-bin-edit" base.plan edited.plan [
    "hello-bin" "hello-bin-clippy" "hello-bin-rustfmt"
  ])
  (planDiff "plan-side-bump" edited.plan bumped.plan [
    "side" "side-clippy" "side-rustfmt"
  ])
  (planDiff "plan-feature" bumped.plan featured.plan [
    "hello-bin" "hello-bin-clippy" "hello-lib" "hello-lib-clippy"
  ])
]

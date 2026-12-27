{ pkgs }:
let
  inherit (pkgs) lib;
  driver = import ../driver.nix { inherit pkgs; };
  checkOutput = import ../check-output.nix;
  system = pkgs.stdenv.buildPlatform.system;
  expect = name: expected: program: args:
    checkOutput { inherit pkgs name expected program args; };
  planDiff = name: before: after: expected:
    derivation {
      inherit name system;
      builder = driver;
      args = [
        "capture" "${pkgs.nix}/bin/nix-instantiate"
        "--eval" "--strict" "--raw"
        "--option" "allow-import-from-derivation" "false"
        "--expr" ''
          let
            readMap = paths: builtins.foldl' (acc: path:
              acc // ((builtins.fromJSON (builtins.readFile path)).drvs or { })
            ) { } paths;
            before = readMap (builtins.fromJSON (builtins.getEnv "BEFORE"));
            after = readMap (builtins.fromJSON (builtins.getEnv "AFTER"));
            expected = builtins.fromJSON (builtins.getEnv "EXPECTED");
            changed = builtins.filter (k: before.''${k} != after.''${k}) (builtins.attrNames before);
          in
            if builtins.attrNames before == builtins.attrNames after && changed == expected
            then "ok"
            else throw "glaze: plan changed keys ''${builtins.toJSON changed}, expected ''${builtins.toJSON expected}"
        ''
      ];
      BEFORE = builtins.toJSON (map (plan: "${plan}") (builtins.attrValues before));
      AFTER = builtins.toJSON (map (plan: "${plan}") (builtins.attrValues after));
      EXPECTED = builtins.toJSON expected;
    };
  dependsOn = name: deps: derivation {
    inherit name system;
    builder = driver;
    args = [ "expect" "${pkgs.coreutils}/bin/true" ];
    GLAZE_EXPECTED = "";
    GLAZE_DEPS = lib.concatStringsSep "\n" (map (dep: "${dep}") deps);
  };
in { inherit driver expect planDiff dependsOn; }

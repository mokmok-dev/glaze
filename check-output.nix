{ pkgs, rustc ? pkgs.rustc, name ? "glaze-check", expected, program, args ? [ ] }:
derivation {
  inherit name;
  system = pkgs.stdenv.buildPlatform.system;
  builder = import ./driver.nix { inherit pkgs rustc; };
  args = [ "expect" program ] ++ args;
  GLAZE_EXPECTED = expected;
}

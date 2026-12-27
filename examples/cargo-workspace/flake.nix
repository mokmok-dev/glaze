{
  description = "Cargo workspace built with Glaze and flake-parts";

  inputs = {
    glaze.url = "path:../..";
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, glaze, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-darwin"
        "x86_64-linux"
      ];

      perSystem =
        { pkgs, ... }:
        let
          ws = glaze.lib.mkWorkspace {
            inherit pkgs;
            src = ./.;
          };
        in
        {
          apps = { };
          checks = ws.checks // { };
          devShells.default = pkgs.mkShell {
            packages = [
              pkgs.cargo
              pkgs.rustc
            ];
          };
          packages = ws.packages // { };
        };
    };
}

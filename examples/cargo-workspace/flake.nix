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

  outputs = inputs@{ flake-parts, glaze, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];

      perSystem = { pkgs, ... }:
        let
          ws = glaze.lib.mkWorkspace {
            inherit pkgs;
            src = ./.;
          };
        in {
          packages = ws.packages // { default = ws.packages.hello; };
          apps.default = {
            type = "app";
            program = "${ws.packages.hello}/bin/hello";
          };
          checks = ws.checks // {
            greeting = pkgs.runCommand "check-greeting" { } ''
              test "$(${ws.packages.hello}/bin/hello Glaze)" = 'Hello, Glaze!'
              touch "$out"
            '';
          };
          devShells.default = pkgs.mkShell {
            packages = [ pkgs.cargo pkgs.rustc ];
          };
        };
    };
}

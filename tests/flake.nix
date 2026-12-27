{
  description = "Glaze test suite";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/a349d4b3ce421fa2a68b233bf13609665ebf0884";
    glaze.url = "path:..";
  };

  outputs =
    {
      self,
      nixpkgs,
      glaze,
    }:
    let
      systems = [
        "aarch64-linux"
        "x86_64-linux"
      ];
      forAll = f: builtins.listToAttrs (map (system: {
        name = system;
        value = f system;
      }) systems);
      repo = builtins.path {
        path = glaze.outPath;
        name = "glaze-source";
        filter = path: _: !(builtins.elem (builtins.baseNameOf path) [ ".git" "result" ]);
      };
      nixpkgsSource = builtins.path {
        path = nixpkgs.outPath;
        name = "nixpkgs-source";
      };
      runner = system: mode:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          gitFixture = builtins.path {
            path = "${repo}/tests/external/repo";
            name = "glaze-git-fixture";
          };
          vendor = assert builtins.pathExists gitFixture;
            pkgs.rustPlatform.importCargoLock {
              lockFileContents = builtins.readFile (repo + "/tests/external/demo/Cargo.lock");
              allowBuiltinFetchGit = true;
            };
        in
        import ./runner.nix {
          inherit pkgs;
          nixpkgs = nixpkgsSource;
          repo = repo;
          mode = mode;
          extraTools = if mode == "external" then [ vendor ] else [ ];
        };
    in
    {
      apps = forAll (system: {
        default = {
          type = "app";
          program = "${runner system "workspace"}";
        };
        external = {
          type = "app";
          program = "${runner system "external"}";
        };
        bench = {
          type = "app";
          program = "${runner system "bench"}";
        };
      });
    };
}

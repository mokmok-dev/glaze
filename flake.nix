{
  description = "Glaze: incremental Cargo workspace builds with Nix dynamic derivations";
  inputs = { };
  outputs = _: {
    lib = {
      graph = import ./graph.nix;
      mkWorkspace = import ./workspace.nix;
      checkOutput = import ./check-output.nix;
    };
  };
}

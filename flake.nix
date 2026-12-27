{
  description = "Glaze: target-level Rust builds and dependency queries";
  inputs = { };
  outputs = _: {
    lib = {
      graph = import ./graph.nix;
      mkWorkspace = import ./workspace.nix;
      checkOutput = import ./check-output.nix;
    };
  };
}

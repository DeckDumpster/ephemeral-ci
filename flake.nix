{
  description = "dev shell for the tools this repo's pins and check rows name";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/7fd4004d0511991fff3a0524856a9be09e28c5f0";

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      # terraform is BSL-licensed (unfree); allow that one package only. The pinned
      # nixpkgs revision carries 1.16.6, the version ci.yml's `infra` job pins.
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfreePredicate = p: (nixpkgs.lib.getName p) == "terraform";
      };
    in {
      devShells.${system}.default = pkgs.mkShell {
        packages = [
          pkgs.terraform
        ];
      };
    };
}

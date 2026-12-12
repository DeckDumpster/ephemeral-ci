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

      # The providers the .terraform.lock.hcl files pin, as their official release
      # zips, so `terraform init` needs no registry (sp-avn0xd). Each sha256 is the
      # lock file's `zh:` hash for linux_amd64; bump both together.
      providers = [
        {
          address = "hashicorp/aws";
          version = "6.69.1";
          url = "https://releases.hashicorp.com/terraform-provider-aws/6.69.1/terraform-provider-aws_6.69.1_linux_amd64.zip";
          sha256 = "0ad1319a9fea21dacf084152e236cfd6c150ccc91854ad547c5ab9bc1cddad9a";
        }
        {
          address = "integrations/github";
          version = "6.13.0";
          url = "https://github.com/integrations/terraform-provider-github/releases/download/v6.13.0/terraform-provider-github_6.13.0_linux_amd64.zip";
          sha256 = "5dd05dee677f6ebdbed00cbb1b9be444ab2d1062d345cbc9ec50a47cb41b8622";
        }
      ];

      # Unpacked mirror layout, so init links each provider instead of copying it.
      providerMirror = pkgs.runCommand "terraform-provider-mirror" { nativeBuildInputs = [ pkgs.unzip ]; }
        (pkgs.lib.concatMapStrings (p: ''
          dir=$out/registry.terraform.io/${p.address}/${p.version}/linux_amd64
          mkdir -p "$dir"
          unzip -q ${pkgs.fetchurl { inherit (p) url sha256; }} -d "$dir"
        '') providers);

      # No `direct` block: a provider missing from the mirror fails, never downloads.
      # It sits in a bin/ on PATH so that `work checks`, which reuses a cached shell
      # while its PATH directories exist, rebuilds once the mirror is collected.
      terraformRc = pkgs.writeTextDir "bin/terraformrc" ''
        provider_installation {
          filesystem_mirror {
            path = "${providerMirror}"
          }
        }
      '';
    in {
      devShells.${system}.default = pkgs.mkShell {
        packages = [
          pkgs.terraform
          terraformRc
        ];
        TF_CLI_CONFIG_FILE = "${terraformRc}/bin/terraformrc";
      };
    };
}

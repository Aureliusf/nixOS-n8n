{
  description = "NixOS configuration for n8n-server";
  
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
  };
  
  outputs = { self, nixpkgs }: {
    nixosConfigurations.n8n-server = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        {
          imports = [ ./hardware-configuration.nix ];
        }
      ];
    };
  };
}

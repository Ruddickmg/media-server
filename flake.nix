{
  description = "NixOS media server - Plex + *arr suite + Deluge";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    declarr = {
      url = "github:upidapi/declarr";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    stylix = {
      url = "github:nix-community/stylix/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      nixpkgs-unstable,
      home-manager,
      disko,
      declarr,
      stylix,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs-unstable = import nixpkgs-unstable {
        inherit system;
        config.allowUnfree = true;
      };
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };
      # Local version pins ahead of nixpkgs (see pkgs/*/default.nix for why).
      # Exposed as flake packages so CI can push just these to the binary
      # cache — same pkgs-unstable.callPackage the service modules use, so
      # the store paths match what the system closure builds.
      localPkgs = {
        beszel = pkgs-unstable.callPackage ./pkgs/beszel { };
        cleanuparr = pkgs-unstable.callPackage ./pkgs/cleanuparr { };
        cross-seed = pkgs-unstable.callPackage ./pkgs/cross-seed { };
        seerr = pkgs-unstable.callPackage ./pkgs/seerr { };
        unpackerr = pkgs-unstable.callPackage ./pkgs/unpackerr { };
      };
      home-manager-config = {
        useGlobalPkgs = true;
        useUserPackages = true;
        backupFileExtension = "hm-backup";
        extraSpecialArgs = { inherit pkgs-unstable; };
        users.media-server = {
          imports = [ ./modules/home/media-server.nix ];
        };
        users.root = {
          imports = [ ./modules/home/root.nix ];
        };
      };
    in
    {
      packages.${system} = localPkgs;

      nixosConfigurations.media-server = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit pkgs-unstable declarr; };
        modules = [
          { nixpkgs.hostPlatform = system; }
          # Bazarr 1.6.2 is packaged from unstable; use its module too so
          # services.bazarr.settings is available.
          "${nixpkgs-unstable}/nixos/modules/services/misc/bazarr.nix"
          disko.nixosModules.disko
          declarr.nixosModules.default
          home-manager.nixosModules.home-manager
          stylix.nixosModules.stylix
          {
            home-manager = home-manager-config;
          }
          ./hosts/media-server/disko.nix
          ./hosts/media-server/default.nix
        ];
      };

      nixosConfigurations.media-server-ci = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit pkgs-unstable declarr; };
        modules = [
          { nixpkgs.hostPlatform = system; }
          # Bazarr 1.6.2 is packaged from unstable; use its module too so
          # services.bazarr.settings is available.
          "${nixpkgs-unstable}/nixos/modules/services/misc/bazarr.nix"
          disko.nixosModules.disko
          declarr.nixosModules.default
          home-manager.nixosModules.home-manager
          stylix.nixosModules.stylix
          {
            home-manager = home-manager-config;
          }
          ./hosts/media-server/disko.nix
          ./hosts/media-server/default.nix

        ];
      };
    };
}

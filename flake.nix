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
  };

  outputs =
    {
      nixpkgs,
      nixpkgs-unstable,
      home-manager,
      disko,
      declarr,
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
        users.media-server = {
          home.stateVersion = "24.05";
          home.packages = [
            pkgs.fzf
            pkgs.util-linux # Provides 'lsblk' for the mount plugin
            pkgs.udisks2 # Provides 'udisksctl' for the mount plugin
            # Read-only hardware diagnostics for on-server debugging.
            pkgs.iproute2
            pkgs.pciutils
            pkgs.ethtool
          ];
          programs.btop = {
            enable = true;
            settings = {
              color_theme = "gruvbox_material_dark";
              theme_background = false;
            };
          };
          # Same read-only git policy as the workstation: a debugging session
          # can inspect the flake but cannot change it. Everything else still
          # asks for approval before running.
          programs.opencode = {
            enable = true;
            package = pkgs-unstable.opencode;
            settings = {
              autoshare = false;
              autoupdate = true;
              permission.bash = {
                "git *" = "deny";
                "git status*" = "allow";
                "git log*" = "allow";
                "git diff*" = "allow";
                "git show*" = "allow";
                "git branch -v*" = "allow";
                "git branch --list*" = "allow";
                "git remote -v*" = "allow";
                "git remote --verbose*" = "allow";
                "git ls-files*" = "allow";
                "git rev-parse*" = "allow";
                "git describe*" = "allow";
                "git tag -l*" = "allow";
              };
            };
            tui.theme = "system";
          };
          programs.yazi = {
            enable = true;
            shellWrapperName = "yy";
            plugins = {
              mount = pkgs.fetchFromGitHub {
                owner = "PHONE1X";
                repo = "lsblk-mount.yazi";
                rev = "73e863ff4f0102e0ef6950f14163f0a4963f1cb4";
                hash = "sha256-HjIDBe2lG9w+tRalfdYIwOK2kRuVPFDPq37HqEdM7UQ=";
              };
            };
            keymap = {
              mgr.prepend_keymap = [
                {
                  on = "M";
                  run = "plugin mount";
                  desc = "Mount partitions";
                }
              ];
            };
            settings = {
              mgr = {
                ratio = [
                  1
                  4
                  3
                ];
                sort_by = "natural";
                sort_sensitive = true;
                sort_reverse = false;
                sort_dir_first = true;
                linemode = "none";
                show_hidden = true;
                show_symlink = true;
              };
              preview = {
                image_filter = "lanczos3";
                image_quality = 90;
                tab_size = 1;
                max_width = 1000;
                max_height = 1000;
                cache_dir = "";
                ueberzug_scale = 1;
                ueberzug_offset = [
                  0
                  0
                  0
                  0
                ];
              };

              tasks = {
                micro_workers = 5;
                macro_workers = 10;
                bizarre_retry = 5;
              };
            };
          };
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
          {
            home-manager = home-manager-config;
          }
          ./hosts/media-server/disko.nix
          ./hosts/media-server/default.nix

        ];
      };
    };
}

{
  pkgs,
  pkgs-unstable,
  ...
}:
{
  home.stateVersion = "24.05";

  home.packages = with pkgs; [
    # yazi's mount plugin shells out to lsblk/udisksctl.
    util-linux
    udisks2
    # Read-only hardware diagnostics for on-server debugging.
    iproute2
    pciutils
    ethtool
  ];

  programs.zsh = {
    enable = true;
    # /etc/zshrc from programs.zsh already runs compinit.
    enableCompletion = false;
    shellAliases = {
      ls = "eza";
      l = "eza";
      la = "eza -a";
      ll = "eza -la";
      cat = "bat";
      metrics = "btop";
    };
  };

  programs.zoxide.enable = true;
  programs.starship = {
    enable = true;
    settings = {
      add_newline = false;
      line_break.disabled = true;
    };
  };

  programs.bat.enable = true;
  programs.eza.enable = true;
  programs.fzf.enable = true;
  programs.btop.enable = true;

  programs.opencode = {
    enable = true;
    package = pkgs-unstable.opencode;
    settings = {
      autoshare = false;
      autoupdate = true;
      # Root gets a shell on the box, so ask before anything that can change
      # state. The git rules below keep inspection convenient but block
      # writes; later entries win over earlier ones.
      permissions = [
        {
          action = "shell";
          resource = "*";
          effect = "ask";
        }
        {
          action = "edit";
          resource = "*";
          effect = "ask";
        }
        {
          action = "shell";
          resource = "git *";
          effect = "deny";
        }
        {
          action = "shell";
          resource = "git status *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git log *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git diff *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git show *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git branch -v *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git branch --list *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git remote -v *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git remote --verbose *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git ls-files *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git rev-parse *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git describe *";
          effect = "allow";
        }
        {
          action = "shell";
          resource = "git tag -l *";
          effect = "allow";
        }
      ];
    };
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

  stylix.targets = {
    bat.enable = true;
    btop.enable = true;
    fzf.enable = true;
    opencode.enable = true;
    starship.enable = true;
    yazi.enable = true;
  };
}

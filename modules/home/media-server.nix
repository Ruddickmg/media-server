{
  ...
}:
{
  home.stateVersion = "24.05";

  programs.zsh = {
    enable = true;
    # /etc/zshrc from programs.zsh already runs compinit.
    enableCompletion = false;
  };

  # Only the prompt is shared with non-root users; the admin tools stay in
  # modules/home/root.nix.
  programs.starship = {
    enable = true;
    settings = {
      add_newline = false;
      line_break.disabled = true;
    };
  };

  stylix.targets.starship.enable = true;
}

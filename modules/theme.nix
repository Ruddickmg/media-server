{
  config,
  pkgs,
  ...
}:
let
  colors = config.lib.stylix.colors.withHashtag;
in
{
  stylix = {
    enable = true;
    polarity = "dark";
    base16Scheme = "${pkgs.base16-schemes}/share/themes/gruvbox-material-dark-soft.yaml";

    # Headless box: only the kernel console is themed here. Home Manager
    # targets are enabled per user for the interactive apps they actually run.
    autoEnable = false;
    targets.console.enable = true;
  };

  # Stylix has no zsh target, so pick the shell's visual accents from the same
  # palette for every user.
  programs.zsh.autosuggestions.highlightStyle = "fg=${colors.base03}";
  programs.zsh.syntaxHighlighting.styles = {
    command = "fg=${colors.base0B}";
    builtin = "fg=${colors.base0C}";
    alias = "fg=${colors.base0C}";
    function = "fg=${colors.base0D}";
    path = "fg=${colors.base0D}";
    globbing = "fg=${colors.base0E}";
    comment = "fg=${colors.base03}";
    unknown-token = "fg=${colors.base08}";
    default = "fg=${colors.base05}";
  };
}

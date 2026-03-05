{
  pkgs,
  ...
}:
{
  programs.zsh = {
    enable = true;
    sessionVariables = {
      EDITOR = "vim";
      VISUAL = "vim";
      LANG = "en_US.UTF-8";
      LC_ALL = "en_US.UTF-8";
      ZSH_THEME_TERM_TAB_TITLE_IDLE = "🐚 %~";
      ZSH_THEME_TERM_TITLE_IDLE = "🐚 %~";
    };
    shellAliases = {
      nvimdiff = "nvim -d";
    };
    oh-my-zsh = {
      enable = true;
      plugins = [ ];
    };
    initContent = ''
      ${builtins.readFile ./init.zsh}
      ${builtins.readFile ./terminal.zsh}
    '';
  };
}


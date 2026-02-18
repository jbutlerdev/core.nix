{
  pkgs,
  lib,
  ...
}:
{
  programs.git.ignores = [
    "*.swp"
    "*.swo"
    "*.swn"
    ".*.swp"
    ".*.swo"
    ".*.swn"
  ];

  programs.neovim = {
    enable = true;
    defaultEditor = true;
    viAlias = true;
    vimAlias = true;
    vimdiffAlias = true; # This enables nvimdiff command
    withRuby = false; # Disabled: Ruby provided by shadowenv for each project
    withNodeJs = true; # Needed for various plugins
    withPython3 = true; # Needed for some plugins

    # LSPs and development tools
    extraPackages = with pkgs; [
      # Language servers
      lua-language-server
      nil # Nix LSP
      # marksman # Markdown LSP - disabled: pulls in .NET runtime → Swift build chain
      typescript-language-server
      nodePackages.vscode-langservers-extracted # HTML/CSS/JSON LSP
      # rubyPackages.solargraph # Disabled: Use shadowenv ruby-lsp instead

      # Formatters and linters
      stylua
      nixfmt-rfc-style
      prettierd
      nodePackages.eslint_d # Fast ESLint daemon for TypeScript/JavaScript linting

      # Development tools
      git
      gh # GitHub CLI
      ripgrep
      fd
      fzf
      lazygit

      # Ruby development
      # Note: Ruby and related tools are managed by shadowenv per-project
      # Don't include Nix Ruby packages as they pollute PATH and conflict
      # with project-specific Ruby versions

      # Build tools for telescope-fzf-native
      gcc
      gnumake
    ];

    # LazyVim requires plugins to be loaded via lazy.nvim
    # So we just provide the base configuration
    extraLuaConfig = builtins.readFile ./init.lua;
  };

  # Link the lua configuration directory
  xdg.configFile."nvim/lua" = {
    source = ./lua;
    recursive = true;
  };

  # Copy lazy-lock.json from personal config to maintain plugin versions
  # TODO: Copy these files to the repository instead of using absolute paths
  # For now, commenting out to fix pure evaluation mode error
  # xdg.configFile."nvim/lazy-lock.json" = {
  #   source = /Users/jbutler/dotfiles/personal/config/nvim/lazy-lock.json;
  # };

  # # Copy other config files
  # xdg.configFile."nvim/stylua.toml" = {
  #   source = /Users/jbutler/dotfiles/personal/config/nvim/stylua.toml;
  # };

  # xdg.configFile."nvim/.neoconf.json" = {
  #   source = /Users/jbutler/dotfiles/personal/config/nvim/.neoconf.json;
  # };
}
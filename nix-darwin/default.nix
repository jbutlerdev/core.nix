{ ... }:
{
  imports = [
    ./fonts
    ./homebrew
    ./system
  ];

  nix.extraOptions = ''
    !include nix.conf.d/shopify.conf
  '';
}


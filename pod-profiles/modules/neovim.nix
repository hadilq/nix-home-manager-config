{
  extra-lua-config-files ? [ ],
  extra-plugins ? [ ],
  extra-treesitter-plugins ? p: [ ],
}:
{
  pkgs,
  lib,
  config,
  ...
}:
let
  luaDir = ./neovim;
  readLua = rel: builtins.readFile (luaDir + "/${rel}");
  # Home-manager installs plugins at ~/.local/share/nvim/site/pack/hm, a
  # directory symlink. Some environments (the nix-effect-pod image copier
  # before it learned to link directory symlinks) copy init.lua but skip
  # that pack. If the default path is missing, put the store pack on
  # packpath before any plugin is required. No-op when the default path
  # already exists, so a normal home-manager profile is unchanged.
  hmPack = config.xdg.dataFile."nvim/site/pack/hm".source or null;
  packRoot =
    if hmPack != null && hmPack != "" then builtins.dirOf (builtins.dirOf hmPack) else null;
  packpathFallback = lib.optionalString (packRoot != null) ''
    do
      local hm = vim.fn.stdpath("data") .. "/site/pack/hm"
      if not (vim.uv or vim.loop).fs_stat(hm) then
        vim.opt.packpath:prepend(${builtins.toJSON packRoot})
      end
    end
  '';
  # Order matters: leader in options.lua must run before any <leader> maps.
  initFiles = [
    "options.lua"
    "theme.lua"
    "plugins/treesitter.lua"
    "plugins/cmp.lua"
    "lsp.lua"
    "plugins/telescope.lua"
    "plugins/fff.lua"
    "plugins/fugitive.lua"
    "plugins/undotree.lua"
    "plugins/trouble.lua"
    "keymaps.lua"
  ];
  extraLua = lib.concatMapStringsSep "\n" lib.strings.fileContents extra-lua-config-files;
in
{
  # Nix-only Neovim: every plugin, grammar, LSP server and tool comes from
  # nixpkgs via home-manager's programs.neovim. Nothing is fetched at runtime.
  # extra-lua-config-files / extra-plugins / extra-treesitter-plugins are
  # appended so darwin and the development pods can extend this module.
  programs.neovim = {
    enable = true;
    defaultEditor = true;
    # home.stateVersion is 23.11, which still implies the old defaults.
    # Adopt the current lean ones: no Ruby or Python provider.
    withRuby = false;
    withPython3 = false;
    extraPackages = with pkgs; [
      nixd
      lua-language-server
    ];
    plugins =
      with pkgs.vimPlugins;
      [
        plenary-nvim
        nvim-web-devicons
        tokyonight-nvim
        catppuccin-nvim
        rose-pine
        kanagawa-nvim
        nord-nvim
        everforest
        gruvbox-nvim
        telescope-nvim
        telescope-fzy-native-nvim
        fff-nvim
        nvim-cmp
        cmp-nvim-lsp
        cmp-buffer
        cmp-path
        cmp-cmdline
        luasnip
        cmp_luasnip
        nvim-lspconfig
        (nvim-treesitter.withPlugins (
          p:
          [
            p.bash
            p.c
            p.cpp
            p.css
            p.html
            p.javascript
            p.json
            p.lua
            p.markdown
            p.markdown_inline
            p.nix
            p.python
            p.query
            p.rust
            p.toml
            p.tsx
            p.typescript
            p.vim
            p.vimdoc
            p.yaml
          ]
          ++ extra-treesitter-plugins p
        ))
        vim-fugitive
        undotree
        trouble-nvim
      ]
      ++ extra-plugins;
    initLua =
      packpathFallback
      + (lib.concatMapStringsSep "\n" (f: "-- ${f}\n${readLua f}") initFiles)
      + lib.optionalString (extraLua != "") "\n-- extra-lua-config-files\n${extraLua}";
  };
}

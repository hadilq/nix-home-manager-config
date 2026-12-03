{ pkgs, pkgs-unstable, lib, config, ... }:
let
  # Newer than pkgs.cursor-cli (2026-05); pkgs-unstable is imported
  # without allowUnfree, and this package is unfree.
  cursor-cli = (import pkgs-unstable.path {
    system = pkgs.stdenv.hostPlatform.system;
    config.allowUnfreePredicate = pkg: lib.getName pkg == "cursor-cli";
  }).cursor-cli;

  # Homebrew cask, not a Nix package. --no-sandbox is required because
  # Electron/Chromium helpers apply their own Seatbelt, and macOS cannot
  # nest sandboxes inside ai-run. Finder / Spotlight / Dock still start
  # the unsandboxed /Applications copy.
  grokBotApp = pkgs.writeShellScriptBin "grok-bot" ''
    app="/Applications/Grok Bot.app/Contents/MacOS/Grok Bot"
    if [ ! -x "$app" ]; then
      echo "grok-bot: $app is missing (install the Homebrew cask grok-bot)" >&2
      exit 1
    fi
    exec "$app" --no-sandbox "$@"
  '';

  neovim-nix = import ../pod-profiles/modules/neovim.nix {
    extra-lua-config-files = [ ];
    extra-treesitter-plugins = p: [
      p.java
      p.json
      p.vim
      p.html
      p.yaml
      p.dockerfile
      p.java
      p.kotlin
      p.swift
      p.kotlin
      p.ruby
      p.python
    ];
  };

  zsh-nix = import ../pod-profiles/modules/zsh.nix {
    initContent = ''
      EDITOR="vim"
    '';
  };
in
{
  imports = [
    ../modules/home.nix
    neovim-nix
    zsh-nix
  ];

  programs.fzf.package = pkgs-unstable.fzf;

  # Client for the secret-broker daemon (darwin/modules/secret-broker.nix):
  # `secret-broker unlock/lock/status`, `secret-run gh pr list`. Approve in a
  # terminal (the Wayland dialog is Linux-only); gpg-agent gets short caches
  # and pinentry-mac.
  programs.secret-broker = {
    enable = true;
    dialog.enable = false;
    gpgAgent.recommended = true;
    gpgAgent.pinentryPackage = pkgs.pinentry_mac;
  };

  # Run AI agents in a Seatbelt sandbox (ai-run, from the secret-broker
  # flake): ~/.netrc, ~/.config/gh, ~/.config/glab-cli, ~/.gnupg, ~/.ssh,
  # ~/.aws, keychains, browser profiles, other agents' logins... are
  # unreadable; $HOME is read-only except ~/dev, ~/Documents, ~/.cache,
  # ~/Library/Caches...; no gpg-agent/ssh-agent/keychain. `secret-run` still
  # works inside (agent socket). `ai-run --list`; `ai-run` alone = sandboxed shell.
  # `wrap` puts a sandboxed `claude` ahead of the real one on PATH.
  programs.ai-run = {
    enable = true;
    wrap = [
      pkgs.claude-code
      cursor-cli
      { package = grokBotApp; profile = "grok-bot"; }
    ];
    profiles.claude-code = {
      description = "Claude Code: its own ~/.claude, ~/.claude.json and keychain login";
      unmask = [ ".claude" ".claude.json" "Library/Keychains" ];
      writable = [ ".claude" ];
      # ~/.claude.json is replaced by rename (~/.claude.json.tmp.*, .backup)
      writablePrefix = [ ".claude.json" "Library/Keychains/login.keychain-db" ];
      # Claude Code keeps its OAuth login in the login keychain on macOS.
      keychain = true;
    };
    # cursor-cli's only binary is `cursor-agent` (not `cursor` / `agent`).
    # Default macOS login is the keychain; force the file store so this
    # profile does not need keychain access (and cannot read other items).
    # After activate: `cursor-agent login` writes ~/.cursor/auth.json.
    profiles.cursor-cli = {
      description = "Cursor CLI (cursor-agent): its own ~/.cursor, login in auth.json (not the keychain)";
      unmask = [ ".cursor" ];
      writable = [ ".cursor" ];
      env.AGENT_CLI_CREDENTIAL_STORE = "file";
    };
    # The module already defines grok-bot with Linux paths (~/.config/Grok Bot,
    # ~/.grokbot, ~/terminals). On macOS the Homebrew app keeps Chromium
    # state under ~/Library/Application Support/Grok Bot (masked by default).
    # Lists merge with the module defaults. keychain stays off: like Linux,
    # Electron safeStorage falls back to a file in the app dir. Seatbelt
    # cannot nest, so tool commands run in this profile (not grok-bot-tools).
    profiles.grok-bot = {
      description = "Grok Bot.app: Application Support, ~/.grokbot, ~/terminals; no keychain";
      unmask = [ "Library/Application Support/Grok Bot" ];
      writable = [
        "Library/Application Support/Grok Bot"
        "Library/HTTPStorages/com.anysphere.sand"
        "Library/Saved Application State/com.anysphere.sand.savedState"
        "Library/Logs/Grok Bot"
      ];
      # Prefs are a file in otherwise read-only ~/Library/Preferences.
      writablePrefix = [ "Library/Preferences/com.anysphere.sand.plist" ];
      # Prepend so tool commands (and secret-run) work even if the parent
      # PATH is thin. Seatbelt cannot nest grok-bot-tools on macOS.
      pathPrefix = [
        "${config.home.profileDirectory}/bin"
        "/usr/bin"
        "/bin"
        "/usr/sbin"
        "/sbin"
      ];
    };
  };

  # User-level instructions for Claude Code (also visible inside the sandbox).
  # linux/home.nix has no equivalent yet.
  home.file.".claude/CLAUDE.md".text = ''
    # GitHub / GitLab credentials

    This sandbox cannot read `~/.netrc`, `~/.config/gh`, `~/.config/glab-cli`,
    or `~/Library/Application Support/glab-cli`. Tokens live in secret-broker.

    Use the allowlisted commands (approval is prompted in the user's terminal):

    - `secret-run gh <args>` — GitHub CLI, read-only (prs, issues, repos, …)
    - `secret-run glab <args>` — GitLab CLI on gitlab.com, read-only (mrs, issues, …)
    - `secret-run git ls-remote [ --heads | --tags ] https://github.com/<owner>/<repo>`
    - `secret-run git ls-remote [ --heads | --tags ] https://gitlab.com/<group>/<project>`

    Do not call `gh` / `glab` / `git` directly for private remotes, and do not
    pass flags that print or redirect tokens (`--show-token`, `--hostname`,
    `-v`, `--verbose`, `--with-token`). `secret-run git` cannot see working
    trees; clone and push stay on the user's own shell.
  '';

  home.packages = with pkgs; [
    python3
    openssl
    nodejs
    zulu17
    podman
    podman-desktop
    qemu_full
    alacritty
    kotlin-language-server
    jdt-language-server # java
    sourcekit-lsp # swift
    sops
    awscli2
    ssm-session-manager-plugin
    yamlfmt
    glab
    ktlint
    claude-code
    cursor-cli
    xcodegen
    yq
  ];

  home.file.".ideavimrc" = {
    text = ''
      imap jj <Esc>
      set timeoutlen=500
    '';
  };
}

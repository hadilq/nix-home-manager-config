# secret-broker on macOS: AI agents (running as you) can USE the tokens in
# secrets/agent.sops.json through allowlisted commands (`secret-run gh pr
# list`) without being able to READ them. The daemon is a launchd daemon that
# drops to the `agent-secrets` user; each profile runs as its own `sb-<name>`
# user, which can't read your home directory (0750) and vice versa.
# Docs/threat model: ~/dev/secret-broker/README.md ("macOS").
#
#   secret-broker unlock --ttl 8h   # once, in a terminal you opened (pinentry-mac)
#   secret-run gh pr list -R owner/repo
#   secret-run glab mr list -R group/project
#   secret-broker lock              # or `lock --forget`
#
# First-time setup of secrets/agent.sops.json (the committed file is an
# unencrypted placeholder because the Mac gpg key has no encryption subkey):
#   gpg --quick-add-key 3DEA20B3BAB1EE11698FFFF2C74872E923A30AA8 cv25519 encr 2y
#   rm secrets/agent.sops.json && sops secrets/agent.sops.json
#     {"github": {"token": "ghp_..."}, "gitlab": {"token": "glpat-..."}}
#
# uid/gid block 410-429 (see secret-broker's nix/darwin-module.nix): 410
# agent-secrets, 411 group secret-broker, profiles pinned below.
{ pkgs, lib, localConfig, ... }:
let
  inherit (localConfig) userName homeDirectory;

  # Arguments that print or redirect credentials, send them to another host,
  # or run arbitrary code, in any position (also inside combined short flags).
  leakTokens = [
    "--hostname" "--hostname=*"
    "--debug" "--debug=*"
    "-v" "--verbose"
    "--show-token" "--with-token"
    "*://*" # full URLs (another host) as -R/--repo values or api paths
  ];

  # git credential helper for the `git` profile: the GitHub token only for
  # github.com, the GitLab token only for gitlab.com, nothing for other hosts.
  gitCredentialHelper = pkgs.writeShellScript "secret-broker-git-credential" ''
    test "''${1:-}" = get || exit 0
    host=
    while IFS='=' read -r k v; do
      [ "$k" = host ] && host=$v
    done
    case "$host" in
      github.com) printf 'username=x-access-token\npassword=%s\n' "$GITHUB_TOKEN" ;;
      gitlab.com) printf 'username=oauth2\npassword=%s\n' "$GITLAB_TOKEN" ;;
    esac
  '';

  # Credential files the sandbox hides; warn if they exist outside it too.
  oldCredentials = [
    ".netrc"
    ".config/gh"
    ".config/glab-cli"
    "Library/Application Support/glab-cli"
    ".git-credentials"
    ".config/git/credentials"
  ];
in
{
  services.secret-broker = {
    enable = true;
    users = [ userName ];

    # sops JSON encrypted to the Mac's gpg key (see ../../.sops.yaml). It is
    # encrypted, so being copied to the world-readable /nix/store is fine,
    # and a store path can't be swapped by anything running as you. Must be
    # tracked by git (flake). Add the real tokens with
    #   sops edit secrets/agent.sops.json
    secretsFile = ../../secrets/agent.sops.json;

    defaultTtl = 8 * 3600; # `secret-broker unlock` without --ttl
    maxTtl = 12 * 3600;
    gpgCacheLimits = {
      defaultCacheTtl = 900;
      maxCacheTtl = 7200;
    };

    # After the TTL (or `secret-broker lock`) the session is sealed: a PIN
    # (`secret-broker set-pin`) reopens it; `lock --forget` or a reboot wipes.
    approval = {
      sealedTimeout = 0;
      pin = {
        enable = true;
        minLength = 6;
        maxAttempts = 5;
      };
    };

    # GitHub CLI, read-mostly. The child runs in /var/lib/secret-broker/home/gh,
    # not your repo: name the repository with -R owner/repo.
    profiles.gh = {
      uid = 412;
      description = "GitHub CLI (read-mostly; use -R owner/repo)";
      command = "${pkgs.gh}/bin/gh";
      env.GH_TOKEN = "github.token";
      extraEnv = {
        GH_PROMPT_DISABLED = "1";
        GH_NO_UPDATE_NOTIFIER = "1";
        GH_NO_EXTENSION_UPDATE_NOTIFIER = "1";
        GH_SPINNER_DISABLED = "1";
      };
      path = [ pkgs.git pkgs.coreutils ];
      allow = [
        [ "pr" "list" "**" ]
        [ "pr" "view" "**" ]
        [ "pr" "diff" "**" ]
        [ "pr" "checks" "**" ]
        [ "pr" "status" "**" ]
        [ "issue" "list" "**" ]
        [ "issue" "view" "**" ]
        [ "issue" "status" "**" ]
        [ "run" "list" "**" ]
        [ "run" "view" "**" ]
        [ "workflow" "list" "**" ]
        [ "repo" "view" "**" ]
        [ "release" "list" "**" ]
        [ "release" "view" "**" ]
        [ "search" "**" ]
        # GET only: exactly one argument, a repos/... path
        [ "api" "repos/*" ]
      ];
      # Never print the token, change config or run arbitrary code.
      deny = [
        [ "auth" "**" ]
        [ "alias" "**" ]
        [ "extension" "**" ]
        [ "config" "**" ]
        [ "secret" "**" ]
        [ "variable" "**" ]
        [ "ssh-key" "**" ]
        [ "gpg-key" "**" ]
        [ "codespace" "**" ]
        [ "attestation" "**" ]
      ];
      denyTokens = leakTokens ++ [ "--web" "-w" ];
    };

    # GitLab CLI, read-mostly. GITLAB_HOST pins the host the token goes to;
    # host-qualified -R values and URLs are refused.
    profiles.glab = {
      uid = 413;
      description = "GitLab CLI (read-mostly; use -R group/project)";
      command = "${pkgs.glab}/bin/glab";
      env.GITLAB_TOKEN = "gitlab.token";
      extraEnv = {
        GITLAB_HOST = "gitlab.com";
        GLAB_CHECK_UPDATE = "false";
        GLAB_SEND_TELEMETRY = "false";
        NO_PROMPT = "true";
        NO_COLOR = "1";
      };
      path = [ pkgs.git pkgs.coreutils ];
      allow = [
        [ "mr" "list" "**" ]
        [ "mr" "view" "**" ]
        [ "mr" "diff" "**" ]
        [ "issue" "list" "**" ]
        [ "issue" "view" "**" ]
        [ "ci" "list" "**" ]
        [ "ci" "view" "**" ]
        [ "ci" "status" "**" ]
        [ "release" "list" "**" ]
        [ "release" "view" "**" ]
        [ "repo" "view" "**" ]
        # GET only: exactly one argument, a projects/... path
        [ "api" "projects/*" ]
      ];
      deny = [
        [ "auth" "**" ]
        [ "config" "**" ]
        [ "alias" "**" ]
        [ "token" "**" ]
        [ "variable" "**" ]
        [ "ssh-key" "**" ]
        [ "gpg-key" "**" ]
        [ "deploy-key" "**" ]
        [ "securefile" "**" ]
      ];
      # also host-qualified repos (host.tld/group/project)
      denyTokens = leakTokens ++ [ "--web" "-w" "*.*/*/*" ];
    };

    # git over HTTPS with the GitHub/GitLab tokens instead of ~/.netrc /
    # osxkeychain. The child runs as sb-git in its own home and can't see
    # your working trees, so this is for remote-only commands (access to a
    # private repo, branches/tags). Push from your own shell or over SSH.
    profiles.git = {
      uid = 414;
      description = "git ls-remote over HTTPS with the github/gitlab tokens (no working tree)";
      command = "${pkgs.git}/bin/git";
      # Fixed, not caller-controlled: only our host-aware helper, no
      # redirects, https only, no user/system config.
      fixedArgs = [
        "-c" "credential.helper="
        "-c" "credential.helper=${gitCredentialHelper}"
        "-c" "core.askPass="
        "-c" "http.followRedirects=false"
        "-c" "protocol.allow=never"
        "-c" "protocol.https.allow=always"
      ];
      env = {
        GITHUB_TOKEN = "github.token";
        GITLAB_TOKEN = "gitlab.token";
      };
      extraEnv = {
        GIT_TERMINAL_PROMPT = "0";
        GIT_CONFIG_NOSYSTEM = "1";
        GIT_CONFIG_GLOBAL = "/dev/null";
      };
      path = [ pkgs.git pkgs.coreutils ];
      allow = [
        [ "ls-remote" "https://github.com/*" ]
        [ "ls-remote" "--heads" "https://github.com/*" ]
        [ "ls-remote" "--tags" "https://github.com/*" ]
        [ "ls-remote" "https://gitlab.com/*" ]
        [ "ls-remote" "--heads" "https://gitlab.com/*" ]
        [ "ls-remote" "--tags" "https://gitlab.com/*" ]
      ];
      denyTokens = [
        "-c" "-c*" "--config-env" "--config-env=*"
        "--upload-pack" "--upload-pack=*" "--exec" "--exec=*" "-u"
        "*@*" "--debug" "-v" "--verbose"
      ];
    };
  };

  # Tokens should live only in secrets/agent.sops.json now. Warn (names only,
  # never contents) about credential files that an unsandboxed process could
  # still read.
  system.activationScripts.postActivation.text = lib.mkAfter ''
    for p in ${lib.escapeShellArgs (map (p: "${homeDirectory}/${p}") oldCredentials)}; do
      if [ -e "$p" ] || [ -L "$p" ]; then
        echo "secret-broker: warning: $p exists; move its token into secrets/agent.sops.json (sops edit) and delete it" >&2
      fi
    done
  '';
}

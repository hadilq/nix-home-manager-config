{
  pkgs,
  lib,
  localConfig,
  ...
}:
let
  inherit (pkgs) stdenv;
in
{
  programs.git = {
    enable = true;
    lfs = {
      enable = true;
      skipSmudge = true;
    };
    settings = {
      core = {
        editor = "vim";
        fileMode = false;
      };
      credential.helper = lib.optionals stdenv.hostPlatform.isDarwin "osxkeychain";
    };

    includes = [
      {
        contents = {
          init.defaultBranch = "main";
          user = {
            email = localConfig.gitEmail;
            name = localConfig.gitName;
            signingKey = localConfig.gitSigningKey;
          };
          commit = {
            gpgSign = true;
          };
        };
      }
    ];
  };
}

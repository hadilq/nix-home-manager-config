{ pkgs, lib, ... }:
let
  inherit (pkgs) stdenv;
in
{
  programs.gpg = {
    enable = true;
  };

  # Linux and macOS (launchd agent on macOS; ssh support stays Linux-only so
  # the Mac keeps its own ssh-agent).
  services.gpg-agent = {
    enable = true;
    enableSshSupport = stdenv.hostPlatform.isLinux;
    pinentry.package = if stdenv.hostPlatform.isDarwin then pkgs.pinentry_mac else pkgs.pinentry-tty;
    # Short passphrase caches: a warm cache lets any process running as this
    # user decrypt or sign silently (secret-broker also refuses to unlock
    # above these limits).
    defaultCacheTtl = 900;
    maxCacheTtl = 7200;
  }
  // lib.optionalAttrs stdenv.hostPlatform.isLinux {
    defaultCacheTtlSsh = 900;
    maxCacheTtlSsh = 7200;
  };
}

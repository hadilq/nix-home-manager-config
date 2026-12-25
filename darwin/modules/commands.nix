{ pkgs, localConfig, ... }:
let
  inherit (pkgs) lib;
  inherit (localConfig) local-projects;

  mkDevPortsContainerCommands = ports: dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --volume=${dir}:/home/dev/src \
        ${
          lib.strings.concatStrings (lib.map (p: " -p ${builtins.toString p}:${builtins.toString p}") ports)
        } --user 1000:1000 --userns keep-id:uid=1000,gid=1000\
        --name=${name}-dev dev-machine:latest

      podman exec -it --user root ${name}-dev nix-daemon &>/dev/null &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  mkDevContainerCommands = dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --volume=${dir}:/home/dev/src \
        --user 1000:1000 --userns keep-id:uid=1000,gid=1000\
        --name=${name}-dev dev-machine:latest

      podman exec -it --user root ${name}-dev nix-daemon &>/dev/null &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  # Same list as linux. Crawler and tensorflow stay on the Linux helpers.
  container-projects = localConfig.container-projects or [ ];

  normalizeContainerProject =
    entry:
    if builtins.isString entry then
      {
        name = entry;
        kind = "dev";
        ports = [ ];
      }
    else
      {
        name = entry.name or (throw "container-projects: each entry needs a name");
        kind = entry.kind or "dev";
        ports = entry.ports or [ ];
      };

  projectDirectory =
    name:
    local-projects.${"${name}-dir"}
      or (throw "container-projects: ${name} has no ${name}-dir in local-projects");

  containerProjectCommands =
    entry:
    let
      project = normalizeContainerProject entry;
      inherit (project) name kind ports;
      dir = projectDirectory name;
    in
    if kind == "crawler" || kind == "tensorflow" then
      [ ]
    else if kind == "ports" || kind == "cache" || kind == "gpu" then
      if ports == [ ] then
        throw "container-projects: ${name} kind ${kind} needs a non-empty ports list"
      else
        mkDevPortsContainerCommands ports dir name
    else if kind == "dev" || kind == "kvm" || kind == "x11" || kind == "nvidia" then
      mkDevContainerCommands dir name
    else
      throw "container-projects: ${name} has unknown kind ${kind}";
in
{
  home.packages = [ ] ++ (lib.concatMap containerProjectCommands container-projects);
}

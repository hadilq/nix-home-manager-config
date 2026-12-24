{
  config,
  pkgs,
  localConfig,
  inputs,
  ...
}:
let
  inherit (pkgs) lib;
  inherit (localConfig) local-projects;
  # Names listed in .local-config.nix `ai-effect-projects` use `ai-effect`.
  # The harness stays on the host. `<name>-grok` is
  # `podman exec` into `<name>-dev`. The shell inside the container is
  # `/bin/sh`. secret-broker also has docker, ssh, ssh+podman, and
  # ssh+docker helpers.
  # `ai-effect-ssh` is a list of containers that are already running on
  # another machine. Each entry's `<name>-grok` shell is
  # `ssh <target> -t <runtime> exec -it <container> <shell>`.
  # `runtime` is `podman` or `docker` (default podman). `shell` defaults
  # to zsh. File tools see that container's filesystem.
  ai-effect-projects = localConfig.ai-effect-projects or [ ];
  inAiEffect = name: lib.elem name ai-effect-projects;
  ai-effect-ssh = localConfig.ai-effect-ssh or [ ];
  aiEffect = {
    inherit pkgs lib;
  };
  mkAiEffectPodmanCommand = inputs.secret-broker.lib.mkAiEffectPodmanCommand aiEffect;
  mkAiEffectSshPodmanCommand = inputs.secret-broker.lib.mkAiEffectSshPodmanCommand aiEffect;
  mkAiEffectSshDockerCommand = inputs.secret-broker.lib.mkAiEffectSshDockerCommand aiEffect;
  grokBin =
    (import pkgs.path {
      inherit (pkgs) system;
      config.allowUnfreePredicate = pkg: lib.getName pkg == "grok-build";
    }).grok-build
    + "/bin/grok";
  # nix-effect-pod's sftp-server, passed into the remote helper. The helper
  # does not assume this path.
  containerSftp = "/nix/var/nix/profiles/default/libexec/sftp-server";
  # Host devices, no Podman host.containers.internal line, and the host's
  # cc. The flag list lives in nix-effect-pod; this only invokes it.
  # `podman start` does not reapply these. Recreate with launch-*-container.
  kvmPodmanArgs = "$(${pkgs.runtimeShell} ${inputs.nix-effect-pod}/modules/microvm-podman-args.sh)";
  # Images already built only have /bin/sh. pod.nix links echo and sleep
  # for new images. Until that image is rebuilt, an unsandboxed
  # secret-broker test execs /bin/echo, fails to report the missing file,
  # and the child aborts with exit 134.
  ensureProfileBins = name: ''
    podman exec --user root ${name} /bin/sh -c 'prof=/nix/var/nix/profiles/default/bin; for t in echo sleep; do if [ ! -x /bin/$t ] && [ -x "$prof/$t" ]; then ln -sfn "$prof/$t" /bin/$t; fi; done'
  '';
  browser-commands = name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      export DOWNLOAD_DIR=$(mktemp -d /tmp/${name}-download-XXXX)
      echo "DOWNLOAD_DIR=$DOWNLOAD_DIR"

      podman run -td --rm --volume=''${DOWNLOAD_DIR}:/home/dev/Downloads\
        --volume=/tmp/.X11-unix/:/tmp/.X11-unix/ -e DISPLAY=$DISPLAY\
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=${name} ${name}-pod:latest

      podman exec -it ${name} ${name} 2>&1 &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name} && podman rm ${name}
    '')
  ];

  crawler-commands = [
    (pkgs.writeShellScriptBin "launch-crawler-container" ''
      podman run -td --rm --pod new:crawler-pod  --volume=${local-projects.crawler-dir}:/home/dev/src \
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=crawler-dev dev-pod:latest

      cd ${local-projects.crawler-dir}/container
      source .env
      podman run --pod crawler-pod\
        --volume=$PWD/data:$DB_DATA\
        -e POSTGRES_DB=$DB_NAME -e POSTGRES_USER="$DB_USER"\
        -e POSTGRES_PASSWORD="$DB_PASSWORD"\
        -e PGDATA=$DB_DATA -e DB_PORT=$DB_PORT\
        -e DB_TEST_DATA=$DB_TEST_DATA -e DB_TEST_NAME=$DB_TEST_NAME\
        --name postgresdb -d postgres

      podman exec -it --user root crawler-dev nix-daemon  &>/dev/null &

      podman cp create-tables.sh postgresdb:/root/create-tables.sh
      podman exec -it crawler-dev /root/create-tables.sh 2>&1 &
    '')

    (pkgs.writeShellScriptBin "stop-crawler-container" ''
      podman stop crawler-dev || true
      podman rm crawler-dev || true
      podman stop postgresdb || true
      podman rm postgresdb || true
      podman pod rm crawler-pod || true
    '')
  ];

  tensorflow-commands = [
    (pkgs.writeShellScriptBin "launch-tensorflow-container" ''
      podman run -td --rm --pod new:tensorflow-pod --volume=${local-projects.tensorflow-dir}:/home/dev/src \
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=tensorflow-dev dev-pod:latest

      podman exec -it --user root tensorflow-dev nix-daemon &>/dev/null &

      mkdir -p ${local-projects.tensorflow-dir}/.packages
      mkdir -p ${local-projects.tensorflow-dir}/.bazelcache

      podman run -td --rm --pod tensorflow-pod --name=tf-sig -w /tf/tensorflow -d \
        --env TF_PYTHON_VERSION=3.9 \
        -v "${local-projects.tensorflow-dir}/.packages:/tf/pkg" \
        -v "${local-projects.tensorflow-dir}:/tf/tensorflow" \
        -v "${local-projects.tensorflow-dir}/.bazelcache:/tf/cache" \
        tf-sig-devel
    '')

    (pkgs.writeShellScriptBin "stop-tensorflow-container" ''
      podman stop tensorflow-dev || true
      podman rm tensorflow-dev || true
      podman stop tf-sig || true
      podman rm tf-sig || true
      podman pod rm tensorflow-pod || true
    '')
  ];

  mkXDevContainerCommands = dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''

      podman run -td --rm --volume=${dir}:/home/dev/src\
        --volume=/tmp/.X11-unix/:/tmp/.X11-unix/ -e DISPLAY=$DISPLAY \
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=${name}-dev dev-pod:latest

      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      podman start ${name}-dev
      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  mkDevPortsContainerCommands = ports: dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --volume=${dir}:/home/dev/src \
        ${
          lib.strings.concatStrings (
            lib.map (p: " -p 127.0.0.1:${builtins.toString p}:${builtins.toString p}") ports
          )
        } --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=${name}-dev dev-pod:latest

      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      podman start ${name}-dev
      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  mkDevCacheWithPortsContainerCommands = ports: dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --volume=${dir}:/home/dev/src --volume=${dir}/cache:/home/dev/.cache\
        ${
          lib.strings.concatStrings (lib.map (p: " -p ${builtins.toString p}:${builtins.toString p}") ports)
        } --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=${name}-dev dev-pod:latest

      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      podman start ${name}-dev
      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  mkDevCacheWithPortsAndGpuContainerCommands = ports: dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --volume=${dir}:/home/dev/src --volume=${dir}/cache:/home/dev/.cache\
        ${
          lib.strings.concatStrings (lib.map (p: " -p ${builtins.toString p}:${builtins.toString p}") ports)
        } --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --device=nvidia.com/gpu=all \
        --name=${name}-dev dev-gpu-pod:latest

      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      podman start ${name}-dev
      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  mkDevContainerCommands = dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --volume=${dir}:/home/dev/src \
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=${name}-dev dev-pod:latest

      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      podman start ${name}-dev
      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  # Same lifecycle as mkDevContainerCommands, with the host KVM device and
  # the rest of what a NixOS VM test needs. secret-broker's `nix flake check`
  # runs its VM test in this container.
  mkKvmDevContainerCommand = dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td ${kvmPodmanArgs} --volume=${dir}:/home/dev/src \
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=${name}-dev dev-pod:latest

      ${ensureProfileBins "${name}-dev"}
      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      podman start ${name}-dev
      ${ensureProfileBins "${name}-dev"}
      podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  # `<name>-grok` only. launch, start, and stop stay on
  # `mkDevContainerCommands`. The container is already running.
  mkAiEffectCommands = dir: name: [
    (mkAiEffectPodmanCommand {
      package = config.programs.secret-broker.package;
      inherit name;
      projectDir = dir;
      harness = grokBin;
      commandName = "${name}-grok";
      container = "${name}-dev";
      shell = "/bin/sh";
      user = ''"$(id -u):$(id -g)"'';
      home = "/home/dev";
      forwardEnv = [
        "TERM"
        "LANG"
      ];
    })
  ];

  # The container is already running. `runtime` selects
  # `mkAiEffectSshPodmanCommand` or `mkAiEffectSshDockerCommand`.
  # The workdir is `directory` when the container has that path, otherwise
  # that container's only bind or volume mount.
  mkSshAiEffectCommands =
    {
      name,
      target,
      container,
      directory,
      shell ? "zsh",
      runtime ? "podman",
      sftpServer ? containerSftp,
    }:
    let
      sshCommand =
        if runtime == "podman" then
          mkAiEffectSshPodmanCommand
        else if runtime == "docker" then
          mkAiEffectSshDockerCommand
        else
          throw "ai-effect-ssh ${name}: runtime must be podman or docker";
    in
    [
      (sshCommand {
        package = config.programs.secret-broker.package;
        inherit
          name
          target
          container
          directory
          shell
          sftpServer
          ;
        harness = grokBin;
        commandName = "${name}-grok";
      })
    ];

  # Lifecycle is always the plain dev container. ai-effect only adds `<name>-grok`.
  devCommands =
    name: dir: nm:
    mkDevContainerCommands dir nm ++ lib.optionals (inAiEffect name) (mkAiEffectCommands dir nm);

  sshAiEffectCommands = lib.concatLists (map mkSshAiEffectCommands ai-effect-ssh);

  checkDir =
    name: commands-fn:
    (lib.optionals (builtins.hasAttr "${name}-dir" local-projects) (
      commands-fn local-projects.${"${name}-dir"} name
    ));
in
{
  home.packages =
    [ ]
    ++ (browser-commands "firefox")
    ++ (browser-commands "librewolf")
    ++ (lib.optionals (builtins.hasAttr "crawler-dir" local-projects) crawler-commands)
    ++ (lib.optionals (builtins.hasAttr "tensorflow-dir" local-projects) tensorflow-commands)
    ++ (checkDir "ml" (devCommands "ml"))
    ++ (checkDir "cv" (devCommands "cv"))
    ++ (checkDir "note" (mkDevPortsContainerCommands [ 1112 ]))
    ++ (checkDir "trustycity" (
      dir: name:
      mkKvmDevContainerCommand dir name ++ lib.optionals (inAiEffect name) (mkAiEffectCommands dir name)
    ))
    ++ (checkDir "secret-broker" (
      dir: name:
      mkKvmDevContainerCommand dir name ++ lib.optionals (inAiEffect name) (mkAiEffectCommands dir name)
    ))
    ++ (checkDir "einstein" (devCommands "einstein"))
    ++ (checkDir "tmp-android" mkXDevContainerCommands)
    ++ (checkDir "clipboard-manager" (devCommands "clipboard-manager"))
    ++ (checkDir "bevy-wasm-gallery" (mkDevPortsContainerCommands [ 1115 ]))
    ++ (checkDir "rqbit" (devCommands "rqbit"))
    ++ (checkDir "had-on" (mkDevPortsContainerCommands [ 1111 ]))
    ++ (checkDir "tabular" (devCommands "tabular"))
    ++ (checkDir "graph-type-nn-distill" (devCommands "graph-type-nn-distill"))
    ++ (checkDir "local-llm" (mkDevCacheWithPortsContainerCommands [ 8083 ]))
    ++ sshAiEffectCommands;
}

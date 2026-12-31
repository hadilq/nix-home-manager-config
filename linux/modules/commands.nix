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
  # `.local-config.nix` `container-projects` is the only list of projects
  # that get container commands. This file does not name them.
  # Each entry is a string (plain dev container) or an attribute set
  # `{ name, kind ? "dev", ports ? [ ] }`. `kind` is `dev`, `ports`,
  # `cache`, `gpu`, `nvidia`, `x11`, `kvm`, `crawler`, or `tensorflow`.
  # The directory is `local-projects.<name>-dir`.
  # Names listed in `.local-config.nix` `ai-effect-projects` use `ai-effect`
  # when `kind` is `dev` or `kvm`.
  # `<name>-grok` file tools see the inside of `<name>-dev`. Shell commands
  # are `podman exec` into that container, with workdir `/home/dev/src`.
  # The configured shell is `/bin/sh`. Grok is handed a tool shell named
  # `bash`, and the command runs as `bash` inside the container.
  # secret-broker also has
  # docker, ssh, ssh+podman, and ssh+docker helpers.
  # `ai-effect-ssh` is a list of containers that are already running on
  # another machine. Each entry's `<name>-grok` shell is
  # `ssh <target> -t <runtime> exec -it <container> <shell>`.
  # `runtime` is `podman` or `docker` (default podman). `shell` defaults
  # to zsh. File tools see that container's filesystem.
  container-projects = localConfig.container-projects or [ ];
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
  # launch-* records them on the container. start-* keeps that container.
  kvmPodmanArgs = "$(${pkgs.runtimeShell} ${inputs.nix-effect-pod}/modules/microvm-podman-args.sh)";
  # pod.nix bakes a PATH of the Nix profiles only. The NVIDIA CDI spec
  # mounts nvidia-smi at /usr/bin/nvidia-smi when the run asks for
  # nvidia.com/gpu. That directory is not on the image PATH, so the
  # command is missing until this env is set at create time.
  nvidiaContainerPath = "/usr/bin:/home/dev/.nix-profile/bin:/nix/var/nix/profiles/default/bin:/nix/var/nix/profiles/default/sbin";
  # The container's writable layer is the cache. start-* uses `podman start`
  # and never removes it. CDI often does not mount the host GPU binaries
  # again on start, and /etc/cdi leaves glibc out, so copy the host
  # nvidia-smi and any store paths it needs into the layer. A read-only
  # bind of glibc makes Nix fail with "chmod .../glibc/lib: Read-only
  # file system", which is why this is an import and not a mount.
  # Run this before nix-daemon so the two do not share the store lock.
  wireHostNvidia = name: ''
    smi=$(command -v nvidia-smi) || {
      echo "nvidia-smi is not on PATH; GPU binaries were not wired" >&2
      exit 1
    }
    smi=$(readlink -f "$smi")
    host_interp=$(grep -a -o '/nix/store/[^[:space:]]*ld-linux[^[:space:]]*' "$smi" | head -1)
    pid=$(podman inspect --format '{{.State.Pid}}' ${name}-dev)
    if ! grep -q ' /usr/bin/nvidia-smi ' /proc/"$pid"/mountinfo 2>/dev/null; then
      guest_interp=$(podman exec ${name}-dev grep -a -o '/nix/store/[^[:space:]]*ld-linux[^[:space:]]*' /usr/bin/nvidia-smi 2>/dev/null | head -1 || true)
      if [ "$host_interp" != "$guest_interp" ]; then
        podman exec --user root ${name}-dev rm -f /usr/bin/nvidia-smi
        podman cp "$smi" ${name}-dev:/usr/bin/nvidia-smi
        podman exec --user root ${name}-dev chmod 555 /usr/bin/nvidia-smi
      fi
    fi
    missing=""
    for p in $host_interp $(ldd "$smi" | sed -n 's/.*\(\/nix\/store\/[^[:space:]]*\).*/\1/p'); do
      rel=''${p#/nix/store/}
      top=''${rel%%/*}
      sp=/nix/store/$top
      case " $missing " in
        *" $sp "*) continue ;;
      esac
      if podman exec ${name}-dev test -e "$sp"; then
        continue
      fi
      missing="$missing $sp"
    done
    if [ -n "$missing" ]; then
      (
        set -o pipefail
        nix-store --export $missing | podman exec -i --user root ${name}-dev nix-store --import
      )
    fi
  '';
  # `podman start` keeps PortBindings from create, and sometimes nothing
  # listens afterwards. When the host port is closed, forward it into the
  # container network namespace. The container itself stays as it is.
  stopPortForwarders = name: ''
    for pidfile in /tmp/${name}-dev-port-*.pid; do
      [ -e "$pidfile" ] || continue
      forwarder=$(cat "$pidfile")
      kill -- "-$forwarder" 2>/dev/null || kill "$forwarder" 2>/dev/null || true
      rm -f "$pidfile"
    done
  '';
  ensurePublishedPorts =
    bind: ports: name:
    ''
      pid=$(podman inspect --format '{{.State.Pid}}' ${name}-dev)
      ${lib.concatMapStrings (port: ''
        if ! ${pkgs.iproute2}/bin/ss -H -ltn sport = :${builtins.toString port} | grep -q .; then
          if ! ${pkgs.util-linux}/bin/nsenter -t "$pid" -n ${pkgs.coreutils}/bin/true; then
            echo "cannot enter ${name}-dev network namespace to publish port ${builtins.toString port}" >&2
            exit 1
          fi
          ${pkgs.util-linux}/bin/setsid ${pkgs.socat}/bin/socat TCP-LISTEN:${builtins.toString port},fork,reuseaddr,bind=${bind} EXEC:"${pkgs.util-linux}/bin/nsenter -t $pid -n ${pkgs.socat}/bin/socat STDIO TCP\:127.0.0.1\:${builtins.toString port}" < /dev/null > /tmp/${name}-dev-port-${builtins.toString port}.log 2>&1 &
          echo $! > /tmp/${name}-dev-port-${builtins.toString port}.pid
        fi
      '') ports}
    '';
  # `podman start` on an already-running container exits non-zero.
  keepAndStart = name: ''
    if ! podman start ${name}-dev; then
      running=$(podman inspect --format '{{.State.Running}}' ${name}-dev 2>/dev/null || echo false)
      if [ "$running" != true ]; then
        exit 1
      fi
    fi
  '';
  startNixDaemon = name: ''
    podman exec -it --user root ${name}-dev nix-daemon < /dev/null > /dev/null 2>&1 &
  '';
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

  crawler-commands = dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --rm --pod new:${name}-pod  --volume=${dir}:/home/dev/src \
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=${name}-dev dev-pod:latest

      cd ${dir}/container
      source .env
      podman run --pod ${name}-pod\
        --volume=$PWD/data:$DB_DATA\
        -e POSTGRES_DB=$DB_NAME -e POSTGRES_USER="$DB_USER"\
        -e POSTGRES_PASSWORD="$DB_PASSWORD"\
        -e PGDATA=$DB_DATA -e DB_PORT=$DB_PORT\
        -e DB_TEST_DATA=$DB_TEST_DATA -e DB_TEST_NAME=$DB_TEST_NAME\
        --name postgresdb -d postgres

      podman exec -it --user root ${name}-dev nix-daemon  &>/dev/null &

      podman cp create-tables.sh postgresdb:/root/create-tables.sh
      podman exec -it ${name}-dev /root/create-tables.sh 2>&1 &
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
      podman stop postgresdb || true
      podman rm postgresdb || true
      podman pod rm ${name}-pod || true
    '')
  ];

  tensorflow-commands = dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --rm --pod new:${name}-pod --volume=${dir}:/home/dev/src \
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=${name}-dev dev-pod:latest

      podman exec -it --user root ${name}-dev nix-daemon &>/dev/null &

      mkdir -p ${dir}/.packages
      mkdir -p ${dir}/.bazelcache

      podman run -td --rm --pod ${name}-pod --name=tf-sig -w /tf/tensorflow -d \
        --env TF_PYTHON_VERSION=3.9 \
        -v "${dir}/.packages:/tf/pkg" \
        -v "${dir}:/tf/tensorflow" \
        -v "${dir}/.bazelcache:/tf/cache" \
        tf-sig-devel
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
      podman stop tf-sig || true
      podman rm tf-sig || true
      podman pod rm ${name}-pod || true
    '')
  ];

  mkXDevContainerCommands = dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --rm --volume=${dir}:/home/dev/src\
        --volume=/tmp/.X11-unix/:/tmp/.X11-unix/ -e DISPLAY=$DISPLAY \
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --name=${name}-dev dev-pod:latest

      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      ${keepAndStart name}
      ${startNixDaemon name}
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

      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      ${stopPortForwarders name}
      ${keepAndStart name}
      ${ensurePublishedPorts "127.0.0.1" ports name}
      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      ${stopPortForwarders name}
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

      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      ${stopPortForwarders name}
      ${keepAndStart name}
      ${ensurePublishedPorts "0.0.0.0" ports name}
      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      ${stopPortForwarders name}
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
        --env PATH=${nvidiaContainerPath} \
        --name=${name}-dev dev-gpu-pod:latest

      ${wireHostNvidia name}
      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      ${stopPortForwarders name}
      ${keepAndStart name}
      ${wireHostNvidia name}
      ${ensurePublishedPorts "0.0.0.0" ports name}
      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      ${stopPortForwarders name}
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  # Plain dev-pod plus the host NVIDIA device. Same lifecycle as
  # mkDevContainerCommands. The CDI hook mounts nvidia-smi into /usr/bin.
  mkNvidiaDevContainerCommands = dir: name: [
    (pkgs.writeShellScriptBin "launch-${name}-container" ''
      podman run -td --volume=${dir}:/home/dev/src \
        --user $(id -u):$(id -g) --userns keep-id:uid=$(id -u),gid=$(id -g)\
        --device=nvidia.com/gpu=all \
        --env PATH=${nvidiaContainerPath} \
        --name=${name}-dev dev-pod:latest

      ${wireHostNvidia name}
      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      ${keepAndStart name}
      ${wireHostNvidia name}
      ${startNixDaemon name}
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

      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      ${keepAndStart name}
      ${startNixDaemon name}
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
      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "start-${name}-container" ''
      ${keepAndStart name}
      ${ensureProfileBins "${name}-dev"}
      ${startNixDaemon name}
    '')

    (pkgs.writeShellScriptBin "stop-${name}-container" ''
      podman stop ${name}-dev || true
      podman rm ${name}-dev || true
    '')
  ];

  # `<name>-grok` only. launch, start, and stop stay on
  # `mkDevContainerCommands`. The container is already running.
  # `directory` is the workdir inside the container. The helper mounts
  # that container's filesystem with `sftpServer`.
  mkAiEffectCommands = dir: name: [
    (mkAiEffectPodmanCommand {
      package = config.programs.secret-broker.package;
      inherit name;
      projectDir = dir;
      harness = grokBin;
      commandName = "${name}-grok";
      container = "${name}-dev";
      directory = "/home/dev/src";
      sftpServer = containerSftp;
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

  sshAiEffectCommands = lib.concatLists (map mkSshAiEffectCommands ai-effect-ssh);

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

  publishedPorts =
    kind: name: ports:
    if (kind == "ports" || kind == "cache" || kind == "gpu") && ports == [ ] then
      throw "container-projects: ${name} kind ${kind} needs a non-empty ports list"
    else
      ports;

  # `<name>-grok` only for the plain dev container and the KVM variant.
  # Launch, start, and stop stay on that variant's helper.
  aiEffectCommands =
    kind: dir: name:
    let
      allowed = kind == "dev" || kind == "kvm";
    in
    if inAiEffect name && !allowed then
      throw "ai-effect-projects: ${name} uses kind ${kind}; only dev and kvm provide <name>-grok"
    else
      lib.optionals (inAiEffect name) (mkAiEffectCommands dir name);

  containerProjectCommands =
    entry:
    let
      project = normalizeContainerProject entry;
      inherit (project) name kind ports;
      dir = projectDirectory name;
      hostPorts = publishedPorts kind name ports;
      lifecycle =
        if kind == "dev" then
          mkDevContainerCommands dir name
        else if kind == "ports" then
          mkDevPortsContainerCommands hostPorts dir name
        else if kind == "cache" then
          mkDevCacheWithPortsContainerCommands hostPorts dir name
        else if kind == "gpu" then
          mkDevCacheWithPortsAndGpuContainerCommands hostPorts dir name
        else if kind == "nvidia" then
          mkNvidiaDevContainerCommands dir name
        else if kind == "x11" then
          mkXDevContainerCommands dir name
        else if kind == "kvm" then
          mkKvmDevContainerCommand dir name
        else if kind == "crawler" then
          crawler-commands dir name
        else if kind == "tensorflow" then
          tensorflow-commands dir name
        else
          throw "container-projects: ${name} has unknown kind ${kind}";
    in
    lifecycle ++ (aiEffectCommands kind dir name);
in
{
  home.packages =
    [ ]
    ++ (browser-commands "firefox")
    ++ (browser-commands "librewolf")
    ++ (lib.concatMap containerProjectCommands container-projects)
    ++ sshAiEffectCommands;
}

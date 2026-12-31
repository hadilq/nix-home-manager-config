let
  userName = "hadi";
  gitEmail = "hadilq.dev@gmail.com";
  gitName = "Hadi";
  gitSigningKey = "EA378A19A23CF576";
in {
  inherit userName gitEmail gitName gitSigningKey;
  homeDirectory = "/home/${userName}"; # or "/Users/${userName}"
  system = "x86_64-linux"; # or aarch64-darwin

  # local-projects = {
  #   cv-dir = "/home/...";
  # };
  local-projects = {
  };

  # Projects that get container commands. Each `name` needs `<name>-dir`
  # in `local-projects`. A string is a plain dev container. An attribute
  # set can set `kind` and `ports`.
  # kind:
  #   dev        — plain dev-pod (the default)
  #   ports      — dev-pod, `ports` published on 127.0.0.1
  #   cache      — dev-pod, a cache volume, `ports` on all interfaces
  #   gpu        — dev-gpu-pod, a cache volume, `ports`, and the nvidia device
  #   nvidia     — dev-pod, the nvidia device, and nvidia-smi on PATH
  #   x11        — dev-pod plus the host X11 socket
  #   kvm        — dev-pod plus the host KVM device
  #   crawler    — crawler pod plus postgres
  #   tensorflow — tensorflow pod plus the tf-sig image
  #
  #  container-projects = [
  #    {
  #      name = "tensorflow";
  #      kind = "tensorflow";
  #    }
  #    "cv"
  #  ];
  container-projects = [
  ];

  # Projects whose `<name>-grok` and `<name>-opencode` commands run that
  # host agent with ai-effect.
  # The name must be a `container-projects` entry whose kind is `dev` or `kvm`.
  # ai-effect-projects = [
  #   "secret-broker"
  # ];
  ai-effect-projects = [
  ];

  # Containers that are already running on another machine.
  # `<name>-grok` and `<name>-opencode` shell commands use
  # `ssh <target> -t <runtime> exec -it <container> <shell>`.
  # `runtime` defaults to podman. `shell` defaults to zsh.
  # Optional `sftpServer` overrides the nix profile sftp path.
  # File tools see that container's filesystem, not `directory` on the
  # remote host. The workdir is `directory` when that path exists in the
  # container, otherwise the container's only bind or volume mount.
  # ai-effect-ssh = [
  #   {
  #     name = "a-name";
  #     target = "hadi@example";
  #     container = "container-name-dev";
  #     directory = "/home/dev/src";
  #     shell = "zsh";
  #   }
  # ];
  ai-effect-ssh = [
  ];
}

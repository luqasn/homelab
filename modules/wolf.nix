# Wolf (https://github.com/games-on-whales/wolf) — Moonlight streaming server
# that exposes a list of apps (here: Chromium and PlasmaTube) as streamable
# virtual desktops.
#
# Wolf itself runs as the container image upstream publishes (it needs the
# Docker API to spawn one container per streaming session, access to the GPU
# render node, and uinput/uhid for virtual gamepads). The apps it streams are
# plain OCI images; GoW publishes Firefox/Steam/... but not the apps below, so
# `wolf-<app>-image.service` builds one per app from their `base-app` image plus
# the distro package, see ./wolf/apps/<app>.
#
# Every paired Moonlight client gets its own state folder (Wolf keys
# `profile_data/` by a hash of the client certificate), so two clients can
# stream different apps — or the same app with separate profiles — at once.
#
# Host layout (everything under `wolf.dataDir`, bind-mounted to /etc/wolf):
#   cfg/config.toml     runtime config. Generated from this module (baseline
#                       assembled below) but `uuid`/`paired_clients` are carried
#                       over from the file on disk, see ./wolf/seed-config.py.
#   cfg/{key,cert}.pem  Wolf's TLS material for the Moonlight pairing protocol
#   icons/              app icons served to Moonlight clients
#   images/             per-app rebuild stamps of the Chromium/PlasmaTube images
#   profile_data/       per client * per app home directories (browser profile,
#                       PlasmaTube's added source/subscriptions, ...)
#   run/                Wayland + PulseAudio sockets shared with app containers
#
# Moonlight ports (opened below for completeness, the firewall is disabled on
# elserver): 47984/tcp 47989/tcp 48010/tcp 47999/udp 48100/udp 48200/udp.
#
# Pairing a client: add this host in Moonlight; it shows a 4-digit PIN and keeps
# waiting. Wolf logs the page for it, and the URL carries a per-attempt secret
# after the `#` — that secret is what ties the PIN to the waiting request, so the
# bare /pin/ page answers "key not found":
#   journalctl -u docker-wolf -f | grep "Insert pin"
#   -> Insert pin at http://192.168.1.9:47989/pin/#<secret>
# Open that full URL (keep the #<secret>) and type the 4 digits. Every pairing
# attempt generates a new secret and drops the previous one (a successful entry
# also consumes it), so if the page says "key not found", re-read the latest log
# line instead of reusing an old URL.
# If the host has more than one address (VPN, container bridges), set
# `wolf.internalIp` so Moonlight is told the LAN address.
#
# First start is slow: Wolf pulls its own image and base-app (~1.5 GiB) and
# builds one image per enabled app (dnf install ...). Follow the progress with
#   journalctl -u 'wolf-*-image' -u docker-wolf -f
# After editing ./wolf/apps/<app> that app's image is rebuilt on the next switch.
# To also pick up a new base-app/package from the registry, force a rebuild with:
#   rm /var/lib/wolf/images/<app>.rev && systemctl restart wolf-<app>-image
#
# "Lack of video traffic" on the client while audio plays means no encoded
# frames were produced: check `journalctl -u docker-wolf` for the encoder Wolf
# picked ("Using hevc encoder: va") and any GStreamer error, then trim the
# advertised codecs with `wolf.codecs` (see those options).
#
# Adding an app: create ./wolf/apps/<name>/{Dockerfile,startup-app.sh} and an
# icon, then set in the machine config
#   wolf.apps.<name> = { enable = true; source = ./...; icon = ./...; title = "..."; };
# (Chromium and PlasmaTube are pre-defined in `defaultApps` below, so there only
# `wolf.apps.<name>.enable = true` is needed.)
#
# Storage: Docker defaults to overlay2 on top of elserver's ZFS root. That works
# on current kernels, but if dockerd refuses to start because of the storage
# driver, put Docker on its own dataset (`zfs create -o mountpoint=/var/lib/docker
# zroot/docker`) or set `virtualisation.docker.storageDriver = "zfs"`.
{ config, lib, pkgs, ... }:
let
  cfg = config.wolf;

  # ./wolf/config.v7.toml is Wolf's own default config, reduced to its
  # [gstreamer] section (vendor-decided encoder order: nvcodec -> va -> qsv ->
  # software). render-config.py merges it with the [[profiles]] block below and
  # the hostname/config_version, and trims the encoder candidates according to
  # `wolf.codecs`.
  baseToml = ./wolf/config.v7.toml;

  # Apps known to this module; enabling one only needs
  # `wolf.apps.<name>.enable = true` in the machine config.
  defaultApps = {
    chromium = {
      title = "Chromium";
      source = ./wolf/apps/chromium;
      icon = ./wolf/apps/icons/chromium.svg;
    };
    plasmatube = {
      title = "PlasmaTube";
      source = ./wolf/apps/plasmatube;
      icon = ./wolf/apps/icons/plasmatube.svg;
    };
  };

  enabledApps = lib.filterAttrs (_: app: app.enable) cfg.apps;

  appEntries = lib.mapAttrsToList (name: app: {
    title = app.title;
    start_virtual_compositor = true;
    runner = {
      type = "docker";
      name = "Wolf-${name}";
      image = app.image;
      mounts = [ ];
      devices = [ ];
      ports = [ ];
      env = app.env;
      # Shared memory for the Wayland buffers (`IpcMode`) and the caps the GoW
      # app images expect; DeviceCgroupRules are recomputed by Wolf at runtime.
      base_create_json = builtins.toJSON {
        HostConfig = {
          IpcMode = "host";
          ExtraHosts = cfg.extraHosts;
          Privileged = false;
          CapAdd = [
            "NET_RAW"
            "MKNOD"
            "NET_ADMIN"
          ];
          DeviceCgroupRules = [
            "c 13:* rmw"
            "c 244:* rmw"
          ];
        };
      };
    };
  } // lib.optionalAttrs (app.icon != null) {
    icon_png_path = "icons/${name}.png";
  }) enabledApps;

  profilesJson = pkgs.writeText "wolf-profiles.json" (
    builtins.toJSON {
      profiles = lib.optional (enabledApps != { }) {
        # Wolf shows the apps of this profile to every paired Moonlight client
        # unless the client picked another profile in the Wolf UI.
        id = "moonlight-profile-id";
        apps = appEntries;
      };
    }
  );

  configToml = pkgs.runCommandLocal "wolf-config.toml" {
    nativeBuildInputs = [ pythonEnv ];
  } ''
    python3 ${./wolf/render-config.py} \
      --gstreamer ${baseToml} \
      --profiles ${profilesJson} \
      --hostname ${lib.escapeShellArg cfg.hostname} \
      --config-version ${toString cfg.configVersion} \
      ${lib.optionalString (!cfg.codecs.hevc) "--disable-hevc"} \
      ${lib.optionalString (!cfg.codecs.av1) "--disable-av1"} \
      ${lib.optionalString cfg.codecs.softwareOnly "--software-only"} \
      > $out
  '';

  # Moonlight app icons are 200x266 (or 628x888); rasterise the SVGs.
  icons = lib.mapAttrs (
    name: app:
    if app.icon == null then
      null
    else
      pkgs.runCommandLocal "wolf-${name}-icon.png" {
        nativeBuildInputs = [ pkgs.librsvg ];
      } ''
        rsvg-convert --width 200 --height 266 ${app.icon} --output $out
      ''
  ) enabledApps;

  pythonEnv = pkgs.python3.withPackages (ps: [ ps.tomli-w ]);

  # Runs before the Wolf container: installs/refreshes the icons, then rewrites
  # config.toml from the generated baseline while preserving the pairing table.
  seedConfig = pkgs.writeShellApplication {
    name = "wolf-seed-config";
    runtimeInputs = [
      pythonEnv
      pkgs.coreutils
    ];
    text = ''
      install -d -m 0750 ${lib.escapeShellArg cfg.dataDir} \
        ${lib.escapeShellArg "${cfg.dataDir}/cfg"} \
        ${lib.escapeShellArg "${cfg.dataDir}/icons"} \
        ${lib.escapeShellArg "${cfg.dataDir}/images"} \
        ${lib.escapeShellArg "${cfg.dataDir}/run"}
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (
          name: icon:
          lib.optionalString (icon != null)
            "install -m 0644 ${icon} ${lib.escapeShellArg "${cfg.dataDir}/icons/${name}.png"}"
        ) icons
      )}
      python3 ${./wolf/seed-config.py} ${configToml} \
        ${lib.escapeShellArg "${cfg.dataDir}/cfg/config.toml"}
    '';
  };

  # Wolf's udev rules, vendored from the upstream repository
  # (https://github.com/games-on-whales/wolf/blob/stable/85-wolf.rules). They
  # grant access to /dev/uinput + /dev/uhid and keep the virtual controllers on
  # a phantom seat so a streamed gamepad cannot drive a local desktop.
  wolfUdevRules = ''
    # Allows Wolf to access /dev/uinput (needed to create the virtual gamepad)
    KERNEL=="uinput", SUBSYSTEM=="misc", MODE="0660", GROUP="input", OPTIONS+="static_node=uinput", TAG+="uaccess"

    # Allows Wolf to access /dev/uhid (needed for DualSense emulation)
    KERNEL=="uhid", MODE="0660", GROUP="input", TAG+="uaccess"

    # Wolf virtual controllers, see
    # https://github.com/games-on-whales/wolf/issues/451
    SUBSYSTEM=="input",  ATTR{name}=="Wolf *virtual*",  MODE="0660", GROUP="input", ENV{ID_SEAT}="seat9", TAG-="uaccess"
    SUBSYSTEMS=="input", ATTRS{name}=="Wolf *virtual*", MODE="0660", GROUP="input", ENV{ID_SEAT}="seat9", TAG-="uaccess"
    KERNEL=="hidraw*",   ATTRS{uevent}=="*HID_NAME=Wolf *virtual*", MODE="0660", GROUP="input", ENV{ID_SEAT}="seat9", TAG-="uaccess"
  '';

  appImageServices = lib.mapAttrs' (
    name: app:
    lib.nameValuePair "wolf-${name}-image" {
      description = "Build the ${app.title} app image used by Wolf";
      wantedBy = [ "multi-user.target" ];
      requires = [ "docker.service" ];
      after = [
        "docker.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      path = [
        config.virtualisation.docker.package
        pkgs.coreutils
      ];
      script = ''
        image=${lib.escapeShellArg app.image}
        stamp=${lib.escapeShellArg "${cfg.dataDir}/images/${name}.rev"}
        # Store path of the build context: changes exactly when the app's
        # Dockerfile/startup script change.
        rev=${app.source}

        if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$rev" ] \
          && docker image inspect "$image" > /dev/null 2>&1; then
          echo "$image is up to date ($rev)"
          exit 0
        fi

        echo "building $image from $rev"
        docker build \
          --pull \
          --tag "$image" \
          --build-arg "BASE_APP_IMAGE=${app.baseImage}" \
          "$rev"
        printf '%s' "$rev" > "$stamp"
      '';
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Pulling base-app + dnf installing the app on a cold cache.
        TimeoutStartSec = "45min";
      };
    }
  ) enabledApps;
in
{
  options.wolf = {
    enable = lib.mkEnableOption "Wolf (Games on Whales) Moonlight streaming server";

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/wolf";
      description = ''
        Host directory bind-mounted to `/etc/wolf` in the Wolf container. Holds
        the runtime config, the pairing TLS material, the app images' rebuild
        stamps and the per-client app state.
      '';
    };

    hostname = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "Name Moonlight shows in its host list.";
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "ghcr.io/games-on-whales/wolf:stable";
      description = ''
        Wolf image. `stable` is upstream's monthly release; use `vYYYY.MM` to
        pin. Keep `configVersion` in sync when bumping to a new major release.
      '';
    };

    internalIp = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        `WOLF_INTERNAL_IP`: the address Wolf advertises to Moonlight clients in
        its pairing/RTSP responses. Unset means auto-detect (fine for a single
        LAN address; set it when the host also has VPN/container addresses so
        clients are told the right one).
      '';
    };

    extraHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Extra `/etc/hosts` entries for every app container, as `"host:ip"`.
        Useful so an app can reach an internal service by its public hostname
        through the LAN address, instead of relying on NAT loopback for DNS
        names that resolve to the public IP.
      '';
    };

    renderNode = lib.mkOption {
      type = lib.types.str;
      default = "/dev/dri/renderD128";
      description = ''
        DRM render node used for the virtual desktops and, by default, for
        encoding (`WOLF_RENDER_NODE`). On elserver `renderD128` is the Intel
        iGPU; `ls -l /sys/class/drm/renderD*/device/driver` tells them apart.
      '';
    };

    logLevel = lib.mkOption {
      type = lib.types.enum [
        "ERROR"
        "WARNING"
        "INFO"
        "DEBUG"
        "TRACE"
      ];
      default = "INFO";
      description = "Wolf log level (`WOLF_LOG_LEVEL`).";
    };

    configVersion = lib.mkOption {
      type = lib.types.int;
      default = 7;
      description = ''
        Schema version written into `config.toml`. `./wolf/config.v7.toml` is
        vendored for version 7; when the Wolf image bumps its config version,
        re-sync that file and this option together (Wolf migrates older files
        on start, which keeps the paired clients and app list but replaces the
        gstreamer pipelines with the image's defaults).
      '';
    };

    codecs = {
      hevc = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Advertise HEVC (H.265) to Moonlight clients. Wolf only checks that the
          `vah265enc`/`nvh265enc` GStreamer element exists, not that the GPU can
          encode with it; when the driver cannot, every frame fails and the
          client reports "lack of video traffic" while audio plays. Disable it
          if the iGPU's HEVC encoder is broken (see `vainfo`: a codec needs a
          `VAEntrypointEncSlice` line).
        '';
      };

      av1 = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Advertise AV1 to Moonlight clients. Without a GPU AV1 encoder this
          means Wolf offers the software `aom` encoder; disabling it keeps
          clients from picking a CPU-heavy codec.
        '';
      };

      softwareOnly = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Only offer software encoders (x264/x265/aom). Escape hatch for broken
          or missing GPU encoding: works everywhere, but streams are encoded on
          the CPU.
        '';
      };
    };

    apps = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            # Defaults for the apps this module knows about (source/icon/title);
            # `mkDefault` so a machine config can still override every field.
            # The attribute names must be static: computing this attrset from
            # `name` would make the module system resolve `_module.args.name`
            # (which needs `config`) while collecting `config` — recursion.
            config = lib.mkIf (defaultApps ? ${name}) {
              title = lib.mkDefault defaultApps.${name}.title;
              source = lib.mkDefault defaultApps.${name}.source;
              icon = lib.mkDefault defaultApps.${name}.icon;
            };

            options = {
              enable = lib.mkEnableOption "the ${name} app";

              title = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = ''
                  App title in Moonlight. It is also the app state folder name
                  under `dataDir/profile_data/<client>/`, so renaming it starts
                  with a fresh app profile.
                '';
              };

              image = lib.mkOption {
                type = lib.types.str;
                default = "gow/wolf-${name}:fedora";
                description = ''
                  Local image tag built by `wolf-${name}-image.service` from
                  `source`. Wolf starts the app containers from it.
                '';
              };

              baseImage = lib.mkOption {
                type = lib.types.str;
                default = "ghcr.io/games-on-whales/base-app:fedora";
                description = ''
                  Games on Whales base image the app image is derived from.
                  Use `:fedora` or pin a digest for reproducibility.
                '';
              };

              source = lib.mkOption {
                type = lib.types.path;
                description = ''
                  Directory with the app's `Dockerfile` and `startup-app.sh`
                  (also the Docker build context). Its contents are the rebuild
                  trigger for the app image.
                '';
              };

              icon = lib.mkOption {
                type = lib.types.nullOr lib.types.path;
                default = null;
                description = ''
                  SVG icon shown in Moonlight clients, rasterised to 200x266 PNG
                  at build time. `null` means no icon.
                '';
              };

              env = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [
                  # base-app starts Sway and runs the app inside it; Wolf's own
                  # compositor has no XWayland.
                  "RUN_SWAY=1"
                  # Devices base-app's init scripts take group membership for.
                  "GOW_REQUIRED_DEVICES=/dev/input/event* /dev/dri/*"
                ];
                description = "Environment variables for the app container.";
              };
            };
          }
        )
      );
      default = { };
      description = ''
        Apps offered to Moonlight clients, by name. Chromium and PlasmaTube are
        pre-defined (with `source`/`icon` pointing into `./wolf/apps`); enable
        them with `wolf.apps.<name>.enable = true`. Additional apps only need a
        build context (see the module header).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Wolf talks to the Docker API to create one container per session, and
    # needs /dev/uinput + /dev/uhid to create virtual input devices.
    # (oci-containers defaults to podman; Wolf is developed against Docker.)
    virtualisation.oci-containers.backend = "docker";
    virtualisation.docker.enable = true;
    hardware.uinput.enable = true;
    boot.kernelModules = [ "uhid" ];

    # `services.udev.extraRules` is applied last (99-local.rules), so the
    # GROUP="input" here overrides hardware.uinput's GROUP="uinput".
    services.udev.extraRules = wolfUdevRules;

    networking.firewall.allowedTCPPorts = [
      47984
      47989
      48010
    ];
    networking.firewall.allowedUDPPorts = [
      47999
      48100
      48200
    ];

    virtualisation.oci-containers.containers.wolf = {
      inherit (cfg) image;
      autoStart = true;
      volumes = [
        # Whole state dir (not just cfg/): Wolf resolves the host path of this
        # mount through the Docker API to bind app state folders into the app
        # containers, and derives the app state root from it.
        "${cfg.dataDir}:/etc/wolf:rw"
        # Wayland + PulseAudio sockets shared with the app containers (the
        # image declares VOLUME /run/user/wolf; bind-mounting a host directory
        # instead keeps the sockets stable across container recreations).
        "${cfg.dataDir}/run:/run/user/wolf:rw"
        "/run/docker.sock:/var/run/docker.sock:rw"
        "/run/udev:/run/udev:ro"
      ];
      devices = [
        "/dev/dri"
        "/dev/uinput"
        "/dev/uhid"
      ];
      environment = {
        HOST_APPS_STATE_FOLDER = "/etc/wolf";
        XDG_RUNTIME_DIR = "/run/user/wolf";
        WOLF_RENDER_NODE = cfg.renderNode;
        WOLF_LOG_LEVEL = cfg.logLevel;
      } // lib.optionalAttrs (cfg.internalIp != null) {
        WOLF_INTERNAL_IP = cfg.internalIp;
      };
      extraOptions = [
        # Moonlight + app containers are reached over the host network.
        "--network=host"
        # Shared memory for the app containers' Wayland buffers.
        "--ipc=host"
        # Allow access to the input devices Wolf creates via uinput.
        "--device-cgroup-rule=c 13:* rmw"
      ];
    };

    # Rewrite config.toml (keeping pairings) right before Wolf (re)starts, and
    # wait for the app image builds (without depending on their success: a
    # registry outage should not take the server down). Build one image per
    # enabled app on boot/in advance; the stamp makes that a no-op unless the
    # app's build context changed or the image was pruned, and base-app/package
    # updates are pulled on the next rebuild (`--pull`).
    systemd.services = appImageServices // {
      docker-wolf = {
        preStart = lib.mkBefore (lib.getExe seedConfig);
      } // lib.optionalAttrs (enabledApps != { }) {
        wants = lib.mapAttrsToList (name: _: "wolf-${name}-image.service") enabledApps;
        after = lib.mapAttrsToList (name: _: "wolf-${name}-image.service") enabledApps;
      };
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0750 root root -"
      "d ${cfg.dataDir}/cfg 0750 root root -"
      "d ${cfg.dataDir}/icons 0750 root root -"
      "d ${cfg.dataDir}/images 0750 root root -"
      "d ${cfg.dataDir}/run 0750 root root -"
    ];
  };
}

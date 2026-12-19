{
  pkgs,
  lib,
  config,
  self,
  homelabPrivate,
  ...
}:
let
  # Semi-secret data (PII) is in-tree in homelab-private.nix (scrubbed on the
  # GitHub mirror).
  private = homelabPrivate;
  vaultwardenDir = "/data/vaultwarden";
in
{
  imports = [
    # contains your disk format and partitioning configuration.
    ./disko.nix
    # this file is shared among all machines
    ../../modules/shared.nix
    ../../modules/remote-unlock.nix
    ../../modules/remote-unlock-tailscale.nix
    ../../modules/homelab.nix
    ../../modules/jellyfin.nix
    ../../modules/seerr.nix
    ../../modules/nextcloud.nix
    ../../modules/vaultwarden.nix
    ../../modules/homelab-backup-keys.nix
    ../../modules/monitoring.nix
    ../../modules/logging.nix
    ../../modules/actual.nix
    ../../modules/karakeep.nix
    ../../modules/offsite-backup.nix
    ../../modules/odysseus.nix
    ../../modules/starr
    ../../modules/mailserver.nix
    ../../modules/immich.nix
    ../../modules/dawarich.nix
    ../../modules/rss.nix
    ../../modules/tandoor.nix
    ../../modules/home-assistant
    ../../modules/kindle-todo
    ../../modules/tandoor-to-kindle
    ../../modules/forgejo.nix
    ../../modules/renovate.nix
    ../../modules/coder/server.nix
    ../../modules/coder/power.nix
    ../../modules/coder/opencode-proxy.nix
    ../../modules/wolf.nix
    ../../modules/invidious.nix
    # microvm.nix host: elserver can ALSO run Coder workspace VMs (not just
    # offsite-backup). The template's `microvm_host` coder_parameter lets a
    # user pick per workspace; the embedded provisioner (running here) SSHes
    # to the chosen host — localhost for elserver, offsite-backup's address
    # otherwise. Requires VT-x/AMD-V enabled in elserver's firmware (KVM).
    ../../modules/coder/microvm-host.nix
  ];

  nixpkgs.config.packageOverrides = pkgs: {
      intel-vaapi-driver = pkgs.intel-vaapi-driver.override { enableHybridCodec = true; };
    };

    systemd.services.jellyfin.environment.LIBVA_DRIVER_NAME = "iHD"; # or i965 for older GPUs
    environment.sessionVariables = { LIBVA_DRIVER_NAME = "iHD"; };

    hardware.graphics = {
      enable = true;

      extraPackages = with pkgs; [
        intel-ocl # Generic OpenCL support

        # For Broadwell and newer (ca. 2014+), use with LIBVA_DRIVER_NAME=iHD:
        intel-media-driver
      ];
    };
      # for hardware acceleration
      users.users.${config.services.jellyfin.user}.extraGroups = [
        "video"
        "render"
      ];
      systemd.services.jellyfin.serviceConfig = {
        DeviceAllow = lib.mkForce [ "/dev/dri/renderD128" ];
      };

  services.tailscale = {
    enable = true;
    authKeyFile = pkgs.writeText "ts-authkey" "tskey-auth-ky3Vdtm9i721CNTRL-5EAGkLHfsX24fKaY4k7PY22UTHrb3KQrZ";
    interfaceName = "userspace-networking";
  };

  # Coder workspace server (web UI + provisioner). Workspaces themselves run
  # as microvm.nix VMs — on offsite-backup (modules/coder/microvm-host.nix) and
  # optionally on elserver itself (same module imported above). The per-workspace
  # `microvm_host` template parameter selects the host; default offsite-backup.
  coder.server.enable = true;

  # Wolf: Moonlight streaming server exposing apps as streamable virtual
  # desktops. Chromium for general browsing, PlasmaTube (touch-first) for
  # YouTube through the self-hosted Invidious instance from
  # modules/invidious.nix. Encodes with the Intel iGPU (renderD128, same device
  # Jellyfin uses); each app keeps its state in /var/lib/wolf/profile_data (see
  # modules/wolf.nix). Mount that directory from its own ZFS dataset
  # (zfs create ssd/data/wolf) if the app profiles should not live on the root
  # dataset; create the dataset before deploying.
  wolf = {
    enable = true;
    # Moonlight clients are on the LAN; elserver also has a Tailscale address
    # (userspace networking) and Docker bridges, so pin the advertised IP.
    internalIp = config.common.internalIp;
    # The iGPU's HEVC/AV1 encoders are not usable through the container's VAAPI
    # driver (Wolf logs "vah265enc: vaEndPicture: internal encoding error", the
    # stream then dies with "lack of video traffic" on the client). Only offer
    # H.264, which the Intel hardware encoder does support.
    codecs = {
      hevc = false;
      av1 = false;
    };
    apps = {
      chromium.enable = true;
      plasmatube.enable = true;
    };
    # PlasmaTube's Invidious source is served under the internal hostname, which
    # resolves to the public IP; point the app containers at the LAN address so
    # playback does not depend on the router's NAT loopback.
    extraHosts = [
      "invidious.${config.common.internalDomain}:${config.common.internalIp}"
    ];
  };

  # elserver as an alternate microvm host. `eno1` is elserver's uplink (the
  # LAN workspace VMs NAT out through). microvm-host.nix also auto-authorises
  # the shared provisioner key on root here, so the embedded provisioner
  # (running here as the `coder` user) can SSH to elserver via 127.0.0.1 to
  # build VMs. Requires /dev/kvm — ensure VT-x/AMD-V is enabled in firmware.
  # NB: elserver runs many homelab services; workspace VMs share its RAM/CPU.
  coder.microvm = {
    enable = true;
    externalInterface = "eno1";
  };

  # Resolve offsite-backup by hostname so the Coder provisioner can SSH to it
  # (CODER_VM_HOST=offsite-backup) without relying on DNS. IP matches
  # offsiteBackupHost in modules/offsite-backup.nix. (For elserver-hosted
  # workspaces the provisioner SSHes to 127.0.0.1, so no hosts entry needed.)
  networking.hosts."192.168.178.4" = [ "offsite-backup" ];

  # homelab settings
  common.domain = private.domain.prod;

  nixpkgs.config.allowUnfree = true;
  mares.starr = {
    enable = true;
    pathPrefix = "/data/starr";
    sabnzbd = {
      enable = true;
      bindAddress = "127.0.0.1";
    };
    radarr.enable = true;
    prowlarr.enable = true;
    sonarr = {
      enable = true;
      bindAddress = "127.0.0.1";
    };
  };

  common.internalIp = "192.168.1.9";
  networking = {
    interfaces = {
      eno1 = {
        useDHCP = true;
        ipv4.addresses = [
          {
            address = config.common.internalIp;
            prefixLength = 24;
          }
        ];
      };
    };
  };

  clan.core.vars.generators.second-stage-encryption-key = {
    prompts.key.description = "the key";
    prompts.key.type = "hidden";
    files.key = {
        secret = true;
        neededFor = "partitioning";
    };
    script = ''
      cat "$prompts/key" > "$out/key"
    '';
  };
  disko.secondStageKeyPath = config.clan.core.vars.generators.second-stage-encryption-key.files.key.path;

  boot.zfs = {
    #      requestEncryptionCredentials = [ "zroot" ];
    requestEncryptionCredentials = true;
  };

  # Find out the required network card driver by running `lspci -k` on the target machine
  boot.initrd.kernelModules = [ "e1000e" ];
  boot.kernelModules = [ "e1000e" ];
  systemd.enableEmergencyMode = false;

  boot = {
    supportedFilesystems = [ "zfs" ];
    kernelParams = [
      "intel_iommu=on"
      "iommu=pt"
      "apm=power_off"
      "acpi=force"
      "reboot=acpi"
    ];
  };

  services.zfs.autoScrub.enable = true;
  services.zfs.autoSnapshot.enable = lib.mkForce false;

  systemd.services.prometheus.unitConfig.ConditionPathIsMountPoint = ["/var/lib/prometheus2"];
  fileSystems."/var/lib/prometheus2" = {
    device = "ssd/data/prometheus";
    fsType = "zfs";
  };

  # Loki index/chunks (modules/logging.nix). The module itself gates
  # loki.service on this path being a mountpoint.
  fileSystems."/var/lib/loki" = {
    device = "ssd/data/loki";
    fsType = "zfs";
  };
  fileSystems."/data/grafana" = {
    device = "ssd/data/grafana";
    fsType = "zfs";
  };
  fileSystems."${vaultwardenDir}" = {
    device = "ssd/data/vaultwarden";
    fsType = "zfs";
  };
  fileSystems."/data/starr" = {
    device = "ssd/data/starr";
    fsType = "zfs";
  };
  systemd.services.influxdb2.unitConfig.ConditionPathIsMountPoint = ["/var/lib/influxdb2"];
  fileSystems."/var/lib/influxdb2" = {
    device = "ssd/data/influxdb2";
    fsType = "zfs";
  };


  systemd.services.actual.unitConfig.ConditionPathIsMountPoint = ["/var/lib/private/actual"];
  fileSystems."/var/lib/private/actual" = {
    device = "ssd/data/actual";
    fsType = "zfs";
  };


  systemd.services.scrutiny.unitConfig.ConditionPathIsMountPoint = ["/var/lib/private/scrutiny"];
  fileSystems."/var/lib/private/scrutiny" = {
    device = "ssd/data/scrutiny";
    fsType = "zfs";
  };

  fileSystems."/data/jellyfin" = {
    device = "ssd/data/jellyfin";
    fsType = "zfs";
  };
  fileSystems."/data/nextcloud" = {
    device = "ssd/data/nextcloud/config";
    fsType = "zfs";
  };
  fileSystems."/data/nextcloud/data" = {
    device = "small/data/nextcloud/files";
    fsType = "zfs";
    options = [ "nofail" ];
  };
  fileSystems."/data/mail" = {
    device = "ssd/data/mail";
    fsType = "zfs";
  };

  fileSystems."/data/postgres" = {
    device = "ssd/data/postgres";
    fsType = "zfs";
  };

  fileSystems."/data/homeassistant" = {
    device = "ssd/data/homeassistant";
    fsType = "zfs";
  };

  # Home Assistant keeps its configuration.yaml, .storage and the recorder
  # SQLite database in configDir; move them off /var/lib/hass (on the root
  # dataset) onto their own ZFS dataset. Gate the unit on the mount so a failed
  # dataset mount cannot make it write into /data on the root dataset instead.
  services.home-assistant.configDir = "/data/homeassistant";
  systemd.services.home-assistant.unitConfig.ConditionPathIsMountPoint = [
    "/data/homeassistant"
  ];

  # One-time, idempotent migration of the data that used to live in
  # /var/lib/hass. The source is left in place as a fallback, so it can be
  # removed by hand once Home Assistant works from /data/homeassistant.
  systemd.services.home-assistant-migrate = {
    description = "Migrate Home Assistant data to /data/homeassistant";
    wantedBy = [ "home-assistant.service" ];
    before = [ "home-assistant.service" ];
    unitConfig.RequiresMountsFor = [ "/data/homeassistant" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail
      marker=/data/homeassistant/.migrated-from-var-lib-hass
      if [ ! -e "$marker" ]; then
        # Only migrate when Home Assistant has never run from the new
        # location and the old one actually holds its state (.storage).
        if [ -e /var/lib/hass/.storage ] && [ ! -e /data/homeassistant/.storage ]; then
          echo "copying /var/lib/hass to /data/homeassistant"
          cp -a /var/lib/hass/. /data/homeassistant/
        fi
        touch "$marker"
      fi
      chown -R hass:hass /data/homeassistant
    '';
  };

  fileSystems."/data/freshrss" = {
    device = "ssd/data/freshrss";
    fsType = "zfs";
  };

  services.freshrss.dataDir = "/data/freshrss";

  fileSystems."/data/forgejo" = {
    device = "ssd/data/forgejo";
    fsType = "zfs";
  };
  services.forgejo.stateDir = "/data/forgejo";

  fileSystems."/data/icloud" = {
    device = "ssd/data/icloud";
    fsType = "zfs";
  };

  fileSystems."/media" = {
    device = "small/apps/mtv_dl/data";
    fsType = "zfs";
    options = [ "nofail" ];
  };

  mailserver = {
    mailDirectory = "/data/mail/mail";
    indexDir = "/data/mail/indices";
  };


  systemd.services.immich-server.unitConfig.ConditionPathIsMountPoint = ["/var/lib/immich"];
  fileSystems."/var/lib/immich" = {
    device = "small/data/immich";
    fsType = "zfs";
  };

  datasets.postgres = "/data/postgres";
  datasets.nextcloud = "/data/nextcloud";

  services.jellyfin.dataDir = "/data/jellyfin";
  services.jellyfin.configDir = "/data/jellyfin/config";

  services.grafana.dataDir = "/data/grafana";

#  services.sonarr.dataDir = "/data/starr/sonarr";
#  services.prowlarr.dataDir = "/data/starr/prowlarr";
#  services.radarr.dataDir = "/data/starr/radarr";

  services.sabnzbd.configFile = "/data/starr/sabnzbd/sabnzbd.ini";
#  systemd.services.sabnzbd = {
#    serviceConfig = {
#      StateDirectory = lib.mkOverride 50 "/data/starr/sabnzbd";
#    };
#  };

#  systemd.services.influxdb2.serviceConfig.StateDirectory = lib.mkOverride 50 "/data/influxdb2";

  services.vaultwarden.config.DATA_FOLDER = vaultwardenDir;
  systemd.services.vaultwarden = {
    serviceConfig = {
      StateDirectory = lib.mkOverride 50 vaultwardenDir;
      ReadWritePaths = [vaultwardenDir];
    };
  };

  systemd.services.karakeep.unitConfig.ConditionPathIsMountPoint = ["/var/lib/karakeep"];
  fileSystems."/var/lib/karakeep" = {
    device = "ssd/data/karakeep";
    fsType = "zfs";
  };

  # Dawarich's uploaded location history and generated secret key base live in
  # /var/lib/dawarich. Gate every Dawarich unit on the mount so a failed
  # dataset import cannot write into /var/lib on the root dataset.
  #
  # Create the dataset once before the first deploy (the `offsite` property
  # opts it into the nightly zfs-autobackup run):
  #   zfs create ssd/data/dawarich
  #   zfs set autobackup:offsite=true ssd/data/dawarich
  fileSystems."/var/lib/dawarich" = {
    device = "ssd/data/dawarich";
    fsType = "zfs";
  };
  systemd.services."dawarich-web".unitConfig.ConditionPathIsMountPoint = [ "/var/lib/dawarich" ];
  systemd.services."dawarich-sidekiq-all".unitConfig.ConditionPathIsMountPoint = [ "/var/lib/dawarich" ];
  systemd.services."dawarich-init-db".unitConfig.ConditionPathIsMountPoint = [ "/var/lib/dawarich" ];

  # Odysseus persistent data (DB, uploads, ChromaDB vectors, generated images,
  # etc.) on its own ZFS dataset. Both the app and the bundled ChromaDB service
  # wait for the mount before starting so they never write into the empty
  # /var/lib root. dataDir is the module default /var/lib/odysseus.
  systemd.services.odysseus.unitConfig.ConditionPathIsMountPoint = ["/var/lib/odysseus"];
  systemd.services.odysseus-chroma.unitConfig.ConditionPathIsMountPoint = ["/var/lib/odysseus"];
  fileSystems."/var/lib/odysseus" = {
    device = "ssd/data/odysseus";
    fsType = "zfs";
  };

  # Seerr's settings and SQLite database live in /var/lib/seerr. Gate the
  # service on the mount so a failed dataset import cannot write into /var/lib
  # on the root dataset. Create the dataset once before the first deploy:
  #   zfs create ssd/data/seerr
  #   zfs set autobackup:offsite=true ssd/data/seerr
  fileSystems."/var/lib/seerr" = {
    device = "ssd/data/seerr";
    fsType = "zfs";
  };
  systemd.services.seerr.unitConfig.ConditionPathIsMountPoint = [ "/var/lib/seerr" ];



#  services.prometheus.stateDir = "prometheus2";
#  systemd.tmpfiles.rules = [
##    "D /var/lib/${config.services.prometheus.stateDir} 0751 prometheus prometheus - -"
##    "L+ /var/lib/${config.services.prometheus.stateDir}/data - - - - /data/prometheus/data"
##    "L+ /var/lib/influxdb2 - - - - /data/influxdb2"
##    "L+ /var/lib/vaultwarden - - - - /data/vaultwarden"
#  ];

  #  security.acme.defaults.server = "https://acme-staging-v02.api.letsencrypt.org/directory";

  # Mail every Prometheus alert to the admin address (Alertmanager). Only set
  # on elserver: it already scrapes every host, and a second Alertmanager on
  # offsite-backup would mail the same alert twice. See modules/monitoring.nix
  # for the SMTP details.
  monitoring.alertEmail = "lucas@romeromail.de";

  # Probe the shared wildcard certificate (vault.example.com, forgejo…,
  # *.internal.example.com vhosts all use the same ACME cert) through one public
  # and one internal vhost. The internal vhost listens only on
  # common.internalIp, so probing it as well covers the internal listener path;
  # the public one covers the externally bound vhosts. See
  # modules/monitoring.nix (monitoring.tlsExpiryTargets).
  monitoring.tlsExpiryTargets = [
    "vault.${config.common.domain}"
    "forgejo.${config.common.internalDomain}"
  ];

  # Loki log collection (modules/logging.nix): Alloy ships the journal of a
  # curated set of units to a local Loki, which Grafana queries through the
  # provisioned Loki datasource. `dataDir` is the ZFS dataset below, so create
  # it before the first deploy:
  #
  #   zfs create ssd/data/loki
  #
  # The systemd units to collect are in `monitoring.logs.units`.
  #
  # Loki listens on 127.0.0.1:3100 only (no auth in Loki OSS, and the push API
  # would be writable too), so Grafana at
  # https://grafana.<internal domain> is the single entry point. Scripted access
  # goes through the same door: create a Viewer service account in Grafana
  # (Administration -> Users and access -> Service accounts), add a token to it
  # and query e.g.
  #
  #   curl -H "Authorization: Bearer $TOKEN" \
  #     'https://grafana.<internal domain>/api/datasources/proxy/uid/loki/loki/api/v1/query_range?query={unit="forgejo.service"}&limit=100'
  #
  # or POST the same LogQL to /api/ds/query. Do not keep the token in this repo.
  monitoring.logs.enable = true;

  monitoring.disks = [
    {
      name = "power-hdd-Z140A0SCFVGG";
      device = "ata-TOSHIBA_MG08ACA16TE_Z140A0SCFVGG";
    }
    {
      name = "power-hdd-Z140A0LAFVGG";
      device = "ata-TOSHIBA_MG08ACA16TE_Z140A0LAFVGG";
    }
  ];

  powerManagement.powertop.enable = true;

  # Set this for clan commands use ssh i.e. `clan machines update`
  # If you change the hostname, you need to update this line to root@<new-hostname>
  # This only works however if you have avahi running on your admin machine else use IP
  clan.core.networking.targetHost = "root@elserver";

  # You can get your disk id by running the following command on the installer:
  # Replace <IP> with the IP of the installer printed on the screen or by running the `ip addr` command.
  # ssh root@<IP> lsblk --output NAME,ID-LINK,FSTYPE,SIZE,MOUNTPOINT
  disko.devices.disk.main.device = "/dev/disk/by-id/nvme-Intenso_SSD_TD25060002782";

  # IMPORTANT! Add your SSH key here
  # e.g. > cat ~/.ssh/id_ed25519.pub
  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOJLoEv6NFo+psb7VFAqeUv1PiIdFyvLGxPLT3+3uvzI luqasn@gmail.com"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIR8NsEuDEGCRn1vm6Tcn5D5RhAqy/tRxkyE4kX6WUv/ homelab"
    # CI deploy key (HOMELAB_DEPLOY_SSH_KEY secret in Forgejo): only its
    # public half is committed here, so the key is managed on every machine
    # the deploy workflow targets instead of relying on manual
    # /root/.ssh/authorized_keys entries. Keep in sync with
    # machines/offsite-backup/configuration.nix.
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKk4bL0xJ+PgtDddVyWOr/SX+w3j36A1F4ZDBQ9O78QD root@elserver"
  ];

  programs.ssh.extraConfig = ''
    Host *
      IdentityFile ${config.clan.core.vars.generators.ssh-key-root.files."id_ed25519".path}
  '';

  system.stateVersion = "25.05";
}

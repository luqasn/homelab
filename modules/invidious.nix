# Invidious — self-hosted YouTube front-end.
#
# It backs the PlasmaTube Wolf app (modules/wolf.nix): the app talks to
# Invidious' API instead of YouTube, so browsing and playback need no Google
# account and no ads. Internal-only, like rss/karakeep: it is a personal
# service and Invidious proxies arbitrary video traffic server-side.
#
# Invidious alone can no longer load video streams from YouTube — that is done
# by `invidious-companion`, a separate service that nixpkgs does not package.
# It runs from the upstream container image (Docker is already used for Wolf) on
# 127.0.0.1:8282. The 16-character shared secret between the two is generated on
# first boot into /var/lib/invidious-companion/ and handed to Invidious through
# `extraSettingsFile`, so it never ends up in the Nix store.
#
# YouTube blocks most datacenter IPs; from a residential line this usually
# works. If playback starts failing with "This video is unavailable" / 403s,
# check `journalctl -u invidious` and the companion's logs
# (`journalctl -u docker-invidious-companion`).
{ config, lib, pkgs, ... }:
let
  utils = import ../lib {
    inherit config lib;
  };
  domain = "invidious.${config.common.internalDomain}";

  companionDir = "/var/lib/invidious-companion";
  companionCacheDir = "${companionDir}/cache";
  companionSecret = "${companionDir}/secret";
  companionEnvFile = "${companionDir}/env";
  companionSettings = "${companionDir}/settings.json";
in
{
  services.invidious = {
    enable = true;
    inherit domain;
    nginx.enable = true;
    # 3000 is Grafana's and 3010 Dawarich's port on elserver (Dawarich had to
    # move off 3000 for the same reason). The module rewrites both Invidious'
    # `port` setting and the nginx proxy_pass from this.
    port = 3011;

    # Companion URL + shared key are added at runtime (generated below).
    extraSettingsFile = companionSettings;

    settings = {
      # Single-user instance: no sign-ups and no popular/statistics feeds, which
      # would only poll YouTube and trip its rate limits.
      registration_enabled = false;
      popular_enabled = false;
      statistics_enabled = false;
      # Defaults (1 channel thread / 1 feed thread) are fine for one user;
      # more threads get the instance rate limited.
    };
  };

  # Invidious' own vhost requests its own ACME certificate; this homelab serves
  # every internal host from the existing wildcard certificate instead. No
  # `port` here: the Invidious module owns `locations."/"` (it also handles
  # `serviceScale` upstreams), mkVirtualHost only contributes TLS/listen config.
  services.nginx.virtualHosts.${domain} = (utils.mkVirtualHost { internal = true; }) // {
    enableACME = false;
  };

  # --- invidious-companion ---------------------------------------------------
  # Invidious must be able to reach it before it starts serving videos, and it
  # must read the same 16-character key.
  virtualisation.oci-containers.backend = "docker";
  virtualisation.docker.enable = true;

  systemd.tmpfiles.rules = [
    "d ${companionDir} 0755 root root -"
  ];

  systemd.services.invidious-companion-secret = {
    description = "Generate the Invidious <-> companion shared secret";
    wantedBy = [ "multi-user.target" ];
    before = [
      "docker-invidious-companion.service"
      "invidious.service"
    ];
    path = [ pkgs.coreutils ];
    script = ''
      install -d -m 0755 ${companionDir}
      # The companion image runs as uid/gid 10001 and caches youtubei.js here.
      install -d -m 0750 -o 10001 -g 10001 ${companionCacheDir}

      if [ ! -s ${companionSecret} ]; then
        head -c 4096 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 16 > ${companionSecret}
      fi
      key=$(cat ${companionSecret})

      # Docker env file for the companion container.
      printf 'SERVER_SECRET_KEY=%s\n' "$key" > ${companionEnvFile}

      # Merged into Invidious' config at start (see extraSettingsFile above).
      printf '{"invidious_companion":[{"private_url":"http://127.0.0.1:8282/companion"}],"invidious_companion_key":"%s"}\n' \
        "$key" > ${companionSettings}
      chmod 0644 ${companionEnvFile} ${companionSettings}
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
  };

  virtualisation.oci-containers.containers.invidious-companion = {
    # Bump together with `pkgs.invidious` if the companion API changes; the
    # upstream image tags are dated (quay.io/invidious/invidious-companion).
    image = "quay.io/invidious/invidious-companion:2026.11.27-2476628";
    environmentFiles = [ companionEnvFile ];
    # Only Invidious needs to reach it; Invidious proxies the video bytes.
    ports = [ "127.0.0.1:8282:8282" ];
    volumes = [ "${companionCacheDir}:/var/tmp/youtubei.js:rw" ];
    extraOptions = [
      "--read-only"
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges"
      "--user=10001:10001"
    ];
  };

  systemd.services."docker-invidious-companion" = {
    wants = [ "invidious-companion-secret.service" ];
    after = [ "invidious-companion-secret.service" ];
  };

  systemd.services.invidious = {
    wants = [
      "invidious-companion-secret.service"
      "docker-invidious-companion.service"
    ];
    after = [
      "invidious-companion-secret.service"
      "docker-invidious-companion.service"
    ];
  };
}

{
  config,
  lib,
  pkgs,
  ...
}:
let
  domain = "seerr.${config.common.domain}";

  # Seerr listens behind nginx on loopback only.
  seerrPort = 5055;
  jellyfinHost = "127.0.0.1";
  jellyfinPort = 8096;
  jellyfinDb = "${config.services.jellyfin.dataDir}/data/jellyfin.db";

  mediaRoots = {
    movies = "/media/Filme";
    shows = "/media/Serien";
  };

  # Clan vars generators are stored under the machine's name and exposed as
  # sops secrets; the placeholders below substitute the plaintext only when
  # sops-nix renders the template at activation.
  machine = config.networking.hostName;
  secret = name: config.sops.placeholder."vars/per-machine/${machine}/seerr-secrets/${name}";
  secretPath = name: config.clan.core.vars.generators.seerr-secrets.files.${name}.path;

  settings = {
    clientId = secret "client-id";
    sessionSecret = secret "session-secret";
    vapidPublic = secret "vapid-public";
    vapidPrivate = secret "vapid-private";

    main = {
      apiKey = secret "api-key";
      applicationTitle = "Seerr";
      applicationUrl = "https://${domain}";
      cacheImages = false;
      defaultPermissions = 32; # Permission.REQUEST
      defaultQuotas = {
        movie = { };
        tv = { };
      };
      hideAvailable = false;
      hideBlocklisted = false;
      hideRequested = false;
      # Jellyfin is the identity provider; hide the unused local-password form.
      localLogin = false;
      mediaServerLogin = true;
      # Allow non-admin Jellyfin users to sign in after the first admin exists.
      newPlexLogin = true;
      discoverRegion = "";
      streamingRegion = "US";
      originalLanguage = "en|de";
      blocklistRegion = "";
      blocklistLanguage = "";
      blocklistedTags = "";
      blocklistedTagsLimit = 50;
      # Seed for the one-time setup wizard. Seerr 3.5.2's normal login route
      # requires serverType on the first admin login, which only the setup
      # wizard sends; after setup the runtime settings file is kept as-is.
      mediaServerType = 4; # MediaServerType.NOT_CONFIGURED
      partialRequestsEnabled = true;
      enableSpecialEpisodes = false;
      locale = "en";
      youtubeUrl = "";
      versionCheck = true;
    };

    jellyfin = {
      name = "Jellyfin";
      # Empty so the setup wizard accepts the Jellyfin URL from the form;
      # preStart still talks to jellyfinHost when syncing libraries.
      ip = "";
      port = jellyfinPort;
      useSsl = false;
      urlBase = "";
      externalHostname = "https://media.${config.common.domain}";
      jellyfinForgotPasswordUrl = "";
      # Filled in by the service's preStart from Jellyfin's own API.
      libraries = [ ];
      serverId = "";
      apiKey = secret "jellyfin-api-key";
    };

    radarr = [
      {
        id = 0;
        name = "Radarr";
        hostname = "127.0.0.1";
        port = 7878;
        apiKey = config.sops.placeholder.arr-apikey;
        useSsl = false;
        baseUrl = "";
        activeProfileId = 1;
        activeProfileName = "Any";
        activeDirectory = mediaRoots.movies;
        minimumAvailability = "released";
        tags = [ ];
        is4k = false;
        isDefault = true;
        syncEnabled = true;
        preventSearch = false;
        tagRequests = true;
      }
    ];

    sonarr = [
      {
        id = 0;
        name = "Sonarr";
        hostname = "127.0.0.1";
        port = 8989;
        apiKey = config.sops.placeholder.arr-apikey;
        useSsl = false;
        baseUrl = "";
        activeProfileId = 1;
        activeProfileName = "Any";
        activeDirectory = mediaRoots.shows;
        activeAnimeProfileId = 1;
        activeAnimeProfileName = "Any";
        activeAnimeDirectory = mediaRoots.shows;
        tags = [ ];
        animeTags = [ ];
        is4k = false;
        isDefault = true;
        enableSeasonFolders = true;
        seriesType = "standard";
        animeSeriesType = "anime";
        monitorNewItems = "all";
        syncEnabled = true;
        preventSearch = false;
        tagRequests = true;
      }
    ];

    public = {
      # Show the one-time setup wizard so the first Jellyfin admin login can
      # create the Seerr admin user and start the scheduled jobs.
      initialized = false;
    };

    network = {
      csrfProtection = false;
      forceIpv4First = false;
      trustProxy = true;
      proxy = {
        enabled = false;
        hostname = "";
        port = 8080;
        useSsl = false;
        user = "";
        password = "";
        bypassFilter = "";
        bypassLocalAddresses = true;
      };
      dnsCache = {
        enabled = false;
        forceMinTtl = 0;
        forceMaxTtl = -1;
      };
      apiRequestTimeout = 10000;
    };

    metadataSettings = {
      tv = "tmdb";
      anime = "tmdb";
    };

    # Skip Seerr's one-time migration that rewrites tags in Radarr/Sonarr;
    # our config already uses the current tag format and the migration would
    # contact both services on every startup until it succeeds.
    migrations = [
      "0007_migrate_arr_tags"
      "0008_migrate_blacklist_to_blocklist"
    ];
  };
in
{
  clan.core.vars.generators.seerr-secrets = {
    files = {
      "api-key".secret = true;
      "client-id".secret = true;
      "jellyfin-api-key".secret = true;
      "session-secret".secret = true;
      "vapid-private".secret = true;
      "vapid-public".secret = true;
    };

    runtimeInputs = [
      pkgs.coreutils
      pkgs.openssl
      pkgs.util-linux
    ];

    script = ''
      set -euo pipefail

      # No trailing newlines: these values are substituted into JSON strings.
      openssl rand -hex 24 | tr -d '\n' > "$out/api-key"
      uuidgen | tr -d '\n' > "$out/client-id"
      openssl rand -hex 16 | tr -d '\n' > "$out/jellyfin-api-key"
      openssl rand -hex 64 | tr -d '\n' > "$out/session-secret"

      tmp="$(mktemp -d)"
      trap 'rm -rf "$tmp"' EXIT

      # Web Push VAPID keypair (P-256). Seerr expects the raw 32-byte private
      # scalar and the uncompressed 65-byte public point, both base64url
      # encoded without padding.
      openssl ecparam -name prime256v1 -genkey -noout -out "$tmp/vapid.pem"
      openssl ec -in "$tmp/vapid.pem" -outform DER -out "$tmp/vapid.der" 2>/dev/null
      dd if="$tmp/vapid.der" bs=1 skip=7 count=32 status=none \
        | base64 -w0 | tr '+/' '-_' | tr -d '=' > "$out/vapid-private"
      openssl ec -in "$tmp/vapid.pem" -pubout -outform DER -out "$tmp/vapid-pub.der" 2>/dev/null
      tail -c 65 "$tmp/vapid-pub.der" \
        | base64 -w0 | tr '+/' '-_' | tr -d '=' > "$out/vapid-public"
    '';
  };

  users.groups.seerr = { };
  users.users.seerr = {
    isSystemUser = true;
    group = "seerr";
    home = "/var/lib/seerr";
  };

  services.seerr = {
    enable = true;
    port = seerrPort;
    # New state layout (/var/lib/seerr) instead of the pre-26.05
    # /var/lib/jellyseerr/config path; this is a fresh installation.
    stateRevision = 1;
    configDir = "/var/lib/seerr";
  };

  # Seed file only; seerr.service's preStart copies it into configDir while
  # the Seerr database has no users, then leaves the runtime settings file
  # alone so the setup-created admin and UI changes persist across deploys.
  sops.templates."seerr-settings.json" = {
    path = "/run/seerr-settings.seed.json";
    content = lib.generators.toJSON { } settings;
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "seerr.service" ];
  };

  # Jellyfin stores API keys in its SQLite database. Seerr needs one to talk to
  # Jellyfin, and normally obtains it by creating a key through the Jellyfin API
  # after an admin signs in. Insert our generated key directly into the
  # database on every boot instead, so Seerr's integration works before the
  # first admin login and survives Jellyfin upgrades. The unit runs as the
  # Jellyfin user so it never leaves root-owned WAL files behind.
  systemd.services.jellyfin-seerr-api-key = {
    description = "Register Seerr's API key in Jellyfin";
    wantedBy = [ "multi-user.target" ];
    wants = [
      "jellyfin.service"
      "sops-nix.service"
    ];
    after = [
      "jellyfin.service"
      "sops-nix.service"
    ];
    path = [
      pkgs.coreutils
      pkgs.sqlite
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = config.services.jellyfin.user;
      Group = config.services.jellyfin.group;
      LoadCredential = [ "jellyfin_api_key:${secretPath "jellyfin-api-key"}" ];
    };
    script = ''
      set -euo pipefail

      db=${lib.escapeShellArg jellyfinDb}
      key="$(tr -d '\n' < "$CREDENTIALS_DIRECTORY/jellyfin_api_key")"
      case "$key" in
        *[!0-9a-f]*|"") echo "invalid Jellyfin API key" >&2; exit 1 ;;
      esac

      # Wait for Jellyfin to create and migrate its database.
      i=0
      while [ "$i" -lt 120 ]; do
        if [ -f "$db" ] && [ "$(sqlite3 "$db" "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='ApiKeys';" 2>/dev/null || echo 0)" = "1" ]; then
          break
        fi
        i=$((i + 1))
        sleep 1
      done

      # Do not let sqlite3 create an empty database if Jellyfin is not ready;
      # that would leave Jellyfin with a schema-less file it cannot recover.
      if [ ! -f "$db" ] || [ "$(sqlite3 "$db" "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='ApiKeys';" 2>/dev/null || echo 0)" != "1" ]; then
        echo "Jellyfin database $db not ready; skipping Seerr API key" >&2
        exit 1
      fi

      # Retry the write while Jellyfin may still be using the database.
      i=0
      while [ "$i" -lt 30 ]; do
        if sqlite3 "$db" <<SQL
PRAGMA busy_timeout = 30000;
DELETE FROM ApiKeys WHERE Name = 'Seerr';
INSERT INTO ApiKeys (DateCreated, DateLastActivity, Name, AccessToken)
VALUES (strftime('%Y-%m-%d %H:%M:%f', 'now'), strftime('%Y-%m-%d %H:%M:%f', 'now'), 'Seerr', '$key');
SQL
        then
          exit 0
        fi
        i=$((i + 1))
        sleep 1
      done

      echo "failed to register Seerr API key in $db" >&2
      exit 1
    '';
  };

  systemd.services.seerr = {
    wants = [
      "jellyfin-seerr-api-key.service"
      "sops-nix.service"
    ];
    after = [
      "network.target"
      "jellyfin-seerr-api-key.service"
      "sops-nix.service"
    ];
    path = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.sqlite
    ];
    environment = {
      HOST = "127.0.0.1";
    };
    preStart = ''
      set -euo pipefail

      settings=${lib.escapeShellArg "${config.services.seerr.configDir}/settings.json"}
      db=${lib.escapeShellArg "${config.services.seerr.configDir}/db/db.sqlite3"}
      key="$(tr -d '\n' < "$CREDENTIALS_DIRECTORY/jellyfin_api_key")"
      base="http://${jellyfinHost}:${toString jellyfinPort}"

      # Seed the declarative config only while Seerr has no users yet. Once
      # the setup wizard has created the admin, keep the runtime settings
      # (including the admin's UI changes) across deploys.
      users=1
      if [ -f "$db" ]; then
        users="$(sqlite3 "$db" "SELECT count(*) FROM user;" 2>/dev/null || echo 0)"
      fi
      if [ ! -f "$settings" ] || [ "$users" = "0" ]; then
        install -m 0660 "$CREDENTIALS_DIRECTORY/seerr_settings" "$settings"
      fi

      folders=""
      i=0
      while [ "$i" -lt 30 ]; do
        if folders="$(curl -fsS --max-time 5 -H "Authorization: MediaBrowser Token=\"$key\"" "$base/Library/MediaFolders" 2>/dev/null)"; then
          break
        fi
        folders=""
        i=$((i + 1))
        sleep 1
      done

      if [ -z "$folders" ]; then
        echo "seerr preStart: Jellyfin not reachable; keeping existing libraries" >&2
        exit 0
      fi

      info="$(curl -fsS --max-time 5 "$base/System/Info/Public" 2>/dev/null || echo '{}')"

      tmp="$(mktemp "$settings.XXXXXX")"
      trap 'rm -f "$tmp"' EXIT
      chmod 0660 "$tmp"

      jq --argjson folders "$folders" --argjson info "$info" --arg jellyfinKey "$key" '
        .jellyfin.serverId = ($info.Id // .jellyfin.serverId)
        | .jellyfin.name = ($info.ServerName // .jellyfin.name)
        | .jellyfin.apiKey = $jellyfinKey
        | ([ ($folders.Items // [])[]
             | select(.Type == "CollectionFolder")
             | select(.CollectionType as $type | (["music","books","musicvideos","homevideos","boxsets"] | index($type)) == null)
             | { id: .Id, name: .Name, type: (if .CollectionType == "movies" then "movie" else "show" end) }
           ]) as $libs
        | if ($libs | length) > 0 then
            . as $settings
            | .jellyfin.libraries = ($libs | map(
                . as $lib
                | (($settings.jellyfin.libraries // []) | map(select(.id == $lib.id)) | first) as $existing
                | $lib
                  + { enabled: (if ($existing != null and ($existing | has("enabled"))) then $existing.enabled else true end) }
                  + (if ($existing != null and ($existing | has("lastScan"))) then { lastScan: $existing.lastScan } else {} end)
              ))
          else . end
      ' "$settings" > "$tmp"
      mv -f "$tmp" "$settings"
      trap - EXIT
    '';
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = lib.mkForce "seerr";
      Group = lib.mkForce "seerr";
      StateDirectory = lib.mkForce "seerr";
      StateDirectoryMode = "0750";
      LoadCredential = [
        "jellyfin_api_key:${secretPath "jellyfin-api-key"}"
        "seerr_settings:/run/seerr-settings.seed.json"
      ];
    };
  };

  services.nginx.virtualHosts.${domain} = {
    forceSSL = true;
    useACMEHost = config.common.domain;

    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString seerrPort}";
      proxyWebsockets = true;
      recommendedProxySettings = true;
    };
  };
}

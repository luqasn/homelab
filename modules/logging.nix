{
  config,
  lib,
  ...
}:
let
  cfg = config.monitoring.logs;

  # Unit names contain dots, and a `.` in a relabel regex matches any
  # character, so escape it to keep every match exact. Everything else unit
  # names are made of (`-`, `@`, `_`, digits, letters) is literal in ERE.
  escapeUnit = name: builtins.replaceStrings [ "." ] [ "\\." ] name;

  # Alloy is configured in a Go-like language whose double-quoted strings have
  # Go escape rules: a regex `\.` is written `\\.` there. Escape the finished
  # alternation once instead of escaping every piece.
  alloyEscape = s: builtins.replaceStrings [ "\\" "\"" ] [ "\\\\" "\\\"" ] s;

  # One alternation used as a `keep` filter on the journal stream: the curated
  # list of units plus any raw regex the caller added. The `kernel` pseudo-unit
  # is in the list because relabel rules give kernel messages that label (they
  # carry no `_SYSTEMD_UNIT` at all).
  exactUnits = lib.optional cfg.includeKernel "kernel" ++ map escapeUnit cfg.units;
  unitFilter = "(${
    lib.concatStringsSep "|" (
      lib.optional (exactUnits != [ ]) (lib.concatStringsSep "|" exactUnits)
      ++ lib.optional (cfg.unitPatterns != [ ]) "(${lib.concatStringsSep "|" cfg.unitPatterns})"
    )
  })";

  alloyConfig = ''
    // Ship a curated slice of the systemd journal to the local Loki.
    //
    // The source reads *everything* the journal exposes and the relabel rules
    // below drop what is not wanted, because `matches` only accepts exact
    // ANDed `FIELD=VALUE` pairs: one source per unit would be needed
    // otherwise, and every source reads the journal independently.
    //
    // `max_age` bounds how far back a start re-reads when there is no stored
    // journal cursor (first start, or a cursor whose entry has rotated away).
    // The cursor itself lives in Alloy's state directory, so a plain restart
    // resumes where it stopped instead of duplicating; the cost of a smaller
    // max_age is that a window missed entirely (state dir wiped) is never
    // shipped.
    loki.source.journal "journal" {
      max_age       = "10m"
      // The internal `__journal_*` labels (see below) are only visible to
      // relabel rules handed to the source this way; a `loki.relabel`
      // component *downstream* would only see the stripped label set.
      relabel_rules = loki.relabel.selected.rules
      forward_to    = [loki.process.noise.receiver]
      labels        = {
        host = "${config.networking.hostName}",
      }
    }

    // Only the `rules` export of this component is used (by the source above);
    // `forward_to = []` is the documented way to say so.
    loki.relabel "selected" {
      forward_to = []

      // `__journal_*` is the raw journal field set: `_SYSTEMD_UNIT` becomes
      // `__journal__systemd_unit` (two underscores, as journald spells it).
      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label  = "unit"
      }

      // Kernel messages (`_TRANSPORT=kernel`: dmesg, ZFS, OOM) have no
      // `_SYSTEMD_UNIT`. Tag them so they can be kept by the filter below.
      rule {
        source_labels = ["__journal__transport"]
        regex         = "kernel"
        target_label  = "unit"
        replacement   = "kernel"
      }

      // Keep only the curated units. Promtail/Loki relabel regexes are fully
      // anchored, so this is an exact match on the whole unit name.
      rule {
        source_labels = ["unit"]
        regex         = "${alloyEscape unitFilter}"
        action        = "keep"
      }

      // Drop the duplicate copy of container output that Docker's journald
      // log driver writes under `docker.service`.
      //
      // NixOS runs `virtualisation.oci-containers` containers in their own
      // unit (`docker-<name>.service`), which captures the container's stdout
      // directly, *and* the daemon forwards the same lines to the journal with
      // `SYSLOG_IDENTIFIER=<12 hex container id>`. Both copies are collected
      // (invidious-companion alone: 366 vs 343 lines for the same 30 min), so
      // every container log line costs twice the SSD and shows up twice in a
      // query. The unit copy is the better attribution, so the daemon's copy
      // goes. Daemon messages of its own (`identifier="dockerd"`, e.g. a
      // container that dies at start) do not match and stay.
      rule {
        source_labels = ["__journal__systemd_unit", "__journal_syslog_identifier"]
        separator     = ";"
        // `.` is left unescaped on purpose: `dockerXservice` cannot exist, and
        // escaping in the Alloy string (`\\.`) is one more thing to get wrong.
        regex         = "docker.service;[0-9a-f]{12}"
        action        = "drop"
      }

      // Debug lines are never worth the SSD wear; everything info and above
      // (0..6) is kept.
      rule {
        source_labels = ["__journal_priority"]
        regex         = "7"
        action        = "drop"
      }

      // Turn the raw priority into a readable `level` label (`error`,
      // `warning`, ...) so Loki/Grafana can filter on it.
      rule {
        source_labels = ["__journal_priority_keyword"]
        target_label  = "level"
      }

      // `SYSLOG_IDENTIFIER` separates the processes that share a unit
      // (`postfix/smtpd`, `postfix/qmgr`, `rspamd` workers, ...).
      rule {
        source_labels = ["__journal_syslog_identifier"]
        target_label  = "identifier"
      }
    }

    // Line-level noise that relabel rules cannot see (they only look at
    // journal fields, not at MESSAGE).
    loki.process "noise" {
      forward_to = [loki.write.loki.receiver]

      // nix-daemon prints one "accepted connection" + one "reaped child
      // process" line per client connection — ~50/min while the CI runner
      // builds, 17% of everything collected, and no information (the unit's
      // real output, including `error:` lines, is unaffected).
      //
      // This is a filter rather than a fix because there is nothing to fix on
      // our side: nix writes these at info level and journald cannot classify
      // them lower (nix logs to stderr without a syslog priority, so every
      // line ends up as `info`). Lowering the daemon's verbosity would need
      // `--quiet` appended to the ExecStart that nixpkgs builds around
      // `nix-nswrapper`, i.e. a `mkForce` of nixpkgs internals on the unit that
      // every build on this host depends on — not worth the risk for log
      // volume.
      stage.drop {
        expression          = "^(accepted connection from pid|reaped child process) "
        drop_counter_reason = "nix_daemon_connection_chatter"
      }
    }

    loki.write "loki" {
      endpoint {
        url = "http://127.0.0.1:${toString cfg.port}/loki/api/v1/push"
      }
    }
  '';
in
{
  options.monitoring.logs = {
    enable = lib.mkEnableOption ''
      Loki log collection with Alloy shipping a curated set of systemd units
      from this host, plus the Grafana Loki datasource. Loki itself listens on
      127.0.0.1 only, so Grafana is the only way in'';

    dataDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/loki";
      description = ''
        Loki's data directory (index, chunks, compactor work). Point this at a
        ZFS dataset like the Prometheus data directory; the module gates the
        unit on the path being a mountpoint when {option}`mountCondition` is
        set.
      '';
    };

    mountCondition = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Require {option}`dataDir` to be a mountpoint before Loki starts, so a
        failed dataset mount cannot make Loki fill the root dataset instead.
        Disable for a plain directory (e.g. in a VM or a test build).
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 3100;
      description = ''
        Loki's HTTP port, serving the push API, the query API and the (bare)
        built-in UI. Bound to 127.0.0.1 only: Grafana is the only way in (see
        {option}`enable`), so neither the query nor the push API is reachable
        from the network.
      '';
    };

    retention = lib.mkOption {
      type = lib.types.str;
      default = "30d";
      description = ''
        How long Loki keeps log entries. The compactor enforces this; there is
        no separate size limit, so the volume is bounded by the amount the
        selected units write in that window.
      '';
    };

    units = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        # --- reverse proxy and the web stack behind it ---------------------
        "nginx.service" # error log (access log goes to /var/log/nginx)
        "postgresql.service"
        "phpfpm-nextcloud.service"
        "phpfpm-freshrss.service"
        "phpfpm-roundcube.service"
        "nextcloud-cron.service"
        "nextcloud-setup.service"
        "nextcloud-config-collabora.service"
        "coolwsd.service"
        "redis-nextcloud.service"
        "redis-immich.service"
        "redis-rspamd.service"
        "redis-dawarich.service"

        # --- applications --------------------------------------------------
        "immich-server.service"
        "immich-machine-learning.service"
        "immich-kiosk.service"
        "jellyfin.service"
        "forgejo.service"
        "forgejo-runner-forgejo-local.service"
        "vaultwarden.service"
        "karakeep-web.service"
        "karakeep-workers.service"
        "karakeep-browser.service"
        "meilisearch.service"
        "dawarich-web.service"
        "dawarich-sidekiq-all.service"
        "tandoor-recipes.service"
        "tandoor-to-kindle-server.service"
        "todos-server.service"
        "freshrss-updater.service"
        "freshrss-config.service"
        "actual.service"
        "invidious.service"
        "docker-invidious-companion.service"
        "home-assistant.service"
        "influxdb2.service"
        "odysseus.service"
        "odysseus-chroma.service"
        "coder.service"
        "sonarr.service"
        "radarr.service"
        "prowlarr.service"
        "sabnzbd.service"
        "esphome.service"
        "mosquitto.service"

        # --- mail ----------------------------------------------------------
        "postfix.service"
        "postfix-tlspol.service"
        "dovecot.service"
        "rspamd.service"
        "roundcube-setup.service"
        "mail-sync.service"

        # --- storage, hardware, network ------------------------------------
        "zfs-zed.service"
        "zfs-scrub.service"
        "zfs-mount.service"
        "zpool-trim.service"
        "smartd.service"
        "scrutiny-collector.service"
        "docker.service"
        "sshd.service"
        "tailscaled.service"
        "systemd-networkd.service"
        "systemd-resolved.service"
        "systemd-journald.service"
        "systemd-oomd.service"

        # --- package management and deploys --------------------------------
        "nix-daemon.service"
        "nix-gc.service"
        "offsite-backup.service"
        "turn-on.service"
        "turn-off.service"

        # --- the observability stack itself --------------------------------
        "prometheus.service"
        "prometheus-node-exporter.service"
        "prometheus-systemd-exporter.service"
        "prometheus-zfs-exporter.service"
        "prometheus-script-exporter.service"
        "cadvisor.service"
        "alertmanager.service"
        "grafana.service"
        "loki.service"
        "alloy.service"
      ];
      description = ''
        systemd units whose journal entries are shipped to Loki. Exact names;
        `monitoring.logs.unitPatterns` takes regexes for units whose name is
        not known ahead of time (`acme-<domain>.service`, `microvm@<name>`).

        The default is deliberately a curated list instead of "everything":
        user sessions, getty, mounts, scopes and per-container docker noise are
        the bulk of the journal and none of them say why a service is broken.

        This list is also the *access* boundary, by decision: Loki OSS has no
        per-stream authorization and Grafana OSS has no per-datasource
        permissions (those are Enterprise), so every Grafana account and every
        service-account token that can query the Loki datasource can read
        everything shipped here. Treat each unit added below as visible to any
        Grafana user, and keep logs that must stay private out of Loki
        (read them with `journalctl` over SSH instead) rather than expecting a
        permission to filter them.
      '';
    };

    unitPatterns = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "acme-.*\\.service"
        "microvm@.*\\.service"
      ];
      description = ''
        Regexes (ERE, matched against the whole unit name) added to
        {option}`units`.
      '';
    };

    includeKernel = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Also ship kernel messages (`_TRANSPORT=kernel`), i.e. what `dmesg`
        shows: ZFS pool errors, OOM kills, driver and disk failures. These have
        no systemd unit and are labelled `unit="kernel"`.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services.loki = {
      enable = true;
      dataDir = cfg.dataDir;
      # `loki -verify-config` rejects the configuration at build time when
      # these are not empty, so the derived config is validated by the build.
      configuration = {
        # Single tenant, single node: no auth, no multi-tenancy.
        auth_enabled = false;

        analytics.reporting_enabled = false;

        server = {
          # Loki logs its own bookkeeping at info — every query
          # (`executing query`), every index-table lookup (`get or create
          # table`, 38/min in this deployment), the streams-recalculation job,
          # ... With a single-binary instance that made `loki.service` the
          # single biggest source in the log store: 35 % of all entries, about
          # its own operation. Warnings and errors (ingester problems, push
          # failures, compactor issues) still come through.
          log_level = "warn";

          # Loopback only, deliberately — unlike Prometheus on 9001.
          #
          # Loki (OSS) has no authentication: `auth_enabled` is only the
          # multi-tenancy switch (the X-Scope-OrgID header is a selector, not a
          # credential), and native auth is enterprise-only. On the LAN that
          # would mean anyone could read every shipped log line *and* push
          # arbitrary entries into the history these logs are meant to be
          # evidence for. Hosting Grafana is the supported way to gate it:
          # Grafana talks to Loki over 127.0.0.1 and enforces its own login and
          # its datasource permissions, so no port forwarding, nginx vhost or
          # basic-auth file is needed, and Alloy's push stays on the host.
          http_listen_address = "127.0.0.1";
          http_listen_port = cfg.port;
          # gRPC is not used by a single-binary deployment and has no auth
          # either.
          grpc_listen_address = "127.0.0.1";
          grpc_listen_port = 9096;
        };

        common = {
          path_prefix = cfg.dataDir;
          replication_factor = 1;
          # Single binary with an in-memory ring: the ring has to advertise
          # the address gRPC actually listens on, otherwise the query frontend
          # logs "error contacting scheduler" for every query (the default
          # picks an interface IP, not 127.0.0.1).
          instance_addr = "127.0.0.1";
          storage.filesystem = {
            chunks_directory = "${cfg.dataDir}/chunks";
            rules_directory = "${cfg.dataDir}/rules";
          };
          ring.kvstore.store = "inmemory";
        };

        # TSDB index with 24h files and v13 (structured metadata) schema. The
        # `from` date only has to lie before the first entry ever pushed; Loki
        # picks the newest config that starts before the entry.
        schema_config.configs = [
          {
            from = "2026-01-01";
            store = "tsdb";
            object_store = "filesystem";
            schema = "v13";
            index = {
              prefix = "index_";
              period = "24h";
            };
          }
        ];

        limits_config = {
          retention_period = cfg.retention;
          # Nothing legitimately pushes days-old entries, so this cannot cut
          # real data; it stops a clock jump or a replaying client from writing
          # outside the retention window.
          reject_old_samples = true;
          reject_old_samples_max_age = "168h";
          # Enables the label/volume endpoints the Grafana Loki datasource and
          # `logcli volume` use; without it they return 404.
          volume_enabled = true;
        };

        compactor = {
          working_directory = "${cfg.dataDir}/compactor";
          # Retention is enforced here, and on a filesystem store the delete
          # requests must be stored there too (Loki otherwise refuses to start
          # with retention_enabled = true).
          retention_enabled = true;
          delete_request_store = "filesystem";
          compaction_interval = "10m";
          retention_delete_delay = "2h";
        };
      };
    };

    systemd.services.loki.unitConfig.ConditionPathIsMountPoint = lib.mkIf cfg.mountCondition [
      cfg.dataDir
    ];

    services.alloy = {
      enable = true;
      extraFlags = [
        # The Alloy UI/API is for bottom-up debugging of the pipeline itself;
        # nginx does not front it, so bind it to loopback.
        "--server.http.listen-addr=127.0.0.1:12345"
        "--disable-reporting"
      ];
    };

    # Kept in /etc so the unit reloads on a config change instead of being
    # restarted (a restart re-reads `max_age` of journal and duplicates it in
    # Loki).
    environment.etc."alloy/config.alloy".text = alloyConfig;

    # Alloy retries, but there is nothing to ship to before Loki is up.
    systemd.services.alloy.after = [ "loki.service" ];
  };
}

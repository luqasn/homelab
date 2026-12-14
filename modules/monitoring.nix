{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.monitoring;
  # TLS expiry probing is only configured on the host that serves the shared
  # certificate (elserver); see monitoring.tlsExpiryTargets.
  sslEnabled = cfg.tlsExpiryTargets != [ ];
  utils = import ../lib {
    inherit config;
    inherit lib;
  };
  getPowerStatus =
    deviceId:
    pkgs.writeShellScript "get-power-status.sh" ''
      ${pkgs.smartmontools}/bin/smartctl -i -d ata -n standby /dev/disk/by-id/${deviceId}
    '';

  # "Normal" gas consumption as a function of the outdoor temperature, used to
  # separate weather-driven heating gas from everything else (tap/shower water,
  # cooking, waste).
  #
  #   normal(T, d) = 0.86 + s(d) · max(16 − T, 0)                [m³/day]
  #   s(d)         = 0.475 − 0.112 · cos(2π · (d − 169) / 365.25)
  #
  # T is the 24 h mean outdoor temperature and d the day of the year (UTC). The
  # heating slope follows the sun: 0.363 m³/day per K around the summer
  # solstice (d = 169, 18 Jun; the fit found that phase on its own, 95 % CI
  # 159–176) and 0.587 in mid-December. A single line could not hold both: at
  # the same temperature the house needs ~1 m³/day less in April than in
  # December, so one line read spring as savings and winter as overuse.
  #
  # Fit data: daily meter differences, 1 Mar 2025 – 9 Dec 2026, against
  # Open-Meteo Hamburg before 2026-09-20 and the local station after it (the
  # grid runs +0.22 K warmer than the station; that offset is applied).
  # Everything before 2025-03-01 in the available export was withdrawn as
  # unreliable. 565 days after leaving out
  #  * 20 Sep – 5 Nov 2026: the heating was failing (meter flat for hours, the
  #    house cooling down) until the repair on 6 Nov;
  #  * 3 Oct – 5 Nov 2025: ~1 m³/day above every candidate model on nearly every
  #    day. From 23 Oct the living room ran at ~20.4 °C with afternoon peaks of
  #    21–23 °C (heating set high) and the excess ends mid-November when that
  #    stops; before 23 Oct its sensor was outdoors (mid-Jul – 22 Oct 2025), so
  #    the first half has no indoor reading to explain it. Left out so it stays
  #    visible as an outlier (ratio 1.32) instead of being fitted away;
  #  * days on which the meter did not move for more than 6 h (outages).
  #
  # The floor is pinned at the observed summer level (median 0.85, 0.86 used)
  # so the heating/hot-water split does not move; the slope terms are least
  # squares on top of it (95 % CI: 0.46–0.49 and 0.09–0.14). RMSE 0.59 m³/day
  # over all fitted days and 0.74 on heating days (T < 14 °C), against 0.95 for
  # the previous single line 7.29 + 0.585 · (5 − min(T, 16)). Monthly mean
  # residuals on heating days stay within ±0.3 m³/day. 16 °C as the balance
  # point is conventional; the data cannot tell 14–16 °C apart.
  #
  # The fitted period reads, as 24 h consumption over normal: Nov–Dec 2025 and
  # Nov–Dec 2026 1.03 each, spring 2025 1.11, spring 2026 0.95, Oct 2025 1.32.
  # Backfill helper for the gas:* rules. The server has no repo checkout, so the
  # backfill script is shipped in the closure.
  gasBackfill = pkgs.runCommand "gas-backfill" { } ''
    mkdir -p $out
    cp ${../scripts/backfill-gas-rules.sh} $out/backfill-gas-rules.sh
    cp ${../scripts/gas-backfill.py} $out/gas-backfill.py
    cp ${../scripts/ha-export-to-openmetrics.py} $out/ha-export-to-openmetrics.py
    chmod +x $out/backfill-gas-rules.sh
  '';

  gasModel = {
    # Heating slope in m³/day per K below the balance point: mean, the swing
    # around it, and the day of the year it bottoms out.
    slope = "0.475";
    slopeSwing = "0.112";
    slopeMinDay = "169";
    balancePointC = "16";
    # The observed summer floor (DHW + cooking), i.e. normal() above the
    # balance point.
    notHeating = "0.86";
    # The heating ratio is noise when there is hardly any heating to compare
    # against: at a 1 m³/day threshold the alert would have fired on 20 days in
    # April and May 2025. At 2 m³/day 3 of them remain (23–25 Apr) and
    # Oct 2025 is still flagged.
    minHeatingNormal = "2";
    # A real day is 3-15 m³; anything above this is a glitched reading.
    maxDailyM3 = "60";
  };
in
{
  options.monitoring.disks = lib.mkOption {
    type = lib.types.listOf (
      lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Script name exposed by the script exporter.";
          };

          device = lib.mkOption {
            type = lib.types.str;
            description = "Disk device identifier passed to getPowerStatus.";
          };
        };
      }
    );

    default = [ ];
    description = "List of disks to monitor via the script exporter.";
  };

  options.monitoring.tlsExpiryTargets = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    description = ''
      Hostnames whose TLS certificate is probed over HTTPS by
      blackbox_exporter (IPv4 preferred), with alerts when the certificate is
      close to expiry or when a probe stops yielding certificate data. An
      empty list (the default) disables the exporter, its scrape job and the
      rules.

      One public and one internal hostname is enough: every nginx vhost uses
      the same wildcard certificate (common.domain), and the two probes cover
      both the public listeners (0.0.0.0/::) and the internal-only ones
      (common.internalIp). Add another hostname only when it serves a separate
      certificate; each target alerts on its own instance.
    '';
  };
  ##########################################################################
  # Alerting
  ##########################################################################
  options.monitoring.alertEmail = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = ''
      Address that Prometheus Alertmanager mails alerts to. `null` (the
      default) keeps Alertmanager disabled on this host.

      Enable it on exactly one machine: the one whose Prometheus already sees
      every host. A second Alertmanager would mail the same alert twice, and
      because both Prometheis scrape themselves on 127.0.0.1 the two mails
      would even carry identical label sets.
    '';
  };

  options.monitoring.scrapeOffsiteBackup = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = ''
      Host/IP of offsite-backup's zfs exporter to scrape from this host's
      Prometheus. Set on the machine running the offsite backup job
      (elserver) only, so offsite-backup does not scrape itself. null disables
      the scrape job. The zfs exporter port is taken from
      `services.prometheus.exporters.zfs.port`.
    '';
  };
  config = {
    clan.core.vars.generators."grafana-secret-key" = {
      files."secret-key".owner = "grafana";
      runtimeInputs = [ pkgs.openssl ];
      script = ''
        openssl rand -hex 32 > "$out/secret-key"
      '';
    };

    services.grafana = {
      enable = true;
      settings = {
        security.secret_key = "$__file{${
          config.clan.core.vars.generators."grafana-secret-key".files."secret-key".path
        }}";
        server = {
          domain = "grafana.${config.common.internalDomain}";
          port = 3000;
          #    http_addr = "127.0.0.1";
        };
        # Every datasource query is logged at info (`logger=query_data ...
        # msg=queryData`, plus one `Plugin Request Completed` line per panel
        # query). With dashboards on auto-refresh and Explore in use that made
        # grafana.service one of the louder units in the log store, and the
        # lines describe *our own queries*, not the server's health. Warnings
        # (e.g. the `manifest watcher` poll messages) and errors still show up.
        log.level = "warn";
      };

      # Grafana 13 does not bundle the Prometheus datasource in its core
      # plugins any more; it downloads it into ${dataDir}/plugins on first
      # startup. Pin it from nixpkgs instead, so a deploy is reproducible and
      # does not depend on grafana.com being reachable at boot. The Loki
      # datasource moved out of core the same way, so it is pinned too — but
      # only on hosts that actually run Loki (modules/logging.nix).
      #
      # This switches Grafana to *only* these plugin directories, so plugins
      # installed through the UI stop being loaded — add them here instead
      # (e.g. `pkgs.grafanaPlugins.tempo`).
      declarativePlugins = [ pkgs.grafanaPlugins.prometheus ] ++ lib.optional config.services.loki.enable pkgs.grafanaPlugins.loki;

      # Datasource and dashboards come from Nix instead of living only in
      # Grafana's sqlite database, so they survive a wiped dataDir and are
      # reviewable in git. The dashboards live in
      # modules/grafana-dashboards/ (host-health, storage-zfs, services, logs,
      # and the bespoke gas dashboard), which the file provider watches: a new
      # JSON file there is provisioned on the next deploy without a Nix change.
      # Every panel query is checked against the live Prometheus/Loki before it
      # is committed — a dashboard that queries a metric family the exporter
      # does not serve looks plausible and stays silently empty.
      provision = {
        datasources.settings = {
          apiVersion = 1;
          datasources = [
            {
              name = "Prometheus";
              # Fixed uid so the dashboards can reference it; the panels
              # actually go through the `${datasource}` template variable so
              # an existing hand-made Prometheus datasource keeps working.
              uid = "prometheus";
              type = "prometheus";
              access = "proxy";
              url = "http://127.0.0.1:${toString config.services.prometheus.port}";
              editable = false;
              # Not default: if this host already has a Prometheus datasource
              # created in the UI, provisioning logs a "data source with the
              # same name already exists" error and skips this one, and the
              # dashboard's variable still resolves to the existing one.
              isDefault = false;
              jsonData = {
                httpMethod = "POST";
                timeInterval = "1m";
                # `gas:*_7d` rules average a week of 24 h windows; give the
                # browser enough time before it gives up on a panel.
                timeout = "60s";
              };
            }
          ]
          # Only provisioned where Loki actually runs (modules/logging.nix),
          # so offsite-backup does not get a datasource pointing at nothing.
          ++ lib.optionals config.services.loki.enable [
            {
              name = "Loki";
              uid = "loki";
              type = "loki";
              access = "proxy";
              url = "http://127.0.0.1:${toString config.monitoring.logs.port}";
              editable = false;
              isDefault = false;
              jsonData = {
                # A host's journal for a day can be thousands of lines; the UI
                # is meant to show the tail, not the whole day.
                maxLines = 1000;
                # Loki returns entries newest-first; Grafana then does not
                # have to reverse large result sets in the browser.
                timeout = "60s";
              };
            }
          ];
        };

        dashboards.settings = {
          apiVersion = 1;
          providers = [
            {
              name = "homelab";
              type = "file";
              # Edits in the UI would be lost on the next deploy, so make that
              # explicit instead of silently overwriting them.
              allowUiUpdates = false;
              options.path = ./grafana-dashboards;
            }
          ];
        };
      };
    };

    sops.secrets.homeassistant-access-token = {
      owner = "prometheus";
      group = "prometheus";
    };

    services.scrutiny = {
      enable = true;
      settings = {
        web.listen = {
          host = "127.0.0.1";
          port = 8081;
        };
      };
    };

    services.nginx.virtualHosts."scrutiny.${config.common.internalDomain}" = utils.mkVirtualHost {
      port = config.services.scrutiny.settings.web.listen.port;
      internal = true;
    };

    services.cadvisor = {
      enable = true;
      extraOptions = [
        "--housekeeping_interval=300s"
        "--disable_metrics=advtcp,app,cpu_topology,cpuset,hugetlb,memory_numa,network,oom_event,percpu,perf_event,process,referenced_memory,resctrl,sched,tcp,udp"
      ];
      port = 9003;
    };
    systemd.services."prometheus-script-exporter" = {
      #environment = {
      #SHELL = lib.getExe pkgs.bash;
      #};
      serviceConfig = {
        #      ExecStart = lib.mkForce "${lib.getExe pkgs.tmux} new-session -A -s systemd-debug";
        #      PrivateTmp = lib.mkForce false;
        #      RestrictAddressFamilies = lib.mkForce [];
        #      Type = "forking";
        #User = "root";
        PrivateDevices = "no";
        AmbientCapabilities = [
          "CAP_SYS_RAWIO"
          "CAP_SYS_ADMIN"
        ];
        CapabilityBoundingSet = [
          "CAP_SYS_RAWIO"
          "CAP_SYS_ADMIN"
        ];
        DevicePolicy = "closed";
        DeviceAllow = lib.mkOverride 50 [
          "block-blkext rw"
          "block-sd rw"
          "char-nvme rw"
        ];
        ProtectProc = "invisible";
        ProcSubset = "pid";
        SupplementaryGroups = [
          "disk"
          #        "smartctl-exporter-access"
        ];
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
      };
    };

    services.prometheus = {
      enable = true;
      port = 9001;

      # NixOS leaves `retentionTime` at null, which omits
      # --storage.tsdb.retention.time and lets Prometheus apply its own default
      # of 15 days, so the TSDB silently dropped everything older than that.
      # Keep two years for capacity/trend queries (~17 GiB/year at the current
      # series count), and leave `retentionSize` unset so time is the only limit.
      retentionTime = "3y";

      extraFlags = [
        "--enable-feature=promql-binop-fill-modifiers"
        # Needed by prometheus-backfill-gas-reset, which tombstones the gas:*
        # history before importing rebuilt blocks. The API listens on
        # 127.0.0.1 and is proxied by the internal vhost like the UI, so this
        # only lets someone who can already open Prometheus overwrite metric
        # data.
        "--web.enable-admin-api"
      ];
      exporters = lib.mkMerge [
        {
          node = {
            enable = true;
            #          enabledCollectors = [ "processes" "systemd" ];
            #          extraFlags = [ "--collector.systemd.unit-include='.*'" ];
            port = 9002;
          };
          systemd = {
            enable = true;
            listenAddress = "localhost";
          };
          script = {
            enable = true;
            port = 9104;

            settings.scripts = map (disk: {
              name = disk.name;
              command = [ (getPowerStatus disk.device) ];
            }) config.monitoring.disks;
          };

        }
        (lib.optionalAttrs sslEnabled {
          blackbox = {
            enable = true;
            listenAddress = "127.0.0.1";
            port = 9115;
            configFile = pkgs.writeText "blackbox-https.yml" (
              builtins.toJSON {
                modules.https_cert = {
                  prober = "http";
                  timeout = "5s";
                  http = {
                    # The certificate is captured during the TLS handshake, so
                    # IPv4 is enough even for the public vhosts that also have
                    # AAAA records (internal vhosts are IPv4-only anyway).
                    preferred_ip_protocol = "ip4";
                    # Follow redirects (most vhosts send / to a login page).
                    # probe_success is not what the expiry rules read:
                    # probe_ssl_earliest_cert_expiry is emitted as soon as the
                    # TLS handshake completed, whatever the final HTTP status.
                    follow_redirects = true;
                  };
                };
              }
            );
          };
        })
        (lib.optionalAttrs (config.boot.supportedFilesystems.zfs or false) {
          zfs = {
            enable = true;
            listenAddress = "localhost";
            # The `dataset-snapshot` collector is disabled by default in
            # pdf/zfs_exporter (it can be expensive on systems with many
            # snapshots). Enable it and collect *only* `creation`, so
            # per-snapshot creation timestamps are exposed natively as
            #   zfs_dataset_creation_timestamp{name="...",pool="...",type="snapshot"}
            # which drives the offsite-backup freshness/lag rules in
            # modules/offsite-backup.nix.
            #
            # Do not add the default snapshot props back:
            # `--properties.dataset-snapshot` defaults to
            # logicalused,referenced,used,written and zfs_exporter runs one
            # `zfs get -Hprt snapshot -o name,property,value` per pool, i.e.
            # one output row per (snapshot × property). Those four only feed
            # the *snapshot* copy of the dataset byte metrics, which nothing
            # queries (`zfs:dataset_used_bytes` filters `type="filesystem"`),
            # and the ingest-side drop that used to discard them still paid for
            # the collection: with 17k snapshots (12.6k of them stale
            # `@ix-applications-backup-*` leftovers since deleted) a scrape was
            # ~84k rows, took ~10 s against <0.3 s for every other job, and
            # missed the 8 s `--deadline` on *every* scrape (720
            # `status=delayed ... context deadline exceeded` warnings/day at
            # the 2m interval).
            extraFlags = [
              "--collector.dataset-snapshot"
              "--properties.dataset-snapshot=creation"
            ];
          };
        })
        #        smartctl = {
        #          enable = true;
        #          listenAddress = "localhost";
        #          maxInterval = "5m";
        #        };
      ];

      checkConfig = false;

      # Alerts are routed to the local Alertmanager below (only enabled on the
      # host that sets `monitoring.alertEmail`).
      alertmanagers = lib.optional (cfg.alertEmail != null) {
        static_configs = [
          {
            targets = [
              "127.0.0.1:${toString config.services.prometheus.alertmanager.port}"
            ];
          }
        ];
      };

      # One file per rule group document. `services.prometheus.rules` would
      # concatenate these JSON documents into a single file, and Prometheus's
      # rule loader only decodes the FIRST YAML document of a rule file — the
      # remaining groups were silently dropped, which is why none of the groups
      # below ever appeared in /api/v1/rules. `ruleFiles` puts each document in
      # its own file instead. `checkConfig` stays false above because promtool
      # would need --enable-feature=promql-binop-fill-modifiers for the
      # offsite-backup rules, so NixOS cannot validate these files at build time.
      ruleFiles = lib.imap0 (
        i: body: pkgs.writeText "monitoring-${toString i}.rules.json" body
      ) [
        (builtins.toJSON {
          groups = [
            {
              name = "rules";
              rules = [
                {
                  # The exporter's metric family is `systemd_*`, not
                  # `node_systemd_*`: pdf/systemd_exporter builds its names with
                  # namespace "systemd" (checked on the live instance,
                  # 1740 `systemd_unit_state` series = 348 units x 5 states).
                  # The previous `node_systemd_unit_state` matched nothing, so
                  # this critical alert could never fire — while `up{job="systemd"}`
                  # stayed 1 the whole time, so nothing else noticed either.
                  # Verify the name before changing it again:
                  #   curl -s 127.0.0.1:9558/metrics | grep '^systemd_unit_state'
                  alert = "systemd unit failed";
                  expr = ''
                    systemd_unit_state{state="failed"} > 0
                  '';
                  for = "5m";
                  labels.severity = "critical";
                  annotations = {
                    summary = "Unit {{ $labels.name }} failed";
                  };
                }
                {
                  # Guards the alert above against the way it actually broke: a
                  # metric family that stops being reported under the name we
                  # query (renamed by an exporter upgrade, filtered away by
                  # --systemd.collector.unit-include/-exclude, collector
                  # disabled) makes the failed-unit alert go quiet instead of
                  # firing. `HostDown` cannot cover this: the exporter answers
                  # /metrics and reports `up` = 1, it just no longer serves the
                  # series we match on. Every unit carries all five states, so a
                  # missing `state="failed"` family is abnormal, never "no
                  # failed units".
                  alert = "SystemdExporterNoUnitState";
                  expr = ''absent(systemd_unit_state{state="failed"})'';
                  for = "10m";
                  labels.severity = "critical";
                  annotations.summary = "systemd exporter reports no unit state; the failed-unit alert is blind";
                }
              ];
            }
          ];
        })

        # Stale ZFS datasets: filesystems that still hold data but haven't
        # been written to for a long time.
        #
        # `node_zfs_zpool_dataset_writes` is a monotonic per-dataset counter
        # from node_exporter's zfs collector, so the last time it increased is
        # the last time the dataset was written. The pdf/zfs_exporter does not
        # expose a cumulative write counter (its `zfs_dataset_written_bytes`
        # is the resettable `written` property, i.e. writes since the previous
        # snapshot), which is why the node_exporter counter is used here.
        #
        # Note the ordering of `last_over_time` and `timestamp`: it must be
        # `last_over_time((timestamp(...)...))`, not the other way around.
        # `timestamp(last_over_time(...))` would always return the current
        # evaluation time, because last_over_time emits the last value as of
        # *now* and loses the original sample timestamp.
        (builtins.toJSON {
          groups = [
            {
              name = "zfs";
              rules = [
                {
                  # Unix time of the last observed write, at 1h resolution.
                  # Comparing against `offset 1h` only counts genuine
                  # increases, so a counter reset on reboot (a decrease) is
                  # ignored. The 91d lookback covers the 90d staleness
                  # threshold below with a day of slack.
                  record = "zfs:dataset_last_write_timestamp_seconds";
                  expr = ''
                    last_over_time(
                      (timestamp(node_zfs_zpool_dataset_writes > node_zfs_zpool_dataset_writes offset 1h))[91d:1h]
                    )
                  '';
                }
                {
                  # Seconds since the last write. Datasets that never changed
                  # during the lookback have no timestamp series, so they fall
                  # back to the lookback length (i.e. "at least 91d stale").
                  # This does mean a freshly-created, never-written dataset is
                  # treated as stale; expose `creation` for the dataset
                  # collector if that becomes a problem.
                  record = "zfs:dataset_write_age_seconds";
                  expr = ''
                    time() - zfs:dataset_last_write_timestamp_seconds
                    or
                    node_zfs_zpool_dataset_writes * 0 + 91 * 24 * 3600
                  '';
                }
                {
                  # zfs_exporter labels the dataset `name` while node_exporter
                  # uses `dataset`; rename so the two can be joined.
                  record = "zfs:dataset_used_bytes";
                  expr = ''
                    label_replace(
                      zfs_dataset_used_bytes{type="filesystem"},
                      "dataset", "$1", "name", "(.*)"
                    )
                  '';
                }
                {
                  # A dataset is stale if it holds more than 1 GiB and hasn't
                  # been written to in 90 days. Tune the used-bytes floor and
                  # the duration, or add exclusions, as needed.
                  alert = "ZfsDatasetStale";
                  expr = ''
                    zfs:dataset_write_age_seconds > 90 * 24 * 3600
                    and on(dataset)
                    zfs:dataset_used_bytes > 1024^3
                  '';
                  for = "1h";
                  labels.severity = "warning";
                  annotations.summary = "ZFS dataset {{ $labels.dataset }} is stale";
                }
                {
                  # pdf/zfs_exporter has no `zfs_pool_capacity_ratio`; the two
                  # capacity alerts below used to query it anyway, so neither
                  # the 85% warning nor the 95% critical could ever fire (the
                  # pool `small` has been above 85% for a while). Derive it from
                  # the metrics the exporter does serve, once, instead of
                  # inlining the division into both thresholds.
                  record = "zfs:pool_capacity_ratio";
                  expr = ''1 - (zfs_pool_free_bytes / zfs_pool_size_bytes)'';
                }
                {
                  # pdf/zfs_exporter exposes the pool health as a numeric code
                  # (0=ONLINE, 1=DEGRADED, 2=FAULTED, 3=OFFLINE, 4=UNAVAIL,
                  # 5=REMOVED, 6=SUSPENDED), so anything non-zero is bad. A
                  # DEGRADED pool still serves data, which is exactly why this
                  # must page: without a spare the next failure takes the pool
                  # offline. `zpool status` shows the offending vdev.
                  alert = "ZfsPoolDegraded";
                  expr = ''zfs_pool_health > 0'';
                  for = "1m";
                  labels.severity = "critical";
                  annotations.summary = ''ZFS pool {{ $labels.pool }} is not ONLINE (health code {{ $value }}: 1=DEGRADED 2=FAULTED 3=OFFLINE 4=UNAVAIL 5=REMOVED 6=SUSPENDED)'';
                }
                {
                  # Same alert name as the warning below on purpose: the
                  # inhibition rule in the Alertmanager config suppresses the
                  # 85% warning while this 95% critical is firing for the same
                  # pool.
                  alert = "ZfsPoolCapacityHigh";
                  expr = ''zfs:pool_capacity_ratio * 100 > 85'';
                  for = "15m";
                  labels.severity = "warning";
                  annotations.summary = "ZFS pool {{ $labels.pool }} on {{ $labels.instance }} is {{ $value | humanize }}% full";
                }
                {
                  alert = "ZfsPoolCapacityHigh";
                  expr = ''zfs:pool_capacity_ratio * 100 > 95'';
                  for = "5m";
                  labels.severity = "critical";
                  annotations.summary = "ZFS pool {{ $labels.pool }} on {{ $labels.instance }} is {{ $value | humanize }}% full";
                }
                {
                  alert = "ZfsPoolReadonly";
                  expr = ''zfs_pool_readonly == 1'';
                  for = "5m";
                  labels.severity = "critical";
                  annotations.summary = "ZFS pool {{ $labels.pool }} is read-only";
                }
                {
                  # Same blind-spot class as SystemdExporterNoUnitState: the
                  # rules above are the ones that page on storage problems, and
                  # every one of them goes silent if the exporter stops serving
                  # the family under the name we query — which is exactly what
                  # happened to `zfs_pool_capacity_ratio` above (it never
                  # existed). `HostDown` only sees the exporter process dying,
                  # not the metric disappearing underneath it.
                  alert = "ZfsExporterNoPoolMetrics";
                  expr = ''absent(zfs_pool_health) or absent(zfs_pool_free_bytes)'';
                  for = "15m";
                  labels.severity = "critical";
                  annotations.summary = "ZFS exporter reports no pool metrics; pool health and capacity alerts are blind";
                }
              ];
            }
          ];
        })

        # Generic host health. Kept in its own group so the alert names match
        # the widely used node_exporter mixin names.
        (builtins.toJSON {
          groups = [
            {
              name = "host";
              rules = [
                {
                  # offsite-backup-zfs is down on purpose (the host is powered
                  # off ~23h/day) and offsite_server_power scrapes the smart
                  # plug on port 80, which only answers while the plug is on;
                  # both have their own coverage in modules/offsite-backup.nix.
                  alert = "HostDown";
                  expr = ''up{job!~"offsite-backup-zfs|offsite_server_power"} == 0'';
                  for = "5m";
                  labels.severity = "critical";
                  annotations.summary = "{{ $labels.job }} target {{ $labels.instance }} is down";
                }
                {
                  # ZFS itself is covered by ZfsPoolCapacityHigh: every dataset
                  # of a pool reports the pool's free space, so alerting per
                  # mountpoint would mail one alert per dataset. This rule is
                  # for real (non-virtual) filesystems such as /boot.
                  alert = "NodeFilesystemSpaceFillingUp";
                  expr = ''
                    100 - (
                      node_filesystem_avail_bytes{fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|iso9660|zfs|fuse.*|autofs|nsfs|cgroup2?"}
                      / node_filesystem_size_bytes{fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|iso9660|zfs|fuse.*|autofs|nsfs|cgroup2?"}
                      * 100
                    ) > 85
                  '';
                  for = "15m";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.mountpoint }} on {{ $labels.instance }} is {{ $value | humanize }}% full";
                }
                {
                  alert = "NodeFilesystemSpaceFillingUp";
                  expr = ''
                    100 - (
                      node_filesystem_avail_bytes{fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|iso9660|zfs|fuse.*|autofs|nsfs|cgroup2?"}
                      / node_filesystem_size_bytes{fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|iso9660|zfs|fuse.*|autofs|nsfs|cgroup2?"}
                      * 100
                    ) > 95
                  '';
                  for = "5m";
                  labels.severity = "critical";
                  annotations.summary = "{{ $labels.mountpoint }} on {{ $labels.instance }} is {{ $value | humanize }}% full";
                }
                {
                  alert = "NodeFilesystemInodesFull";
                  expr = ''
                    node_filesystem_files_free{fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|iso9660|zfs|fuse.*|autofs|nsfs|cgroup2?"}
                    / node_filesystem_files{fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|iso9660|zfs|fuse.*|autofs|nsfs|cgroup2?"}
                    * 100 < 5
                  '';
                  for = "1h";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.mountpoint }} on {{ $labels.instance }} is running out of inodes ({{ $value | humanize }}% free)";
                }
                {
                  alert = "NodeCpuUsageHigh";
                  expr = ''
                    100 - (avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m])) * 100) > 90
                  '';
                  for = "15m";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.instance }} CPU usage is {{ $value | humanize }}%";
                }
                {
                  # A usage percentage is not a symptom: `used` includes every
                  # page the kernel cannot reclaim *now* (page cache it can
                  # drop, the ZFS ARC, container tmpfs, ...), so the number says
                  # nothing about whether anyone actually had to wait for memory.
                  # Here it sat at 80-96 % with the ZFS ARC alone swinging by
                  # 4 GiB, and the old `MemAvailable`-based rule fired six times
                  # in five days without a single stall (PSI was 0).
                  #
                  # Stall time is the symptom, so alert on that instead:
                  # `stalled` is the share of the time in which *all* tasks
                  # were blocked on memory, which is the machine being unusable
                  # rather than merely busy. Deliberately not `waiting` (any
                  # task blocked), which is nonzero most of the time and would
                  # reproduce the noise.
                  #
                  # Calibration on elserver (24 days): the 1 h sum sits below
                  # 33 s the whole time, and the one real incident — 02.12,
                  # where the kernel OOM-killed four processes — peaked at
                  # 418 s. 120 s/h (3.3 %) is a clean line between the two.
                  # A 1 h window instead of `rate(...[5m])` on purpose: the
                  # scrape gaps in that same incident made the 5 m rate
                  # undefined at the moment it mattered, while `increase`
                  # bridges them. The price is that the alert stays up for the
                  # rest of its window after a burst dies down.
                  #
                  # NodeOomKill below is the only other memory rule: a fast or
                  # cgroup-local kill can happen without the host ever stalling
                  # (the 29.11 kills stayed under 0.4 % pressure), and that case
                  # has no lead time to warn about anyway.
                  alert = "NodeMemoryPressureHigh";
                  expr = ''
                    increase(node_pressure_memory_stalled_seconds_total[1h]) > 120
                  '';
                  for = "5m";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.instance }} had all tasks stalled on memory for {{ $value | humanizeDuration }} in the last hour";
                }
                {
                  # elserver runs VMs and containers, so 2x cores is the point
                  # where it stops being "busy" and starts being "stuck".
                  alert = "NodeLoadHigh";
                  expr = ''
                    node_load5 > on (instance) (count by (instance) (node_cpu_seconds_total{mode="idle"}) * 2)
                  '';
                  for = "30m";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.instance }} load5 is {{ $value }}, more than twice its core count";
                }
                {
                  alert = "NodeOomKill";
                  expr = ''increase(node_vmstat_oom_kill[15m]) > 0'';
                  for = "0m";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.instance }} killed a process because it ran out of memory";
                }
                {
                  alert = "PrometheusConfigReloadFailed";
                  expr = ''prometheus_config_last_reload_successful == 0'';
                  for = "10m";
                  labels.severity = "warning";
                  annotations.summary = "Prometheus on {{ $labels.instance }} failed to reload its config";
                }
                {
                  alert = "PrometheusRuleEvaluationFailures";
                  expr = ''increase(prometheus_rule_evaluation_failures_total[15m]) > 0'';
                  for = "10m";
                  labels.severity = "warning";
                  annotations.summary = "Prometheus on {{ $labels.instance }} is failing to evaluate rules";
                }
                {
                  alert = "PrometheusCompactionFailures";
                  expr = ''increase(prometheus_tsdb_compactions_failed_total[1h]) > 0'';
                  for = "1h";
                  labels.severity = "warning";
                  annotations.summary = "Prometheus on {{ $labels.instance }} is failing to compact its TSDB";
                }
                {
                  # Catches a broken mail path (wrong password, SMTP host down)
                  # without needing to wait for the next real alert.
                  alert = "AlertmanagerNotificationsFailing";
                  expr = ''increase(alertmanager_notifications_failed_total[15m]) > 0'';
                  for = "5m";
                  labels.severity = "warning";
                  annotations.summary = "Alertmanager on {{ $labels.instance }} is failing to send notifications";
                }
              ];
            }
          ];
        })

        # Gas consumption vs. the weather, from the gas meter entity that
        # Home Assistant already exports (`homeassistant_sensor_gas_mu0xb3` —
        # HA puts the unit into the metric name, so the μ³ of "m³" shows up as
        # `mu0xb3`; a unit change on the entity renames the metric).
        #
        # Three traps in the source data (all verified against the live
        # Prometheus):
        #
        #  * `increase()` must NOT be used on the meter total. The reading
        #    wiggles *down* by ~0.2 m³ now and then (rounding/corrections:
        #    resets() ≈ 35 per day), and every wiggle looks like a counter
        #    reset, so increase() adds the whole reading (~77 000 m³) each
        #    time and returns nonsense. delta() over the same window is
        #    correct, because it only looks at the endpoints.
        #  * `sensor.gasmeter_rate_per_time_unit` (the m³/h rate sensor) is a
        #    held gauge: it reports a value at the meter's readout rounds and
        #    keeps it for hours (37 % of all samples were the same 2.07 m³/h),
        #    so integrating it overcounts by ~2x. Only the total is
        #    trustworthy, so the rules diff that instead.
        #  * `sensor.gasmeter_value` is the last official readout and freezes
        #    for days between rounds; `sensor.gasmeter_raw` is the live total
        #    and is the one used here.
        #
        # The 24 h window matches how the line was fitted (daily gas vs. daily
        # mean temperature). `_7d` variants average a week of that so one long
        # shower or one cold night does not trip an alert.
        (builtins.toJSON {
          groups = [
            {
              name = "gas";
              interval = "5m";
              rules = [
                {
                  # Median of the last hour rather than the raw reading. The
                  # meter occasionally reports garbage for a scrape or two: on
                  # 2026-12-08 it said 114.4 m³ instead of ~77 030 for ten
                  # minutes, which a 24 h delta turns into ±77 000 m³ and the
                  # 7-day mean then shows as a 56x ratio for a week. A median
                  # ignores short spikes in either direction, and a genuine
                  # meter reset still comes through, half an hour late.
                  #
                  # `max` drops the entity/job/instance labels so the rest of
                  # the group can pair it with the temperature series in a
                  # binary operation; there is exactly one gas meter.
                  record = "gas:meter_m3";
                  expr = ''
                    max(
                      quantile_over_time(0.5, homeassistant_sensor_gas_mu0xb3{entity="sensor.gasmeter_raw"}[1h])
                    )
                  '';
                }
                {
                  # Local weather station (not Open-Meteo): same series the
                  # model was fitted on, so the line stays valid.
                  record = "gas:outdoor_temperature_celsius";
                  expr = ''
                    max(
                      homeassistant_sensor_temperature_celsius{entity="sensor.wettermessung_temperatur"}
                    )
                  '';
                }
                {
                  record = "gas:outdoor_temperature_24h_celsius";
                  expr = ''
                    avg_over_time(gas:outdoor_temperature_celsius[24h])
                  '';
                }
                {
                  # The `and` guard skips the value until the window is actually
                  # covered. Without it the first day after a restart publishes
                  # a 24 h delta extrapolated from a couple of hours (~12x too
                  # high), which then poisons the 7-day mean and fires
                  # GasConsumptionAboveNormal.
                  #
                  # The second `and` drops implausible differences: a real day
                  # is 3-15 m³, so a jump of 60 m³ or more is a glitched meter
                  # reading (2026-10-21: +1068 m³ for 45 min, which the 1 h
                  # median follows, and a single such sample then sits in the
                  # 7-day mean for a week and reports 56x normal). Dropping the
                  # sample keeps the day out of the mean instead of poisoning it.
                  record = "gas:consumption_24h_m3";
                  expr = ''
                    clamp_min(delta(gas:meter_m3[24h]), 0)
                    and on()
                    count_over_time(gas:meter_m3[24h]) > 250
                    and on()
                    delta(gas:meter_m3[24h]) < ${gasModel.maxDailyM3}
                  '';
                }
                {
                  # clamp_min makes warm days contribute no heating (the line
                  # is flat at the floor above the balance point). Both sides
                  # of the product carry no labels — day_of_year() is built
                  # from vector(time()) and the temperature went through max()
                  # — so they match one-to-one.
                  record = "gas:normal_24h_m3";
                  expr = ''
                    ${gasModel.notHeating}
                    + (
                        ${gasModel.slope}
                        - ${gasModel.slopeSwing} * cos(2 * pi() * (day_of_year() - ${gasModel.slopeMinDay}) / 365.25)
                      )
                      * clamp_min(${gasModel.balancePointC} - gas:outdoor_temperature_24h_celsius, 0)
                  '';
                }
                {
                  record = "gas:ratio_to_normal";
                  expr = ''
                    gas:consumption_24h_m3 / gas:normal_24h_m3
                  '';
                }
                {
                  record = "gas:excess_24h_m3";
                  expr = ''
                    gas:consumption_24h_m3 - gas:normal_24h_m3
                  '';
                }
                {
                  # Same idea for the week: a 7-day mean computed from two hours
                  # of samples is meaningless, so stay quiet until ~6 days of
                  # daily values exist.
                  record = "gas:consumption_7d_m3_per_day";
                  expr = ''
                    avg_over_time(gas:consumption_24h_m3[7d])
                    and on()
                    count_over_time(gas:consumption_24h_m3[7d]) > 1700
                  '';
                }
                {
                  record = "gas:normal_7d_m3_per_day";
                  expr = ''
                    avg_over_time(gas:normal_24h_m3[7d])
                  '';
                }
                {
                  record = "gas:ratio_to_normal_7d";
                  expr = ''
                    gas:consumption_7d_m3_per_day / gas:normal_7d_m3_per_day
                  '';
                }
                {
                  # Heating-only view: subtract the non-heating floor so a
                  # week of extra hot water does not read as extra heating.
                  record = "gas:heating_7d_m3_per_day";
                  expr = ''
                    clamp_min(gas:consumption_7d_m3_per_day - ${gasModel.notHeating}, 0)
                  '';
                }
                {
                  record = "gas:heating_normal_7d_m3_per_day";
                  expr = ''
                    clamp_min(gas:normal_7d_m3_per_day - ${gasModel.notHeating}, 0)
                  '';
                }
                {
                  record = "gas:heating_ratio_to_normal_7d";
                  expr = ''
                    gas:heating_7d_m3_per_day / gas:heating_normal_7d_m3_per_day
                  '';
                }
                {
                  # Gas is billed in kWh (Hu = 10.4 kWh/m³ for Erdgas H), and
                  # that is the unit the utility meter / bills use.
                  record = "gas:consumption_7d_kwh_per_day";
                  expr = ''
                    gas:consumption_7d_m3_per_day * 10.4
                  '';
                }
                {
                  # Only fires when there is a real heating load to compare
                  # against, so it stays quiet in summer and on mild weeks.
                  alert = "GasConsumptionAboveNormal";
                  expr = ''
                    gas:heating_ratio_to_normal_7d > 1.3
                    and
                    gas:heating_normal_7d_m3_per_day > ${gasModel.minHeatingNormal}
                  '';
                  for = "6h";
                  labels.severity = "warning";
                  annotations = {
                    summary = "Gas heating is {{ $value | humanizePercentage }} of the weather-normalised expectation";
                    description = ''
                      The 7-day mean heating gas use (consumption minus the 0.86 m³/day
                      hot-water floor) is above the normal curve
                      0.86 + (0.475 − 0.112 · cos(2π · (day − 169) / 365.25)) · max(16 − T, 0)
                      m³/day for the current outdoor temperature and time of year. Check
                      the thermostat setpoint, open windows, and the boiler. The curve
                      was fitted on 565 days (Mar 2025 – Dec 2026).
                    '';
                  };
                }
                {
                  # Both inputs have dropped out for days at a time before
                  # (multi-day meter outages, a weather station that stops
                  # reporting). Without this the gas series above silently
                  # freeze at their last value and the ratio just goes quiet.
                  alert = "GasInputStale";
                  expr = ''
                    time() - max by (entity) (
                      homeassistant_last_updated_time_seconds{entity=~"sensor.gasmeter_raw|sensor.wettermessung_temperatur"}
                    ) > 3 * 3600
                  '';
                  for = "1h";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.entity }} has not reported for {{ $value | humanizeDuration }}";
                }
              ];
            }
          ];
        })
      ] ++ lib.optional sslEnabled (pkgs.writeText "monitoring-ssl.rules.json" (builtins.toJSON {
        groups = [
          {
            name = "ssl";
            rules = [
              {
                alert = "SslCertificateExpirySoon";
                expr = ''
                  probe_ssl_earliest_cert_expiry{job="blackbox-https"} - time() < 21 * 86400
                '';
                for = "1h";
                labels.severity = "warning";
                annotations.summary = "TLS certificate for {{ $labels.instance }} expires in {{ $value | humanizeDuration }}";
              }
              {
                alert = "SslCertificateExpirySoon";
                expr = ''
                  probe_ssl_earliest_cert_expiry{job="blackbox-https"} - time() < 7 * 86400
                '';
                for = "10m";
                labels.severity = "critical";
                annotations.summary = "TLS certificate for {{ $labels.instance }} expires in {{ $value | humanizeDuration }}";
              }
              {
                # A probe that fails before the TLS handshake (DNS, connect,
                # handshake error) does not emit probe_ssl_earliest_cert_expiry
                # for that target, so the expiry rules above would simply go
                # quiet for it instead of firing. `up == 1` says the scrape of
                # the exporter itself worked, so the missing ssl metric is the
                # probe's fault; HostDown covers the exporter being down.
                alert = "SslCertificateProbeFailed";
                expr = ''
                  up{job="blackbox-https"} == 1
                  unless on(instance)
                  probe_ssl_earliest_cert_expiry{job="blackbox-https"}
                '';
                for = "10m";
                labels.severity = "warning";
                annotations.summary = "TLS certificate probe for {{ $labels.instance }} returns no certificate data";
              }
              {
                # Blind-spot guard like SystemdExporterNoUnitState /
                # ZfsExporterNoPoolMetrics: if the job disappears altogether
                # (blackbox disabled, scrape config dropped, metric family
                # renamed) there is no `up` series to trigger HostDown and no
                # per-target series for the rule above, so the expiry alerts
                # would be silent. Check the whole family for absence.
                alert = "SslCertificateNoMetrics";
                expr = ''absent(probe_ssl_earliest_cert_expiry{job="blackbox-https"})'';
                for = "15m";
                labels.severity = "critical";
                annotations.summary = "blackbox TLS probes report no certificate expiry metrics; certificate expiry alerting is blind";
              }
            ];
          }
        ];
      }));

      scrapeConfigs = [
        {
          # Scrape Prometheus itself so TSDB health is visible: retention and
          # compaction (`prometheus_tsdb_*`), head series cardinality and scrape
          # duration. Without this job those metrics do not exist anywhere.
          job_name = "prometheus";
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString config.services.prometheus.port}" ];
            }
          ];
        }
        {
          job_name = "node";
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.node.port}" ];
            }
          ];
        }
        {
          job_name = "systemd";
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.systemd.port}" ];
            }
          ];
        }
        {
          job_name = "homeassistant";
          scheme = "https";
          metrics_path = "/api/prometheus";
          bearer_token_file = config.sops.secrets.homeassistant-access-token.path;
          static_configs = [
            {
              targets = [ "homeassistant.${config.common.internalDomain}:443" ];
            }
          ];
        }
        {
          job_name = "offsite_server_power";
          static_configs = [
            {
              targets = [ "192.168.178.7" ];
            }
          ];
        }
        {
          job_name = "cadvisor";
          params = {
            max_age = [ "1s" ];
          };
          static_configs = [
            { targets = [ "127.0.0.1:${toString config.services.cadvisor.port}" ]; }
          ];
        }
      ]
      ++ lib.optional (cfg.alertEmail != null) {
        # Scrape Alertmanager so its own health is visible (delivery failures,
        # config reload) and `HostDown` covers it like any other target.
        job_name = "alertmanager";
        static_configs = [
          {
            targets = [
              "127.0.0.1:${toString config.services.prometheus.alertmanager.port}"
            ];
          }
        ];
      }
      ++ map (disk: {
        job_name = "script-${disk.name}";
        metrics_path = "/probe";
        params = {
          script = [ disk.name ];
        };
        static_configs = [
          {
            targets = [
              "127.0.0.1:${toString config.services.prometheus.exporters.script.port}"
            ];
          }
        ];
      }) config.monitoring.disks
      ++ lib.optionals config.services.prometheus.exporters.zfs.enable [
        {
          job_name = "zfs";
          # Before the snapshot collector was reduced to `creation` (see the
          # exporter above) this job alone produced ~74% of all scraped samples
          # (86k of 117k per scrape) and took ~10 s; it is also the only job on
          # a 2m interval. The datasets/snapshots it describes only change on
          # the order of hours: snapshots are created once a night and used
          # bytes barely move. 2m instead of 60s halves that with no loss of
          # alerting resolution. Do not go to 5m: the default
          # `query.lookback-delta` is 5m, so instant queries/panels would start
          # showing gaps.
          scrape_interval = "2m";
          scrape_timeout = "30s";
          static_configs = [
            { targets = [ "localhost:${toString config.services.prometheus.exporters.zfs.port}" ]; }
          ];
        }
      ]
      ++ lib.optionals config.services.prometheus.exporters.smartctl.enable [
        {
          job_name = "smartctl";
          static_configs = [
            { targets = [ "localhost:${toString config.services.prometheus.exporters.smartctl.port}" ]; }
          ];
        }
      ]
      ++ lib.optional (config.monitoring.scrapeOffsiteBackup != null) {
        # Scrape offsite-backup's zfs exporter (snapshot collector) so its
        # snapshot timestamps are available for backup-freshness rules. Only
        # enabled on elserver via `monitoring.scrapeOffsiteBackup` to avoid
        # offsite-backup scraping itself.
        #
        # offsite-backup is powered off ~23h/day and only briefly up during the
        # backup window. Instead of scraping frequently, `offsite-backup.service`
        # (on elserver) sleeps for 5 minutes after the replication finishes so
        # the host stays up long enough for a few scrapes at the default 60s
        # interval before it powers off. Failed scrapes while it's off are
        # harmless (up=0); the freshness rules use last_over_time(...[48h]) to
        # retain the last good sample for 48h.
        #
        # Keep the default 60s interval here (unlike the local `zfs` job): the
        # host is only up for ~5 minutes per night, so a coarser interval would
        # leave just one or two scrapes in that window. Fly-by scrapes of a
        # powered-off host cost nothing in storage.
        job_name = "offsite-backup-zfs";
        static_configs = [
          {
            targets = [
              "${config.monitoring.scrapeOffsiteBackup}:${toString config.services.prometheus.exporters.zfs.port}"
            ];
          }
        ];
      }
      ++ lib.optional sslEnabled {
        # Blackbox TLS probe for each configured hostname. The usual blackbox
        # relabel pattern: the target URL is handed to the exporter as
        # __param_target, the instance label is the bare hostname, and
        # __address__ points at the local exporter.
        job_name = "blackbox-https";
        metrics_path = "/probe";
        params.module = [ "https_cert" ];
        # 2m like the zfs job: expiry moves on the order of days, and a 5m
        # interval equals the default query lookback, which makes instant
        # queries and the rules flicker between scrapes. scrape_timeout stays
        # above the exporter's 5s probe timeout.
        scrape_interval = "2m";
        scrape_timeout = "10s";
        static_configs = [
          { targets = map (host: "https://${host}") cfg.tlsExpiryTargets; }
        ];
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            target_label = "__param_target";
          }
          {
            source_labels = [ "__address__" ];
            regex = "https://(.*)";
            target_label = "instance";
            replacement = "$1";
          }
          {
            target_label = "__address__";
            replacement = "127.0.0.1:${toString config.services.prometheus.exporters.blackbox.port}";
          }
        ];
      };
    };

    # ------------------------------------------------------------------
    # Alertmanager: mail every firing/resolved alert to
    # `monitoring.alertEmail`.
    #
    # Mail goes out through the same upstream SMTP account that msmtp already
    # uses for every other notification in this repo (modules/homelab.nix),
    # not through the local mailserver: the local one only knows the mailbox
    # because a nightly imapsync copies it from goserver.host, so sending
    # straight to the upstream host keeps alerts in the mailbox the user
    # actually reads. Enable it on elserver only (`monitoring.alertEmail`),
    # which also avoids duplicate mails from offsite-backup's Prometheus.
    # ------------------------------------------------------------------
    # Backfill of the `gas` recording rules, so the Grafana dashboard has
    # history from before the rules existed. Prometheus cannot backfill
    # recording rules itself, and promtool cannot chain rules that read another
    # recorded series, hence scripts/gas-backfill.py, which recomputes the same
    # 14 series locally (see its header).
    #
    # Two units, both manual and both stopped short of `now` so they never
    # overlap the live rules:
    #
    #   prometheus-backfill-gas         write the gas:* history for [START, END)
    #   prometheus-backfill-gas-reset   delete the gas:* history through the
    #                                   admin API first, then do the same
    #
    # Use the plain one to extend the history. Use the reset one only when the
    # existing gas:* samples are wrong: a rule change that alters how the meter
    # series is derived, or a glitched reading that got recorded. Re-running the
    # plain unit over existing samples is refused on purpose — Prometheus does
    # not de-duplicate overlapping blocks, so a second backfill interleaves with
    # the first instead of replacing it, and every query over the range then
    # mixes both (an instant query and a `*_over_time()` can disagree). The
    # reset unit runs the delete_series admin API (hence
    # `--web.enable-admin-api`, localhost + the internal vhost, no worse than
    # the UI that is already reachable there).
    #
    #   sudo systemctl start prometheus-backfill-gas
    #   sudo systemctl start prometheus-backfill-gas-reset
    #   journalctl -u prometheus-backfill-gas[-reset] -f
    #
    # History from before Prometheus scraped the meter (2026-09-20) comes from
    # a Home Assistant export dropped on the host — no nix edit needed:
    #
    #   install -D gas-export.csv /var/lib/prometheus2/gas-backfill/export.csv
    #   sudo systemctl start prometheus-backfill-gas-reset
    #
    # The unit converts it (scripts/ha-export-to-openmetrics.py), takes the
    # temperature for that era from the Open-Meteo archive for Hamburg, joins
    # the two eras into one continuous series (the export is shifted onto
    # Prometheus' first reading, and a gap of more than 100 m3 is reported as a
    # suspect export), and then runs the same verified filter over the whole
    # range. HA_START defaults to 2024-04-01; override it in the unit's
    # environment if the export starts earlier.
    #
    # Note the deliberate absence of Requires/PartOf: the script stops
    # prometheus.service itself, and a dependency would make systemd tear this
    # unit down in the middle of the copy.
    systemd.services.prometheus-backfill-gas = lib.mkIf config.services.prometheus.enable {
      description = "Backfill the gas:* Prometheus recording rules from the Home Assistant series";
      after = [ "prometheus.service" ];
      path = [
        pkgs.bash
        pkgs.coreutils
        pkgs.curl
        pkgs.findutils
        pkgs.systemd
        pkgs.prometheus.cli
        pkgs.python3
      ];
      environment = {
        PROM_URL = "http://127.0.0.1:${toString config.services.prometheus.port}";
        DATA_DIR = "/var/lib/${config.services.prometheus.stateDir}/data";
      };
      serviceConfig = {
        Type = "oneshot";
        # Not RemainAfterExit: a one-shot that is meant to be re-run after a
        # rule change has to be startable again, and with RemainAfterExit=true
        # `systemctl start` silently does nothing on the second run.
        RemainAfterExit = false;
        # 80 days at 5-minute resolution against localhost: minutes, not seconds.
        TimeoutStartSec = "1h";
        ExecStart = "${gasBackfill}/backfill-gas-rules.sh";
      };
    };

    # Same script, but it deletes the gas:* history (to *now*, so the 24 h/7 d
    # samples that the live rules derived from the bad data go as well) before
    # importing the rebuilt blocks. This is the repair path after a bad reading
    # was recorded or a rule changed; see the comment above the other unit.
    systemd.services.prometheus-backfill-gas-reset = lib.mkIf config.services.prometheus.enable {
      description = "Delete and rebuild the gas:* Prometheus history from the Home Assistant series";
      after = [ "prometheus.service" ];
      path = [
        pkgs.bash
        pkgs.coreutils
        pkgs.curl
        pkgs.findutils
        pkgs.systemd
        pkgs.prometheus.cli
        pkgs.python3
      ];
      environment = {
        PROM_URL = "http://127.0.0.1:${toString config.services.prometheus.port}";
        DATA_DIR = "/var/lib/${config.services.prometheus.stateDir}/data";
        DELETE_EXISTING = "1";
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = false;
        TimeoutStartSec = "1h";
        ExecStart = "${gasBackfill}/backfill-gas-rules.sh";
      };
    };

    services.prometheus.alertmanager =
      lib.mkIf (cfg.alertEmail != null)
        (
          let
            smtp = config.programs.msmtp.accounts.default;
          in
          {
            enable = true;
            listenAddress = "127.0.0.1";
            port = 9093;
            webExternalUrl = "https://alertmanager.${config.common.internalDomain}";

            configuration = {
              route = {
                receiver = "email";
                # One mail per alert per instance: grouping harder would bury a
                # single downed host inside unrelated alerts.
                group_by = [
                  "alertname"
                  "instance"
                ];
                group_wait = "30s";
                group_interval = "5m";
                # A still-firing alert re-mails twice a day, which is enough to
                # notice a problem that nobody fixed overnight.
                repeat_interval = "12h";
              };

              inhibit_rules = [
                {
                  # The 95% critical silences the 85% warning for the same
                  # alert (same `alertname`, e.g. ZfsPoolCapacityHigh) on the
                  # same target. `pool`/`mountpoint` are in `equal` so a
                  # critical for one pool does not mute the warning for a
                  # different pool on that host.
                  source_matchers = [ ''severity="critical"'' ];
                  target_matchers = [ ''severity="warning"'' ];
                  equal = [
                    "alertname"
                    "instance"
                    "pool"
                    "mountpoint"
                  ];
                }
              ];

              receivers = [
                {
                  name = "email";
                  email_configs = [
                    {
                      to = cfg.alertEmail;
                      from = smtp.from;
                      # Reuse the msmtp account so there is a single set of SMTP
                      # credentials to maintain. msmtp uses port 465 with
                      # implicit TLS (tls_starttls=off); Alertmanager applies
                      # implicit TLS automatically for port 465.
                      smarthost = "${smtp.host}:${toString config.programs.msmtp.defaults.port}";
                      auth_username = smtp.user;
                      # Alertmanager runs as a DynamicUser, so it cannot read
                      # the root-owned sops secret itself. The unit is handed
                      # the secret as a systemd credential (see below) and
                      # reads it from there.
                      auth_password_file = "/run/credentials/${config.systemd.services.alertmanager.name}/smtp-password";
                      # Fail loudly if the server offers no TLS instead of
                      # silently sending credentials in the clear.
                      require_tls = true;
                      # Mail the all-clear as well, otherwise a fixed problem
                      # looks identical to a problem nobody ever noticed.
                      send_resolved = true;
                    }
                  ];
                }
              ];
            };
          }
        );

    systemd.services.alertmanager = lib.mkIf (cfg.alertEmail != null) {
      # The credential is copied by systemd (as root) when the unit starts, so
      # the secret's own owner/group/permissions do not matter. sops-nix
      # installs /run/secrets/* from its activation script, so the file is
      # already there whenever this unit starts.
      serviceConfig.LoadCredential = "smtp-password:${
        config.sops.secrets.sendgrid-password.path
      }";
    };

    services.nginx.virtualHosts."alertmanager.${config.common.internalDomain}" =
      lib.mkIf (cfg.alertEmail != null)
        (
          utils.mkVirtualHost {
            port = config.services.prometheus.alertmanager.port;
            internal = true;
          }
        );

    services.nginx.virtualHosts."prometheus.${config.common.internalDomain}" = utils.mkVirtualHost {
      port = config.services.prometheus.port;
      internal = true;
    };

    services.nginx.virtualHosts."grafana.${config.common.internalDomain}" = utils.mkVirtualHost {
      port = config.services.grafana.settings.server.port;
      internal = true;
      settings = {
        proxyWebsockets = true;
      };
    };
  };
}

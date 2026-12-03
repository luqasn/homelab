{
  config,
  lib,
  pkgs,
  ...
}:
let
  utils = import ../lib {
    inherit config;
    inherit lib;
  };
  getPowerStatus =
    deviceId:
    pkgs.writeShellScript "get-power-status.sh" ''
      ${pkgs.smartmontools}/bin/smartctl -i -d ata -n standby /dev/disk/by-id/${deviceId}
    '';

  # With `--collector.dataset-snapshot` + `--properties.dataset-snapshot=...`
  # (see the zfs exporter below) pdf/zfs_exporter emits the snapshot copy of
  # *every* listed property. The four byte families therefore exist once per
  # snapshot, which made them ~17k series each (~68k total, ~57% of the whole
  # TSDB) while nothing ever queries the snapshot variants:
  #   - `zfs:dataset_used_bytes` filters `type="filesystem"`
  #   - the offsite freshness/lag rules only use `zfs_dataset_creation_timestamp`
  # Drop the snapshot byte families at ingest and keep everything else, so
  # per-snapshot sizes are still available for `type="filesystem"` and the
  # creation timestamps stay intact.
  dropSnapshotSizeMetrics = {
    source_labels = [
      "__name__"
      "type"
    ];
    regex = "zfs_dataset_(logical_used|referenced|used|written)_bytes;snapshot";
    action = "drop";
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

      extraFlags = [ "--enable-feature=promql-binop-fill-modifiers" ];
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
        (lib.optionalAttrs (config.boot.supportedFilesystems.zfs or false) {
          zfs = {
            enable = true;
            listenAddress = "localhost";
            # The `dataset-snapshot` collector is disabled by default in
            # pdf/zfs_exporter (it can be expensive on systems with many
            # snapshots). Enable it and add `creation` to its property set so
            # per-snapshot creation timestamps are exposed natively as
            #   zfs_dataset_creation_timestamp{name="...",pool="...",type="snapshot"}
            # which drives the offsite-backup freshness/lag rules in
            # modules/offsite-backup.nix. `creation` is not in the default
            # snapshot props (logicalused,referenced,used,written), so it must
            # be appended explicitly or the creation metric won't exist for
            # snapshots at all.
            extraFlags = [
              "--collector.dataset-snapshot"
              "--properties.dataset-snapshot=logicalused,referenced,used,written,creation"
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

      rules = [
        (builtins.toJSON {
          groups = [
            {
              name = "rules";
              rules = [
                {
                  alert = "systemd unit failed";
                  expr = ''
                    node_systemd_unit_state{state="failed"} > 0
                  '';
                  for = "5m";
                  annotations = {
                    summary = "Unit {{ $labels.name }} failed";
                  };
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
              ];
            }
          ];
        })
      ];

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
          # This job alone produced ~74% of all scraped samples (86k of 117k per
          # scrape) and the datasets/snapshots it describes only change on the
          # order of hours: snapshots are created once a night and used bytes
          # barely move. 2m instead of 60s halves that with no loss of alerting
          # resolution. Do not go to 5m: the default `query.lookback-delta` is
          # 5m, so instant queries/panels would start showing gaps.
          scrape_interval = "2m";
          scrape_timeout = "30s";
          metric_relabel_configs = [ dropSnapshotSizeMetrics ];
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
        # powered-off host cost nothing in storage. The snapshot byte families
        # are dropped for the same reason as in the local job.
        job_name = "offsite-backup-zfs";
        metric_relabel_configs = [ dropSnapshotSizeMetrics ];
        static_configs = [
          {
            targets = [
              "${config.monitoring.scrapeOffsiteBackup}:${toString config.services.prometheus.exporters.zfs.port}"
            ];
          }
        ];
      };
    };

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

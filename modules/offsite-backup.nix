{
  config,
  lib,
  pkgs,
  ...
}:
let
  offsiteBackupHost = "192.168.178.4";
  offsiteBackupHostIpmi = "192.168.178.5";
  smartSwitchHost = "192.168.178.7";

  # Metric/label names verified against pdf/zfs_exporter v2.3.11 (the
  # prometheus-zfs-exporter package): snapshot creation time is exposed as
  #   zfs_dataset_creation_timestamp{name="<pool/dataset>@<snap>",pool="...",type="snapshot"}
  # when the `dataset-snapshot` collector is enabled and `creation` is added
  # to its property set (done in monitoring.nix). zfs-autobackup's `offsite`
  # plan names snapshots `offsite-...`, so `name=~"@offsite-.*"` selects them.
  # zfs exporter port (offsite-backup listens on 0.0.0.0, same default port):
  #   curl -s <offsiteBackupHost>:9134/metrics | grep -iE 'zfs_dataset_creation_timestamp'

  # Datasets that must always have an offsite backup. `OffsiteBackupStale` can
  # only fire while a backup series exists, so a dataset that has no replicated
  # snapshot at all would go unnoticed; `OffsiteBackupMissing` uses one
  # `absent()` per dataset below to catch exactly that. Keep in sync with the
  # important datasets covered by the prefix filter on OffsiteBackupStale.
  requiredBackupDatasets = [
    "ssd/data/postgres"
    "ssd/data/vaultwarden"
    "ssd/data/nextcloud/config"
    "small/data/nextcloud/files"
    "ssd/data/mail"
    "ssd/data/forgejo"
    "small/data/immich"
    "ssd/data/karakeep"
    "ssd/data/dawarich"
    "ssd/data/actual"
    "ssd/data/homeassistant"
    "ssd/data/freshrss"
    "ssd/data/odysseus"
    "ssd/data/seerr"
    "zroot/local/lib"
  ];
  missingBackupExpr = lib.concatMapStringsSep " or\n" (
    dataset: ''absent(offsite_backup_source_last_snapshot_timestamp_seconds{dataset="${dataset}"})''
  ) requiredBackupDatasets;
in
{
  # This module is imported by elserver only. Tell monitoring.nix (imported by
  # both elserver and offsite-backup) to scrape offsite-backup's zfs exporter
  # from elserver's Prometheus, so the scrape config lives next to the others
  # and is not duplicated on offsite-backup itself.
  monitoring.scrapeOffsiteBackup = offsiteBackupHost;

  sops.templates."offsite-backup-on" = {
    mode = "700";
    content = ''
      #!/usr/bin/env bash
      set -euo pipefail
      echo "Turning on power outlet"
      curl "http://${smartSwitchHost}/cm?cmnd=Power%20ON"

      echo "Turning on power via IPMI"
      while ! ipmitool -H ${offsiteBackupHostIpmi} -U ${config.sops.placeholder.ipmi-username} -P ${config.sops.placeholder.ipmi-password} power on 2>&1; do
        echo "IPMI command failed, retrying"
        sleep 5
      done
      echo

      echo "Waiting for host..."
      while [ -z "$(socat -T2 stdout tcp:${offsiteBackupHost}:22,connect-timeout=2,readbytes=1 2>/dev/null)" ]; do
        echo "still waiting..."
        sleep 5
      done
      echo "up!"
    '';
  };

  sops.templates."offsite-backup-off" = {
    mode = "700";
    content = ''
      #!/usr/bin/env bash
      set -euo pipefail
      # Don't power off while Coder workspaces are running on offsite-backup.
      # This makes turn-off safe to call from both the nightly backup target
      # and the Coder autostop timer (modules/coder/power.nix): if a workspace
      # is up, skip — the autostop timer will shut the host down once all
      # workspaces go idle. A failed SSH (host already down / unreachable)
      # falls through to the IPMI/switch commands below, which are idempotent.
      active_vms=$(ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        root@${offsiteBackupHost} \
        "systemctl list-units --type=service --state=active 'microvm@*' --no-legend --no-pager 2>/dev/null | grep -c . || true" 2>/dev/null || echo 0)
      if [ "$active_vms" -gt 0 ]; then
        echo "Coder workspaces active on offsite-backup; skipping power-off."
        exit 0
      fi
      ipmitool -H ${offsiteBackupHostIpmi} -U ${config.sops.placeholder.ipmi-username} -P ${config.sops.placeholder.ipmi-password} power soft
      echo "Waiting for shutdown..."
      while true; do
        echo "still waiting"
        output=$(ipmitool -H ${offsiteBackupHostIpmi} -U ${config.sops.placeholder.ipmi-username} -P ${config.sops.placeholder.ipmi-password} power status)
        if [[ "$output" == *"Power is off"* ]]; then # Check if the output contains "Power is off"
          echo "Power is off. Exiting loop."
          break
        fi
        sleep 5
      done
      curl "http://${smartSwitchHost}/cm?cmnd=Power%20OFF"
    '';
  };

  systemd.targets.offsite-backup = {
    description = "Backup Job Target";
    bindsTo = [
      "turn-on.service"
      "offsite-backup.service"
      "turn-off.service"
    ];
  };

  systemd.services.turn-on = {
    path = with pkgs; [
      curl
      ipmitool
      bash
      socat
    ];
    description = "Turn on offsite-backup socket and server";
    partOf = [ "offsite-backup.target" ];
    before = [ "offsite-backup.service" ];
    wants = [
      "sops-nix.service"
    ];
    after = [
      "sops-nix.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutSec = 300;
      ExecStart = "${pkgs.bash}/bin/bash ${config.sops.templates."offsite-backup-on".path}";
    };
    restartIfChanged = false;
  };

  systemd.services.offsite-backup = {
    description = "Run backup script";
    partOf = [ "offsite-backup.target" ];
    after = [ "turn-on.service" ];
    requires = [ "turn-on.service" ];
    before = [ "turn-off.service" ];
    path = with pkgs; [
      hostname
      zfs
      zfs-autobackup
      openssh
      curl
    ];
    script = ''
      # This nightly run is the only place allowed to thin: it applies the
      # retention schedule to source and target in the same pass and never drops
      # the snapshot both sides have in common. The deploy workflow's
      # snapshot-only run passes --no-thinning for that reason — if it thinned,
      # the source would discard the snapshot the target is still based on and
      # the dataset would stop replicating with "incompatible snapshots on
      # target" (see .forgejo/workflows/deploy-machines.yml).
      zfs-autobackup -v --clear-mountpoint --destroy-missing 14d --no-holds --set-properties readonly=on --ssh-target ${offsiteBackupHost} offsite backup/proxmox

      curl -m 5 --retry 3 https://ping.checklyhq.com/149e341d-fd4e-4e22-a3eb-aa816c8f7444
      # Keep offsite-backup up for 5 minutes after the replication finishes so
      # elserver's Prometheus can scrape its zfs exporter at the default 60s
      # interval before the host powers off (turn-off.service runs only after
      # this service completes, since it's ordered `before turn-off.service`).
      # The scrape carries the freshly-replicated snapshot timestamps, which
      # the freshness rules retain via last_over_time(...[48h]) while it's off.
      echo "backup done; sleeping 5m so Prometheus can scrape offsite-backup's zfs exporter"
      sleep 300
    '';
    serviceConfig = {
      Type = "oneshot";
    };
    restartIfChanged = false;

  };

  systemd.services.turn-off = {
    path = with pkgs; [
      curl
      ipmitool
      bash
      openssh
      gnugrep
    ];
    description = "Turn off backup socket";
    partOf = [ "offsite-backup.target" ];
    wants = [
      "sops-nix.service"
    ];
    after = [
      "offsite-backup.service"
      "sops-nix.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutSec = 300;
      # Run the rendered script through bash, never `ExecStart = <path>`
      # directly: sops-nix mounts the secrets filesystem (`/run/secrets.d`,
      # reachable as `/run/secrets`) with MS_NOEXEC, so executing a template in
      # place always fails with
      #   Failed at step EXEC spawning /run/secrets/rendered/offsite-backup-off:
      #   Permission denied
      # regardless of the template's `mode`. bash only needs read access, which
      # is why turn-on above is wrapped the same way (commit a06911f).
      ExecStart = "${pkgs.bash}/bin/bash ${config.sops.templates."offsite-backup-off".path}";
    };
    restartIfChanged = false;
  };

  # ------------------------------------------------------------------
  # Prometheus monitoring: how up-to-date are the offsite backups?
  #
  # No capture script: offsite-backup's zfs exporter (snapshot collector
  # enabled in monitoring.nix, listenAddress widened in its machine config)
  # is scraped directly by elserver's Prometheus. Both elserver and
  # offsite-backup expose per-snapshot creation timestamps natively, so
  # source/target freshness and lag are pure PromQL over the two scrape
  # jobs. Aggregate (no per-dataset labels) per request.
  #
  # offsite-backup is powered off ~23h/day, so its scrape is down most of the
  # time -- that's expected. `last_over_time(...[48h])` retains the last
  # scraped freshness value for 48h so age/stale alerts keep working while
  # it's off, and a separate alert covers "not scraped successfully in 48h".
  #
  # The scrape config itself lives in monitoring.nix (gated by
  # `monitoring.scrapeOffsiteBackup`, set above) so it sits with the others
  # and is not duplicated on offsite-backup.
  # ------------------------------------------------------------------

  # `ruleFiles` rather than `rules`: the latter concatenates every entry into
  # one file and Prometheus only reads the first YAML document of a rule file,
  # so this group would shadow (or be shadowed by) the groups from
  # modules/monitoring.nix. One document per file avoids that entirely.
  services.prometheus.ruleFiles = [
    (pkgs.writeText "offsite-backup.rules.json" (builtins.toJSON {
      groups = [
        {
          name = "offsite-backup";
          rules = [
            # Newest offsite-... snapshot per dataset on offsite-backup. The
            # real metric from pdf/zfs_exporter is `zfs_dataset_creation_timestamp`
            # with labels name/pool/type; snapshot `name` looks like
            # `pool/dataset@offsite-...`, so the dataset is the part before `@`.
            # zfs-autobackup replicates elserver's source datasets under
            # `backup/proxmox/`, so a replicated snapshot's `name` is
            # `backup/proxmox/<source>@offsite-...`. The `name=~` selector keeps
            # only replicated snapshots (the host's own system datasets and
            # non-offsite snapshots are ignored), then two `label_replace`s
            # capture `<source>` (stripping both the replication prefix and the
            # `@offsite-...` suffix) into a new `dataset` label, so it matches
            # elserver's source path (e.g. `ssd/data/postgres`) and the lag join
            # lines up per dataset. `max by (dataset)` then keeps the newest
            # creation per dataset. `last_over_time` keeps the last good value
            # for 48h while the host is powered off, so the age alert keeps
            # counting up instead of going stale.
            {
              record = "offsite_backup_last_snapshot_timestamp_seconds";
              expr = ''
                max by (dataset) (
                  label_replace(
                    label_replace(
                      last_over_time(zfs_dataset_creation_timestamp{job="offsite-backup-zfs",type="snapshot",name=~"backup/proxmox/.*@offsite-.*"}[48h]),
                      "dataset", "$1", "name", "([^@]*)@.*"
                    ),
                    "dataset", "$1", "dataset", "backup/proxmox/(.*)"
                  )
                )
              '';
            }
            {
              record = "offsite_backup_last_snapshot_age_seconds";
              expr = "time() - offsite_backup_last_snapshot_timestamp_seconds";
            }
            # Newest offsite-... snapshot per dataset on elserver (native local
            # `zfs` job). Same dataset-label extraction as above. Used as the
            # source-side reference for per-dataset lag.
            {
              record = "offsite_backup_source_last_snapshot_timestamp_seconds";
              expr = ''
                max by (dataset) (
                  label_replace(
                    zfs_dataset_creation_timestamp{job="zfs",type="snapshot"},
                    "dataset", "$1", "name", "([^@]*)@.*"
                  )
                )
              '';
            }
            # Age of the newest local snapshot per dataset. The timestamp rule
            # above is an absolute Unix time, so staleness must subtract it from
            # the current time (compare this against 48 * 3600, not the raw
            # timestamp).
            {
              record = "offsite_backup_source_last_snapshot_age_seconds";
              expr = "time() - offsite_backup_source_last_snapshot_timestamp_seconds";
            }
            # Per-dataset replication lag = newest elserver offsite snapshot
            # minus newest offsite-backup offsite snapshot, joined on the
            # `dataset` label. Both recording rules expose the elserver *source*
            # path as `dataset` (the target-side rule strips the `backup/proxmox/`
            # replication prefix), so the join matches per dataset.
            {
              record = "offsite_backup_lag_seconds";
              expr = "offsite_backup_source_last_snapshot_timestamp_seconds - fill_right(0) offsite_backup_last_snapshot_timestamp_seconds";
            }

            # offsite-backup hasn't been scraped successfully in 48h (i.e. the
            # backup window hasn't run / host can't be reached). `up` is 1 for
            # every successful scrape and 0 for every failed one, and the box is
            # powered off for part of the day on purpose, so a 0 sample inside
            # the window is normal — what is not normal is *nothing but* 0
            # samples. `min_over_time(...) == 0` fired on the single failed
            # scrape of every nightly boot and never resolved (it was firing
            # continuously from 2026-10-22 until this change).
            #
            # `absent` covers the other way to go blind: a target or scrape
            # config removed from Prometheus leaves `up` with no samples at all,
            # so there is no max to take and the alert would stay quiet.
            {
              alert = "OffsiteBackupUnreachable";
              expr = ''
                max_over_time(up{job="offsite-backup-zfs"}[48h]) == 0
                or
                absent(up{job="offsite-backup-zfs"})
              '';
              for = "10m";
              labels.severity = "warning";
              annotations.summary = "offsite-backup has not been scraped successfully in 48h";
            }
            {
              alert = "OffsiteBackupLagging";
              # Only alert for datasets that are actually replicated offsite:
              # everything under the ssd/data and small/data pools, plus the
              # /var/lib dataset (zroot/local/lib). The recording rule above
              # exposes the source path as `dataset`, so these prefixes match
              # directly. Anything else (monitoring, caches, media, ...) is
              # intentionally ignored.
              expr = "offsite_backup_lag_seconds{dataset=~\"ssd/data/.*|small/data/.*|zroot/local/lib.*\"} > 48 * 3600";
              for = "10m";
              labels.severity = "warning";
              annotations.summary = "Offsite backup of dataset {{ $labels.dataset }} is lagging behind elserver by >48h";
            }
            # One `absent()` per required dataset: fires when a dataset has no
            # replicated snapshot at all (which OffsiteBackupStale can't see).
            {
              alert = "OffsiteBackupMissing";
              expr = missingBackupExpr;
              for = "10m";
              labels.severity = "warning";
              annotations.summary = "No offsite backup exists for dataset {{ $labels.dataset }}";
            }
            {
              alert = "SnapshotsStale";
              expr = "offsite_backup_source_last_snapshot_age_seconds{dataset=~\"ssd/data/.*|small/data/.*|zroot/local/lib.*\"} > 48 * 3600";
              for = "10m";
              labels.severity = "warning";
              annotations.summary = "Local snapshot of dataset {{ $labels.dataset }} is older than >48h";
            }
          ];
        }
      ];
    }))
  ];

  systemd.timers.offsite-backup = {
    description = "Run the full offsite-backup sequence";
    wantedBy = [ "timers.target" ];
    wants = [ "offsite-backup.target" ];
    timerConfig = {
      OnCalendar = "daily";
      #          OnCalendar = "hourly";
      Persistent = true;
      Unit = "offsite-backup.target";
    };
    #      unitConfig = {
    #        Unit = "backup.target";
    #      };
  };
}

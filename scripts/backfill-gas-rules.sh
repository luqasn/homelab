#!/usr/bin/env bash
# Backfill the gas:* recording rules so the Grafana "Gas vs. weather" dashboard
# has history from before the rules existed.
#
# Two things make the obvious approach unusable:
#
#  * `promtool tsdb create-blocks-from rules` evaluates each rule through the
#    Prometheus API and does not see the blocks it just wrote, so every rule
#    that reads another recorded series (gas:consumption_24h_m3, the normals,
#    everything 7d) comes back empty. Verified: only gas:meter_m3 and
#    gas:outdoor_temperature_celsius survived.
#  * Prometheus only looks back 5 minutes from each evaluation timestamp, so
#    hourly samples are invisible to a Grafana panel that steps every 30
#    minutes. Verified: 1 visible point out of 1440.
#
# gas-backfill.py therefore fetches the two raw Home Assistant series once and
# computes the same 14 series locally on the same 5-minute grid the live rules
# run on; this script imports them as TSDB blocks.
#
# Usage — on the Prometheus host, after the ruleFiles fix is deployed. The
# script is shipped in the closure as systemd unit `prometheus-backfill-gas`
# (modules/monitoring.nix), so the server needs no checkout:
#
#   sudo systemctl start prometheus-backfill-gas
#   journalctl -u prometheus-backfill-gas -f
#
# Blocks only (no root, no systemd), from a checkout:
#
#   nix run nixpkgs#python3 -- scripts/gas-backfill.py --url http://127.0.0.1:9001 \
#     --start "$(date -d 2026-09-20 +%s)" --end "$(date +%s)" > /tmp/gas.om
#
# Prometheus is stopped for the block copy (~10 s), then started again. Samples
# that already exist stay; the new blocks overlap them and Prometheus merges the
# two at query time.
set -euo pipefail

PROM_URL=${PROM_URL:-http://127.0.0.1:9001}
DATA_DIR=${DATA_DIR:-/var/lib/prometheus2/data}
# First day the gas meter was scraped into Prometheus. Earlier days have no
# meter data, so there is nothing to backfill.
PROM_START=${PROM_START:-2026-09-20T11:24:00Z}
# Reconstruct the history before Prometheus from a Home Assistant export, e.g.
#
#   install -D export.csv /var/lib/prometheus2/gas-backfill/export.csv
#
# and the run below picks it up (or point GAS_EXPORT at it). HA_START is the
# first day it covers, the temperature before PROM_START comes from the
# Open-Meteo archive for OPEN_METEO (the local station minus that grid differs
# by TEMP_OFFSET K, measured over 81 days: +0.22 K, sd 0.51 K).
# sensor.gasmeter_value is trusted from 2025-03-01; the 2024-04..2025-02 stretch
# of the available export was withdrawn by the operator (2026-12-10). Earlier
# time stays a gap instead of being invented.
HA_START=${HA_START:-2025-03-01T00:00:00Z}
OPEN_METEO=${OPEN_METEO:-53.551,9.994}
TEMP_OFFSET=${TEMP_OFFSET:-0.22}
GAS_EXPORT=${GAS_EXPORT:-}
if [ -z "$GAS_EXPORT" ]; then
  for candidate in "$(dirname "$DATA_DIR")/gas-backfill"/export.*; do
    [ -f "$candidate" ] && GAS_EXPORT=$candidate && break
  done
fi

START=${START:-${GAS_EXPORT:+$HA_START}}
# Stop 3h short of now: that window is covered by the live rules.
START=${START:-2026-09-20T00:00:00Z}
END=${END:-$(date -u -d '-3 hours' +%Y-%m-%dT%H:%M:%SZ)}
# Set FORCE=1 only when the gas:* samples in the window have been deleted (or
# tombstoned through /api/v1/admin/tsdb/delete_series) and this run is the
# replacement. Without it the run stops: see the overlap check below.
FORCE=${FORCE:-0}
# Set DELETE_EXISTING=1 to delete the gas:* history through the admin API
# before writing the blocks (needs --web.enable-admin-api). The systemd unit
# prometheus-backfill-gas-reset does this; it is the repair path, not the
# normal one.
DELETE_EXISTING=${DELETE_EXISTING:-0}

here=$(dirname "$(readlink -f "$0")")

for bin in curl promtool python3; do
  command -v "$bin" >/dev/null || {
    echo "$bin not found on PATH" >&2
    exit 1
  }
done

# Refuse to write blocks that overlap existing gas:* samples. Prometheus does
# not de-duplicate overlapping blocks consistently — an instant query and a
# `*_over_time()` over the same window can return samples from different blocks
# — so a second run over the same range does not replace the first one, it
# interleaves with it and every gas rule then mixes both. That is how one
# garbage meter reading (2026-10-21) survived three runs and turned the whole
# history into a flat line.
start_s=$(date -u -d "$START" +%s)
end_s=$(date -u -d "$END" +%s)

if [ "$DELETE_EXISTING" = 1 ]; then
  # Delete up to *now*, not to $END: the live rules kept computing
  # gas:consumption_24h_m3 & co. from the poisoned samples until this moment,
  # so those samples are wrong even though they are newer than the window that
  # is about to be rewritten. They are recreated from clean data within 24 h.
  del_end=${DELETE_END:-$(date -u +%s)}
  echo "deleting gas:* samples from $START to $(date -u -d "@$del_end" +%Y-%m-%dT%H:%M:%SZ)"
  curl -sfXPOST -G "$PROM_URL/api/v1/admin/tsdb/delete_series" \
    --data-urlencode 'match[]={__name__=~"gas:.*"}' \
    --data-urlencode "start=$start_s" \
    --data-urlencode "end=$del_end" \
    || {
      echo "delete_series failed — is --web.enable-admin-api set?" >&2
      exit 1
    }
  # Physically drop the tombstoned samples so the imported blocks are the only
  # copy and nothing has to be merged later.
  curl -sfXPOST "$PROM_URL/api/v1/admin/tsdb/clean_tombstones" || {
    echo "clean_tombstones failed" >&2
    exit 1
  }
  echo "gas:* history deleted, rebuilding it from the raw Home Assistant series"
fi

existing=$(curl -sfG "$PROM_URL/api/v1/query" \
  --data-urlencode "query=count_over_time(gas:meter_m3[$((end_s - start_s))s])" \
  --data-urlencode "time=$end_s" \
  | python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(int(sum(float(x["value"][1]) for x in r)))' 2>/dev/null) || {
  echo "cannot read $PROM_URL to check for existing gas:* samples; set FORCE=1 if you are sure the range is empty" >&2
  exit 1
}
if [ "$existing" -gt 0 ] && [ "$FORCE" != 1 ]; then
  cat >&2 <<EOF
refusing to run: $existing gas:meter_m3 samples already exist between $START and $END.

Prometheus does not merge overlapping blocks reliably, so writing this range a
second time would mix the old and the new values in every query instead of
replacing them. Decide what should happen to the existing data first:

  * keep it and backfill only the range before it (move START/END), or
  * delete the gas:* history and rebuild it: either set DELETE_EXISTING=1
    (systemd unit prometheus-backfill-gas-reset, needs --web.enable-admin-api)
    or remove the blocks that hold only the gas:* series (they have ~14
    series, unlike the live blocks) and then re-run with FORCE=1.
EOF
  exit 1
fi

work=$(mktemp -d /var/tmp/gas-backfill.XXXXXX)
cleanup() {
  # Never leave Prometheus stopped, even if the copy fails halfway.
  systemctl start prometheus 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

echo "computing gas:* from $START to $END"
if [ -n "$GAS_EXPORT" ]; then
  echo "reconstructing $HA_START..$PROM_START from $GAS_EXPORT"
  raw="$work/raw.om"
  python3 "$here/ha-export-to-openmetrics.py" \
    --meter "$GAS_EXPORT" \
    --open-meteo "$OPEN_METEO,$HA_START" --temp-offset "$TEMP_OFFSET" \
    --prometheus "$PROM_URL" --prometheus-from "$(date -u -d "$PROM_START" +%s)" \
    --out "$raw"
  python3 "$here/gas-backfill.py" \
    --meter-om "$raw" --temp-om "$raw" \
    --start "$(date -u -d "$START" +%s)" \
    --end "$(date -u -d "$END" +%s)" > "$work/gas.om"
else
  python3 "$here/gas-backfill.py" \
    --url "$PROM_URL" \
    --start "$(date -u -d "$START" +%s)" \
    --end "$(date -u -d "$END" +%s)" > "$work/gas.om"
fi

echo "importing $(( $(wc -l < "$work/gas.om") )) samples as TSDB blocks"
# 24 h blocks: two and a half years at the default 2 h would be ~11 000 dirs.
promtool tsdb create-blocks-from openmetrics --max-block-duration=24h \
  "$work/gas.om" "$work/blocks" >/dev/null

mapfile -t blocks < <(find "$work/blocks" -mindepth 1 -maxdepth 1 -type d | sort)
[ "${#blocks[@]}" -gt 0 ] || {
  echo "promtool produced no blocks — is $PROM_URL reachable?" >&2
  exit 1
}

if [ "${DRY_RUN:-0}" = 1 ]; then
  echo "DRY_RUN: ${#blocks[@]} blocks in $work/blocks, nothing installed"
  trap - EXIT
  exit 0
fi

[ "$(id -u)" -eq 0 ] || {
  echo "run as root: the script stops and starts prometheus.service" >&2
  exit 1
}

echo "installing ${#blocks[@]} blocks into $DATA_DIR"
systemctl stop prometheus
for b in "${blocks[@]}"; do
  cp -r "$b" "$DATA_DIR/"
  chown -R prometheus:prometheus "$DATA_DIR/$(basename "$b")"
done
systemctl start prometheus

echo "done — prometheus restarted with the backfilled blocks"
echo "check: curl -s $PROM_URL/api/v1/query?query=gas:ratio_to_normal_7d"

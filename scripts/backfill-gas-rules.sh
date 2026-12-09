#!/usr/bin/env bash
# Backfill the gas:* recording rules so the Grafana "Gas vs. weather" dashboard
# has history the moment it is deployed, instead of starting from zero.
#
# Why not backfill the deployed rule file directly:
#   promtool evaluates every recording rule by querying the Prometheus API and
#   does NOT see the blocks it just wrote. In modules/monitoring.nix most gas
#   rules read another recorded series (gas:meter_m3, gas:consumption_24h_m3,
#   ...), which has no samples before the rules were first evaluated, so those
#   rules come back empty for the backfill window. Verified: only
#   gas:meter_m3 and gas:outdoor_temperature_celsius survive a direct backfill.
#
#   scripts/gas-backfill.rules.json is the same rule set with those dependencies
#   flattened: every expression reads the raw Home Assistant series directly, so
#   one pass produces the whole history. Two details differ from the live rules
#   and are invisible on a chart:
#     * 7-day consumption is delta(meter[7d])/7, which is exactly the mean of
#       the seven trailing 24 h deltas the live rules average;
#     * the 7-day normal uses the 7-day mean temperature instead of the mean of
#       the seven daily normals (~0.1 m³/d).
#
# Usage — on the Prometheus host, after the ruleFiles fix is deployed. The
# script is shipped in the system closure as systemd unit
# `prometheus-backfill-gas` (modules/monitoring.nix), so the server needs no
# checkout:
#
#   sudo systemctl start prometheus-backfill-gas
#   journalctl -u prometheus-backfill-gas -f
#
# To only generate the blocks (no systemd, no root) run the copy from a
# checkout instead:
#
#   nix shell nixpkgs#prometheus.cli -c \
#     env DRY_RUN=1 scripts/backfill-gas-rules.sh
#
# Prometheus is stopped for the block copy (~10 s), then started again. Samples
# that already exist stay; the new blocks overlap them and Prometheus merges the
# two at query time.
set -euo pipefail

PROM_URL=${PROM_URL:-http://127.0.0.1:9001}
DATA_DIR=${DATA_DIR:-/var/lib/prometheus2/data}
# First day the gas meter was scraped into Prometheus. Earlier days have no
# meter data, so there is nothing to backfill.
START=${START:-2026-09-20T00:00:00Z}
# Stop 3h short of now: that window is covered by the live rules, and leaving it
# to them avoids a block that overlaps the head block for no benefit.
END=${END:-$(date -u -d '-3 hours' +%Y-%m-%dT%H:%M:%SZ)}

here=$(dirname "$(readlink -f "$0")")
rules=$here/gas-backfill.rules.json

command -v promtool >/dev/null || {
  echo "promtool not found — run this inside 'nix shell nixpkgs#prometheus.cli'" >&2
  exit 1
}
[ -f "$rules" ] || {
  echo "missing $rules" >&2
  exit 1
}

work=$(mktemp -d /var/tmp/gas-backfill.XXXXXX)
cleanup() {
  # Never leave Prometheus stopped, even if the copy fails halfway.
  systemctl start prometheus 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

echo "backfilling $START .. $END (this takes a few minutes)"
promtool tsdb create-blocks-from rules \
  --quiet --url="$PROM_URL" --start="$START" --end="$END" \
  --output-dir="$work" "$rules"

mapfile -t blocks < <(find "$work" -mindepth 1 -maxdepth 1 -type d | sort)
[ "${#blocks[@]}" -gt 0 ] || {
  echo "no blocks produced — is the Prometheus reachable at $PROM_URL?" >&2
  exit 1
}

if [ "${DRY_RUN:-0}" = 1 ]; then
  echo "DRY_RUN: ${#blocks[@]} blocks left in $work"
  trap - EXIT
  exit 0
fi

[ "$(id -u)" -eq 0 ] || {
  echo "run as root: the script stops and starts prometheus.service" >&2
  exit 1
}

echo "moving ${#blocks[@]} blocks into $DATA_DIR"
systemctl stop prometheus
for b in "${blocks[@]}"; do
  cp -r "$b" "$DATA_DIR/"
  chown -R prometheus:prometheus "$DATA_DIR/$(basename "$b")"
done
systemctl start prometheus

echo "done — prometheus restarted with the backfilled blocks"
echo "check: curl -s $PROM_URL/api/v1/query?query=gas:ratio_to_normal_7d"

#!/usr/bin/env python3
"""Emit the gas:* recording rules for a past window as OpenMetrics.

Prometheus cannot backfill recording rules, and `promtool tsdb create-blocks-from
rules` is not usable here: it evaluates each rule through the API, so rules that
read another recorded series (gas:consumption_24h_m3, the normals, ...) find
nothing, and the 7-day subqueries make it minutes per rule per day.

This script fetches the two raw Home Assistant series once and computes the same
14 series locally, on the same 5-minute grid the live rules run on, and prints
them for `promtool tsdb create-blocks-from openmetrics`.

Resolution matters: Prometheus only looks back 5 minutes from each evaluation
timestamp. Hourly backfilled samples are therefore invisible to a Grafana panel
that steps every 30 minutes (verified: 1 visible point out of 1440), so the
backfill has to be as dense as the rules themselves.

Differences from the live rules, all invisible on a chart:
  * the 24 h / 7 d values are exact meter differences instead of
    delta()/avg_over_time() over a recorded series (the 7-day figure is exactly
    the mean of the seven trailing daily differences);
  * the 7-day normal uses the 7-day mean temperature instead of the mean of the
    daily normals (~0.1 m³/d);
  * windows with less than 90 % coverage are skipped instead of publishing a
    value extrapolated from a partial window;
  * the meter is filtered like the live `gas:meter_m3` rule — an upper median
    over the last hour, where the live rule interpolates between the raw samples
    of that hour — and additionally forced to be non-decreasing. The live rules
    tolerate a downwards wiggle because every daily difference is clamped
    individually; here the 7-day figure is one difference over the whole week,
    so a single wiggle would make it slightly negative. Start the run at least
    an hour before the first timestamp that has to be correct, so the median
    window is primed instead of growing from the first sample onwards.
"""

import argparse
import json
import sys
import urllib.parse
import urllib.request

STEP = 300                     # grid resolution, matches the `gas` rule group
DAY = 86400 // STEP            # slots per day (288)
WEEK = 7 * DAY                 # slots per week (2016)
MIN_COVERAGE = 0.9

AT_5C = 7.12                   # see gasModel in modules/monitoring.nix
SLOPE = 0.585
BALANCE_POINT = 16.0
NOT_HEATING = 0.69
KWH_PER_M3 = 10.4

METER = 'max(homeassistant_sensor_gas_mu0xb3{entity="sensor.gasmeter_raw"})'
TEMP = ('max(homeassistant_sensor_temperature_celsius'
        '{entity="sensor.wettermessung_temperatur"})')


def fetch(url, expr, start, end):
    """Samples of `expr` on the 5-minute grid, as {slot: value}."""
    out = {}
    chunk = 10000 * STEP          # stay under the API's 11000 points/query
    t = start
    while t < end:
        e = min(t + chunk, end)
        q = urllib.parse.urlencode({
            "query": expr, "start": t, "end": e, "step": STEP})
        with urllib.request.urlopen(f"{url}/api/v1/query_range?{q}", timeout=120) as r:
            data = json.load(r)
        if data["status"] != "success":
            raise SystemExit(f"query failed for {expr}: {data.get('error')}")
        for series in data["data"]["result"]:
            for ts, val in series["values"]:
                slot = int(float(ts)) // STEP
                out[slot] = float(val)
        t = e
    return out


def window_mean(slots, values, upto, n):
    """Mean of the n slots ending at (inclusive) index `upto`, or None."""
    lo = upto - n + 1
    if lo < 0:
        return None
    vals = [values.get(s) for s in slots[lo:upto + 1]]
    present = [v for v in vals if v is not None]
    if len(present) < n * MIN_COVERAGE:
        return None
    return sum(present) / len(present)


def sanitize(meter, slots, window=3600 // STEP):
    """Median-filter the meter and keep it non-decreasing.

    The raw series glitches now and then (114.4 m³ instead of ~77 030 for ten
    minutes on 2026-12-08), which a 24 h difference turns into ±77 000 m³. The
    live rule takes the median of the raw samples in the last hour for the same
    reason, and so does this (over the 12 grid samples of that hour); the
    window is bounded in time, not in samples, so a gap cannot drag pre-gap
    readings across it. It also enforces monotonicity, which a cumulative meter
    has by definition.

    Slots without a sample stay missing: a gap means "unknown", and filling it
    forward would publish a steadily shrinking 24 h consumption for the length
    of the outage and then a doubled jump when the meter reports again, where
    the unfilled series skips the slots and gets the day exactly right.
    """
    out, recent = {}, []
    for slot in slots:
        cutoff = slot - window + 1
        recent = [(s, v) for (s, v) in recent if s >= cutoff]
        if slot in meter:
            recent.append((slot, meter[slot]))
            out[slot] = sorted(v for (_, v) in recent)[len(recent) // 2]
    prev = None
    for slot in slots:
        if slot in out:
            if prev is not None and out[slot] < prev:
                out[slot] = prev
            prev = out[slot]
    return out


def value_at(slots, values, idx, lookback=3):
    """Last known value at or before idx (point samples, like the raw series)."""
    for back in range(lookback + 1):
        if idx - back >= 0:
            v = values.get(slots[idx - back])
            if v is not None:
                return v
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--start", required=True, type=int, help="unix seconds")
    ap.add_argument("--end", required=True, type=int, help="unix seconds")
    args = ap.parse_args()

    grid_start = args.start // STEP * STEP
    grid_end = args.end // STEP * STEP
    slots = list(range(grid_start // STEP, grid_end // STEP + 1))

    meter = fetch(args.url, METER, args.start, args.end)
    meter = sanitize(meter, slots)
    temp = fetch(args.url, TEMP, args.start, args.end)
    print(f"fetched meter={len(meter)} temp={len(temp)} slots={len(slots)}",
          file=sys.stderr)

    series = {k: [] for k in (
        "gas:meter_m3", "gas:outdoor_temperature_celsius",
        "gas:outdoor_temperature_24h_celsius", "gas:consumption_24h_m3",
        "gas:normal_24h_m3", "gas:ratio_to_normal", "gas:excess_24h_m3",
        "gas:consumption_7d_m3_per_day", "gas:normal_7d_m3_per_day",
        "gas:ratio_to_normal_7d", "gas:heating_7d_m3_per_day",
        "gas:heating_normal_7d_m3_per_day", "gas:heating_ratio_to_normal_7d",
        "gas:consumption_7d_kwh_per_day")}

    def normal(t_mean):
        return AT_5C + SLOPE * (5 - min(t_mean, BALANCE_POINT))

    for idx, slot in enumerate(slots):
        ts = slot * STEP
        m = value_at(slots, meter, idx, lookback=0)
        t = value_at(slots, temp, idx, lookback=0)
        if m is None:
            continue
        series["gas:meter_m3"].append((ts, m))
        if t is not None:
            series["gas:outdoor_temperature_celsius"].append((ts, t))

        t24 = window_mean(slots, temp, idx, DAY)
        if t24 is not None:
            series["gas:outdoor_temperature_24h_celsius"].append((ts, t24))
        m24 = value_at(slots, meter, idx - DAY, lookback=0)
        if m24 is not None and t24 is not None:
            c24 = max(m - m24, 0)      # the live rule clamps the same way
            n24 = normal(t24)
            series["gas:consumption_24h_m3"].append((ts, c24))
            series["gas:normal_24h_m3"].append((ts, n24))
            series["gas:ratio_to_normal"].append((ts, c24 / n24))
            series["gas:excess_24h_m3"].append((ts, c24 - n24))

        t7 = window_mean(slots, temp, idx, WEEK)
        m7 = value_at(slots, meter, idx - WEEK, lookback=0)
        if t7 is not None and m7 is not None:
            c7 = (m - m7) / 7
            n7 = normal(t7)
            h7 = max(c7 - NOT_HEATING, 0)
            hn7 = max(n7 - NOT_HEATING, 0)
            series["gas:consumption_7d_m3_per_day"].append((ts, c7))
            series["gas:normal_7d_m3_per_day"].append((ts, n7))
            series["gas:ratio_to_normal_7d"].append((ts, c7 / n7))
            series["gas:heating_7d_m3_per_day"].append((ts, h7))
            series["gas:heating_normal_7d_m3_per_day"].append((ts, hn7))
            series["gas:heating_ratio_to_normal_7d"].append(
                (ts, h7 / hn7 if hn7 > 0 else float("nan")))
            series["gas:consumption_7d_kwh_per_day"].append(
                (ts, c7 * KWH_PER_M3))

    for name, points in series.items():
        if not points:
            continue
        print(f"# TYPE {name} gauge")
        for ts, val in points:
            if val != val:                     # NaN: no meaningful ratio
                continue
            # OpenMetrics timestamps are seconds (not the millisecond
            # field of the classic text format); promtool multiplies by 1000.
            print(f"{name} {val:.6f} {ts}")
    print("# EOF")


if __name__ == "__main__":
    main()

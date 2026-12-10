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
  * the 7-day normal uses the 7-day mean temperature and today's slope instead
    of the mean of the daily normals (~0.1 m³/d);
  * windows with less than 90 % coverage are skipped instead of publishing a
    value extrapolated from a partial window;
  * the meter is filtered like the live `gas:meter_m3` rule — an upper median
    over the last hour, where the live rule interpolates between the raw samples
    of that hour — and implausible samples are dropped instead of being trusted
    (see `sanitize()`). The result is forced to be non-decreasing, which the
    live rules get from clamping every daily difference individually; here the
    7-day figure is one difference over the whole week, so a single downwards
    wiggle would make it slightly negative. Start the run at least an hour
    before the first timestamp that has to be correct, so the median window is
    primed instead of growing from the first sample onwards.
"""

import argparse
import datetime
import json
import math
import sys
import urllib.parse
import urllib.request

STEP = 300                     # grid resolution, matches the `gas` rule group
DAY = 86400 // STEP            # slots per day (288)
WEEK = 7 * DAY                 # slots per week (2016)
MIN_COVERAGE = 0.9
MAX_STEP = 30.0               # m³; a whole cold day is ~25, a glitch is >1000
REBASE_AFTER = 7200           # s a new level must persist before it is believed
MAX_DAILY = 60.0               # m³/day; the same ceiling as the live 24 h rule

SLOPE = 0.475                  # keep in sync with gasModel in modules/monitoring.nix
SLOPE_SWING = 0.112
SLOPE_MIN_DAY = 169
BALANCE_POINT = 16.0
NOT_HEATING = 0.86             # ... and with notHeating there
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


def load_openmetrics(path, metric):
    """Samples of `metric` from an OpenMetrics file, as {slot: value}.

    `scripts/ha-export-to-openmetrics.py` writes History from before Prometheus
    existed in this format; the parse is deliberately minimal (no exemplars, no
    HELP) because that is all the converter emits.
    """
    out = {}
    with open(path) as handle:
        for line in handle:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            name = line.split("{")[0].split(" ")[0]
            if name != metric:
                continue
            fields = line.split()
            if len(fields) != 3:
                raise SystemExit(f"{path}: cannot parse {line!r}")
            out[int(fields[2]) // STEP] = float(fields[1])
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


def sanitize(meter, slots, window=3600 // STEP, max_step=MAX_STEP,
             rebase_after=REBASE_AFTER // STEP):
    """Median-filter the meter, drop garbage samples, keep the total monotone.

    The raw series glitches more often than the 1 h median can absorb: for
    ~45 min on 2026-10-21 it reported 77 747 m³ instead of ~76 679, and on
    2026-12-08 it said 114.4 instead of ~77 030. Half an hour of garbage is
    already the majority of an hour window, so the median (live or here) can
    only follow it.

    What must never happen is that a glitch becomes permanent, so a reading
    more than `max_step` away from the median of the accepted readings is
    rejected and replaced by that median. `max_step` has to leave room for a
    coarse export: the readings may be hourly or even daily, and a cold day is
    ~25 m³, while the glitches seen so far are >1000 m³ off. A rejected reading
    is not fed into the window — otherwise one glitch freezes the reference and
    every following reading is "rejected" too (measured: 259 384 rejections in
    a 2.5-year run instead of 16) — and a rejection is reported.

    A *sustained* disagreement is a real level change: a meter swap, or an
    export whose readings are so coarse that each one is a big step. After
    `rebase_after` seconds of consistent disagreement the new level is adopted
    (and reported), because the alternative — holding the old level forever —
    is the plateau that 2026-10-21 produced. A 45-minute glitch never gets
    there.

    Slots without a sample stay missing: a gap means "unknown", and filling it
    forward would publish a steadily shrinking 24 h consumption for the length
    of the outage and then a doubled jump when the meter reports again, where
    the unfilled series skips the slots and gets the day exactly right.

    The window is bounded in time, not in samples, so a gap cannot drag
    pre-gap readings across it.
    """
    out, recent = {}, []
    rejected, held, levels, resets, corrections = [], [], [], [], []
    disagreeing_since = None
    reference = None                # level of the last accepted readings
    for slot in slots:
        cutoff = slot - window + 1
        recent = [(s, v) for (s, v) in recent if s >= cutoff]
        if slot not in meter:
            disagreeing_since = None
            continue
        value = meter[slot]
        # `reference` keeps the level when nothing accepted is left in the
        # window: a glitch longer than the window would otherwise empty it and
        # let the next garbage reading through (measured on 2026-10-21: the
        # 12th garbage sample of the episode was adopted, then the returning
        # good samples were rejected against it).
        median = sorted(v for (_, v) in recent)[len(recent) // 2] if recent else reference
        if median is not None and abs(value - median) > max_step:
            if disagreeing_since is None:
                disagreeing_since = slot
            if slot - disagreeing_since < rebase_after:
                rejected.append((slot, value, median))
                out[slot] = median
                continue
            levels.append((slot, median, value))
            disagreeing_since = None
            recent = []            # the old level is history now
        else:
            disagreeing_since = None
        recent.append((slot, value))
        out[slot] = sorted(v for (_, v) in recent)[len(recent) // 2]
        reference = out[slot]

    prev = None
    prev_slot = None
    offset = 0.0
    corrections = []
    for slot in slots:
        if slot not in out:
            continue
        value = out[slot] + offset
        if prev is not None and value < prev:
            drop = prev - value
            if drop > max_step:
                # A decrease this large survived the rejection pass, so it is a
                # real level change the other way: a replaced/reset meter. Shift
                # the rest of the series instead of flattening it, so the total
                # stays monotone and the differences keep meaning consumption.
                offset += drop
                resets.append((slot, prev, value))
                value = prev
            else:
                held.append((slot, out[slot], prev))
                value = prev
        elif (prev is not None and value > prev + max_step
              and (slot - prev_slot) * STEP <= rebase_after * STEP):
            # A jump this large within one sampling cadence cannot be
            # consumption — 30 m³ in 2 h is 360 m³/day. It is the meter being
            # re-read or corrected (2026-10-17: +35 m³), which would otherwise
            # show up as one day of 42 m³ and push the 7-day mean up for a week.
            # Shift it out; across a real gap the same jump is usage and is kept.
            corrections.append((slot, prev, value))
            offset -= value - prev
            value = prev
        out[slot] = value
        prev = value
        prev_slot = slot

    for slot, value, median in rejected:
        print(f"rejected {value:.1f} m³ at {slot * STEP} "
              f"(median {median:.1f}, off by {value - median:.1f})", file=sys.stderr)
    for slot, old, new in levels:
        print(f"believed a level change {old:.1f} -> {new:.1f} m³ at {slot * STEP} "
              f"after {REBASE_AFTER // 60} min of disagreement", file=sys.stderr)
    for slot, old, new in resets:
        print(f"shifted a decrease {old:.1f} -> {new:.1f} m³ at {slot * STEP} "
              f"(reset, deltas keep working)", file=sys.stderr)
    for slot, old, new in corrections:
        print(f"shifted a correction {old:.1f} -> {new:.1f} m³ at {slot * STEP} "
              f"out of the series (not consumption)", file=sys.stderr)
    for slot, value, prev in held:
        print(f"held {prev:.1f} m³ over {value:.1f} at {slot * STEP}", file=sys.stderr)
    print(f"sanitize: {len(out)} samples, {len(rejected)} rejected, "
          f"{len(levels)} level changes, {len(resets)} resets, "
          f"{len(corrections)} corrections, {len(held)} held", file=sys.stderr)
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
    ap.add_argument("--url", help="Prometheus to read the raw series from")
    ap.add_argument("--meter-om",
                    help="read the meter from this OpenMetrics file instead of --url")
    ap.add_argument("--temp-om",
                    help="read the temperature from this OpenMetrics file instead of --url")
    ap.add_argument("--start", required=True, type=int, help="unix seconds")
    ap.add_argument("--end", required=True, type=int, help="unix seconds")
    args = ap.parse_args()
    if not args.url and not (args.meter_om and args.temp_om):
        raise SystemExit("pass --url, or both --meter-om and --temp-om for an offline run")

    grid_start = args.start // STEP * STEP
    grid_end = args.end // STEP * STEP
    slots = list(range(grid_start // STEP, grid_end // STEP + 1))

    if args.meter_om:
        meter = load_openmetrics(args.meter_om, 'homeassistant_sensor_gas_mu0xb3')
    else:
        meter = fetch(args.url, METER, args.start, args.end)
    meter = sanitize(meter, slots)
    if args.temp_om:
        temp = load_openmetrics(args.temp_om, 'homeassistant_sensor_temperature_celsius')
    else:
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

    def normal(t_mean, ts):
        # day_of_year() in PromQL is UTC, 1-based.
        day = datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).timetuple().tm_yday
        slope = SLOPE - SLOPE_SWING * math.cos(2 * math.pi * (day - SLOPE_MIN_DAY) / 365.25)
        return NOT_HEATING + slope * max(BALANCE_POINT - t_mean, 0)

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
        c24 = None if m24 is None else m - m24
        # The live rule drops a 24 h difference this large (`and on()
        # delta(...) < 60`), so a leftover glitch cannot poison the week either.
        if c24 is not None and c24 > MAX_DAILY:
            print(f"skipping an implausible 24 h difference of {c24:.1f} m³ "
                  f"at {ts}", file=sys.stderr)
            c24 = None
        if c24 is not None and t24 is not None:
            c24 = max(c24, 0)          # the live rule clamps the same way
            n24 = normal(t24, ts)
            series["gas:consumption_24h_m3"].append((ts, c24))
            series["gas:normal_24h_m3"].append((ts, n24))
            series["gas:ratio_to_normal"].append((ts, c24 / n24))
            series["gas:excess_24h_m3"].append((ts, c24 - n24))

        t7 = window_mean(slots, temp, idx, WEEK)
        m7 = value_at(slots, meter, idx - WEEK, lookback=0)
        if t7 is not None and m7 is not None:
            c7 = (m - m7) / 7
            n7 = normal(t7, ts)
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

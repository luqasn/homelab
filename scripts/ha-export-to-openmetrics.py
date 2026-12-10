#!/usr/bin/env python3
"""Turn a Home Assistant export into the raw series the gas rules diff.

The `gas` recording rules read exactly two series from Home Assistant:

  homeassistant_sensor_gas_mu0xb3{entity="sensor.gasmeter_raw"}      m³, cumulative
  homeassistant_sensor_temperature_celsius{entity="sensor.wettermessung_temperatur"}  °C

Prometheus only has them since it started scraping, so anything before that
has to be reconstructed from an export and written to TSDB blocks — which is
what `gas-backfill.py` does once it can read the series from a file. This
script produces those files (OpenMetrics, one series each, on the 5-minute
grid) from whatever Home Assistant gave you:

  * history CSV      `entity_id,state,last_changed` (Home Assistant → History →
                     download; what HA's recorder kept, usually ~10 days)
  * statistics JSON  `{"sensor.x": [{"start": ..., "sum": ...}, ...]}` (the
                     long-term statistics API / websocket
                     `recorder/statistics_during_period`; this is the one that
                     still has 2024)
  * statistics CSV   the same with `start` and `sum`/`change` columns
  * Open-Meteo JSON  `{"hourly": {"time": [...], "temperature_2m": [...]}}`

Two things make this less trivial than a format conversion:

  * **Only a cumulative total may be integrated, never a rate.** The rate
    sensor (`sensor.gasmeter_rate_per_time_unit`) is a held gauge: its value
    sticks for hours, so summed over a month it matches the meter to 0.5 %
    but per day it is off by a median of 1.5x (0.2-4.2x over 37 measured
    days). `--integrate-rate` exists for completeness and says so loudly.
  * **The 5-minute grid is filled by holding the last reading** for at most
    `--max-hold` seconds. For a cumulative total that is not a guess: the
    value between two readings is somewhere between them, and every rule
    diffs two slots with the same phase, so a 24 h difference of held readings
    is still the exact 24 h difference. Longer holds (an outage) become real
    gaps, which the backfill keeps as "unknown" instead of inventing zero.
"""

import argparse
import csv
import datetime
import json
import statistics
import sys
import time
import urllib.parse
import urllib.request

STEP = 300
GAS_METRIC = "homeassistant_sensor_gas_mu0xb3"
TEMP_METRIC = "homeassistant_sensor_temperature_celsius"
GAS_ENTITY = "sensor.gasmeter_raw"
TEMP_ENTITY = "sensor.wettermessung_temperatur"

NON_NUMERIC = {
    "", "unknown", "unavailable", "none", "nan", "null", "None", "Unknown", "Unavailable",
}


def epoch(value):
    """Seconds since the epoch from an ISO string or a number."""
    if isinstance(value, (int, float)):
        return int(value)
    text = str(value).strip()
    if text.isdigit():
        return int(text)
    dt = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return int(dt.timestamp())


def number(value):
    """Float, or None for Home Assistant's not-a-number states."""
    if value is None:
        return None
    text = str(value).strip()
    if text in NON_NUMERIC:
        return None
    try:
        return float(text)
    except ValueError:
        return None


def read_history_csv(path):
    """`entity_id,state,last_changed` → [(epoch, value)]."""
    points = []
    with open(path, newline="") as handle:
        for row in csv.DictReader(handle):
            value = number(row.get("state"))
            stamp = row.get("last_changed") or row.get("last_updated")
            if value is None or not stamp:
                continue
            points.append((epoch(stamp), value))
    return points


def read_statistics(path):
    """Long-term statistics, JSON/CSV/pipe-separated → [(epoch, total)].

    Accepts what `sqlite3` actually prints, which is not always a pretty CSV:
    no header, `|` as the separator, and whatever extra columns the query
    selected. With a header the columns are used by name (`start`/`start_ts`,
    `sum`); without one the first parseable timestamp and the last numeric
    field of each row are used.
    """
    if path.endswith(".json"):
        raw = json.load(open(path))
        if isinstance(raw, dict) and "hourly" in raw:
            raise SystemExit(f"{path}: that is an Open-Meteo file, pass it to --temp")
        rows = None
        if isinstance(raw, dict):
            for value in raw.values():
                if isinstance(value, list):
                    rows = value
                    break
        else:
            rows = raw
        if rows is None:
            raise SystemExit(f"{path}: no statistics rows found")
        points = [(epoch(r["start"]), number(r.get("sum"))) for r in rows]
        entries = [(t, v) for t, v in points if v is not None]
    else:
        with open(path) as handle:
            lines = [line.rstrip("\n") for line in handle if line.strip()]
        if not lines:
            raise SystemExit(f"{path}: empty")
        delimiter = max(",|\t;", key=lines[0].count)
        rows = [[field.strip().strip('"') for field in line.split(delimiter)] for line in lines]
        names = [field.lower() for field in rows[0]]

        def stamp_of(fields):
            for field in fields:
                try:
                    return epoch(field)
                except (ValueError, TypeError):
                    continue
            return None

        if "sum" in names:
            time_index = next((names.index(n) for n in ("start", "start_ts", "time") if n in names), 0)
            entries = [(stamp_of([row[time_index]]), number(row[names.index("sum")]))
                       for row in rows[1:]]
        else:
            if stamp_of(rows[0]) is not None:      # no header after all
                body = rows
            else:
                body = rows[1:]
            entries = []
            for row in body:
                stamp = stamp_of(row)
                values = [number(field) for field in row]
                numbers = [v for v in values if v is not None]
                entries.append((stamp, numbers[-1] if numbers else None))
        entries = [(t, v) for t, v in entries if t is not None and v is not None]

    points = entries
    if len(points) > 1 and not any(b[1] > a[1] for a, b in zip(points, points[1:])):
        print(f"  {path}: statistics look like per-period changes, summing them",
              file=sys.stderr)
        total, running = [], 0.0
        for t, v in points:
            running += v
            total.append((t, running))
        points = total
    return points


def read_open_meteo(path):
    """Open-Meteo archive JSON → [(epoch, °C)]."""
    hourly = json.load(open(path))["hourly"]
    times, temps = hourly["time"], hourly["temperature_2m"]
    return [(epoch(t), float(v)) for t, v in zip(times, temps) if v is not None]


def fetch_open_meteo(lat, lon, start, end):
    query = urllib.parse.urlencode({
        # the archive API wants plain dates, not timestamps
        "latitude": lat, "longitude": lon,
        "start_date": str(start)[:10], "end_date": str(end)[:10],
        "hourly": "temperature_2m", "timezone": "UTC"})
    url = f"https://archive-api.open-meteo.com/v1/archive?{query}"
    with urllib.request.urlopen(url, timeout=120) as response:
        hourly = json.load(response)["hourly"]
    points = [(epoch(t), float(v)) for t, v in zip(hourly["time"], hourly["temperature_2m"])
              if v is not None]
    print(f"open-meteo {lat},{lon} {start}..{end}: {len(points)} hourly points",
          file=sys.stderr)
    return points


def read_points(path):
    with open(path, "rb") as probe:
        head = probe.read(4096).decode("utf-8", "replace").lstrip()
    if head.startswith("{"):
        raw = json.load(open(path))
        if isinstance(raw, dict) and "hourly" in raw:
            return read_open_meteo(path)
        return read_statistics(path)
    if "last_changed" in head or "last_updated" in head:
        return read_history_csv(path)
    return read_statistics(path)


def integrate_rate(points):
    """m³/h held between samples → cumulative m³."""
    total, running, previous = [], 0.0, None
    for stamp, rate in points:
        if previous is not None:
            hours = (stamp - previous) / 3600
            if 0 < hours <= 6:                  # a longer hold is a gap, not zero use
                running += rate * hours
        total.append((stamp, running))
        previous = stamp
    return total


def to_grid(points, max_hold, label, interpolate=True):
    """Place readings on the 5-minute grid.

    A cumulative meter that reports official readouts freezes between them and
    then jumps by several days of consumption at once (2026-11-26..12-03: eight
    flat days, then +82.4 m³). A step would book that as one absurd day, and
    holding or dropping it would lose the consumption altogether. So consecutive
    readings are joined by a straight line: the total is exactly preserved and
    the lump is spread over the interval it covers, which is the best available
    guess at the shape. `--hold` switches back to holding the last value, and
    stops at `max_hold` so an outage stays a gap.

    Interpolated time is reported, so the log says how much of the series is
    estimated rather than measured.
    """
    if not points:
        return {}
    points.sort()
    grid = {}
    first = points[0][0] // STEP * STEP
    last = points[-1][0] // STEP * STEP
    filled = 0
    previous = None
    for stamp, value in points:
        if previous is None:
            grid[stamp // STEP * STEP] = value
            previous = (stamp, value)
            continue
        t0, v0 = previous
        span = stamp - t0
        if interpolate:
            if span > 0:
                slots = range(t0 // STEP * STEP + STEP, stamp // STEP * STEP + 1, STEP)
                for slot in slots:
                    grid[slot] = v0 + (value - v0) * (slot - t0) / span
                filled += 1
        elif span <= max_hold:
            for slot in range(t0 // STEP * STEP, stamp // STEP * STEP + 1, STEP):
                grid[slot] = v0
        grid[stamp // STEP * STEP] = value
        previous = (stamp, value)
    print(f"  {label}: {len(points)} readings → {len(grid)} grid slots "
          f"({datetime.datetime.fromtimestamp(min(grid), datetime.UTC):%Y-%m-%d}"
          f"..{datetime.datetime.fromtimestamp(max(grid), datetime.UTC):%Y-%m-%d}), "
          f"{'interpolated between readings' if interpolate else 'last value held'}"
          f"{'' if interpolate else f' (max {max_hold // 60} min, longer holds stay gaps)'}",
          file=sys.stderr)
    return grid


def describe(label, points, cumulative=False):
    """Report the things that make a series unusable before it is imported."""
    if not points:
        print(f"  {label}: EMPTY", file=sys.stderr)
        return
    values = [v for _, v in points]
    span = (points[-1][0] - points[0][0]) / 86400
    steps = [(b[0] - a[0]) / 60 for a, b in zip(points, points[1:])]
    drops = [(a[0], a[1], b[1]) for a, b in zip(points, points[1:]) if b[1] < a[1] - 1.0]
    print(f"  {label}: {len(points)} readings over {span:.0f} days, "
          f"{min(values):.3f}..{max(values):.3f}", file=sys.stderr)
    if steps:
        print(f"    spacing: median {statistics.median(steps):.0f} min, "
              f"max {max(steps):.0f} min", file=sys.stderr)
    if drops and cumulative:
        worst = min(drops, key=lambda d: d[2] - d[1])
        print(f"    {len(drops)} decreases >1 unit (largest {worst[2] - worst[1]:+.1f} at "
              f"{datetime.datetime.fromtimestamp(worst[0], datetime.UTC):%Y-%m-%d %H:%M}); "
              f"if the meter was replaced, align the series here", file=sys.stderr)


def fetch_prometheus(url, expr, start, end):
    """5-minute samples from a running Prometheus, as [(epoch, value)]."""
    points, t = [], start
    while t < end:
        e = min(t + 10000 * STEP, end)
        query = urllib.parse.urlencode({"query": expr, "start": t, "end": e, "step": STEP})
        with urllib.request.urlopen(f"{url}/api/v1/query_range?{query}", timeout=120) as response:
            data = json.load(response)
        if data.get("status") != "success":
            raise SystemExit(f"query failed for {expr}: {data.get('error')}")
        for series in data["data"]["result"]:
            points += [(int(float(a)), float(b)) for a, b in series["values"]]
        t = e
    return sorted(set(points))


def join(points, extra):
    """Concatenate two [(epoch, value)] series, `extra` winning on duplicates."""
    merged = {t: v for t, v in points}
    merged.update({t: v for t, v in extra})
    return sorted(merged.items())


def align(points, reference):
    """Shift a cumulative export so it meets Prometheus continuity.

    Two sources for the same meter can disagree by a constant offset (different
    starting point, or an export that begins before the meter was installed),
    which is harmless for differences but breaks the seam if it is left in: the
    first 24 h after the join would show a jump of the whole offset. The
    comparison is made at the join timestamp — the export may well continue past
    it, and then its own late readings are not what has to line up.
    """
    if not points or not reference:
        return points
    join_ts = reference[0][0]
    at_join = [v for t, v in points if t <= join_ts]
    if not at_join:
        print(f"  WARNING: the export ends before the Prometheus era starts "
              f"({datetime.datetime.fromtimestamp(points[-1][0], datetime.UTC):%Y-%m-%d}); "
              f"not shifting it", file=sys.stderr)
        return points
    gap = reference[0][1] - at_join[-1]
    print(f"  joining at {datetime.datetime.fromtimestamp(join_ts, datetime.UTC):%Y-%m-%d %H:%M}: "
          f"export {at_join[-1]:.3f}, Prometheus {reference[0][1]:.3f} (gap {gap:+.3f})",
          file=sys.stderr)
    if abs(gap) > 100:
        print("  WARNING: that gap is far too large for the same meter; check that the export "
              "is the cumulative reading and not a different device or unit. Continuing with "
              "the shift, so a wrong export will look plausible and be wrong.", file=sys.stderr)
    return [(t, v + gap) for t, v in points]


def emit(handle, metric, entity, grid):
    if not grid:
        return 0
    handle.write(f"# TYPE {metric} gauge\n")
    for slot in sorted(grid):
        handle.write(f'{metric}{{entity="{entity}"}} {grid[slot]:.6f} {slot}\n')
    return len(grid)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--meter", help="export of the cumulative gas total")
    parser.add_argument("--meter-entity", default=GAS_ENTITY)
    parser.add_argument("--meter-kind", choices=["cumulative", "rate"], default="cumulative",
                        help="'rate' needs --integrate-rate to be usable at all")
    parser.add_argument("--integrate-rate", action="store_true",
                        help="integrate an m³/h rate export (last resort, see the header)")
    parser.add_argument("--temp", help="export of the outdoor temperature")
    parser.add_argument("--temp-entity", default=TEMP_ENTITY)
    parser.add_argument("--temp-offset", type=float, default=0.0,
                        help="K added to --temp; use the local-station minus Open-Meteo "
                             "offset (+0.22 K for the Hamburg grid) so the series stays "
                             "in the units the normal line was fitted in")
    parser.add_argument("--open-meteo", metavar="LAT,LON,START[,END]",
                        help="fetch --temp hourly from the Open-Meteo archive instead")
    parser.add_argument("--prometheus", metavar="URL",
                        help="append the Prometheus era from this URL, so the export and the "
                             "live rules form one continuous series (no seam to explain)")
    parser.add_argument("--prometheus-from", type=int, metavar="EPOCH",
                        help="first timestamp the export does not cover any more")
    parser.add_argument("--prometheus-to", type=int, metavar="EPOCH", default=None,
                        help="last timestamp to take from Prometheus (default: now)")
    parser.add_argument("--max-hold", type=int, default=7200,
                        help="with --hold: seconds a reading may be held before it counts as a gap")
    parser.add_argument("--hold", action="store_true",
                        help="hold the last reading instead of interpolating between readings")
    parser.add_argument("--out", required=True, help="OpenMetrics file to write")
    args = parser.parse_args()

    if not args.meter and not args.temp and not args.open_meteo and not args.prometheus:
        raise SystemExit("nothing to do: pass --meter, --temp, --open-meteo or --prometheus")
    if args.prometheus and args.prometheus_from is None:
        raise SystemExit("--prometheus needs --prometheus-from (where the export ends)")

    meter_points, temp_points = [], []
    if args.meter:
        print(f"meter {args.meter} ({args.meter_kind}):", file=sys.stderr)
        meter_points = read_points(args.meter)
        describe("  as read", meter_points, cumulative=True)
        if args.meter_kind == "rate":
            if not args.integrate_rate:
                raise SystemExit(
                    "refusing to integrate a rate series without --integrate-rate: it is a "
                    "held gauge, exact over weeks but off by a median of 1.5x per day. Export "
                    "sensor.gasmeter_raw (statistics, sum) instead.")
            print("  integrating m³/h — expect ±1.5x error at 24 h resolution", file=sys.stderr)
            meter_points = integrate_rate(meter_points)
            describe("  integrated", meter_points, cumulative=True)

    if args.open_meteo:
        lat, lon, start = args.open_meteo.split(",")[:3]
        parts = args.open_meteo.split(",")
        end = parts[3] if len(parts) > 3 else \
            datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%d")
        temp_points = fetch_open_meteo(lat, lon, start, end)
    elif args.temp:
        print(f"temperature {args.temp}:", file=sys.stderr)
        temp_points = read_points(args.temp)
    if temp_points and args.temp_offset:
        print(f"  applying {args.temp_offset:+.2f} K offset", file=sys.stderr)
        temp_points = [(t, v + args.temp_offset) for t, v in temp_points]
    if temp_points:
        describe("  as read", temp_points)

    if args.prometheus:
        print(f"prometheus {args.prometheus} from "
              f"{datetime.datetime.fromtimestamp(args.prometheus_from, datetime.UTC):%Y-%m-%d %H:%M}",
              file=sys.stderr)
        live_to = args.prometheus_to or int(time.time())
        live_meter = fetch_prometheus(
            args.prometheus, f'max({GAS_METRIC}{{entity="{GAS_ENTITY}"}})',
            args.prometheus_from, live_to)
        live_temp = fetch_prometheus(
            args.prometheus, f'max({TEMP_METRIC}{{entity="{TEMP_ENTITY}"}})',
            args.prometheus_from, live_to)
        print(f"  {len(live_meter)} meter and {len(live_temp)} temperature samples",
              file=sys.stderr)
        if live_meter:
            if meter_points:
                meter_points = align(meter_points, live_meter)
            meter_points = join(meter_points, live_meter)
        if live_temp:
            temp_points = join(temp_points, live_temp)

    with open(args.out, "w") as out:
        if meter_points:
            emit(out, GAS_METRIC, args.meter_entity,
                 to_grid(meter_points, args.max_hold, "meter grid", not args.hold))
        if temp_points:
            emit(out, TEMP_METRIC, args.temp_entity,
                 to_grid(temp_points, args.max_hold, "temp grid", not args.hold))
        out.write("# EOF\n")


if __name__ == "__main__":
    main()

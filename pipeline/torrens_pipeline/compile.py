"""Compile an unzipped GTFS folder into a Torrens timetable bundle.

The bundle layout and the meaning of every column are defined in
schema/bundle.sql, which this module executes verbatim. Trips are deduplicated
into shared stop patterns and timings, which takes Adelaide's 1.8M stop-times
down to a database of under 10 MB. Walking links between stops (links.py) and
the line each trip follows (shapes.py) add about 2 MB.
"""

from __future__ import annotations

import csv
import os
import sqlite3
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

from .links import build_links
from .shapes import build_lines, read_shapes

SCHEMA_PATH = Path(__file__).resolve().parents[2] / "schema" / "bundle.sql"
SCHEMA_VERSION = 2

MODE_TRAM, MODE_TRAIN, MODE_BUS, MODE_FERRY, MODE_COACH, MODE_SCHOOL_BUS = 1, 2, 4, 8, 16, 32


@dataclass(frozen=True)
class CompileStats:
    """What went into a bundle. Used by the pipeline to validate a release."""

    schema_version: int
    feed_version: int
    feed_start: int  # YYYYMMDD
    feed_end: int  # YYYYMMDD
    stops: int
    routes: int
    services: int
    trips: int
    patterns: int
    timings: int
    links: int  # rows of the link table: two for each pair of stops
    shapes: int  # distinct route lines
    trips_with_line: int  # trips the app can draw along a line rather than straight between stops
    bundle_bytes: int


def mode_bit(route_type: int) -> int:
    """Map a GTFS route_type, basic or extended, to a stop.modes bit.

    Keep in step with Mode(routeType:) in TorrensCore/Models.swift.
    """
    if route_type in (0, 5) or 900 <= route_type < 1000:
        return MODE_TRAM
    if route_type in (1, 2, 12) or 100 <= route_type < 200 or 400 <= route_type < 700:
        return MODE_TRAIN
    if route_type == 4 or 1000 <= route_type < 1100 or route_type == 1200:
        return MODE_FERRY
    if route_type == 712:
        return MODE_SCHOOL_BUS
    if 200 <= route_type < 300 or 700 <= route_type < 800:
        return MODE_COACH
    return MODE_BUS


def parse_time(value: str) -> int:
    """'HH:MM:SS' to seconds. Hours can exceed 23 (service past midnight)."""
    hours, minutes, seconds = value.split(":")
    return int(hours) * 3600 + int(minutes) * 60 + int(seconds)


def _rows(gtfs_dir: Path, name: str):
    with open(gtfs_dir / name, newline="", encoding="utf-8-sig") as handle:
        yield from csv.DictReader(handle)


def _int_or_none(value: str | None) -> int | None:
    return int(value) if value else None


def compile_bundle(gtfs_dir: Path | str, out_path: Path | str) -> CompileStats:
    """Build the bundle at out_path from the GTFS text files in gtfs_dir.

    The output is written to a temporary file and moved into place, so a failed
    run never leaves a partial bundle behind. Identical input gives an identical
    file.
    """
    gtfs_dir, out_path = Path(gtfs_dir), Path(out_path)
    tmp_path = out_path.with_name(out_path.name + ".tmp")
    if tmp_path.exists():
        tmp_path.unlink()
    db = sqlite3.connect(tmp_path)
    try:
        stats = _build(db, gtfs_dir)
        db.commit()
        db.execute("VACUUM")
    except BaseException:
        db.close()
        tmp_path.unlink(missing_ok=True)
        raise
    db.close()
    os.replace(tmp_path, out_path)
    return CompileStats(bundle_bytes=out_path.stat().st_size, **stats)


def _build(db: sqlite3.Connection, gtfs_dir: Path) -> dict:
    db.executescript(SCHEMA_PATH.read_text(encoding="utf-8"))

    feed = next(_rows(gtfs_dir, "feed_info.txt"))
    feed_version = int(feed["feed_version"])
    feed_start, feed_end = int(feed["feed_start_date"]), int(feed["feed_end_date"])
    db.executemany(
        "INSERT INTO meta VALUES (?, ?)",
        [("feed_version", str(feed_version)), ("feed_start", str(feed_start)), ("feed_end", str(feed_end))],
    )

    # Routes get bundle-local ids in file order.
    route_ids: dict[str, int] = {}
    route_bits: dict[int, int] = {}
    for number, row in enumerate(_rows(gtfs_dir, "routes.txt"), start=1):
        route_type = int(row["route_type"])
        route_ids[row["route_id"]] = number
        route_bits[number] = mode_bit(route_type)
        db.execute(
            "INSERT INTO route VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (
                number,
                row["route_id"],
                row.get("route_short_name") or "",
                row.get("route_long_name") or "",
                route_type,
                (row.get("route_color") or "").upper() or None,
                (row.get("route_text_color") or "").upper() or None,
                int(row.get("agency_id") or 0),  # optional when the feed has one agency
            ),
        )

    services = 0
    for row in _rows(gtfs_dir, "calendar.txt"):
        days = sum(
            int(row[day]) << bit
            for bit, day in enumerate(("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"))
        )
        db.execute(
            "INSERT INTO service VALUES (?, ?, ?, ?)",
            (int(row["service_id"]), days, int(row["start_date"]), int(row["end_date"])),
        )
        services += 1
    if (gtfs_dir / "calendar_dates.txt").exists():
        db.executemany(
            "INSERT INTO service_exception VALUES (?, ?, ?)",
            ((int(r["service_id"]), int(r["date"]), int(r["exception_type"])) for r in _rows(gtfs_dir, "calendar_dates.txt")),
        )

    # Group stop_times by trip. Indexed access keeps 1.8M rows fast.
    per_trip: dict[str, list[tuple[int, int, int, int, int, str]]] = defaultdict(list)
    with open(gtfs_dir / "stop_times.txt", newline="", encoding="utf-8-sig") as handle:
        reader = csv.reader(handle)
        header = next(reader)
        col = {name: index for index, name in enumerate(header)}
        i_trip, i_arr, i_dep = col["trip_id"], col["arrival_time"], col["departure_time"]
        i_stop, i_seq = col["stop_id"], col["stop_sequence"]
        i_pickup, i_drop = col.get("pickup_type"), col.get("drop_off_type")
        i_dist = col.get("shape_dist_traveled")
        for line_number, row in enumerate(reader, start=2):
            if not row:
                continue  # a blank line, usually the last one
            if not row[i_arr] or not row[i_dep]:
                raise ValueError(f"stop_times.txt line {line_number}: missing arrival or departure time")
            pickup = int(row[i_pickup] or 0) if i_pickup is not None else 0
            drop = int(row[i_drop] or 0) if i_drop is not None else 0
            dist = row[i_dist] if i_dist is not None else ""  # kept as text: shapes.py parses it once for each line, not each trip
            per_trip[row[i_trip]].append(
                (int(row[i_seq]), int(row[i_stop]), parse_time(row[i_arr]), parse_time(row[i_dep]), pickup | (drop << 2), dist)
            )

    patterns: dict[tuple, int] = {}
    timings: dict[tuple, int] = {}
    headsigns: dict[str, int] = {}
    pattern_bits: dict[int, int] = defaultdict(int)
    trip_rows = []
    trip_lines = []  # (trip id, pattern id, GTFS shape_id, each stop's shape_dist_traveled)
    for row in _rows(gtfs_dir, "trips.txt"):
        stop_times = sorted(per_trip.get(row["trip_id"], ()))
        if not stop_times:
            continue  # a trip with no stop_times cannot be shown
        if any(a[0] == b[0] for a, b in zip(stop_times, stop_times[1:])):
            raise ValueError(f"trip {row['trip_id']} repeats a stop_sequence, so the order of its stops is unknown")
        start = stop_times[0][3]
        pattern_key = tuple((stop_id, flags) for _, stop_id, _, _, flags, _ in stop_times)
        pattern_id = patterns.setdefault(pattern_key, len(patterns) + 1)
        timing_key = (pattern_id, tuple((arr - start, dep - start) for _, _, arr, dep, _, _ in stop_times))
        timing_id = timings.setdefault(timing_key, len(timings) + 1)
        headsign_id = headsigns.setdefault(row.get("trip_headsign") or "", len(headsigns) + 1)
        route_id = route_ids[row["route_id"]]
        pattern_bits[pattern_id] |= route_bits[route_id]
        trip_rows.append(
            (int(row["trip_id"]), route_id, int(row["service_id"]), pattern_id, timing_id, start, headsign_id,
             int(row.get("direction_id") or 0))
        )
        trip_lines.append((int(row["trip_id"]), pattern_id, row.get("shape_id") or "", tuple(call[5] for call in stop_times)))

    db.executemany("INSERT INTO trip VALUES (?, ?, ?, ?, ?, ?, ?, ?)", trip_rows)
    db.executemany("INSERT INTO headsign VALUES (?, ?)", ((number, text) for text, number in headsigns.items()))
    db.executemany(
        "INSERT INTO pattern_stop VALUES (?, ?, ?, ?)",
        (
            (stop_id, pattern_id, seq, flags)
            for pattern_key, pattern_id in patterns.items()
            for seq, (stop_id, flags) in enumerate(pattern_key)
        ),
    )
    db.executemany(
        "INSERT INTO timing_offset VALUES (?, ?, ?, ?)",
        (
            (timing_id, seq, arr, dep)
            for (_, offsets), timing_id in timings.items()
            for seq, (arr, dep) in enumerate(offsets)
        ),
    )

    # Stops last: their modes come from the patterns that call at them.
    stop_modes: dict[int, int] = defaultdict(int)
    for pattern_key, pattern_id in patterns.items():
        for stop_id, _ in pattern_key:
            stop_modes[stop_id] |= pattern_bits[pattern_id]
    stop_rows = list(_rows(gtfs_dir, "stops.txt"))
    for row in stop_rows:
        if row.get("parent_station"):
            stop_modes[int(row["parent_station"])] |= stop_modes[int(row["stop_id"])]
    db.executemany(
        "INSERT INTO stop VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        (
            (
                int(row["stop_id"]),
                _int_or_none(row.get("stop_code")),
                row["stop_name"],
                row.get("stop_desc") or None,
                float(row["stop_lat"]),
                float(row["stop_lon"]),
                _int_or_none(row.get("parent_station")),
                1 if row.get("location_type") == "1" else 0,
                stop_modes[int(row["stop_id"])],
            )
            for row in stop_rows
        ),
    )

    # Walking links and route lines both need to know where the stops are.
    positions = {int(row["stop_id"]): (float(row["stop_lat"]), float(row["stop_lon"])) for row in stop_rows}
    parents = {int(row["stop_id"]): int(row["parent_station"]) for row in stop_rows if row.get("parent_station")}
    pattern_stops = {pattern_id: [stop_id for stop_id, _ in pattern_key] for pattern_key, pattern_id in patterns.items()}
    served = {stop_id for stops in pattern_stops.values() for stop_id in stops}
    link_rows = build_links(positions, served, parents)
    db.executemany("INSERT INTO link VALUES (?, ?, ?)", link_rows)

    lines = build_lines(read_shapes(gtfs_dir / "shapes.txt"), positions, pattern_stops, trip_lines)
    db.executemany("INSERT INTO shape VALUES (?, ?, ?)", lines.shapes)
    db.executemany("INSERT INTO pattern_shape VALUES (?, ?)", lines.pattern_shape)
    db.executemany("INSERT INTO trip_shape VALUES (?, ?)", lines.trip_shape)

    return {
        "schema_version": SCHEMA_VERSION,
        "feed_version": feed_version,
        "feed_start": feed_start,
        "feed_end": feed_end,
        "stops": len(stop_rows),
        "routes": len(route_ids),
        "services": services,
        "trips": len(trip_rows),
        "patterns": len(patterns),
        "timings": len(timings),
        "links": len(link_rows),
        "shapes": len(lines.shapes),
        "trips_with_line": lines.trips_with_line,
    }


if __name__ == "__main__":  # minimal entry point; the full CLI lives in __main__.py
    import sys

    print(compile_bundle(sys.argv[1], sys.argv[2]))

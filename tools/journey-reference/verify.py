"""Check journeys against the raw GTFS tables in raw.db, without using the bundle.

verify(raw_db_path, net, journey, params) returns a list of problems (empty = fine)
and, with show=True, prints the stop_times rows each leg rests on.
"""
from __future__ import annotations

import datetime as dt
import math
import sqlite3


def hms(seconds: int) -> str:
    return f"{seconds // 3600:02d}:{seconds // 60 % 60:02d}:{seconds % 60:02d}"


class Raw:
    def __init__(self, path: str):
        self.db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)

    def runs_on(self, service_id: str, date: int) -> bool:
        """calendar.txt + calendar_dates.txt, written independently of router.py."""
        d = dt.date(date // 10000, date // 100 % 100, date % 100)
        column = ("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")[d.weekday()]
        exc = self.db.execute("SELECT exception_type FROM calendar_dates WHERE service_id = ? AND date = ?",
                              (service_id, str(date))).fetchone()
        if exc:
            return exc[0] == "1"
        row = self.db.execute(f"SELECT {column}, start_date, end_date FROM calendar WHERE service_id = ?", (service_id,)).fetchone()
        return bool(row) and row[0] == "1" and int(row[1]) <= date <= int(row[2])

    def stop_times(self, trip_id: int):
        return self.db.execute(
            "SELECT stop_id, arrival_time, departure_time, pickup_type, drop_off_type, stop_sequence FROM stop_times "
            "WHERE trip_id = ? ORDER BY CAST(stop_sequence AS INTEGER)", (str(trip_id),)).fetchall()

    def trip(self, trip_id: int):
        return self.db.execute("SELECT route_id, service_id, trip_headsign, block_id FROM trips WHERE trip_id = ?", (str(trip_id),)).fetchone()

    def stop(self, stop_id: int):
        return self.db.execute("SELECT stop_name, stop_lat, stop_lon, parent_station FROM stops WHERE stop_id = ?", (str(stop_id),)).fetchone()

    def metres(self, a: int, b: int) -> float:
        _, la1, lo1, _ = self.stop(a)
        _, la2, lo2, _ = self.stop(b)
        la1, lo1, la2, lo2 = map(math.radians, map(float, (la1, lo1, la2, lo2)))
        h = math.sin((la2 - la1) / 2) ** 2 + math.cos(la1) * math.cos(la2) * math.sin((lo2 - lo1) / 2) ** 2
        return 2 * 6371008.8 * math.asin(math.sqrt(h))


def verify(raw: Raw, net, journey: dict, min_change: int, link_limit: float, show: bool = False) -> list:
    problems = []
    previous = None  # (arrival seconds on the router's clock, stop id)
    pending_walk = 0
    for leg in journey["legs"]:
        if leg["kind"] == "walk":
            a = None if leg["from"] is None else net.stop_id[leg["from"]]
            b = None if leg["to"] is None else net.stop_id[leg["to"]]
            pending_walk = leg["seconds"]
            if a is not None and b is not None:
                d = raw.metres(a, b)
                same_parent = raw.stop(a)[3] and raw.stop(a)[3] == raw.stop(b)[3]
                if d > link_limit + 1 and not same_parent:
                    problems.append(f"walk {a}->{b} is {d:.0f} m, over the limit")
                if show:
                    print(f"      walk {a} -> {b}: {d:.0f} m straight line, {leg['seconds']} s allowed")
            continue
        route_id, service_id, headsign, block = raw.trip(leg["trip"])
        rows = raw.stop_times(leg["trip"])
        a, b = rows[leg["from_seq"]], rows[leg["to_seq"]]
        board_id, alight_id = net.stop_id[leg["from"]], net.stop_id[leg["to"]]
        if show:
            print(f"      trip {leg['trip']} route {route_id} service {service_id} block {block} headsign {headsign!r}, service day {leg['date']}")
            print(f"        stop_times row seq {a[5]}: stop {a[0]} arr {a[1]} dep {a[2]} pickup_type {a[3]!r}")
            print(f"        stop_times row seq {b[5]}: stop {b[0]} arr {b[1]} dep {b[2]} drop_off_type {b[4]!r}")
        if not raw.runs_on(service_id, leg["date"]):
            problems.append(f"trip {leg['trip']}: service {service_id} does not run on {leg['date']}")
        if int(a[0]) != board_id or int(b[0]) != alight_id:
            problems.append(f"trip {leg['trip']}: stops differ ({a[0]}, {b[0]}) vs ({board_id}, {alight_id})")
        if a[2] != hms(leg["raw_dep"]) and a[2].zfill(8) != hms(leg["raw_dep"]):
            problems.append(f"trip {leg['trip']}: departure {a[2]} vs {hms(leg['raw_dep'])}")
        if b[1] != hms(leg["raw_arr"]) and b[1].zfill(8) != hms(leg["raw_arr"]):
            problems.append(f"trip {leg['trip']}: arrival {b[1]} vs {hms(leg['raw_arr'])}")
        if a[3] == "1":
            problems.append(f"trip {leg['trip']}: no pick-up at {a[0]}")
        if b[4] == "1":
            problems.append(f"trip {leg['trip']}: no set-down at {b[0]}")
        if int(b[5]) <= int(a[5]):
            problems.append(f"trip {leg['trip']}: alights before boarding")
        if previous is not None:
            need = min_change + pending_walk
            if leg["dep"] - previous[0] < need:
                problems.append(f"change before trip {leg['trip']}: {leg['dep'] - previous[0]} s, needs {need} s")
            if not pending_walk and previous[1] != board_id:
                problems.append(f"change before trip {leg['trip']}: arrives at {previous[1]}, boards at {board_id}, no walk")
            if show:
                print(f"        change: {leg['dep'] - previous[0]} s available, {need} s required")
        previous = (leg["arr"], alight_id)
        pending_walk = 0
    return problems

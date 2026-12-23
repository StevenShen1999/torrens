"""Prototype journey planner over a Torrens timetable bundle (schema version 1).

Range-RAPTOR on the bundle's own structure: a bundle *pattern* is a RAPTOR route,
a *timing* gives every trip's times as start + offset. Standard library only.

Nothing here writes to the bundle. Times inside the router are whole seconds
relative to "noon minus 12 h" of the query's Adelaide service date D (the same
zero the app's AdelaideCalendar uses), so trips of D-1 and D+1 are shifted by the
real distance between those zeros (86 400 s, or 82 800 / 90 000 s across a
daylight-saving change).
"""
from __future__ import annotations

import datetime as dt
import math
import sqlite3
import time
from array import array
from bisect import bisect_left
from collections import defaultdict
from zoneinfo import ZoneInfo

INF = 1 << 60
TZ = ZoneInfo("Australia/Adelaide")


# --------------------------------------------------------------------------- calendar

def ymd(date: int) -> dt.date:
    return dt.date(date // 10000, date // 100 % 100, date % 100)


def to_int(d: dt.date) -> int:
    return d.year * 10000 + d.month * 100 + d.day


def day_zero_epoch(date: int) -> int:
    """Epoch seconds of 'noon minus 12 hours' on an Adelaide service date."""
    d = ymd(date)
    noon = dt.datetime(d.year, d.month, d.day, 12, tzinfo=TZ)
    return int(noon.timestamp()) - 12 * 3600


def local_datetime(text: str) -> dt.datetime:
    """'2027-02-10 16:30' as Adelaide wall time."""
    return dt.datetime.strptime(text, "%Y-%m-%d %H:%M").replace(tzinfo=TZ)


def clock(epoch: int) -> str:
    return dt.datetime.fromtimestamp(epoch, TZ).strftime("%a %H:%M:%S")


# --------------------------------------------------------------------------- network

class Network:
    """Everything day-independent, read once from the bundle."""

    def __init__(self, path: str):
        t0 = time.perf_counter()
        db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
        self.path = path
        self.meta = dict(db.execute("SELECT key, value FROM meta"))

        # stops, dense index in id order
        self.stop_id, self.stop_name, self.stop_lat, self.stop_lon = [], [], [], []
        self.stop_parent_id, self.stop_is_station, self.stop_modes, self.stop_code = [], [], [], []
        for sid, name, lat, lon, parent, is_station, modes, code in db.execute(
                "SELECT id, name, lat, lon, parent, is_station, modes, code FROM stop ORDER BY id"):
            self.stop_id.append(sid); self.stop_name.append(name); self.stop_lat.append(lat); self.stop_lon.append(lon)
            self.stop_parent_id.append(parent); self.stop_is_station.append(is_station); self.stop_modes.append(modes)
            self.stop_code.append(code)
        self.index = {sid: i for i, sid in enumerate(self.stop_id)}
        self.n_stops = len(self.stop_id)
        self.children = defaultdict(list)
        for i, parent in enumerate(self.stop_parent_id):
            if parent is not None:
                self.children[parent].append(i)

        # patterns: ordered stops and flags
        n_pat = db.execute("SELECT MAX(pattern_id) FROM pattern_stop").fetchone()[0]
        self.p_stops = [[] for _ in range(n_pat + 1)]
        self.p_board = [[] for _ in range(n_pat + 1)]
        self.p_alight = [[] for _ in range(n_pat + 1)]
        index = self.index
        for stop, pattern, flags in db.execute("SELECT stop_id, pattern_id, flags FROM pattern_stop ORDER BY pattern_id, seq"):
            self.p_stops[pattern].append(index[stop])
            self.p_board[pattern].append(flags & 3 != 1)
            self.p_alight[pattern].append((flags >> 2) & 3 != 1)

        # timings: offsets from the trip's start
        n_tim = db.execute("SELECT MAX(timing_id) FROM timing_offset").fetchone()[0]
        self.t_arr = [[] for _ in range(n_tim + 1)]
        self.t_dep = [[] for _ in range(n_tim + 1)]
        for timing, arr, dep in db.execute("SELECT timing_id, arr, dep FROM timing_offset ORDER BY timing_id, seq"):
            self.t_arr[timing].append(arr)
            self.t_dep[timing].append(dep)

        # trips grouped by service
        self.trips_by_service = defaultdict(list)  # service -> [(pattern, start, timing, trip_id)]
        self.trip_route, self.trip_headsign = {}, {}
        self.n_trips = 0
        for tid, route, service, pattern, timing, start, headsign in db.execute(
                "SELECT id, route, service, pattern, timing, start, headsign FROM trip"):
            self.trips_by_service[service].append((pattern, start, timing, tid))
            self.trip_route[tid] = route
            self.trip_headsign[tid] = headsign
            self.n_trips += 1

        self.services = list(db.execute('SELECT id, days, start, "end" FROM service'))
        self.exceptions = defaultdict(dict)  # date -> {service: type}
        for service, date, kind in db.execute("SELECT service_id, date, type FROM service_exception"):
            self.exceptions[date][service] = kind
        self.route = {r[0]: r[1:] for r in db.execute("SELECT id, gtfs_id, short, long, type FROM route")}
        self.headsign = dict(db.execute("SELECT id, text FROM headsign"))
        db.close()
        self.load_seconds = time.perf_counter() - t0
        self.links = [[] for _ in range(self.n_stops)]
        self.link_limit = 0
        self._fifo_gap = {}

    # ---- sizes

    def packed_bytes(self) -> dict:
        """Bytes the routing data takes as flat 32-bit arrays (what a Swift port would hold)."""
        ps = sum(len(p) for p in self.p_stops)
        to = sum(len(t) for t in self.t_arr)
        return {
            "pattern stops (stop:int32 + flags:uint8)": ps * 5,
            "pattern index (offset:int32)": len(self.p_stops) * 4,
            "timing offsets (arr,dep: int32 each)": to * 8,
            "timing index (offset:int32)": len(self.t_arr) * 4,
            "trips (id,start,timing: int32; pattern,service,route: int16)": self.n_trips * 18,
            "stop -> (pattern,seq) (int16 each) + index": ps * 4 + self.n_stops * 4,
            "stop coordinates + parent (float32 x2, int32)": self.n_stops * 12,
            "walk links (to:int16, seconds:int16) + index": sum(len(l) for l in self.links) * 4 + self.n_stops * 4,
        }

    # ---- services

    def active_services(self, date: int) -> set:
        """Same rule as the app's SQL: calendar window and weekday bit, minus type 2, plus type 1."""
        weekday = ymd(date).weekday()
        exc = self.exceptions.get(date, {})
        act = {sid for sid, days, start, end in self.services
               if start <= date <= end and (days >> weekday) & 1 and exc.get(sid) != 2}
        act.update(sid for sid, kind in exc.items() if kind == 1)
        return act

    # ---- places

    def place_stops(self, place_id: int) -> list:
        """Dense indexes of the stops of a place: itself plus its children."""
        out = [self.index[place_id]] if place_id in self.index else []
        return out + self.children.get(place_id, [])

    def find(self, text: str, limit: int = 20):
        text = text.lower()
        return [(self.stop_id[i], self.stop_name[i], self.stop_modes[i], self.stop_is_station[i])
                for i in range(self.n_stops)
                if self.stop_parent_id[i] is None and self.stop_modes[i] and text in self.stop_name[i].lower()][:limit]

    # ---- walking links

    def distance(self, a: int, b: int) -> float:
        la1, lo1, la2, lo2 = map(math.radians, (self.stop_lat[a], self.stop_lon[a], self.stop_lat[b], self.stop_lon[b]))
        h = math.sin((la2 - la1) / 2) ** 2 + math.cos(la1) * math.cos(la2) * math.sin((lo2 - lo1) / 2) ** 2
        return 2 * 6371008.8 * math.asin(math.sqrt(h))

    def build_links(self, limit_m: float, seconds_per_metre: float = 1.0) -> float:
        """Straight-line links between served stops within limit_m, plus every pair
        of platforms of one station whatever their distance. Returns build seconds."""
        t0 = time.perf_counter()
        served = [i for i in range(self.n_stops) if self.stop_modes[i] and not self.stop_is_station[i]]
        links = [[] for _ in range(self.n_stops)]
        seen = set()
        if limit_m > 0:
            cell = max(limit_m, 50.0)
            mlat, mlon = 111195.0, 111195.0 * math.cos(math.radians(-34.9))
            grid = defaultdict(list)
            for s in served:
                grid[(int(self.stop_lat[s] * mlat // cell), int(self.stop_lon[s] * mlon // cell))].append(s)
            for (cy, cx), members in grid.items():
                for dy in (-1, 0, 1):
                    for dx in (-1, 0, 1):
                        for b in grid.get((cy + dy, cx + dx), ()):
                            for a in members:
                                if a < b:
                                    d = self.distance(a, b)
                                    if d <= limit_m:
                                        seen.add((a, b))
                                        w = int(math.ceil(d * seconds_per_metre))
                                        links[a].append((b, w, int(d)))
                                        links[b].append((a, w, int(d)))
        for kids in self.children.values():  # platforms of one station always connect
            for i, a in enumerate(kids):
                for b in kids[i + 1:]:
                    if (min(a, b), max(a, b)) not in seen:
                        d = self.distance(a, b)
                        w = int(math.ceil(d * seconds_per_metre))
                        links[a].append((b, w, int(d)))
                        links[b].append((a, w, int(d)))
        self.links, self.link_limit = links, limit_m
        return time.perf_counter() - t0

    def load_links(self, seconds_per_metre: float = 1.0) -> bool:
        """Use the bundle's own `link` table (schema version 2), so walking times
        are exactly the app's: whole metres times seconds_per_metre. Returns
        False, leaving the links alone, when the bundle has no such table."""
        db = sqlite3.connect(f"file:{self.path}?mode=ro", uri=True)
        try:
            if not db.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'link'").fetchone():
                return False
            links = [[] for _ in range(self.n_stops)]
            for a, b, metres in db.execute("SELECT from_stop, to_stop, metres FROM link"):
                links[self.index[a]].append((self.index[b], int(math.ceil(metres * seconds_per_metre)), metres))
            self.links, self.link_limit = links, None
            return True
        finally:
            db.close()

    # ---- overtaking

    def fifo_gap(self, ta: int, tb: int) -> int:
        """Smallest start(b) - start(a) for which a trip with timing tb never runs
        ahead of one with timing ta at any stop (arrivals and departures)."""
        key = (ta, tb)
        gap = self._fifo_gap.get(key)
        if gap is None:
            gap = max(max(x - y for x, y in zip(self.t_arr[ta], self.t_arr[tb])),
                      max(x - y for x, y in zip(self.t_dep[ta], self.t_dep[tb])))
            self._fifo_gap[key] = gap
        return gap


# --------------------------------------------------------------------------- one query day

class Route:
    __slots__ = ("pattern", "stops", "board", "alight", "starts", "tdep", "tarr", "trip_ids", "day_of", "timing")


class Day:
    """The trips that can matter to a query on Adelaide date D: service days D-1
    (only trips still running after D's zero), D, D+1 and D+2, merged per pattern
    and split into lanes in which no trip overtakes another. A board looks 30
    hours ahead, so one that starts in the evening reaches into D+2."""

    def __init__(self, net: Network, date: int, days=(-1, 0, 1, 2)):
        t0 = time.perf_counter()
        self.net, self.date = net, date
        self.zero = day_zero_epoch(date)
        d = ymd(date)
        self.dates = [to_int(d + dt.timedelta(days=o)) for o in days]
        self.shift = [day_zero_epoch(x) - self.zero for x in self.dates]
        per_pattern = defaultdict(list)
        t_arr = net.t_arr
        self.active_trips = 0
        # The earliest moment a query on this date can ask about: local midnight.
        # Usually 0; -3600 on the day clocks go back, whose zero is 01:00 wall time.
        floor = int(dt.datetime(d.year, d.month, d.day, tzinfo=TZ).timestamp()) - self.zero
        for di, (date_i, shift) in enumerate(zip(self.dates, self.shift)):
            for service in net.active_services(date_i):
                for pattern, start, timing, tid in net.trips_by_service.get(service, ()):
                    begin = start + shift
                    if begin + t_arr[timing][-1] < floor:
                        continue  # finished before the query date began
                    per_pattern[pattern].append((begin, timing, tid, di))
                    self.active_trips += 1

        self.routes = []
        self.stop_routes = [[] for _ in range(net.n_stops)]
        self.patterns_split = 0
        self.overtakes = 0
        for pattern, trips in per_pattern.items():
            trips.sort()
            lanes = []
            for trip in trips:
                for lane in lanes:
                    last = lane[-1]
                    if last[1] == trip[1] or trip[0] - last[0] >= net.fifo_gap(last[1], trip[1]):
                        lane.append(trip)
                        break
                else:
                    lanes.append([trip])
            if len(lanes) > 1:
                self.patterns_split += 1
                self.overtakes += sum(len(l) for l in lanes[1:])
            stops = net.p_stops[pattern]
            for lane in lanes:
                r = Route()
                r.pattern, r.stops, r.board, r.alight = pattern, stops, net.p_board[pattern], net.p_alight[pattern]
                r.starts = [t[0] for t in lane]
                r.timing = [t[1] for t in lane]
                r.tdep = [net.t_dep[t[1]] for t in lane]
                r.tarr = [t_arr[t[1]] for t in lane]
                r.trip_ids = [t[2] for t in lane]
                r.day_of = [t[3] for t in lane]
                number = len(self.routes)
                self.routes.append(r)
                for pos, s in enumerate(stops):
                    self.stop_routes[s].append((number, pos))
        self.build_seconds = time.perf_counter() - t0


# --------------------------------------------------------------------------- search

class Params:
    def __init__(self, max_rides=3, min_change=120, access_walk=False, window=7200, penalty=300,
                 slow_factor=2.0, slow_slack=1800):
        self.max_rides = max_rides      # rides = changes + 1
        self.min_change = min_change    # seconds added to every change, on top of any walk
        self.access_walk = access_walk  # may the journey start or end with a walk link
        self.window = window            # seconds of departures one range search covers
        self.penalty = penalty          # seconds an extra change must save to be listed
        self.slow_factor = slow_factor  # a listed journey takes at most slow_factor x the quickest known
        self.slow_slack = slow_slack    # ... plus this many seconds (None for slow_factor = no such rule)


def _first_trip(route: Route, pos: int, t: int) -> int:
    """Index of the first trip of the route leaving position pos at or after t."""
    starts, tdep = route.starts, route.tdep
    lo, hi = 0, len(starts)
    while lo < hi:
        mid = (lo + hi) >> 1
        if starts[mid] + tdep[mid][pos] < t:
            lo = mid + 1
        else:
            hi = mid
    return lo


def departure_events(day: Day, origins: dict, t_from: int, t_to: int) -> list:
    """Distinct times one could leave the origin place to board something, latest first."""
    events = set()
    for o, access in origins.items():
        for number, pos in day.stop_routes[o]:
            route = day.routes[number]
            if not route.board[pos] or pos == len(route.stops) - 1:
                continue
            starts, tdep = route.starts, route.tdep
            j = _first_trip(route, pos, t_from + access)
            while j < len(starts):
                dep = starts[j] + tdep[j][pos]
                if dep - access > t_to:
                    break
                events.add(dep - access)
                j += 1
    return sorted(events, reverse=True)


class Search:
    """Range-RAPTOR state. Labels survive from one departure time to the next
    (processed latest first), which is what makes the range search cheap."""

    def __init__(self, day: Day, origins: dict, targets: dict, params: Params):
        self.day, self.net, self.origins, self.targets, self.p = day, day.net, origins, targets, params
        n, k = day.net.n_stops, params.max_rides + 1
        self.arr = [[INF] * n for _ in range(k)]      # arrival by vehicle with <= k rides
        self.ready = [[INF] * n for _ in range(k)]    # earliest boarding time after <= k rides
        self.par_arr = [[None] * n for _ in range(k)]
        self.par_ready = [[None] * n for _ in range(k)]
        self.best = [INF] * k                          # best arrival at the destination with <= k rides
        self.journeys = []
        self.route_scans = 0
        self.stop_visits = 0

    def run(self, tau: int):
        day, net, p = self.day, self.net, self.p
        arr, ready, par_arr, par_ready, best = self.arr, self.ready, self.par_arr, self.par_ready, self.best
        routes, stop_routes, links, targets = day.routes, day.stop_routes, net.links, self.targets
        min_change = p.min_change
        marked = []
        touched_ready, touched_arr = set(), set()
        r0 = ready[0]
        for o, access in self.origins.items():
            if tau + access < r0[o]:
                r0[o] = tau + access
                par_ready[0][o] = (-1, 0, access)
                marked.append(o)
                touched_ready.add(o)
        found = []
        for k in range(1, p.max_rides + 1):
            if not marked:
                break
            # a label with fewer rides is also a label with more
            prev_r, cur_r, prev_a, cur_a = ready[k - 1], ready[k], arr[k - 1], arr[k]
            for s in touched_ready:
                if prev_r[s] < cur_r[s]:
                    cur_r[s] = prev_r[s]
                    par_ready[k][s] = par_ready[k - 1][s]
            for s in touched_arr:
                if prev_a[s] < cur_a[s]:
                    cur_a[s] = prev_a[s]
                    par_arr[k][s] = par_arr[k - 1][s]
            if best[k - 1] < best[k]:
                best[k] = best[k - 1]
            bound = best[k]

            queue = {}
            for s in marked:
                for number, pos in stop_routes[s]:
                    q = queue.get(number)
                    if q is None or pos < q:
                        queue[number] = pos
            improved = []
            pa = par_arr[k]
            hit = None
            for number, first in queue.items():
                route = routes[number]
                stops, board, alight = route.stops, route.board, route.alight
                starts, tdep, tarr = route.starts, route.tdep, route.tarr
                cur = -1
                cur_start = 0
                cur_arr = cur_dep = None
                board_pos = -1
                self.route_scans += 1
                for i in range(first, len(stops)):
                    s = stops[i]
                    if cur >= 0:
                        a = cur_start + cur_arr[i]
                        if a < cur_a[s] and a < bound and alight[i]:
                            cur_a[s] = a
                            pa[s] = (number, cur, board_pos, i, k)
                            improved.append(s)
                            egress = targets.get(s)
                            if egress is not None and a + egress < bound:
                                bound = a + egress
                                hit = s
                    t = prev_r[s]
                    if t < bound and board[i]:
                        if cur < 0:
                            j = _first_trip(route, i, t)
                            if j < len(starts):
                                cur = j
                            else:
                                continue
                        elif t <= cur_start + cur_dep[i]:
                            j = cur
                            while j > 0 and starts[j - 1] + tdep[j - 1][i] >= t:
                                j -= 1
                            if j == cur:
                                continue
                            cur = j
                        else:
                            continue
                        cur_start, cur_arr, cur_dep, board_pos = starts[cur], tarr[cur], tdep[cur], i
                self.stop_visits += len(stops) - first

            if hit is not None:
                best[k] = bound
                found.append((k, hit))
            # changes: wait at the same stop, or walk one link
            marked = []
            pr = par_ready[k]
            for s in set(improved):
                touched_arr.add(s)
                a = cur_a[s]
                if a >= bound:
                    continue  # cannot lead anywhere that beats the best arrival so far
                t = a + min_change
                if t < cur_r[s]:
                    cur_r[s] = t
                    pr[s] = (s, k, 0)
                    marked.append(s)
                    touched_ready.add(s)
                for s2, walk, _ in links[s]:
                    t = a + walk + min_change
                    if t < cur_r[s2]:
                        cur_r[s2] = t
                        pr[s2] = (s, k, walk)
                        marked.append(s2)
                        touched_ready.add(s2)
        for k, s in found:
            self.journeys.append(self.extract(k, s))

    def extract(self, k: int, s: int) -> dict:
        day, net = self.day, self.net
        legs = []
        egress = self.targets[s]
        end = self.arr[k][s] + egress
        if egress:
            legs.append({"kind": "walk", "from": s, "to": None, "seconds": egress})
        rides = 0
        while True:
            number, trip, bpos, apos, kr = self.par_arr[k][s]
            route = day.routes[number]
            b = route.stops[bpos]
            legs.append({
                "kind": "ride", "trip": route.trip_ids[trip], "date": day.dates[route.day_of[trip]],
                "from": b, "to": s, "from_seq": bpos, "to_seq": apos,
                "dep": route.starts[trip] + route.tdep[trip][bpos], "arr": route.starts[trip] + route.tarr[trip][apos],
                "raw_dep": route.starts[trip] - day.shift[route.day_of[trip]] + route.tdep[trip][bpos],
                "raw_arr": route.starts[trip] - day.shift[route.day_of[trip]] + route.tarr[trip][apos],
            })
            rides += 1
            src, k_src, walk = self.par_ready[kr - 1][b]
            if src == -1:
                if walk:
                    legs.append({"kind": "walk", "from": None, "to": b, "seconds": walk})
                start = legs[-1 if not walk else -2]["dep"] - walk
                break
            if walk:
                legs.append({"kind": "walk", "from": src, "to": b, "seconds": walk})
            s, k = src, k_src
        legs.reverse()
        return {"dep": start, "arr": end, "rides": rides, "legs": legs,
                "walk": sum(l["seconds"] for l in legs if l["kind"] == "walk")}


def endpoints(net: Network, origin_place: int, dest_place: int, params: Params):
    origins = {s: 0 for s in net.place_stops(origin_place) if not net.stop_is_station[s]}
    targets = {s: 0 for s in net.place_stops(dest_place) if not net.stop_is_station[s]}
    if params.access_walk:
        # The other end's own stops are not a walk away: walking to the
        # destination's stop to board there, or riding back to the origin's
        # stop to walk from it, is no journey.
        for ends, others in ((origins, set(targets)), (targets, set(origins))):
            own = list(ends)
            for s in own:
                for s2, walk, _ in net.links[s]:
                    if s2 not in own and s2 not in others and walk < ends.get(s2, INF):
                        ends[s2] = walk
    return origins, targets


def earliest_arrival(day: Day, origin_place: int, dest_place: int, t: int, params: Params):
    """One RAPTOR run from time t: the earliest arrival for each number of rides."""
    origins, targets = endpoints(day.net, origin_place, dest_place, params)
    search = Search(day, origins, targets, params)
    search.run(t)
    return search


def board(day: Day, origin_place: int, dest_place: int, t: int, n: int, params: Params,
          horizon: int = 30 * 3600, first_events: int = 24):
    """The next n sensible journeys leaving at or after t.

    Range search over successive windows. A window is the next `first_events`
    departure events (doubling each time), not a fixed span of time, so a busy
    stop costs about the same as a quiet one. Before a window's own events the
    search runs once from the window's end: that "closing" run finds, for each
    number of rides, the best arrival of anything leaving later, so every
    journey the window emits is already known not to be beaten by a later one
    and the list is final as soon as it holds n rows.
    Returns (journeys, stats)."""
    net = day.net
    origins, targets = endpoints(net, origin_place, dest_place, params)
    stats = {"windows": 0, "events": 0, "route_scans": 0, "raw": 0}
    emitted, kept = [], []
    start, limit, budget = t, t + horizon, first_events
    while start < limit:
        # gather the next `budget` events, looking further ahead in growing slices
        events, span = [], 3600
        while True:
            end = min(start + span, limit)
            events = departure_events(day, origins, start, end - 1)
            if len(events) >= budget or end >= limit:
                break
            span *= 2
        if len(events) > budget:
            end = events[-budget] + 1  # events are latest first
            events = events[-budget:]
        stats["windows"] += 1
        stats["events"] += len(events)
        search = Search(day, origins, targets, params)
        # The closing run, also at the board's own end: what leaves after it
        # can beat a row of this board.
        search.run(end)
        closing, search.journeys = search.journeys, []
        for tau in events:
            search.run(tau)
        # Drawn out or not is settled against what is known by the end of a
        # journey's own window, so a longer list has the same rows as a shorter one.
        mark_drawn_out(search.journeys, emitted + search.journeys + closing, params)
        emitted += search.journeys
        stats["route_scans"] += search.route_scans
        kept = [j for j in sensible(emitted, params.penalty, closing) if not j["slow"]]
        if len(kept) >= n or not closing:
            break  # enough rows, or nothing at all leaves after this window
        start, budget = end, budget * 2
    stats["raw"] = len(emitted)
    return kept[:n], stats


def sensible(journeys: list, penalty: int, later: list = ()) -> list:
    """Drop a journey if another leaves no earlier and is no worse on
    arrival + penalty per ride. Ties keep the one with fewer rides, then less walking.
    `later` holds journeys known to leave after all of `journeys`: they can knock
    rows out but are not listed themselves."""
    def cost(j):
        return j["arr"] + penalty * j["rides"]
    order = sorted(journeys, key=lambda j: (-j["dep"], cost(j), j["rides"], j["walk"]))
    kept, best_cost = [], min((cost(j) for j in later), default=INF)
    for j in order:  # latest departure first
        c = cost(j)
        if c < best_cost:
            kept.append(j)
            best_cost = c
    kept.reverse()
    return kept


def mark_drawn_out(journeys: list, known: list, params: Params) -> None:
    """Mark the journeys that take far longer than the quickest one known (for
    example the last train tonight plus a five-hour wait for the first bus tomorrow)."""
    quickest = min((j["arr"] - j["dep"] for j in known), default=None)
    for j in journeys:
        j["slow"] = (quickest is not None and params.slow_factor is not None
                     and j["arr"] - j["dep"] > params.slow_factor * quickest + params.slow_slack)


def pareto3(journeys: list) -> list:
    """Classic three-criteria Pareto set: departure, arrival, rides."""
    out = []
    for j in journeys:
        if not any(o is not j and o["dep"] >= j["dep"] and o["arr"] <= j["arr"] and o["rides"] <= j["rides"]
                   and (o["dep"], o["arr"], o["rides"]) != (j["dep"], j["arr"], j["rides"]) for o in journeys):
            out.append(j)
    return sorted(out, key=lambda j: (j["dep"], j["arr"]))


# --------------------------------------------------------------------------- output

def describe(day: Day, journey: dict) -> str:
    net, zero = day.net, day.zero
    lines = [f"  leave {clock(zero + journey['dep'])}  arrive {clock(zero + journey['arr'])}  "
             f"({(journey['arr'] - journey['dep']) // 60} min, {journey['rides'] - 1} change(s), walk {journey['walk']} s)"]
    for leg in journey["legs"]:
        if leg["kind"] == "walk":
            a = "origin" if leg["from"] is None else f"{net.stop_id[leg['from']]} {net.stop_name[leg['from']]}"
            b = "destination" if leg["to"] is None else f"{net.stop_id[leg['to']]} {net.stop_name[leg['to']]}"
            lines.append(f"    walk {leg['seconds']} s  {a} -> {b}")
        else:
            gtfs_id, short, _, rtype = net.route[net.trip_route[leg["trip"]]]
            mode = {0: "tram", 2: "train", 3: "bus", 4: "ferry"}.get(rtype, "coach" if rtype != 712 else "school bus")
            lines.append(
                f"    {mode} {short or gtfs_id} to {net.headsign[net.trip_headsign[leg['trip']]]!r} "
                f"(trip {leg['trip']}, service day {leg['date']}): "
                f"{clock(zero + leg['dep'])} stop {net.stop_id[leg['from']]} {net.stop_name[leg['from']]!r} -> "
                f"{clock(zero + leg['arr'])} stop {net.stop_id[leg['to']]} {net.stop_name[leg['to']]!r}")
    return "\n".join(lines)


# --------------------------------------------------------------------------- the app's direct query, ported

DIRECT_SQL = """
WITH active(id) AS (
  SELECT id FROM service
  WHERE start <= :date AND "end" >= :date AND (days >> :weekday) & 1 = 1
    AND id NOT IN (SELECT service_id FROM service_exception WHERE date = :date AND type = 2)
  UNION
  SELECT service_id FROM service_exception WHERE date = :date AND type = 1
)
SELECT t.id, t.start + oa.dep AS dep, t.start + ob.arr AS arr, sa.id, sb.id,
       MIN((t.start + oa.dep) * 1000000 + t.start + ob.arr)
FROM pattern_stop pa
JOIN pattern_stop pb ON pb.pattern_id = pa.pattern_id AND pb.seq > pa.seq
JOIN trip t ON t.pattern = pa.pattern_id
JOIN timing_offset oa ON oa.timing_id = t.timing AND oa.seq = pa.seq
JOIN timing_offset ob ON ob.timing_id = t.timing AND ob.seq = pb.seq
JOIN stop sa ON sa.id = pa.stop_id
JOIN stop sb ON sb.id = pb.stop_id
WHERE pa.stop_id IN ({origins})
  AND pb.stop_id IN ({destinations})
  AND (pa.flags & 3) <> 1 AND ((pb.flags >> 2) & 3) <> 1
  AND t.service IN (SELECT id FROM active)
  AND t.start + oa.dep >= :threshold
GROUP BY t.id
ORDER BY dep, arr, t.id
LIMIT :limit
"""


def direct_departures(path: str, origin_place: int, dest_place: int, after_epoch: int, limit: int, search_days: int = 7):
    """SQLiteTimetable.departures in Python: same SQL, same day loop. Returns
    [(trip_id, service_date, dep_epoch, arr_epoch, board_stop_id, alight_stop_id)]."""
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    ids = lambda place: [r[0] for r in db.execute("SELECT id FROM stop WHERE id = ?1 OR parent = ?1", (place,))]
    origins, destinations = ids(origin_place), ids(dest_place)
    valid_to = int(db.execute("SELECT value FROM meta WHERE key = 'feed_end'").fetchone()[0])
    today = dt.datetime.fromtimestamp(after_epoch, TZ).date()
    sql = DIRECT_SQL.format(origins=",".join(map(str, origins)), destinations=",".join(map(str, destinations)))
    found = []
    for offset in range(-1, search_days):
        d = today + dt.timedelta(days=offset)
        date = to_int(d)
        if date > valid_to:
            break
        zero = day_zero_epoch(date)
        if len(found) >= limit and found[limit - 1][2] <= zero:
            break
        for tid, dep, arr, sa, sb, _ in db.execute(sql, {"date": date, "weekday": d.weekday(),
                                                         "threshold": after_epoch - zero, "limit": limit}):
            found.append((tid, date, zero + dep, zero + arr, sa, sb))
        found.sort(key=lambda r: (r[2], r[3], r[1], r[0]))
    db.close()
    return found[:limit]

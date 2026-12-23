"""Walking links between stops, for journeys that change vehicle.

A link joins two stops a passenger can walk between: any two served stops
within LINK_METRES of each other in a straight line, and the platforms of one
station whatever their distance. The journey planner on the phone reads them
from the bundle's `link` table (schema/bundle.sql).

The same definition as Network.build_links in tools/journey-reference/router.py,
which the Swift planner is checked against.
"""

from __future__ import annotations

import math
from collections import defaultdict
from collections.abc import Iterable, Mapping

LINK_METRES = 400
EARTH_RADIUS_M = 6371008.8


def distance_m(a: tuple[float, float], b: tuple[float, float]) -> float:
    """Great-circle distance in metres between two (lat, lon) points in degrees."""
    lat1, lon1, lat2, lon2 = map(math.radians, (a[0], a[1], b[0], b[1]))
    h = math.sin((lat2 - lat1) / 2) ** 2 + math.cos(lat1) * math.cos(lat2) * math.sin((lon2 - lon1) / 2) ** 2
    return 2 * EARTH_RADIUS_M * math.asin(math.sqrt(h))


def build_links(
    positions: Mapping[int, tuple[float, float]],
    served: Iterable[int],
    parents: Mapping[int, int],
    limit_m: float = LINK_METRES,
) -> list[tuple[int, int, int]]:
    """Rows for the `link` table: (from_stop, to_stop, metres), sorted, both directions.

    positions  stop id -> (lat, lon) in degrees.
    served     ids of the stops a trip calls at. A stop with no position is skipped.
    parents    stop id -> its parent station's id, for stops that have one.

    Two served stops are linked when they are at most limit_m apart, and always
    when they share a parent station. `metres` is the distance rounded down, so
    a pair 400.4 m apart is not linked although its whole metres are 400.
    """
    stops = sorted(stop for stop in set(served) if stop in positions)
    pairs: dict[tuple[int, int], int] = {}

    if stops and limit_m > 0:
        # A grid in degrees whose cells are at least limit_m across everywhere the
        # stops are, so every stop within reach of another is in one of the nine
        # cells around it. Longitude cells are sized for the stop nearest a pole.
        margin = 1.01
        cell_lat = math.degrees(limit_m / EARTH_RADIUS_M) * margin
        widest = max(abs(positions[stop][0]) for stop in stops)
        cell_lon = cell_lat / max(math.cos(math.radians(widest)), 1e-6)
        grid: dict[tuple[int, int], list[int]] = defaultdict(list)
        for stop in stops:
            lat, lon = positions[stop]
            grid[(math.floor(lat / cell_lat), math.floor(lon / cell_lon))].append(stop)
        for (row, column), members in grid.items():
            for d_row in (-1, 0, 1):
                for d_column in (-1, 0, 1):
                    for b in grid.get((row + d_row, column + d_column), ()):
                        for a in members:
                            if a < b:
                                metres = distance_m(positions[a], positions[b])
                                if metres <= limit_m:
                                    pairs[(a, b)] = int(metres)

    platforms: dict[int, list[int]] = defaultdict(list)
    for stop in stops:
        if stop in parents:
            platforms[parents[stop]].append(stop)
    for siblings in platforms.values():
        for index, a in enumerate(siblings):
            for b in siblings[index + 1 :]:
                if (a, b) not in pairs:
                    pairs[(a, b)] = int(distance_m(positions[a], positions[b]))

    rows = [(a, b, metres) for (a, b), metres in pairs.items()]
    rows += [(b, a, metres) for (a, b), metres in pairs.items()]
    rows.sort()
    return rows

"""Route lines: where each trip runs between its stops, from the feed's shapes.txt.

The app draws a ride on the map from the bundle's `shape`, `pattern_shape` and
`trip_shape` tables (schema/bundle.sql). A stored line is the feed's shape with
a vertex placed at every stop of the pattern, simplified, and rounded to 1e-5
degrees, so the piece between any two stops is a slice of its points.

Upstream shapes have faults this module has to live with: shape_dist_traveled
orders the points but is not always a true length, lines can jump kilometres
in one step, loops pass the same stop twice, and some stops sit well off their
line. So a stop is first placed by its distance, never by the nearest point of
the whole line, and only then moved to the nearest point close by.
"""

from __future__ import annotations

import csv
import math
from bisect import bisect_left, bisect_right
from collections import Counter, defaultdict
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import dataclass, field
from pathlib import Path

TOLERANCE_M = 2.0  # simplification: no dropped vertex is further than this from the kept line
SNAP_WINDOW_M = 300.0  # how far along the line a stop may move from where its distance puts it
SCALE = 100_000  # stored coordinates are whole multiples of 1e-5 degrees, about 1 m

_M_PER_DEG_LAT = 111_132.0  # near 35 S; only used to compare distances over a few hundred metres
_EPSILON = 1e-9

Point = tuple[float, float, float]  # lat, lon, shape_dist_traveled


def _m_per_deg_lon(lat: float) -> float:
    return 111_320.0 * math.cos(math.radians(lat))


# ---- reading shapes.txt -----------------------------------------------------


def read_shapes(path: Path | str) -> dict[str, list[Point]]:
    """shape_id -> its points in shape_pt_sequence order, for every usable shape.

    A shape is left out when it has fewer than two points, a point without a
    position or a distance, or distances that go backwards: its trips then
    have no line. A missing file gives no shapes.
    """
    path = Path(path)
    if not path.exists():
        return {}
    raw: dict[str, list[tuple[int, float, float, float]]] = defaultdict(list)
    broken: set[str] = set()
    with open(path, newline="", encoding="utf-8-sig") as handle:
        reader = csv.reader(handle)
        header = next(reader, None)
        if header is None:
            return {}
        col = {name: index for index, name in enumerate(header)}
        if any(name not in col for name in ("shape_id", "shape_pt_lat", "shape_pt_lon", "shape_pt_sequence", "shape_dist_traveled")):
            return {}  # without distances the stops cannot be placed
        i_id, i_lat, i_lon = col["shape_id"], col["shape_pt_lat"], col["shape_pt_lon"]
        i_seq, i_dist = col["shape_pt_sequence"], col["shape_dist_traveled"]
        for row in reader:
            if not row:
                continue
            try:
                lat, lon, dist = float(row[i_lat]), float(row[i_lon]), float(row[i_dist])
                if not (-90.0 <= lat <= 90.0 and -180.0 <= lon <= 180.0 and 0.0 <= dist < math.inf):
                    raise ValueError
                raw[row[i_id]].append((int(row[i_seq]), lat, lon, dist))
            except (ValueError, IndexError):
                broken.add(row[i_id] if len(row) > i_id else "")
    shapes = {}
    for shape_id, rows in raw.items():
        if shape_id in broken or len(rows) < 2:
            continue
        rows.sort()
        if any(a[3] > b[3] for a, b in zip(rows, rows[1:])):
            continue
        shapes[shape_id] = [(lat, lon, dist) for _, lat, lon, dist in rows]
    return shapes


# ---- geometry ---------------------------------------------------------------


def _segment_distance(
    px: float, py: float, ax: float, ay: float, bx: float, by: float, low: float = 0.0, high: float = 1.0
) -> tuple[float, float]:
    """Distance from P to the segment AB, and where on it the closest point is (0 at A, 1 at B).

    With low and high, only the part of AB between those two fractions counts.
    """
    dx, dy = bx - ax, by - ay
    length2 = dx * dx + dy * dy
    if length2 == 0.0:
        return math.hypot(px - ax, py - ay), low
    t = ((px - ax) * dx + (py - ay) * dy) / length2
    t = low if t < low else high if t > high else t
    return math.hypot(px - (ax + t * dx), py - (ay + t * dy)), t


def simplify(xy: Sequence[tuple[float, float]], tolerance: float, keep: Iterable[int] = ()) -> list[int]:
    """Douglas-Peucker: the indexes of the points of xy (in metres) to keep.

    The first and last point and every index in `keep` always survive. Every
    dropped point is within `tolerance` of the line through the kept ones.
    """
    n = len(xy)
    if n <= 2:
        return list(range(n))
    anchors = sorted({0, n - 1, *keep})
    kept = [False] * n
    for index in anchors:
        kept[index] = True
    stack = list(zip(anchors, anchors[1:]))
    while stack:
        a, b = stack.pop()
        if b - a < 2:
            continue
        ax, ay = xy[a]
        bx, by = xy[b]
        worst, index = -1.0, -1
        for i in range(a + 1, b):
            distance, _ = _segment_distance(xy[i][0], xy[i][1], ax, ay, bx, by)
            if distance > worst:
                worst, index = distance, i
        if worst > tolerance:
            kept[index] = True
            stack.append((a, index))
            stack.append((index, b))
    return [i for i in range(n) if kept[i]]


def _place_stops(points: Sequence[Point], xy, cum, stops_xy, dists: Sequence[float]) -> list[tuple[int, float]]:
    """Where each stop sits on the line: (segment index, fraction along it), never going backwards.

    A stop starts where its shape_dist_traveled puts it, then moves to the
    nearest point of the line no more than SNAP_WINDOW_M from there along the
    line. Of two equally near points, the earlier one wins.
    """
    dist_list = [point[2] for point in points]
    last_segment = len(points) - 2
    placed = []
    previous = (0, 0.0)
    for (px, py), dist in zip(stops_xy, dists):
        i = max(0, min(bisect_right(dist_list, dist) - 1, last_segment))
        a, b = dist_list[i], dist_list[i + 1]
        t = 0.0 if b == a else min(1.0, max(0.0, (dist - a) / (b - a)))
        here = cum[i] + t * (cum[i + 1] - cum[i])
        first, last = here - SNAP_WINDOW_M, here + SNAP_WINDOW_M
        best = (math.inf, i, t)
        for j in range(max(0, bisect_left(cum, first) - 1), min(last_segment + 1, bisect_right(cum, last))):
            length = cum[j + 1] - cum[j]
            low = max(0.0, (first - cum[j]) / length) if length else 0.0
            high = min(1.0, (last - cum[j]) / length) if length else 1.0
            if low > high:
                continue
            distance, fraction = _segment_distance(px, py, xy[j][0], xy[j][1], xy[j + 1][0], xy[j + 1][1], low, high)
            if distance < best[0]:
                best = (distance, j, fraction)
        position = max((best[1], best[2]), previous)
        if position[1] >= 1.0 - _EPSILON and position[0] < last_segment:
            position = (position[0] + 1, 0.0)  # the end of one segment is the start of the next
        previous = position
        placed.append(position)
    return placed


def _insert_stops(points: Sequence[Point], placed: Sequence[tuple[int, float]]):
    """The line's (lat, lon) points with a vertex at every stop, and each stop's index among them."""
    line: list[tuple[float, float]] = []
    indexes: list[int] = []
    k = 0
    for i, (lat, lon, _) in enumerate(points):
        line.append((lat, lon))
        vertex = len(line) - 1
        while k < len(placed) and placed[k][0] == i:
            t = placed[k][1]
            if t <= _EPSILON:
                indexes.append(vertex)
            elif t >= 1.0 - _EPSILON:
                indexes.append(len(line))  # the next point of the shape, added on the next turn
            else:
                nxt = points[i + 1]
                point = (lat + t * (nxt[0] - lat), lon + t * (nxt[1] - lon))
                if line[-1] != point:
                    line.append(point)
                indexes.append(len(line) - 1)
            k += 1
    return line, indexes


def build_line(
    points: Sequence[Point],
    stops: Sequence[tuple[float, float] | None],
    dists: Sequence[float | None],
    tolerance: float = TOLERANCE_M,
) -> tuple[list[tuple[int, int]], list[int]] | None:
    """One stored line: its points as (lat, lon) in 1e-5 degrees, and each stop's index into them.

    points  A usable shape from read_shapes.
    stops   (lat, lon) of each stop of the pattern, in order.
    dists   shape_dist_traveled of each stop, in the shape's own unit.

    None when the line cannot be built: a stop without a position or a
    distance, or a shape that collapses to a single point.
    """
    if len(points) < 2 or not stops or len(stops) != len(dists):
        return None
    if any(stop is None for stop in stops) or any(dist is None or not 0.0 <= dist < math.inf for dist in dists):
        return None
    kx = _m_per_deg_lon(sum(point[0] for point in points) / len(points))
    xy = [(lon * kx, lat * _M_PER_DEG_LAT) for lat, lon, _ in points]
    cum = [0.0]
    for (ax, ay), (bx, by) in zip(xy, xy[1:]):
        cum.append(cum[-1] + math.hypot(bx - ax, by - ay))
    stops_xy = [(lon * kx, lat * _M_PER_DEG_LAT) for lat, lon in stops]

    line, at = _insert_stops(points, _place_stops(points, xy, cum, stops_xy, dists))
    kept = simplify([(lon * kx, lat * _M_PER_DEG_LAT) for lat, lon in line], tolerance, keep=at)
    position = {index: n for n, index in enumerate(kept)}

    # Round, then drop points that rounding made equal to the one before.
    out: list[tuple[int, int]] = []
    renumber = []
    for index in kept:
        point = (round(line[index][0] * SCALE), round(line[index][1] * SCALE))
        if not out or out[-1] != point:
            out.append(point)
        renumber.append(len(out) - 1)
    if len(out) < 2:
        return None
    return out, [renumber[position[index]] for index in at]


# ---- encoding ---------------------------------------------------------------


def _varints(values: Iterable[int]) -> bytes:
    out = bytearray()
    for value in values:
        while value >= 0x80:
            out.append((value & 0x7F) | 0x80)
            value >>= 7
        out.append(value)
    return bytes(out)


def encode_points(points: Sequence[tuple[int, int]]) -> bytes:
    """shape.points: zigzag varints of each point's (lat, lon) step from the one before, the first from (0, 0)."""
    values = []
    last_lat = last_lon = 0
    for lat, lon in points:
        for step in (lat - last_lat, lon - last_lon):
            values.append((step << 1) ^ (step >> 63))
        last_lat, last_lon = lat, lon
    return _varints(values)


def encode_stops(indexes: Sequence[int]) -> bytes:
    """shape.stops: unsigned varints, the first stop's index then the increase to each next one."""
    return _varints([indexes[0], *(b - a for a, b in zip(indexes, indexes[1:]))])


def _read_varints(blob: bytes) -> list[int]:
    out, value, shift = [], 0, 0
    for byte in blob:
        value |= (byte & 0x7F) << shift
        if byte & 0x80:
            shift += 7
            if shift > 63:
                raise ValueError("a number is longer than 64 bits")
        else:
            out.append(value)
            value, shift = 0, 0
    if shift:
        raise ValueError("the last number is cut off")
    return out


def decode_points(blob: bytes) -> list[tuple[int, int]]:
    """The reverse of encode_points. ValueError when blob is not a whole list of points."""
    values = [(value >> 1) ^ -(value & 1) for value in _read_varints(blob)]
    if len(values) % 2:
        raise ValueError("a point has a latitude and no longitude")
    points, lat, lon = [], 0, 0
    for i in range(0, len(values), 2):
        lat += values[i]
        lon += values[i + 1]
        points.append((lat, lon))
    return points


def decode_stops(blob: bytes) -> list[int]:
    """The reverse of encode_stops."""
    indexes, total = [], 0
    for value in _read_varints(blob):
        total += value
        indexes.append(total)
    return indexes


# ---- which line each trip uses ----------------------------------------------


@dataclass
class Lines:
    """Rows for the three line tables, and how many trips ended up with a line."""

    shapes: list[tuple[int, bytes, bytes]] = field(default_factory=list)  # id, points, stops
    pattern_shape: list[tuple[int, int]] = field(default_factory=list)  # pattern_id, shape_id
    trip_shape: list[tuple[int, int]] = field(default_factory=list)  # trip_id, shape_id
    trips_with_line: int = 0


def build_lines(
    shapes: Mapping[str, Sequence[Point]],
    positions: Mapping[int, tuple[float, float]],
    patterns: Mapping[int, Sequence[int]],
    trips: Iterable[tuple[int, int, str, tuple[str, ...]]],
) -> Lines:
    """Work out every distinct line and which one each pattern and trip uses.

    shapes     From read_shapes.
    positions  stop id -> (lat, lon).
    patterns   pattern id -> its stop ids in order.
    trips      (trip id, pattern id, GTFS shape_id, the trip's shape_dist_traveled
               values as written in stop_times.txt), in feed order.

    A line is built once for each (pattern, shape, distances) and lines that
    come out identical share a row. A pattern's default is the line most of its
    trips use (ties: the one met first); its other trips are listed one by one.
    A trip without a usable shape follows its pattern's default, if there is one.
    """
    if not shapes:
        return Lines()
    row_ids: dict[tuple[bytes, bytes], int] = {}
    built: dict[tuple[int, str, tuple[str, ...]], int | None] = {}
    usage: dict[int, Counter[int]] = defaultdict(Counter)
    own_line: list[tuple[int, int, int]] = []  # trip id, pattern id, shape row id
    pattern_trips: Counter[int] = Counter()
    for trip_id, pattern_id, shape_id, dist_texts in trips:
        pattern_trips[pattern_id] += 1
        points = shapes.get(shape_id)
        if points is None:
            continue
        key = (pattern_id, shape_id, dist_texts)
        if key not in built:
            line = build_line(points, [positions.get(stop) for stop in patterns[pattern_id]], [_distance(text) for text in dist_texts])
            built[key] = None if line is None else row_ids.setdefault((encode_points(line[0]), encode_stops(line[1])), len(row_ids) + 1)
        row = built[key]
        if row is not None:
            usage[pattern_id][row] += 1
            own_line.append((trip_id, pattern_id, row))
    default = {pattern_id: min(counter, key=lambda row: (-counter[row], row)) for pattern_id, counter in usage.items()}
    return Lines(
        shapes=[(row, points, stops) for (points, stops), row in row_ids.items()],
        pattern_shape=sorted(default.items()),
        trip_shape=sorted((trip_id, row) for trip_id, pattern_id, row in own_line if row != default[pattern_id]),
        trips_with_line=sum(pattern_trips[pattern_id] for pattern_id in default),
    )


def _distance(text: str) -> float | None:
    try:
        return float(text)
    except ValueError:
        return None

import math
import random
import tempfile
import unittest
from pathlib import Path

from torrens_pipeline import shapes
from torrens_pipeline.shapes import build_line, build_lines, encode_points, encode_stops, read_shapes, simplify

from . import line_decoder

# A flat patch of Adelaide to draw test lines on, in metres east and north of a corner.
LAT0, LON0 = -34.9, 138.6
KY = 111_132.0
KX = 111_320.0 * math.cos(math.radians(LAT0))
ROUNDING_M = 0.8  # the most a point moves when rounded to 1e-5 degrees


def at(x, y):
    """(lat, lon) of the point x metres east and y metres north of the corner."""
    return (LAT0 + y / KY, LON0 + x / KX)


def metres(point):
    """(x, y) of a stored point, given in whole 1e-5 degrees."""
    return ((point[1] / 1e5 - LON0) * KX, (point[0] / 1e5 - LAT0) * KY)


def shape(*xy, scale=1.0):
    """A shape through these (x, y) points, its distances in kilometres along the line times scale."""
    out, total = [], 0.0
    for n, (x, y) in enumerate(xy):
        if n:
            total += math.hypot(x - xy[n - 1][0], y - xy[n - 1][1])
        out.append((*at(x, y), total / 1000 * scale))
    return out


def distance_to_line(p, line):
    best = math.inf
    for (ax, ay), (bx, by) in zip(line, line[1:]):
        dx, dy = bx - ax, by - ay
        t = 0.0 if dx == dy == 0 else max(0.0, min(1.0, ((p[0] - ax) * dx + (p[1] - ay) * dy) / (dx * dx + dy * dy)))
        best = min(best, math.hypot(p[0] - ax - t * dx, p[1] - ay - t * dy))
    return best


class EncodingTests(unittest.TestCase):
    def test_points_are_zigzag_varint_steps_from_zero(self):
        self.assertEqual(encode_points([(1, -1)]), bytes([0x02, 0x01]))
        self.assertEqual(encode_points([(0, 0), (64, -64)]), bytes([0x00, 0x00, 0x80, 0x01, 0x7F]))
        # -34.92110, 138.59590 and a step of (-890, +60)
        blob = encode_points([(-3492110, 13859590), (-3493000, 13859650)])
        self.assertEqual(blob.hex(), "9ba4aa038cec9b0df30d78")

    def test_stops_are_the_first_index_then_increases(self):
        self.assertEqual(encode_stops([1, 3, 3, 5]), bytes([1, 2, 0, 2]))
        self.assertEqual(encode_stops([0]), bytes([0]))
        self.assertEqual(encode_stops([300, 301]), bytes([0xAC, 0x02, 0x01]))

    def test_round_trip_through_the_tests_own_decoder(self):
        rng = random.Random(7)
        for _ in range(50):
            points, lat, lon = [], rng.randint(-9_000_000, 9_000_000), rng.randint(-18_000_000, 18_000_000)
            for _ in range(rng.randint(1, 60)):
                points.append((lat, lon))
                lat, lon = lat + rng.randint(-5000, 5000), lon + rng.randint(-5000, 5000)
            self.assertEqual(line_decoder.points(encode_points(points)), points)
            indexes = sorted(rng.randint(0, 400) for _ in range(rng.randint(1, 40)))
            self.assertEqual(line_decoder.stops(encode_stops(indexes)), indexes)

    def test_the_pipelines_decoders_agree(self):
        points = [(-3492110, 13859590), (-3493000, 13859650), (-3493000, 13859650), (9_000_000, -18_000_000)]
        self.assertEqual(shapes.decode_points(encode_points(points)), points)
        self.assertEqual(shapes.decode_stops(encode_stops([2, 2, 9, 130])), [2, 2, 9, 130])
        self.assertEqual(shapes.decode_points(b""), [])

    def test_decoding_refuses_a_broken_blob(self):
        for blob in (bytes([0x80]), bytes([0x02, 0x01, 0x81]), bytes([0x02]), bytes([0x02, 0x01, 0x04]), bytes([0xFF] * 11)):
            with self.subTest(blob=blob.hex()), self.assertRaises(ValueError):
                shapes.decode_points(blob)
        with self.assertRaises(ValueError):
            shapes.decode_stops(bytes([0x01, 0x80]))


class SimplifyTests(unittest.TestCase):
    def test_the_tolerance_is_two_metres(self):
        self.assertEqual(shapes.TOLERANCE_M, 2.0)

    def test_a_point_within_the_tolerance_is_dropped_and_one_beyond_is_kept(self):
        self.assertEqual(simplify([(0, 0), (50, 1.9), (100, 0)], 2.0), [0, 2])
        self.assertEqual(simplify([(0, 0), (50, 2.1), (100, 0)], 2.0), [0, 1, 2])

    def test_pinned_points_always_survive(self):
        line = [(0, 0), (25, 0), (50, 0), (75, 0), (100, 0)]
        self.assertEqual(simplify(line, 2.0), [0, 4])
        self.assertEqual(simplify(line, 2.0, keep=[1, 3]), [0, 1, 3, 4])

    def test_a_pinned_point_splits_the_line_it_is_measured_against(self):
        # Without the pin, (50, 1.5) is within 2 m of the straight line. With (60, 20) pinned it is not.
        line = [(0, 0), (50, 1.5), (60, 20), (100, 0)]
        self.assertEqual(simplify(line, 30.0), [0, 3])
        self.assertEqual(simplify([(0, 0), (30, 9), (60, 20), (100, 0)], 3.0, keep=[2]), [0, 2, 3])
        self.assertEqual(simplify([(0, 0), (30, 14), (60, 20), (100, 0)], 3.0, keep=[2]), [0, 1, 2, 3])

    def test_short_lines_are_kept_whole(self):
        self.assertEqual(simplify([], 2.0), [])
        self.assertEqual(simplify([(0, 0)], 2.0), [0])
        self.assertEqual(simplify([(0, 0), (1, 1)], 2.0), [0, 1])

    def test_every_dropped_point_is_within_the_tolerance_of_what_is_kept(self):
        rng = random.Random(42)
        line, x, y, heading = [], 0.0, 0.0, 0.0
        for _ in range(600):
            line.append((x, y))
            heading += rng.uniform(-0.25, 0.25)
            step = rng.uniform(2, 40)
            x, y = x + step * math.cos(heading), y + step * math.sin(heading)
        kept = simplify(line, 2.0)
        self.assertLess(len(kept), len(line))
        self.assertEqual((kept[0], kept[-1]), (0, len(line) - 1))
        for a, b in zip(kept, kept[1:]):
            for i in range(a + 1, b):
                self.assertLessEqual(distance_to_line(line[i], [line[a], line[b]]), 2.0)


class BuildLineTests(unittest.TestCase):
    def assert_near(self, point, x, y, within=ROUNDING_M):
        px, py = metres(point)
        self.assertLessEqual(math.hypot(px - x, py - y), within, f"{(px, py)} is not within {within} m of {(x, y)}")

    def test_a_stop_gets_a_vertex_where_it_meets_the_line(self):
        # A straight kilometre with one stop 6 m to the side of it, 400 m along.
        line, stops = build_line(shape((0, 0), (1000, 0)), [at(0, 0), at(400, 6), at(1000, 0)], [0, 0.4, 1.0])
        self.assertEqual(stops, [0, 1, 2])
        self.assertEqual(len(line), 3)
        self.assert_near(line[1], 400, 0)

    def test_stop_vertices_survive_simplification(self):
        gentle = shape(*[(x, 1.5 * math.sin(x / 1000 * math.pi)) for x in range(0, 1001, 50)])
        line, stops = build_line(gentle, [at(0, 0), at(1000, 0)], [0, 1.0])
        self.assertEqual((len(line), stops), (2, [0, 1]))
        line, stops = build_line(gentle, [at(0, 0), at(250, 0), at(700, 0), at(1000, 0)], [0, 0.25, 0.7, 1.0])
        self.assertEqual((len(line), stops), (4, [0, 1, 2, 3]))
        self.assert_near(line[1], 250, 1.06)
        self.assert_near(line[2], 700, 1.21)

    def test_points_further_than_the_tolerance_from_the_line_are_kept(self):
        # A kink of 1.5 m at x = 200 goes; a kink of 3 m at x = 600 stays.
        line, stops = build_line(shape((0, 0), (200, 1.5), (400, 0), (600, 3.0), (800, 0), (1000, 0)), [at(0, 0), at(1000, 0)], [0, 1.0])
        self.assertEqual(stops, [0, len(line) - 1])
        self.assertEqual([round(metres(p)[0], -1) for p in line], [0, 600, 1000])

    def test_the_stored_line_stays_within_the_tolerance_of_the_shape(self):
        rng = random.Random(3)
        xy, x, y, heading = [], 0.0, 0.0, 0.3
        for _ in range(300):
            xy.append((x, y))
            heading += rng.uniform(-0.3, 0.3)
            x, y = x + 12 * math.cos(heading), y + 12 * math.sin(heading)
        source = shape(*xy)
        length = source[-1][2]
        stop_at = [0, 60, 150, 299]
        line, stops = build_line(source, [at(*xy[i]) for i in stop_at], [source[i][2] for i in stop_at])
        self.assertLess(len(line), len(xy))
        self.assertGreater(length, 3.0)
        stored = [metres(p) for p in line]
        for point in xy:
            self.assertLessEqual(distance_to_line(point, stored), shapes.TOLERANCE_M + ROUNDING_M)
        for index, i in zip(stops, stop_at):
            self.assert_near(line[index], *xy[i])

    def test_points_are_rounded_to_1e5_degrees_and_repeats_are_dropped(self):
        # Three points 0.2 m apart round to the same place.
        source = shape((0, 0), (0.2, 0), (0.4, 0), (500, 0), (500.2, 0.1), (1000, 0))
        line, stops = build_line(source, [at(0, 0), at(0.3, 0), at(500.1, 0), at(1000, 0)], [0, 0.0003, 0.5001, 1.0])
        self.assertEqual(len(set(line)), len(line))
        self.assertTrue(all(a != b for a, b in zip(line, line[1:])))
        self.assertEqual(stops, [0, 0, 1, 2])  # the first two stops share a point
        self.assertEqual(line[0], (round(LAT0 * 1e5), round(LON0 * 1e5)))

    def test_a_line_can_start_before_its_first_stop_and_run_past_its_last(self):
        line, stops = build_line(shape((0, 0), (100, 50), (500, 50), (600, 0)), [at(100, 50), at(500, 50)], [0.1118, 0.5118])
        self.assertEqual(stops, [1, 2])
        self.assertEqual(len(line), 4)

    def test_out_and_back_along_one_road_keeps_the_two_passes_apart(self):
        # East for a kilometre and back again. Stop 20 is passed in both directions.
        source = shape((0, 0), (500, 0), (1000, 0), (500, 0), (0, 0))
        pattern = [at(0, 3), at(500, 3), at(1000, 0), at(500, -3), at(0, -3)]
        line, stops = build_line(source, pattern, [0, 0.5, 1.0, 1.5, 2.0])
        self.assertEqual(stops, [0, 1, 2, 3, 4])
        self.assertEqual([round(metres(p)[0]) for p in line], [0, 500, 1000, 500, 0])
        # The last leg is the piece after the turn, not the first 500 m again.
        self.assertEqual([round(metres(p)[0]) for p in line[stops[3] : stops[4] + 1]], [500, 0])

    def test_a_loop_that_ends_where_it_began(self):
        square = shape((0, 0), (400, 0), (400, 400), (0, 400), (0, 0))
        pattern = [at(0, 0), at(400, 200), at(0, 200), at(0, 0)]
        line, stops = build_line(square, pattern, [0, 0.6, 1.4, 1.6])
        self.assertEqual((stops[0], stops[-1]), (0, len(line) - 1))
        self.assertEqual(line[0], line[-1])
        self.assertEqual(stops, sorted(stops))
        self.assert_near(line[stops[1]], 400, 200)
        self.assert_near(line[stops[2]], 0, 200)

    def test_a_stop_is_placed_by_distance_not_by_the_nearest_point_of_the_whole_line(self):
        # The line passes the stop at x = 300 early on and again 2 km later. Its distance says the second pass.
        source = shape((0, 0), (1000, 0), (1000, 20), (0, 20))
        line, stops = build_line(source, [at(0, 0), at(300, 12), at(0, 20)], [0, 1.72, 2.02])
        x, y = metres(line[stops[1]])
        self.assertAlmostEqual(x, 300, delta=1)
        self.assertAlmostEqual(y, 20, delta=1)

    def test_a_stop_moves_to_the_nearest_point_within_300_metres_along_the_line(self):
        self.assertEqual(shapes.SNAP_WINDOW_M, 300.0)
        source = shape((0, 0), (100, 0), (200, 0), (300, 0), (400, 0), (500, 0), (600, 0), (700, 0), (800, 0), (900, 0), (1000, 0))
        # The stop is at x = 400, but its distance puts it at x = 550: 150 m out.
        line, stops = build_line(source, [at(0, 0), at(400, 5), at(1000, 0)], [0, 0.55, 1.0])
        self.assert_near(line[stops[1]], 400, 0)
        # 450 m out is beyond the window: it lands where the window ends, 300 m from x = 550.
        line, stops = build_line(source, [at(0, 0), at(100, 5), at(1000, 0)], [0, 0.55, 1.0])
        self.assert_near(line[stops[1]], 250, 0)

    def test_the_window_is_measured_along_the_line_even_inside_one_long_segment(self):
        # Out and back with no point in between: one segment each way, a kilometre long.
        source = shape((0, 0), (1000, 0), (0, 0))
        # The stop at x = 800 is called at on the way back (1.2 km along). The way out passes it too,
        # 400 m of line earlier, which is out of reach.
        line, stops = build_line(source, [at(0, 0), at(1000, 0), at(800, -3), at(0, 0)], [0, 1.0, 1.2, 2.0])
        self.assertEqual(stops, [0, 1, 2, 3])
        self.assertEqual([round(metres(p)[0]) for p in line], [0, 1000, 800, 0])

    def test_distances_need_not_be_true_lengths(self):
        # As upstream: the first 7 m of line claim 20 km. The stops are still found.
        source = [(*at(0, 0), 0.0), (*at(7, 0), 20.0), (*at(500, 0), 20.5), (*at(1000, 0), 21.0)]
        line, stops = build_line(source, [at(0, 4), at(250, 4), at(1000, 0)], [0, 20.25, 21.0])
        self.assertEqual(stops, [0, 1, 2])
        self.assert_near(line[1], 250, 0)
        # A stop whose distance falls inside the false 20 km sits on the 7 m, then moves to where it is.
        line, stops = build_line(source, [at(0, 4), at(200, 4), at(1000, 0)], [0, 12.0, 21.0])
        self.assert_near(line[stops[1]], 200, 0)

    def test_a_line_with_a_long_jump_is_kept_as_it_is(self):
        source = shape((0, 0), (300, 0), (7300, 400), (7600, 400))
        line, stops = build_line(source, [at(0, 0), at(300, 0), at(7300, 400), at(7600, 400)], [point[2] for point in source])
        self.assertEqual((len(line), stops), (4, [0, 1, 2, 3]))

    def test_stops_never_go_backwards(self):
        source = shape((0, 0), (1000, 0))
        # The second and third stop are in the wrong order along the line.
        line, stops = build_line(source, [at(0, 0), at(600, 0), at(400, 0), at(1000, 0)], [0, 0.6, 0.4, 1.0])
        self.assertEqual(stops, [0, 1, 1, 2])
        self.assert_near(line[1], 600, 0)

    def test_a_stop_beyond_the_end_sits_on_the_last_point(self):
        line, stops = build_line(shape((0, 0), (1000, 0)), [at(0, 0), at(1200, 0)], [0, 1.2])
        self.assertEqual((len(line), stops), (2, [0, 1]))

    def test_a_stop_far_from_its_line_gets_the_nearest_point_on_the_line(self):
        line, stops = build_line(shape((0, 0), (1000, 0)), [at(0, 0), at(500, 80), at(1000, 0)], [0, 0.5, 1.0])
        self.assert_near(line[stops[1]], 500, 0)

    def test_what_cannot_be_built_is_none(self):
        source = shape((0, 0), (1000, 0))
        self.assertIsNone(build_line(source, [at(0, 0), None], [0, 1.0]))  # a stop with no position
        self.assertIsNone(build_line(source, [at(0, 0), at(1000, 0)], [0, None]))  # a stop with no distance
        self.assertIsNone(build_line(source, [at(0, 0), at(1000, 0)], [0, math.nan]))
        self.assertIsNone(build_line(source, [at(0, 0), at(1000, 0)], [0]))
        self.assertIsNone(build_line(source[:1], [at(0, 0)], [0]))
        self.assertIsNone(build_line(shape((0, 0), (0.1, 0)), [at(0, 0), at(0.1, 0)], [0, 0.0001]))  # rounds to one point


class ReadShapesTests(unittest.TestCase):
    HEADER = "shape_id,shape_pt_lat,shape_pt_lon,shape_pt_sequence,shape_dist_traveled\n"

    def read(self, text, name="shapes.txt"):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / name
            path.write_text(text, encoding="utf-8")
            return read_shapes(path)

    def test_points_come_back_in_sequence_order(self):
        text = self.HEADER + "A,-34.2,138.2,20,0.5\nB,-35,139,1,0\nA,-34.1,138.1,3,0\nB,-35.5,139.5,2,7\nA,-34.3,138.3,100,1.25\n"
        self.assertEqual(
            self.read(text),
            {"A": [(-34.1, 138.1, 0.0), (-34.2, 138.2, 0.5), (-34.3, 138.3, 1.25)], "B": [(-35.0, 139.0, 0.0), (-35.5, 139.5, 7.0)]},
        )

    def test_a_byte_order_mark_blank_lines_and_other_columns_are_fine(self):
        text = "\ufeffshape_pt_sequence,extra,shape_id,shape_pt_lon,shape_pt_lat,shape_dist_traveled\r\n1,x,A,138.1,-34.1,0\r\n\r\n2,y,A,138.2,-34.2,0.5\r\n\r\n"
        self.assertEqual(self.read(text), {"A": [(-34.1, 138.1, 0.0), (-34.2, 138.2, 0.5)]})

    def test_unusable_shapes_are_left_out(self):
        good = "OK,-34.1,138.1,1,0\nOK,-34.2,138.2,2,0.5\n"
        for name, rows in {
            "one point": "X,-34.1,138.1,1,0\n",
            "no distance": "X,-34.1,138.1,1,0\nX,-34.2,138.2,2,\n",
            "distance goes backwards": "X,-34.1,138.1,1,0.5\nX,-34.2,138.2,2,0.4\n",
            "not a number": "X,-34.1,138.1,1,0\nX,south,138.2,2,0.5\n",
            "not a place on earth": "X,-34.1,138.1,1,0\nX,-134.2,138.2,2,0.5\n",
            "infinite distance": "X,-34.1,138.1,1,0\nX,-34.2,138.2,2,inf\n",
            "short row": "X,-34.1,138.1,1,0\nX,-34.2\n",
        }.items():
            with self.subTest(name):
                self.assertEqual(list(self.read(self.HEADER + rows + good)), ["OK"])

    def test_equal_distances_are_allowed(self):
        self.assertEqual(len(self.read(self.HEADER + "A,-34.1,138.1,1,0\nA,-34.2,138.2,2,0\nA,-34.3,138.3,3,0.5\n")["A"]), 3)

    def test_no_file_no_rows_or_no_distance_column_gives_no_shapes(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(read_shapes(Path(tmp) / "shapes.txt"), {})
        self.assertEqual(self.read(""), {})
        self.assertEqual(self.read(self.HEADER), {})
        self.assertEqual(self.read("shape_id,shape_pt_lat,shape_pt_lon,shape_pt_sequence\nA,-34.1,138.1,1\nA,-34.2,138.2,2\n"), {})


class BuildLinesTests(unittest.TestCase):
    """Which line each pattern and trip ends up with."""

    POSITIONS = {1: at(0, 0), 2: at(500, 0), 3: at(1000, 0), 9: at(5000, 5000)}
    PATTERNS = {1: [1, 2, 3], 2: [1, 3], 3: [1, 2, 3], 4: [1, 9]}
    SHAPES = {
        "straight": shape((0, 0), (1000, 0)),
        "straight-copy": shape((0, 0), (1000, 0)),
        "north": shape((0, 0), (250, 300), (500, 0), (1000, 0)),
        "south": shape((0, 0), (250, -300), (500, 0), (1000, 0)),
    }
    DISTS = {"straight": ("0", "0.5", "1"), "straight-copy": ("0", "0.5", "1"), "north": ("0", "0.781", "1.281"), "south": ("0", "0.781", "1.281")}

    def lines(self, *trips):
        """trips: (trip id, pattern id, shape id), with distances that suit pattern 1 and 3."""
        rows = []
        for trip_id, pattern_id, shape_id in trips:
            dists = self.DISTS.get(shape_id, ("", "", ""))
            rows.append((trip_id, pattern_id, shape_id, dists if len(self.PATTERNS[pattern_id]) == 3 else (dists[0], dists[2])))
        return build_lines(self.SHAPES, self.POSITIONS, self.PATTERNS, rows)

    def decoded(self, lines):
        return {row: (line_decoder.points(points), line_decoder.stops(stops)) for row, points, stops in lines.shapes}

    def test_one_line_for_a_pattern(self):
        lines = self.lines((11, 1, "straight"), (12, 1, "straight"))
        self.assertEqual(lines.pattern_shape, [(1, 1)])
        self.assertEqual(lines.trip_shape, [])
        self.assertEqual(lines.trips_with_line, 2)
        points, stops = self.decoded(lines)[1]
        self.assertEqual((len(points), stops), (3, [0, 1, 2]))

    def test_a_pattern_with_two_lines_lists_the_trips_on_the_less_used_one(self):
        lines = self.lines((11, 1, "north"), (12, 1, "straight"), (13, 1, "straight"), (14, 1, "north"), (15, 1, "straight"))
        self.assertEqual([row for row, _, _ in lines.shapes], [1, 2])  # numbered as first met
        self.assertEqual(lines.pattern_shape, [(1, 2)])  # the straight line: three trips of five
        self.assertEqual(lines.trip_shape, [(11, 1), (14, 1)])
        self.assertEqual(lines.trips_with_line, 5)
        decoded = self.decoded(lines)
        self.assertEqual(len(decoded[1][0]), 4)
        self.assertEqual(len(decoded[2][0]), 3)

    def test_a_tie_goes_to_the_line_met_first(self):
        lines = self.lines((11, 1, "north"), (12, 1, "straight"))
        self.assertEqual(lines.pattern_shape, [(1, 1)])
        self.assertEqual(lines.trip_shape, [(12, 2)])

    def test_shapes_with_the_same_geometry_share_a_row(self):
        lines = self.lines((11, 1, "straight"), (12, 1, "straight-copy"), (13, 3, "straight-copy"))
        self.assertEqual(len(lines.shapes), 1)
        self.assertEqual(lines.pattern_shape, [(1, 1), (3, 1)])
        self.assertEqual(lines.trip_shape, [])

    def test_trips_on_copies_of_one_line_count_together(self):
        lines = self.lines((11, 1, "north"), (12, 1, "north"), (13, 1, "straight"), (14, 1, "straight-copy"), (15, 1, "straight-copy"))
        self.assertEqual(lines.pattern_shape, [(1, 2)])
        self.assertEqual(lines.trip_shape, [(11, 1), (12, 1)])

    def test_the_same_shape_gives_each_pattern_its_own_stop_indexes(self):
        lines = self.lines((11, 1, "straight"), (21, 2, "straight"))
        decoded = self.decoded(lines)
        self.assertEqual(decoded[1][1], [0, 1, 2])
        self.assertEqual(decoded[2], (decoded[1][0][::2], [0, 1]))
        self.assertEqual(lines.pattern_shape, [(1, 1), (2, 2)])

    def test_a_trip_with_no_shape_follows_its_patterns_line(self):
        lines = self.lines((11, 1, "straight"), (12, 1, ""), (13, 1, "no-such-shape"))
        self.assertEqual(lines.pattern_shape, [(1, 1)])
        self.assertEqual(lines.trip_shape, [])
        self.assertEqual(lines.trips_with_line, 3)

    def test_a_pattern_whose_trips_have_no_shape_has_no_line(self):
        lines = self.lines((11, 1, "straight"), (21, 2, ""), (22, 2, "no-such-shape"))
        self.assertEqual(lines.pattern_shape, [(1, 1)])
        self.assertEqual(lines.trips_with_line, 1)

    def test_a_trip_without_distances_or_with_a_stop_that_has_no_position_has_no_line(self):
        rows = [(11, 1, "straight", ("0", "", "1")), (12, 1, "straight", ("0", "half", "1")), (41, 4, "straight", ("0", "1"))]
        positions = {stop: place for stop, place in self.POSITIONS.items() if stop != 9}
        lines = build_lines(self.SHAPES, positions, self.PATTERNS, rows)
        self.assertEqual((lines.shapes, lines.pattern_shape, lines.trip_shape, lines.trips_with_line), ([], [], [], 0))

    def test_trips_that_place_their_stops_differently_get_different_lines(self):
        rows = [(11, 1, "straight", ("0", "0.5", "1")), (12, 1, "straight", ("0", "0.5", "1")), (13, 1, "straight", ("0", "0.2", "1"))]
        positions = dict(self.POSITIONS)
        lines = build_lines(self.SHAPES, positions, self.PATTERNS, rows)
        # Stop 2 is at 500 m, and 0.2 km is within the 300 m a stop may move: all three end up the same.
        self.assertEqual(len(lines.shapes), 1)
        rows[2] = (13, 1, "straight", ("0", "0.1", "1"))  # 400 m out: it stays where the window ends
        lines = build_lines(self.SHAPES, positions, self.PATTERNS, rows)
        self.assertEqual(len(lines.shapes), 2)
        self.assertEqual(lines.trip_shape, [(13, 2)])

    def test_no_shapes_no_lines(self):
        lines = build_lines({}, self.POSITIONS, self.PATTERNS, [(11, 1, "straight", ("0", "0.5", "1"))])
        self.assertEqual((lines.shapes, lines.pattern_shape, lines.trip_shape, lines.trips_with_line), ([], [], [], 0))


if __name__ == "__main__":
    unittest.main()

import shutil
import sqlite3
import tempfile
import unittest
from pathlib import Path

from torrens_pipeline.compile import (
    MODE_BUS,
    MODE_COACH,
    MODE_TRAIN,
    compile_bundle,
    mode_bit,
    parse_time,
)

from . import line_decoder

FIXTURE = Path(__file__).resolve().parents[1] / "fixtures" / "gtfs-mini"

# The mini feed's lines as stored: points in whole 1e-5 degrees, then the index of each stop.
# Packages/TorrensKit/Tests/Fixtures/README.md lists the same values for the Swift tests.
TRAIN_OUT = (
    [(-3492110, 13859590), (-3493000, 13859650), (-3494000, 13859800), (-3495007, 13860022), (-3496500, 13860500), (-3498010, 13861010)],
    [0, 3, 5],
)
TRAIN_IN = (
    [(-3497990, 13860990), (-3496500, 13860480), (-3494990, 13859990), (-3494000, 13859780), (-3493000, 13859630), (-3492110, 13859590)],
    [0, 2, 5],
)
BUS = (
    [
        (-3492410, 13859840),
        (-3492700, 13860050),
        (-3493000, 13860100),
        (-3493800, 13860150),
        (-3494499, 13860310),
        (-3495300, 13860500),
        (-3496000, 13860600),
        (-3497000, 13860800),
        (-3497900, 13860900),
    ],
    [0, 2, 4, 6, 8],
)
BUS_DETOUR = (BUS[0][:5] + [(-3495300, 13860900)] + BUS[0][6:], BUS[1])
EXPRESS = (
    [
        (-3492350, 13859780),
        (-3492410, 13859840),
        (-3494000, 13860700),
        (-3496000, 13860600),
        (-3497000, 13860800),
        (-3497900, 13860900),
        (-3498000, 13860850),
    ],
    [1, 3, 5],
)


class CompileMiniFeedTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.path = Path(cls.tmp.name) / "mini.sqlite"
        cls.stats = compile_bundle(FIXTURE, cls.path)
        cls.db = sqlite3.connect(cls.path)

    @classmethod
    def tearDownClass(cls):
        cls.db.close()
        cls.tmp.cleanup()

    def one(self, sql, *args):
        return self.db.execute(sql, args).fetchone()

    def test_stats(self):
        s = self.stats
        self.assertEqual((s.schema_version, s.feed_version, s.feed_start, s.feed_end), (2, 9001, 20270104, 20270430))
        self.assertEqual((s.stops, s.routes, s.services, s.trips), (14, 4, 4, 15))
        # train out, train in, bus, express bus, coach
        self.assertEqual(s.patterns, 5)
        # the inbound train has a normal and a slow timing
        self.assertEqual(s.timings, 6)
        # four pairs of stops, both ways; five lines; every trip but the coach has one
        self.assertEqual((s.links, s.shapes, s.trips_with_line), (8, 5, 14))
        self.assertEqual(s.bundle_bytes, self.path.stat().st_size)

    def test_meta(self):
        meta = dict(self.db.execute("SELECT key, value FROM meta"))
        self.assertEqual(
            meta, {"schema_version": "2", "feed_version": "9001", "feed_start": "20270104", "feed_end": "20270430"}
        )

    def test_stations_and_children(self):
        self.assertEqual(self.one("SELECT code, parent, is_station, modes FROM stop WHERE id=500"), (None, None, 1, MODE_TRAIN))
        self.assertEqual(self.one("SELECT code, parent, is_station, descr FROM stop WHERE id=201"), (10201, 500, 0, "1 Up St, Midway"))
        self.assertIsNone(self.one("SELECT 1 FROM pattern_stop WHERE stop_id IN (500, 501)"))

    def test_stop_modes(self):
        modes = dict(self.db.execute("SELECT id, modes FROM stop"))
        self.assertEqual(modes[100], MODE_TRAIN | MODE_COACH)
        self.assertEqual(modes[301], MODE_BUS)
        self.assertEqual(modes[401], MODE_COACH)
        self.assertEqual(modes[306], 0)  # no trip calls here
        self.assertIsNone(self.one("SELECT descr FROM stop WHERE id=401")[0])

    def test_routes(self):
        self.assertEqual(
            self.one("SELECT short, long, type, color, text_color, agency FROM route WHERE gtfs_id='C9'"),
            ("C9", "City to Farville", 701, "90489A", "FFFFFF", 10),
        )

    def test_service_days_and_exceptions(self):
        self.assertEqual(self.one("SELECT days, start, \"end\" FROM service WHERE id=1"), (0b0011111, 20270104, 20270430))
        self.assertEqual(self.one("SELECT days FROM service WHERE id=2")[0], 0b1100000)
        self.assertEqual(self.one("SELECT days FROM service WHERE id=3")[0], 0b0010000)
        self.assertEqual(
            self.db.execute("SELECT service_id, type FROM service_exception WHERE date=20270126 ORDER BY 1").fetchall(),
            [(1, 2), (4, 1)],
        )

    def test_pattern_sequence_and_flags(self):
        pattern = self.one("SELECT pattern FROM trip WHERE id=4001")[0]
        rows = self.db.execute("SELECT seq, stop_id, flags FROM pattern_stop WHERE pattern_id=? ORDER BY seq", (pattern,)).fetchall()
        # seq is 0-based; stop 304 is set-down only on the express (pickup_type 1)
        self.assertEqual(rows, [(0, 301, 0), (1, 304, 1), (2, 305, 0)])
        train = self.one("SELECT pattern FROM trip WHERE id=1001")[0]
        flags = [r[0] for r in self.db.execute("SELECT flags FROM pattern_stop WHERE pattern_id=? ORDER BY seq", (train,))]
        self.assertEqual(flags, [1 << 2, 0, 1])  # no alighting at the first stop, no boarding at the last

    def test_trips_share_patterns_and_timings(self):
        a = self.one("SELECT pattern, timing, start FROM trip WHERE id=1001")
        b = self.one("SELECT pattern, timing, start FROM trip WHERE id=1003")
        self.assertEqual(a[:2], b[:2])
        self.assertEqual((a[2], b[2]), (7 * 3600, 8 * 3600))
        normal = self.one("SELECT pattern, timing FROM trip WHERE id=2001")
        slow = self.one("SELECT pattern, timing FROM trip WHERE id=2002")
        self.assertEqual(normal[0], slow[0])
        self.assertNotEqual(normal[1], slow[1])

    def test_timing_offsets_keep_dwell(self):
        timing = self.one("SELECT timing FROM trip WHERE id=1001")[0]
        rows = self.db.execute("SELECT seq, arr, dep FROM timing_offset WHERE timing_id=? ORDER BY seq", (timing,)).fetchall()
        self.assertEqual(rows, [(0, 0, 0), (1, 600, 660), (2, 1200, 1200)])

    def test_trip_past_midnight(self):
        self.assertEqual(self.one("SELECT start, service FROM trip WHERE id=1201"), (24 * 3600 + 600, 3))

    def test_headsign_and_direction(self):
        self.assertEqual(
            self.one("SELECT h.text, t.direction FROM trip t JOIN headsign h ON h.id=t.headsign WHERE t.id=2001"),
            ("City", 1),
        )

    def test_links(self):
        # The platforms of each station, and Hilltop's platforms with the bus interchange beside it.
        self.assertEqual(
            self.db.execute("SELECT from_stop, to_stop, metres FROM link ORDER BY from_stop, to_stop").fetchall(),
            [(201, 202, 28), (202, 201, 28), (203, 204, 28), (203, 305, 158), (204, 203, 28), (204, 305, 129), (305, 203, 158), (305, 204, 129)],
        )

    def test_stops_just_over_400_metres_apart_are_not_linked(self):
        # City Station and stop 301 are 404 m apart.
        self.assertIsNone(self.one("SELECT 1 FROM link WHERE from_stop IN (100, 301) OR to_stop IN (100, 301)"))

    def test_stations_and_unserved_stops_have_no_links(self):
        # Stations 500 and 501 are metres from their platforms; stop 306 has no service.
        self.assertIsNone(self.one("SELECT 1 FROM link WHERE from_stop IN (500, 501, 306) OR to_stop IN (500, 501, 306)"))

    def test_lines(self):
        rows = self.db.execute("SELECT id, points, stops FROM shape ORDER BY id").fetchall()
        lines = [(line_decoder.points(points), line_decoder.stops(stops)) for _, points, stops in rows]
        self.assertEqual([row[0] for row in rows], [1, 2, 3, 4, 5])
        self.assertEqual(lines, [TRAIN_OUT, TRAIN_IN, BUS, BUS_DETOUR, EXPRESS])

    def test_each_pattern_has_its_most_used_line(self):
        patterns = {trip: self.one("SELECT pattern FROM trip WHERE id=?", trip)[0] for trip in (1001, 2001, 3001, 4001, 5001)}
        self.assertEqual(
            self.db.execute("SELECT pattern_id, shape_id FROM pattern_shape ORDER BY pattern_id").fetchall(),
            [(patterns[1001], 1), (patterns[2001], 2), (patterns[3001], 3), (patterns[4001], 5)],
        )

    def test_a_trip_on_another_line_than_its_pattern_is_listed(self):
        # The weekend bus takes a detour; the two weekday buses share the pattern's line.
        self.assertEqual(self.db.execute("SELECT trip_id, shape_id FROM trip_shape").fetchall(), [(3101, 4)])
        self.assertEqual(line_decoder.line_of_trip(self.db, 3101), BUS_DETOUR)
        self.assertEqual(line_decoder.line_of_trip(self.db, 3001), BUS)
        self.assertEqual(line_decoder.line_of_trip(self.db, 3002), BUS)

    def test_a_copy_of_a_shape_under_another_id_is_the_same_line(self):
        # Trip 1101 names shape HILL-OUT-B, which has the points of HILL-OUT.
        self.assertEqual(line_decoder.line_of_trip(self.db, 1101), TRAIN_OUT)
        self.assertIsNone(self.one("SELECT 1 FROM trip_shape WHERE trip_id=1101"))

    def test_a_trip_without_a_shape_follows_its_patterns_line(self):
        self.assertEqual(line_decoder.line_of_trip(self.db, 1301), TRAIN_OUT)

    def test_a_trip_whose_pattern_has_no_shape_has_no_line(self):
        self.assertIsNone(line_decoder.line_of_trip(self.db, 5001))
        self.assertIsNone(self.one("SELECT 1 FROM pattern_shape WHERE pattern_id=(SELECT pattern FROM trip WHERE id=5001)"))

    def test_every_line_has_one_stop_index_for_each_stop_of_its_pattern(self):
        for pattern, points, stops in self.db.execute("SELECT p.pattern_id, s.points, s.stops FROM pattern_shape p JOIN shape s ON s.id=p.shape_id"):
            count = self.one("SELECT COUNT(*) FROM pattern_stop WHERE pattern_id=?", pattern)[0]
            indexes = line_decoder.stops(stops)
            self.assertEqual(len(indexes), count)
            self.assertEqual(indexes, sorted(indexes))
            self.assertLess(indexes[-1], len(line_decoder.points(points)))

    def test_a_leg_is_a_slice_of_its_line(self):
        # Trip 3001 from stop 302 (seq 1) to stop 304 (seq 3).
        points, stops = line_decoder.line_of_trip(self.db, 3001)
        self.assertEqual(points[stops[1] : stops[3] + 1], BUS[0][2:7])
        # The express line starts before its first stop: the whole ride leaves the lead-in and the tail out.
        points, stops = line_decoder.line_of_trip(self.db, 4001)
        self.assertEqual(points[stops[0] : stops[2] + 1], EXPRESS[0][1:6])

    def test_output_is_deterministic(self):
        again = Path(self.tmp.name) / "again.sqlite"
        compile_bundle(FIXTURE, again)
        self.assertEqual(again.read_bytes(), self.path.read_bytes())

    def test_no_temp_file_left(self):
        self.assertFalse(self.path.with_name("mini.sqlite.tmp").exists())


class HelperTests(unittest.TestCase):
    def test_parse_time(self):
        self.assertEqual(parse_time("07:10:30"), 7 * 3600 + 630)
        self.assertEqual(parse_time("29:40:00"), 29 * 3600 + 2400)

    def test_mode_bit(self):
        self.assertEqual([mode_bit(t) for t in (0, 2, 3, 4, 701, 712)], [1, 2, 4, 8, 16, 32])

    def test_mode_bit_for_other_route_types(self):
        # Subway, cable tram, trolleybus, monorail, then extended types.
        self.assertEqual([mode_bit(t) for t in (1, 5, 11, 12)], [2, 1, 4, 2])
        self.assertEqual([mode_bit(t) for t in (109, 204, 401, 700, 715, 900, 1000, 1200)], [2, 16, 2, 16, 16, 1, 8, 8])


class EditedFeedTestCase(unittest.TestCase):
    def compile(self, edit):
        """Compile the mini feed after edit(feed folder). Returns (stats, open bundle)."""
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        feed = Path(tmp.name) / "feed"
        shutil.copytree(FIXTURE, feed)
        edit(feed)
        out = Path(tmp.name) / "out.sqlite"
        stats = compile_bundle(feed, out)
        db = sqlite3.connect(out)
        self.addCleanup(db.close)
        return stats, db

    def compiled(self, edit):
        """The bytes of a bundle compiled from the mini feed after edit(feed folder)."""
        _, db = self.compile(edit)
        path = db.execute("PRAGMA database_list").fetchone()[2]
        return Path(path).read_bytes()


def without_column(feed, name, column):
    """Remove one column from a file of the feed."""
    rows = [line.split(",") for line in (feed / name).read_text().splitlines()]
    index = rows[0].index(column)
    (feed / name).write_text("".join(",".join(row[:index] + row[index + 1 :]) + "\n" for row in rows))


class FeedsWithoutLinesTests(EditedFeedTestCase):
    def counts(self, db):
        return tuple(db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] for table in ("link", "shape", "pattern_shape", "trip_shape"))

    def test_a_feed_with_no_shapes_file_still_compiles(self):
        stats, db = self.compile(lambda feed: (feed / "shapes.txt").unlink())
        self.assertEqual((stats.trips, stats.links, stats.shapes, stats.trips_with_line), (15, 8, 0, 0))
        self.assertEqual(self.counts(db), (8, 0, 0, 0))

    def test_an_empty_shapes_file_gives_no_lines(self):
        for content in ("", "shape_id,shape_pt_lat,shape_pt_lon,shape_pt_sequence,shape_dist_traveled\n"):
            with self.subTest(content=content):
                stats, db = self.compile(lambda feed: (feed / "shapes.txt").write_text(content))
                self.assertEqual((stats.shapes, stats.trips_with_line), (0, 0))
                self.assertEqual(self.counts(db), (8, 0, 0, 0))

    def test_feeds_without_the_shape_columns_still_compile(self):
        def strip(feed):
            without_column(feed, "trips.txt", "shape_id")
            without_column(feed, "stop_times.txt", "shape_dist_traveled")

        stats, db = self.compile(strip)
        self.assertEqual((stats.trips, stats.timings, stats.shapes, stats.trips_with_line), (15, 6, 0, 0))
        self.assertEqual(self.counts(db), (8, 0, 0, 0))

    def test_stops_without_distances_give_no_lines(self):
        stats, _ = self.compile(lambda feed: without_column(feed, "stop_times.txt", "shape_dist_traveled"))
        self.assertEqual((stats.shapes, stats.trips_with_line), (0, 0))

    def test_a_broken_shape_only_costs_its_own_trips_their_line(self):
        def break_the_express(feed):
            text = (feed / "shapes.txt").read_text()
            self.assertIn("B1X,-34.94000,138.60700,3,2.020304\n", text)
            (feed / "shapes.txt").write_text(text.replace("B1X,-34.94000,138.60700,3,2.020304\n", "B1X,-34.94000,138.60700,3,\n"))

        stats, db = self.compile(break_the_express)
        self.assertEqual((stats.shapes, stats.trips_with_line), (4, 13))
        self.assertIsNone(line_decoder.line_of_trip(db, 4001))
        self.assertEqual(line_decoder.line_of_trip(db, 3001), BUS)

    def test_the_rest_of_the_bundle_does_not_depend_on_shapes(self):
        _, with_shapes = self.compile(lambda feed: None)
        _, without = self.compile(lambda feed: (feed / "shapes.txt").unlink())
        for table in ("stop", "route", "trip", "pattern_stop", "timing_offset", "service", "service_exception", "headsign", "link", "meta"):
            rows = [sorted(db.execute(f"SELECT * FROM {table}"), key=repr) for db in (with_shapes, without)]
            self.assertEqual(rows[0], rows[1], table)
            self.assertTrue(rows[0], table)


class LenientInputTests(EditedFeedTestCase):

    def test_blank_lines_in_stop_times_are_skipped(self):
        def add_blank_lines(feed):
            with open(feed / "stop_times.txt", "a", newline="") as handle:
                handle.write("\r\n\r\n")

        self.assertEqual(self.compiled(add_blank_lines), self.compiled(lambda feed: None))

    def test_a_repeated_stop_sequence_is_refused(self):
        def repeat_a_call(feed):
            lines = (feed / "stop_times.txt").read_text().splitlines(keepends=True)
            (feed / "stop_times.txt").write_text("".join(lines + [lines[1]]))

        with self.assertRaisesRegex(ValueError, "repeats a stop_sequence"):
            self.compiled(repeat_a_call)


if __name__ == "__main__":
    unittest.main()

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

FIXTURE = Path(__file__).resolve().parents[1] / "fixtures" / "gtfs-mini"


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
        self.assertEqual((s.schema_version, s.feed_version, s.feed_start, s.feed_end), (1, 9001, 20270104, 20270430))
        self.assertEqual((s.stops, s.routes, s.services, s.trips), (14, 4, 4, 15))
        # train out, train in, bus, express bus, coach
        self.assertEqual(s.patterns, 5)
        # the inbound train has a normal and a slow timing
        self.assertEqual(s.timings, 6)
        self.assertEqual(s.bundle_bytes, self.path.stat().st_size)

    def test_meta(self):
        meta = dict(self.db.execute("SELECT key, value FROM meta"))
        self.assertEqual(
            meta, {"schema_version": "1", "feed_version": "9001", "feed_start": "20270104", "feed_end": "20270430"}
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


class LenientInputTests(unittest.TestCase):
    def compiled(self, edit):
        """The bytes of a bundle compiled from the mini feed after edit(feed folder)."""
        with tempfile.TemporaryDirectory() as tmp:
            feed = Path(tmp) / "feed"
            shutil.copytree(FIXTURE, feed)
            edit(feed)
            out = Path(tmp) / "out.sqlite"
            compile_bundle(feed, out)
            return out.read_bytes()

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

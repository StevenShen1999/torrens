import dataclasses
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

from torrens_pipeline.compile import CompileStats, compile_bundle
from torrens_pipeline.validate import ValidationError, adelaide_today, find_bundle_problems, find_problems, iso_date, validate

PIPELINE = Path(__file__).resolve().parents[1]
FIXTURE = PIPELINE / "fixtures" / "gtfs-mini"

STATS = CompileStats(
    schema_version=2,
    feed_version=9001,
    feed_start=20270104,
    feed_end=20270430,
    stops=14,
    routes=4,
    services=4,
    trips=1000,
    patterns=5,
    timings=6,
    links=8,
    shapes=5,
    trips_with_line=14,
    bundle_bytes=73728,
)
TODAY = date(2027, 1, 4)


def problems(today=TODAY, previous=None, **changes):
    return find_problems(dataclasses.replace(STATS, **changes), today=today, previous_manifest=previous)


class ValidateTests(unittest.TestCase):
    def test_a_good_bundle_passes(self):
        self.assertEqual(problems(), [])
        validate(STATS, today=TODAY)

    def test_refuses_no_trips(self):
        self.assertEqual(problems(trips=0), ["the bundle has no trips"])

    def test_refuses_no_stops(self):
        self.assertEqual(problems(stops=0), ["the bundle has no stops"])

    def test_refuses_an_expired_feed(self):
        self.assertEqual(problems(today=date(2027, 4, 30)), [])  # the last day still counts
        self.assertEqual(
            problems(today=date(2027, 5, 1)),
            ["the feed ended on 2027-04-30, before today in Adelaide (2027-05-01)"],
        )

    def test_refuses_a_feed_that_has_not_started(self):
        self.assertEqual(problems(today=date(2027, 1, 4)), [])  # the first day counts
        self.assertEqual(
            problems(today=date(2027, 1, 3)),
            ["the feed starts on 2027-01-04, after today in Adelaide (2027-01-03)"],
        )

    def test_refuses_a_large_drop_in_stops_or_routes(self):
        # 14 of 20 stops is exactly 30%, which is allowed; 4 of 5 routes is 20%.
        self.assertEqual(problems(previous={"stats": {"trips": 1000, "stops": 20, "routes": 5}}), [])
        self.assertEqual(
            problems(previous={"stats": {"stops": 21, "routes": 8}}),
            [
                "stops dropped by 33.3% since the previous release (21 to 14); the limit is 30.0%",
                "routes dropped by 50.0% since the previous release (8 to 4); the limit is 30.0%",
            ],
        )

    def test_refuses_a_large_trip_drop(self):
        previous = {"stats": {"trips": 1000}}
        self.assertEqual(problems(previous=previous, trips=700), [])  # exactly 30% is allowed
        self.assertEqual(
            problems(previous=previous, trips=699),
            ["trips dropped by 30.1% since the previous release (1000 to 699); the limit is 30.0%"],
        )
        self.assertEqual(problems(previous=previous, trips=5000), [])  # growth is fine

    def test_trip_drop_threshold_can_be_changed(self):
        previous = {"stats": {"trips": 1000}}
        stats = dataclasses.replace(STATS, trips=500)
        self.assertEqual(find_problems(stats, today=TODAY, previous_manifest=previous, max_trip_drop=0.5), [])
        self.assertEqual(len(find_problems(stats, today=TODAY, previous_manifest=previous, max_trip_drop=0.49)), 1)

    def test_previous_manifest_without_usable_stats_skips_the_comparison(self):
        for previous in (None, {}, {"feed_version": 9000}, {"stats": None}, {"stats": {}}, {"stats": {"trips": "many"}}, {"stats": {"trips": 0}}):
            with self.subTest(previous=previous):
                self.assertEqual(problems(previous=previous, trips=1), [])

    def test_validate_raises_with_every_problem(self):
        stats = dataclasses.replace(STATS, trips=0, stops=0)
        with self.assertRaises(ValidationError) as caught:
            validate(stats, today=date(2028, 1, 1), previous_manifest={"stats": {"trips": 10}})
        self.assertEqual(len(caught.exception.problems), 4)
        self.assertIn("the bundle has no trips; the bundle has no stops", str(caught.exception))


class BundleRowTests(unittest.TestCase):
    """Checks of the bundle's own rows, on the mini bundle after a change to it."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "mini.sqlite"
        self.stats = compile_bundle(FIXTURE, self.path)

    def problems(self, *statements):
        with closing(sqlite3.connect(self.path)) as db:
            for statement in statements:
                db.execute(statement)
            db.commit()
        return find_bundle_problems(self.path, today=TODAY)

    def test_the_mini_bundle_passes(self):
        self.assertEqual(self.problems(), [])
        validate(self.stats, today=TODAY, bundle_path=self.path)

    def test_refuses_a_bundle_with_no_walking_links(self):
        self.assertEqual(self.problems("DELETE FROM link"), ["the bundle has no walking links between stops"])

    def test_one_link_is_enough(self):
        self.assertEqual(self.problems("DELETE FROM link WHERE from_stop <> 201"), [])

    def test_refuses_when_fewer_than_nine_trips_in_ten_have_a_line(self):
        # 14 of the 15 trips have a line. Taking the express bus's away leaves 13: 86.7%.
        self.assertEqual(
            self.problems("DELETE FROM pattern_shape WHERE pattern_id = (SELECT pattern FROM trip WHERE id = 4001)"),
            ["only 13 of 15 trips (86.7%) have a route line; the limit is 90% (is shapes.txt missing?)"],
        )

    def test_exactly_nine_trips_in_ten_with_a_line_pass(self):
        # Without five of the trains, 9 of 10 trips have a line.
        fewer_trains = "DELETE FROM trip WHERE id IN (1002, 1003, 1004, 1101, 1201)"
        self.assertEqual(self.problems(fewer_trains), [])
        self.assertEqual(
            self.problems("DELETE FROM trip WHERE id = 1301"),
            ["only 8 of 9 trips (88.9%) have a route line; the limit is 90% (is shapes.txt missing?)"],
        )

    def test_a_trip_listed_in_trip_shape_counts_as_having_a_line(self):
        # The coach's pattern has no line, but a row of its own gives the trip one.
        self.assertEqual(
            self.problems(
                "INSERT INTO shape VALUES (9, X'00000202', X'0001')",
                "INSERT INTO trip_shape VALUES (5001, 9)",
                "DELETE FROM pattern_shape WHERE pattern_id = (SELECT pattern FROM trip WHERE id = 4001)",
            ),
            [],
        )

    def test_refuses_a_bundle_with_no_lines_at_all(self):
        problems = self.problems("DELETE FROM shape", "DELETE FROM pattern_shape", "DELETE FROM trip_shape")
        self.assertEqual(problems, ["only 0 of 15 trips (0.0%) have a route line; the limit is 90% (is shapes.txt missing?)"])

    def test_refuses_a_line_that_does_not_decode(self):
        with closing(sqlite3.connect(self.path)) as db:
            points = db.execute("SELECT hex(points) FROM shape WHERE id = 2").fetchone()[0]
        for name, change in {
            "points cut off in the middle of a number": f"UPDATE shape SET points = X'{points}80' WHERE id = 2",
            "a latitude without a longitude": f"UPDATE shape SET points = X'{points}02' WHERE id = 2",
            "stops cut off in the middle of a number": "UPDATE shape SET stops = X'000280' WHERE id = 2",
            "a single point": "UPDATE shape SET points = X'0202', stops = X'000000' WHERE id = 2",
            "no stops": "UPDATE shape SET stops = X'' WHERE id = 2",
            "a stop index past the last point": "UPDATE shape SET stops = X'000204' WHERE id = 2",
            "text where a blob belongs": "UPDATE shape SET points = 'line' WHERE id = 2",
        }.items():
            with self.subTest(name):
                self.setUp()
                self.assertEqual(self.problems(change), ["1 route lines cannot be decoded (the first is shape 2)"])

    def test_refuses_a_line_whose_stops_do_not_match_its_pattern(self):
        # Shape 2 belongs to the inbound train, which has three stops.
        expected = ["1 route lines do not have one stop index for each stop of a pattern that uses them (the first is shape 2)"]
        self.assertEqual(self.problems("UPDATE shape SET stops = X'0002' WHERE id = 2"), expected)
        self.setUp()
        self.assertEqual(self.problems("UPDATE shape SET stops = X'00020300' WHERE id = 2"), expected)

    def test_refuses_a_trip_on_a_line_made_for_another_pattern(self):
        # Shape 1 has the three stops of the outbound train; trip 4001's pattern also has three, 3001's has five.
        self.assertEqual(self.problems("INSERT INTO trip_shape VALUES (4001, 1)"), [])
        self.assertEqual(
            self.problems("INSERT INTO trip_shape VALUES (3001, 1)"),
            ["1 route lines do not have one stop index for each stop of a pattern that uses them (the first is shape 1)"],
        )

    def test_refuses_a_pattern_or_trip_that_points_at_no_line(self):
        self.assertEqual(
            self.problems("UPDATE pattern_shape SET shape_id = 77 WHERE shape_id = 2", "UPDATE trip_shape SET shape_id = 78"),
            ["2 patterns or trips refer to a route line that is not in the bundle"],
        )

    def test_validate_reports_the_rows_with_everything_else(self):
        self.problems("DELETE FROM link", "UPDATE shape SET points = X'80' WHERE id = 5")
        with self.assertRaises(ValidationError) as caught:
            validate(self.stats, today=date(2027, 5, 1), bundle_path=self.path)
        self.assertEqual(
            caught.exception.problems,
            [
                "the feed ended on 2027-04-30, before today in Adelaide (2027-05-01)",
                "no trip runs in the 7 days from 2027-05-01",
                "the bundle has no walking links between stops",
                "1 route lines cannot be decoded (the first is shape 5)",
            ],
        )


class DateTests(unittest.TestCase):
    def test_today_is_the_date_in_adelaide(self):
        # Adelaide is UTC+10:30 in January (daylight time) and UTC+9:30 in June.
        self.assertEqual(adelaide_today(datetime(2027, 1, 3, 13, 29, tzinfo=timezone.utc)), date(2027, 1, 3))
        self.assertEqual(adelaide_today(datetime(2027, 1, 3, 13, 30, tzinfo=timezone.utc)), date(2027, 1, 4))
        self.assertEqual(adelaide_today(datetime(2027, 6, 30, 14, 29, tzinfo=timezone.utc)), date(2027, 6, 30))
        self.assertEqual(adelaide_today(datetime(2027, 6, 30, 14, 30, tzinfo=timezone.utc)), date(2027, 7, 1))
        self.assertLessEqual(abs(adelaide_today() - datetime.now(timezone.utc).date()), timedelta(days=1))

    def test_importing_the_pipeline_needs_no_time_zone_database(self):
        # A machine without one fails when a zone is looked up. The pipeline
        # must import all the same: its caller may pass the date itself.
        code = (
            "import zoneinfo\n"
            "def no_database(key): raise zoneinfo.ZoneInfoNotFoundError(key)\n"
            "zoneinfo.ZoneInfo = no_database\n"
            "import torrens_pipeline.__main__, torrens_pipeline.validate as validate\n"
            "try: validate.adelaide_today()\n"
            "except zoneinfo.ZoneInfoNotFoundError: print('imported; only adelaide_today needs the database')\n"
        )
        result = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, cwd=PIPELINE, timeout=60)

        self.assertEqual((result.returncode, result.stdout.strip()), (0, "imported; only adelaide_today needs the database"), result.stderr)

    def test_iso_date(self):
        self.assertEqual(iso_date(20270104), "2027-01-04")
        self.assertEqual(iso_date(20261231), "2026-12-31")


if __name__ == "__main__":
    unittest.main()

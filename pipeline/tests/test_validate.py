import dataclasses
import unittest
from datetime import date, datetime, timedelta, timezone

from torrens_pipeline.compile import CompileStats
from torrens_pipeline.validate import ValidationError, adelaide_today, find_problems, iso_date, validate

STATS = CompileStats(
    schema_version=1,
    feed_version=9001,
    feed_start=20270104,
    feed_end=20270430,
    stops=14,
    routes=4,
    services=4,
    trips=1000,
    patterns=5,
    timings=6,
    bundle_bytes=57344,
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


class DateTests(unittest.TestCase):
    def test_today_is_the_date_in_adelaide(self):
        # Adelaide is UTC+10:30 in January (daylight time) and UTC+9:30 in June.
        self.assertEqual(adelaide_today(datetime(2027, 1, 3, 13, 29, tzinfo=timezone.utc)), date(2027, 1, 3))
        self.assertEqual(adelaide_today(datetime(2027, 1, 3, 13, 30, tzinfo=timezone.utc)), date(2027, 1, 4))
        self.assertEqual(adelaide_today(datetime(2027, 6, 30, 14, 29, tzinfo=timezone.utc)), date(2027, 6, 30))
        self.assertEqual(adelaide_today(datetime(2027, 6, 30, 14, 30, tzinfo=timezone.utc)), date(2027, 7, 1))
        self.assertLessEqual(abs(adelaide_today() - datetime.now(timezone.utc).date()), timedelta(days=1))

    def test_iso_date(self):
        self.assertEqual(iso_date(20270104), "2027-01-04")
        self.assertEqual(iso_date(20261231), "2026-12-31")


if __name__ == "__main__":
    unittest.main()

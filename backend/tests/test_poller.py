import json
import unittest

import index
from tests import pb
from tests.fakes import FakeClock, FakeUpstream, MemoryStore
from tests.test_alerts_api import sample_alerts
from tests.test_api import T, sample_feed
from torrens_realtime.poller import Poller
from torrens_realtime.stored import ALERTS_KEY, SHARD_KEYS, VERSION_KEY, shard_key, unpack
from torrens_realtime.upstream import SERVICE_ALERTS_URL, TRIP_UPDATES_URL, VEHICLE_POSITIONS_URL, VERSION_URL

MINUTE = T // 60  # 30,000,000: a minute that is a multiple of five


class PollerTestCase(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock(T + 2)
        self.upstream = FakeUpstream(version=b"1734\n", feed=sample_feed(), alerts=sample_alerts())
        self.store = MemoryStore()
        self.poller = Poller(self.upstream, self.clock, self.store)

    def run_minutes(self, first: int, count: int) -> list[dict]:
        reports = []
        for minute in range(first, first + count):
            self.clock.now = minute * 60 + 2
            reports.append(self.poller.run(minute))
        return reports


class ScheduleTests(PollerTestCase):
    def test_every_run_fetches_trip_updates(self):
        self.run_minutes(MINUTE, 7)

        self.assertEqual(self.upstream.count(TRIP_UPDATES_URL), 7)

    def test_every_fifth_run_also_fetches_the_alerts_and_the_version(self):
        self.run_minutes(MINUTE, 1)  # the first run of a new copy: everything
        self.upstream.calls.clear()

        reports = self.run_minutes(MINUTE + 1, 10)

        slow = [report["service_alerts"] for report in reports]
        self.assertEqual(slow, ["skipped"] * 4 + ["stored"] + ["skipped"] * 4 + ["stored"])
        self.assertEqual([report["version"] for report in reports], slow)
        self.assertEqual(self.upstream.count(TRIP_UPDATES_URL), 10)
        self.assertEqual(self.upstream.count(SERVICE_ALERTS_URL), 2)
        self.assertEqual(self.upstream.count(VERSION_URL), 2)

    def test_the_first_run_of_a_new_copy_stores_everything_whatever_the_minute(self):
        report = self.poller.run(MINUTE + 3)

        self.assertEqual(report, {"trip_updates": "stored", "service_alerts": "stored", "version": "stored"})
        self.assertEqual(self.poller.run(MINUTE + 4)["service_alerts"], "skipped")

    def test_a_slow_feed_that_failed_on_the_first_run_is_tried_again_on_the_next(self):
        self.upstream.alerts = OSError("timed out")
        first = self.poller.run(MINUTE + 1)
        self.upstream.alerts = sample_alerts()
        second = self.poller.run(MINUTE + 2)
        third = self.poller.run(MINUTE + 3)

        self.assertEqual((first["service_alerts"], first["version"]), ("fetch failed", "stored"))
        self.assertEqual((second["service_alerts"], second["version"]), ("stored", "skipped"))
        self.assertEqual(third["service_alerts"], "skipped")

    def test_never_fetches_vehicle_positions(self):
        self.run_minutes(MINUTE, 11)

        self.assertEqual(self.upstream.count(VEHICLE_POSITIONS_URL), 0)

    def test_without_a_minute_it_uses_the_clock(self):
        self.poller.run()
        self.upstream.calls.clear()
        self.clock.now = (MINUTE + 4) * 60 + 59

        self.assertEqual(self.poller.run()["version"], "skipped")
        self.clock.now = (MINUTE + 5) * 60
        self.assertEqual(self.poller.run()["version"], "stored")


class WriteTests(PollerTestCase):
    def test_stores_every_shard_the_alerts_and_the_version(self):
        self.poller.run(MINUTE)

        self.assertEqual(sorted(self.store.records), sorted([*SHARD_KEYS, ALERTS_KEY, VERSION_KEY]))
        self.assertEqual(len(SHARD_KEYS), 32)
        self.assertEqual([len(keys) for keys in self.store.writes], [32, 1, 1])
        self.assertTrue(all(record.fetched_at == T + 2 for record in self.store.records.values()))

    def test_a_trip_is_stored_in_its_own_shard_as_flat_numbers_relative_to_the_header(self):
        self.poller.run(MINUTE)

        shard = unpack(self.store.records[shard_key("1001")].body)

        self.assertEqual(shard["as_of"], T)
        self.assertEqual(shard["trips"]["1001"], [14, 6702, 60, None, 15, 6683, 120, 150, 999, 6665, None, 300])
        held = {trip for key in SHARD_KEYS for trip in unpack(self.store.records[key].body)["trips"]}
        self.assertEqual(held, {"1001", "1002", "1003"})

    def test_shards_without_trips_are_still_written(self):
        self.poller.run(MINUTE)

        empty = [key for key in SHARD_KEYS if not unpack(self.store.records[key].body)["trips"]]
        self.assertEqual(len(empty), 32 - len({shard_key(trip) for trip in ("1001", "1002", "1003")}))
        self.assertTrue(all(unpack(self.store.records[key].body)["as_of"] == T for key in empty))

    def test_a_trip_that_left_the_feed_leaves_the_table(self):
        self.poller.run(MINUTE)
        self.upstream.feed = pb.feed(T + 60, [pb.trip("1002", [pb.stop(2, "16282", arrival=T + 90)])])

        self.poller.run(MINUTE + 1)

        self.assertNotIn("1001", unpack(self.store.records[shard_key("1001")].body)["trips"])
        self.assertEqual(unpack(self.store.records[shard_key("1002")].body)["trips"]["1002"], [2, 16282, 30, None])

    def test_alerts_are_stored_as_they_will_be_served(self):
        self.poller.run(MINUTE)

        stored = unpack(self.store.records[ALERTS_KEY].body)

        self.assertEqual(stored["as_of"], T + 37800)
        first = stored["alerts"][0]
        self.assertEqual(first["description"], "Buses 286, 287 and 288 turn left.")  # HTML already turned into text
        self.assertEqual(first["periods"], [{"start": T - 900, "end": T + 900}])  # split period already joined
        self.assertEqual(first["cause"], "construction")
        self.assertEqual([alert["id"] for alert in stored["alerts"]], ["A1", "A2", "A3", "A4", "A5"])

    def test_the_version_is_stored_as_digits(self):
        self.poller.run(MINUTE)

        self.assertEqual(self.store.records[VERSION_KEY].body, b"1734")


class FailureTests(PollerTestCase):
    def setUp(self):
        super().setUp()
        self.poller.run(MINUTE)
        self.before = dict(self.store.records)
        self.clock.advance(300)

    def test_a_failed_fetch_leaves_the_previous_copy_in_place(self):
        self.upstream.feed = OSError("timed out")
        self.upstream.alerts = OSError("connection reset")
        self.upstream.version = OSError("timed out")

        report = self.poller.run(MINUTE + 5)

        self.assertEqual(report, {"trip_updates": "fetch failed", "service_alerts": "fetch failed", "version": "fetch failed"})
        self.assertEqual(self.store.records, self.before)

    def test_a_feed_that_does_not_decode_leaves_the_previous_copy_in_place(self):
        self.upstream.feed = b"<html>Service Unavailable</html>"
        self.upstream.alerts = sample_alerts()[:-5]
        self.upstream.version = b"not a number"

        report = self.poller.run(MINUTE + 5)

        self.assertEqual(report, {"trip_updates": "bad feed", "service_alerts": "bad feed", "version": "bad feed"})
        self.assertEqual(self.store.records, self.before)

    def test_one_feed_failing_does_not_stop_the_others(self):
        self.upstream.feed = OSError("timed out")
        self.upstream.version = b"1735\n"

        report = self.poller.run(MINUTE + 5)

        self.assertEqual(report, {"trip_updates": "fetch failed", "service_alerts": "stored", "version": "stored"})
        self.assertEqual(self.store.records[VERSION_KEY].body, b"1735")
        self.assertEqual(self.store.records[VERSION_KEY].fetched_at, T + 302)
        self.assertEqual(self.store.records[SHARD_KEYS[0]], self.before[SHARD_KEYS[0]])

    def test_a_failed_write_is_reported_and_the_next_run_tries_again(self):
        self.store.fail_writes = True
        failed = self.poller.run(MINUTE + 5)
        self.store.fail_writes = False
        self.upstream.feed = sample_feed(T + 360)
        self.clock.advance(60)
        recovered = self.poller.run(MINUTE + 6)

        self.assertEqual(failed, {"trip_updates": "store failed", "service_alerts": "store failed", "version": "store failed"})
        self.assertEqual(recovered["trip_updates"], "stored")
        self.assertEqual(unpack(self.store.records[SHARD_KEYS[0]].body)["as_of"], T + 360)

    def test_an_older_copy_from_upstream_is_not_stored(self):
        self.upstream.feed = sample_feed(T - 120)

        report = self.poller.run(MINUTE + 6)

        self.assertEqual(report["trip_updates"], "older copy")
        self.assertEqual(self.store.records, self.before)

    def test_the_same_copy_again_is_stored_again_with_its_new_fetch_time(self):
        self.assertEqual(self.poller.run(MINUTE + 6)["trip_updates"], "stored")
        self.assertEqual(self.store.records[SHARD_KEYS[0]].fetched_at, T + 302)


class EntryPointTests(PollerTestCase):
    def setUp(self):
        super().setUp()
        self.lines: list[str] = []
        self.poll = index.make_poll(self.poller, log=self.lines.append, timer=self.clock)

    def test_runs_the_minute_the_schedule_names_and_writes_one_log_line(self):
        self.poll({"scheduled_time": "2027-01-15T08:01:00Z"}, None)  # first run: everything
        report = self.poll({"scheduled_time": "2027-01-15T08:04:00Z"}, None)
        self.poll({"scheduled_time": "2027-01-15T08:05:00Z"}, None)

        self.assertEqual(report, {"trip_updates": "stored", "service_alerts": "skipped", "version": "skipped"})
        self.assertEqual(len(self.lines), 3)
        self.assertEqual(
            json.loads(self.lines[1]),
            {"level": "INFO", "poll": 30000004, "ms": 0, "trip_updates": "stored", "service_alerts": "skipped", "version": "skipped"},
        )
        self.assertEqual(json.loads(self.lines[2])["service_alerts"], "stored")

    def test_reads_the_schedules_time(self):
        cases = {
            "2027-01-15T08:00:00Z": 30000000,
            "2027-01-15T08:00:59Z": 30000000,
            "2027-01-15T08:01:00.000Z": 30000001,
            "1970-01-01T00:05:00Z": 5,
        }
        for text, minute in cases.items():
            with self.subTest(text=text):
                self.assertEqual(index.scheduled_minute({"scheduled_time": text}), minute)

    def test_an_event_without_a_usable_time_falls_back_to_the_clock(self):
        for event in ({}, None, [], "x", {"scheduled_time": "<aws.scheduler.scheduled-time>"}, {"scheduled_time": 5}, {"scheduled_time": "2027-13-45T99:00:00Z"}, {"scheduled_time": "2027-01-15 08:00:00"}):
            with self.subTest(event=event):
                self.assertIsNone(index.scheduled_minute(event))

        self.poll({}, None)
        self.assertEqual(json.loads(self.lines[-1])["trip_updates"], "stored")

    def test_a_failure_is_logged_as_an_error(self):
        self.upstream.feed = OSError("timed out")

        self.poll({"scheduled_time": "2027-01-15T08:00:00Z"}, None)

        line = json.loads(self.lines[0])
        self.assertEqual((line["level"], line["trip_updates"]), ("ERROR", "fetch failed"))

    def test_the_log_never_holds_feed_content(self):
        self.poll({"scheduled_time": "2027-01-15T08:00:00Z"}, None)

        (line,) = self.lines
        self.assertLess(len(line), 200)
        for secret in ("1001", "6702", "Detour", "1734", "286"):
            self.assertNotIn(secret, line)

    def test_a_bug_becomes_one_short_error_line(self):
        class Broken:
            def run(self, minute):
                raise KeyError("a secret from the feed")

        poll = index.make_poll(Broken(), log=self.lines.append)

        self.assertEqual(poll({}, None), {"error": "KeyError"})
        self.assertEqual(len(self.lines), 1)
        self.assertEqual(json.loads(self.lines[0])["level"], "ERROR")
        self.assertNotIn("secret", self.lines[0])


if __name__ == "__main__":
    unittest.main()

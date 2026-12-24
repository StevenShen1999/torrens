"""The poller with the recorder attached: when it records, what it carries, and
that nothing in it can break a poll or the reader."""

import json
import os
import tempfile
import unittest

import index
from tests import bundle, pb
from tests.bundle import DAY, MANIFEST_URL, T
from tests.fakes import FakeClock, FakeUpstream, MemoryHistory, MemoryStore, stored_api
from tests.test_recorder import listing
from torrens_realtime.history import DayRecord
from torrens_realtime.stored import HISTORY_STATE_KEY, SHARD_KEYS, VERSION_KEY
from torrens_realtime.store import StoreError
from torrens_realtime.timetable import MANIFEST_TTL_SECONDS

MINUTE = T // 60


class HistoryPollerTestCase(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name
        self.clock = FakeClock(T - 30)
        self.upstream = FakeUpstream(version=b"1734\n", feed=pb.feed(T - 30), alerts=pb.message(T))
        self.store = MemoryStore()
        self.history = MemoryHistory()
        self.copies = 0
        self.poller = self.new_copy()

    def publish(self, **options) -> None:
        self.upstream.bodies.update(bundle.published(self.folder, **options))

    def new_copy(self):
        """A new copy of the poller function, with its own /tmp and nothing in memory."""
        self.copies += 1
        work = os.path.join(self.folder, f"tmp{self.copies}")
        os.mkdir(work)
        environ = {"TORRENS_TABLE": "feeds", "TORRENS_HISTORY_TABLE": "history", "TORRENS_MANIFEST_URL": MANIFEST_URL}
        poller = index.make_poller(
            environ, fetch=self.upstream, clock=self.clock, store_for=lambda table: self.store,
            history_for=lambda table: self.history, fetch_bundle=self.upstream,
        )  # fmt: skip
        poller._history._timetables._directory = work
        return poller

    def poll(self, as_of: int, *trips: bytes, minute: int | None = None, poller=None) -> dict:
        self.clock.now = as_of + 12  # the poll runs a little after the feed's own time
        self.upstream.feed = pb.feed(as_of, list(trips))
        return (poller or self.poller).run(minute)

    def run_5001(self, late: int = 30, poller=None) -> None:
        for first, as_of in enumerate((T - 30, T + 40, T + 220, T + 400, T + 520, T + 640)):
            trips = [listing(5001, first=first, late=late)] if first < 5 else []
            self.poll(as_of, *trips, poller=poller)


class SkippingTests(HistoryPollerTestCase):
    def assert_live_feeds_stored(self, report: dict) -> None:
        self.assertEqual((report["trip_updates"], report["service_alerts"], report["version"]), ("stored", "stored", "stored"))
        self.assertTrue(all(key in self.store.records for key in SHARD_KEYS))

    def test_with_no_release_yet_it_polls_as_before_and_says_why_it_records_nothing(self):
        report = self.poll(T - 30, listing(5001, late=30))

        self.assert_live_feeds_stored(report)
        self.assertEqual(report["history"], "off: no timetable: the manifest cannot be fetched")
        self.assertNotIn(HISTORY_STATE_KEY, self.store.records)  # and it adds no write
        self.assertEqual(self.history.adds, [])

    def test_a_bundle_that_does_not_verify(self):
        self.publish(sha256="0" * 64)

        report = self.poll(T - 30, listing(5001, late=30))

        self.assert_live_feeds_stored(report)
        self.assertEqual(report["history"], "off: no timetable: the bundle does not match the manifest's checksum")

    def test_a_timetable_that_is_not_upstreams_version(self):
        self.publish(feed_version=1733)

        report = self.poll(T - 30, listing(5001, late=30))

        self.assert_live_feeds_stored(report)
        self.assertEqual(report["history"], "off: timetable 1733, upstream 1734")
        self.assertEqual(self.history.adds, [])

    def test_an_upstream_version_that_could_not_be_read(self):
        self.publish()
        self.upstream.version = OSError("timed out")

        report = self.poll(T - 30, listing(5001, late=30))

        self.assertEqual(report["version"], "fetch failed")
        self.assertEqual(report["history"], "off: the upstream version is not known")

    def test_a_poll_whose_trip_updates_failed_records_nothing_and_loses_nothing(self):
        self.publish()
        self.poll(T - 30, listing(5001, late=30))
        self.upstream.feed = OSError("timed out")
        self.clock.advance(60)
        failed = self.poller.run()
        self.poll(T + 100, listing(5001, first=1, late=30))

        self.assertEqual((failed["trip_updates"], failed["history"]), ("fetch failed", "waiting: no new poll"))
        self.assertEqual(self.poller._history._recorder._open["5001"].done, {0: 30})

    def test_it_starts_recording_once_a_release_appears(self):
        first = self.poll(T - 30, listing(5001, late=30))
        self.publish()
        self.clock.advance(MANIFEST_TTL_SECONDS)
        later = self.poll(T + 300, listing(5001, first=2, late=30))

        self.assertTrue(first["history"].startswith("off: no timetable"))
        self.assertEqual(later["history"], "recording")


class RecordingTests(HistoryPollerTestCase):
    def setUp(self):
        super().setUp()
        self.publish()

    def test_records_a_trip_and_writes_it_once(self):
        self.run_5001()

        self.assertEqual(self.history.adds, [("5001", DAY)])
        self.assertEqual(
            self.history.records[("5001", DAY)],
            DayRecord("5001", DAY, 1734, "GAW", {seq: (100 + seq, 30) for seq in range(5)}),
        )

    def test_the_report_says_what_was_done(self):
        self.poll(T - 30, listing(5001, late=30))
        passing = self.poll(T + 40, listing(5001, first=1, late=30))
        ending = self.poll(T + 100)

        self.assertEqual({k: passing[k] for k in ("history", "passed", "written", "open")}, {"history": "recording", "passed": 1, "written": 0, "open": 1})
        self.assertEqual({k: ending[k] for k in ("history", "passed", "written", "open")}, {"history": "recording", "passed": 1, "written": 1, "open": 0})

    def test_the_state_rides_along_as_one_small_item_a_poll(self):
        self.poll(T - 30, listing(5001, late=30))
        self.store.writes.clear()

        self.poll(T + 40, listing(5001, first=1, late=30), minute=MINUTE + 1)

        self.assertEqual([len(keys) for keys in self.store.writes], [32, 1])  # the shards, then the state
        self.assertEqual(self.store.writes[1], [HISTORY_STATE_KEY])
        self.assertLess(len(self.store.records[HISTORY_STATE_KEY].body), 60)
        self.assertEqual(self.history.adds, [])  # and no write per stop

    def test_the_timetable_is_downloaded_once_per_copy(self):
        self.run_5001()

        bundle_url = MANIFEST_URL.rsplit("/", 1)[0] + "/torrens-1734.sqlite.xz"
        self.assertEqual(self.upstream.count(bundle_url), 1)
        self.assertEqual(self.upstream.count(MANIFEST_URL), 2)  # eleven minutes of polls: looked for again after five

    def test_the_log_line_has_the_numbers_and_no_feed_content(self):
        lines: list[str] = []
        poll = index.make_poll(self.poller, log=lines.append, timer=self.clock)
        self.upstream.feed = pb.feed(T - 30, [listing(5001, late=30)])
        poll({"scheduled_time": "2027-01-15T08:00:00Z"}, None)
        self.upstream.feed = pb.feed(T + 40, [listing(5001, first=1, late=30)])
        self.clock.advance(60)
        poll({"scheduled_time": "2027-01-15T08:01:00Z"}, None)

        line = json.loads(lines[1])
        self.assertEqual((line["level"], line["history"], line["passed"], line["written"], line["open"]), ("INFO", "recording", 1, 0, 1))
        self.assertLess(len(lines[1]), 260)
        for secret in ("5001", "GAW", '"100"', "1734"):
            self.assertNotIn(secret, lines[1])

    def test_not_recording_is_not_an_error_in_the_log(self):
        self.upstream.bodies[MANIFEST_URL] = OSError("HTTP Error 404: Not Found")
        lines: list[str] = []
        index.make_poll(self.new_copy(), log=lines.append, timer=self.clock)({}, None)

        line = json.loads(lines[0])
        self.assertEqual(line["level"], "INFO")
        self.assertTrue(line["history"].startswith("off: no timetable"))


class ColdStartTests(HistoryPollerTestCase):
    def setUp(self):
        super().setUp()
        self.publish()

    def test_a_new_copy_of_the_poller_carries_on_with_the_trips_in_progress(self):
        self.poll(T - 30, listing(5001, late=30))
        self.poll(T + 40, listing(5001, first=1, late=30))
        self.poll(T + 220, listing(5001, first=2, late=30))

        second = self.new_copy()  # nothing in memory: only the two tables
        for first, as_of in ((3, T + 400), (4, T + 520), (5, T + 640)):
            trips = [listing(5001, first=first, late=30)] if first < 5 else []
            self.poll(as_of, *trips, poller=second)

        self.assertEqual(self.history.adds, [("5001", DAY)])  # still one write
        self.assertEqual(self.history.delays("5001", DAY), {seq: 30 for seq in range(5)})

    def test_it_reads_what_the_last_copy_left_before_it_overwrites_it(self):
        self.poll(T - 30, listing(5001, late=30))
        self.poll(T + 40, listing(5001, first=1, late=30))
        self.store.reads.clear()
        self.store.writes.clear()

        second = self.new_copy()
        self.poll(T + 220, listing(5001, first=2, late=30), minute=MINUTE + 3, poller=second)

        self.assertEqual(self.store.reads, [[HISTORY_STATE_KEY, *SHARD_KEYS]])  # one read, once
        self.assertEqual(second._history._recorder._open["5001"].done, {0: 30, 1: 30})
        self.poll(T + 400, listing(5001, first=3, late=30), minute=MINUTE + 4, poller=second)
        self.assertEqual(len(self.store.reads), 1)

    def test_a_table_that_cannot_be_read_at_start_up_costs_only_what_was_held(self):
        self.poll(T - 30, listing(5001, late=30))
        self.poll(T + 40, listing(5001, first=1, late=30))
        self.store.fail_reads = True
        second = self.new_copy()
        report = self.poll(T + 220, listing(5001, first=2, late=30), poller=second)
        for first, as_of in ((3, T + 400), (4, T + 520), (5, T + 640)):
            trips = [listing(5001, first=first, late=30)] if first < 5 else []
            self.poll(as_of, *trips, poller=second)

        self.assertEqual((report["trip_updates"], report["history"]), ("stored", "recording"))
        self.assertEqual(self.history.delays("5001", DAY), {2: 30, 3: 30, 4: 30})


class TimetableChangeTests(HistoryPollerTestCase):
    def setUp(self):
        super().setUp()
        self.publish()

    def test_a_new_upstream_version_stops_recording_and_writes_the_trips_in_progress(self):
        self.poll(T - 30, listing(5001, late=30), listing(5002, late=10))
        self.poll(T + 40, listing(5001, first=1, late=30), listing(5002, first=1, late=10))

        self.upstream.version = b"1735\n"
        report = self.poll(T + 100, listing(5001, first=1, late=30), minute=MINUTE + 5)  # a run that reads the version

        self.assertEqual(report["history"], "off: timetable 1734, upstream 1735")
        self.assertEqual(report["written"], 2)
        self.assertEqual(self.history.records[("5001", DAY)], DayRecord("5001", DAY, 1734, "GAW", {0: (100, 30)}))
        self.assertEqual(self.history.records[("5002", DAY)].stops, {0: (200, 10)})
        self.assertEqual(report["trip_updates"], "stored")  # and the live feed went on

    def test_it_records_again_once_the_new_timetable_is_released(self):
        self.poll(T - 30, listing(5001, late=30))
        self.poll(T + 40, listing(5001, first=1, late=30))
        self.upstream.version = b"1735\n"
        self.poll(T + 100, listing(5001, first=1, late=30), minute=MINUTE + 5)

        self.publish(feed_version=1735)
        resumed = self.poll(T + 400, listing(5001, first=2, late=44))  # five minutes on: the manifest is read again
        self.poll(T + 500, listing(5001, first=3, late=44))
        self.poll(T + 560)

        self.assertEqual(resumed["history"], "recording")
        # Under the new version the trip id is the new timetable's: the record is replaced, not mixed.
        self.assertEqual(self.history.records[("5001", DAY)], DayRecord("5001", DAY, 1735, "GAW", {2: (102, 44), 3: (103, 44)}))

    def test_no_stale_state_is_left_behind_when_recording_stops(self):
        self.poll(T - 30, listing(5001, late=30))
        self.poll(T + 40, listing(5001, first=1, late=30))
        self.upstream.version = b"1735\n"
        self.poll(T + 100, listing(5001, first=1, late=30), minute=MINUTE + 5)

        second = self.new_copy()
        self.upstream.version = b"1734\n"
        self.poll(T + 400, listing(5001, first=2, late=30), minute=MINUTE + 10, poller=second)

        # Stop 0 was written when recording stopped and is not held again. Stop 1
        # passed since the last stored poll, which had it 50 s away.
        self.assertEqual(second._history._recorder._open["5001"].done, {1: 30})


class NeverBreaksTests(HistoryPollerTestCase):
    """A failing history path must not touch a poll or the three existing routes."""

    def setUp(self):
        super().setUp()
        self.publish()

    def assert_live_path_works(self, report: dict) -> None:
        self.assertEqual((report["trip_updates"], report["service_alerts"], report["version"]), ("stored", "stored", "stored"))
        api = stored_api(self.store, self.upstream, self.clock)
        self.assertEqual(api.handle("GET", "/v1/predictions", "feed=1734&trips=5001").status, 200)
        self.assertEqual(api.handle("GET", "/v1/alerts", "routes=GAW").status, 200)

    def test_a_history_table_that_does_not_answer(self):
        self.history.fail = True
        self.poll(T - 30, listing(5001, late=30))
        report = self.poll(T + 40)

        self.assert_live_path_works(report)
        self.assertEqual((report["history"], report["waiting"]), ("failed: the history table", 1))

        self.history.fail = False
        self.assertEqual(self.poll(T + 100)["written"], 1)  # and the trip is written when the table is back

    def test_a_state_that_cannot_be_stored(self):
        original = self.store.write

        def write(records):
            if HISTORY_STATE_KEY in records:
                raise StoreError("no room")
            original(records)

        self.store.write = write
        report = self.poll(T - 30, listing(5001, late=30))

        self.assert_live_path_works(report)
        self.assertEqual(report["history"], "failed: the state")

    def test_a_bug_in_the_recorder(self):
        self.poller._history._recorder.observe = lambda feed, timetable: 1 / 0
        report = self.poll(T - 30, listing(5001, late=30))

        self.assert_live_path_works(report)
        self.assertEqual(report["history"], "failed: ZeroDivisionError")

    def test_a_bug_in_the_timetable_loader(self):
        self.poller._history._timetables.current = lambda: 1 / 0
        report = self.poll(T - 30, listing(5001, late=30))

        self.assert_live_path_works(report)
        self.assertEqual(report["history"], "failed: ZeroDivisionError")

    def test_a_bundle_that_turns_out_broken_in_use(self):
        self.poll(T - 30, listing(5001, late=30))
        self.poller._history._timetables._timetable._db.close()  # the file under it is gone
        report = self.poll(T + 40, listing(5001, first=1, late=30), listing(5002))

        self.assert_live_path_works(report)
        self.assertTrue(report["history"].startswith("failed: "))

    def test_a_failure_is_an_error_in_the_log_but_the_poll_still_counts(self):
        self.history.fail = True
        lines: list[str] = []
        poll = index.make_poll(self.poller, log=lines.append, timer=self.clock)
        self.upstream.feed = pb.feed(T - 30, [listing(5001, late=30)])
        poll({}, None)
        self.upstream.feed = pb.feed(T + 40)
        self.clock.advance(60)
        report = poll({}, None)

        self.assertEqual(json.loads(lines[1])["level"], "ERROR")
        self.assertEqual(report["trip_updates"], "stored")  # deploy.sh's first-poll check still passes

    def test_without_a_manifest_address_nothing_is_recorded_and_nothing_is_fetched(self):
        environ = {"TORRENS_TABLE": "feeds", "TORRENS_HISTORY_TABLE": "history"}
        for address in (None, ""):
            with self.subTest(address=address):
                poller = index.make_poller(
                    environ | ({"TORRENS_MANIFEST_URL": address} if address is not None else {}),
                    fetch=self.upstream, clock=self.clock, store_for=lambda table: self.store,
                    history_for=lambda table: self.history, fetch_bundle=self.upstream,
                )  # fmt: skip

                report = poller.run()

                self.assertEqual(report["history"], "off: no manifest address")
                self.assertEqual(report["trip_updates"], "stored")
                self.assertEqual(self.upstream.count(MANIFEST_URL), 0)

    def test_without_a_history_table_the_poller_is_as_it_was(self):
        poller = index.make_poller({"TORRENS_TABLE": "feeds"}, fetch=self.upstream, clock=self.clock, store_for=lambda table: self.store)

        report = poller.run()

        self.assertEqual(report, {"trip_updates": "stored", "service_alerts": "stored", "version": "stored"})
        self.assertEqual(self.upstream.count(MANIFEST_URL), 0)
        self.assertEqual(self.store.reads, [])
        self.assertEqual(self.store.records[VERSION_KEY].body, b"1734")


if __name__ == "__main__":
    unittest.main()

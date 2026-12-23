"""The reader answering from the table the poller fills."""

import pathlib
import unittest

from tests.fakes import FakeClock, FakeUpstream, MemoryStore, make_api, poll_once, stored_api
from tests.test_alerts_api import sample_alerts
from tests.test_api import T, sample_feed
from tests.test_vehicles_api import sample_vehicles
from torrens_realtime.poller import Poller
from torrens_realtime.store import Record
from torrens_realtime.stored import (
    ALERTS_KEY,
    GRACE_SECONDS,
    SHARD_KEYS,
    VEHICLES_KEY,
    VERSION_KEY,
    keep_until,
    pack,
    pack_trips,
    shard_key,
    unpack,
    unpack_trip,
)
from torrens_realtime.upstream import SERVICE_ALERTS_URL, TRIP_UPDATES_URL, VEHICLE_POSITIONS_URL, VERSION_URL

FIXTURES = pathlib.Path(__file__).parent / "fixtures"
PREDICTIONS = "/v1/predictions"
VEHICLES = "/v1/vehicles"
ALERTS = "/v1/alerts"


class StoredTestCase(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock(T + 2)
        self.upstream = FakeUpstream(
            version=b"1734\n", feed=sample_feed(), vehicles=sample_vehicles(), alerts=sample_alerts()
        )
        self.store = MemoryStore()
        self.report = poll_once(self.store, self.upstream, self.clock)
        self.upstream.calls.clear()
        self.store.reads.clear()
        self.store.writes.clear()
        self.api = stored_api(self.store, self.upstream, self.clock)

    def get(self, path: str, query: str):
        return self.api.handle("GET", path, query)


class CodecTests(unittest.TestCase):
    def test_trips_come_back_exactly_as_they_went_in(self):
        trips = {
            "1001": [
                {"seq": 14, "stop": 6702, "arrival": T + 60, "departure": None},
                {"seq": 999, "stop": None, "arrival": None, "departure": T - 5},
                {"seq": None, "stop": 16281, "arrival": T, "departure": T},
            ],
            "1003": [],
        }

        bodies = pack_trips(T, trips)

        self.assertEqual(sorted(bodies), SHARD_KEYS)
        for trip_id, stops in trips.items():
            shard = unpack(bodies[shard_key(trip_id)])
            self.assertEqual(unpack_trip(shard["as_of"], shard["trips"][trip_id]), stops)

    def test_a_trip_always_falls_in_the_same_shard(self):
        self.assertEqual(shard_key("1086155"), "trip_updates.32.29")
        self.assertEqual({shard_key(str(n)) for n in range(5000)}, set(SHARD_KEYS))

    def test_a_body_that_is_not_ours_is_a_value_error(self):
        for body in (b"", b"not gzip", pack({"a": 1})[:-4], b"\x1f\x8b\x08\x00garbage"):
            with self.subTest(body=body):
                with self.assertRaises(ValueError):
                    unpack(body)

    def test_how_long_a_reader_keeps_a_stored_copy(self):
        now = 1000.0
        # Fetched 20 s ago, replaced every 60 s: look again 10 s after the next copy is due.
        self.assertEqual(keep_until(now, now - 20, window=60, period=60), now + 40 + GRACE_SECONDS)
        # Never longer than the window.
        self.assertEqual(keep_until(now, now - 20, window=120, period=300), now + 120)
        self.assertEqual(keep_until(now, now + 3600, window=60, period=60), now + 60)
        # The stored copy is overdue (the poller is late or down): a whole window, not a tight loop.
        self.assertEqual(keep_until(now, now - 71, window=60, period=60), now + 60)
        self.assertEqual(keep_until(now, now - 86400, window=60, period=60), now + 60)


class SameAnswersTests(StoredTestCase):
    """For the same feed bytes, both ways of getting the feeds give the same body."""

    def setUp(self):
        super().setUp()
        self.on_demand = make_api(self.upstream, self.clock)

    def assert_same(self, path: str, query: str, status: int = 200):
        stored = self.get(path, query)
        fetched = self.on_demand.handle("GET", path, query)
        self.assertEqual(stored.status, status)
        self.assertEqual((stored.status, stored.body, stored.headers), (fetched.status, fetched.body, fetched.headers))
        return stored.body

    def test_predictions(self):
        body = self.assert_same(PREDICTIONS, "feed=1734&trips=1002,1001,424242,1003")

        self.assertEqual(list(body["trips"]), ["1002", "1001", "1003"])
        self.assertEqual(body["as_of"], T)

    def test_vehicles(self):
        for query in ("feed=1734&routes=200", "feed=1734&trips=1001,1004&routes=H30", "feed=1734&routes=NOPE"):
            with self.subTest(query=query):
                self.assert_same(VEHICLES, query)

    def test_alerts(self):
        for query in ("routes=286", "stops=6702&trips=1001", "routes=H30,GLNELG", "routes=NOPE"):
            with self.subTest(query=query):
                self.assert_same(ALERTS, query)

    def test_the_version_check_and_bad_requests(self):
        self.assert_same(PREDICTIONS, "feed=1733&trips=1001", status=409)
        self.assert_same(VEHICLES, "feed=1&routes=200", status=409)
        self.assert_same(PREDICTIONS, "feed=1734", status=400)
        self.assert_same(ALERTS, "", status=400)
        self.assert_same("/nope", "", status=404)

    def test_the_publishers_own_feeds(self):
        upstream = FakeUpstream(
            version=b"1734\n",
            feed=(FIXTURES / "trip_updates_3_trips.pb").read_bytes(),
            vehicles=(FIXTURES / "vehicle_positions_3_vehicles.pb").read_bytes(),
            alerts=(FIXTURES / "service_alerts_2_alerts.pb").read_bytes(),
        )
        store = MemoryStore()
        poll_once(store, upstream, self.clock)
        stored, fetched = stored_api(store, upstream, self.clock), make_api(upstream, self.clock)

        for path, query in (
            (PREDICTIONS, "feed=1734&trips=1086155,1205068,1206940"),
            (VEHICLES, "feed=1734&routes=200,G10,GLNELG,GAW,H30&trips=1202905"),
            (ALERTS, "routes=286,222"),
        ):
            with self.subTest(path=path):
                one, other = stored.handle("GET", path, query), fetched.handle("GET", path, query)
                self.assertEqual((one.status, one.body), (200, other.body))
                self.assertTrue(one.body.get("trips") or one.body.get("vehicles") or one.body.get("alerts"))


class NothingStoredTests(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock(T + 2)
        self.upstream = FakeUpstream(version=b"1734\n", feed=sample_feed(), alerts=sample_alerts())
        self.store = MemoryStore()
        self.api = stored_api(self.store, self.upstream, self.clock)

    def test_502_on_every_route_before_the_first_poll(self):
        for path, query in ((PREDICTIONS, "feed=1734&trips=1001"), (VEHICLES, "feed=1734&routes=200"), (ALERTS, "routes=286")):
            with self.subTest(path=path):
                response = self.api.handle("GET", path, query)
                self.assertEqual((response.status, list(response.body)), (502, ["error"]))

        self.assertEqual(self.upstream.calls, [])  # and it does not go to upstream instead

    def test_502_when_the_version_is_stored_but_the_feed_is_not(self):
        self.store.write({VERSION_KEY: Record(b"1734", T)})

        self.assertEqual(self.api.handle("GET", PREDICTIONS, "feed=1734&trips=1001").status, 502)
        self.assertEqual(self.api.handle("GET", PREDICTIONS, "feed=1&trips=1001").status, 409)

    def test_answers_as_soon_as_the_first_poll_has_run(self):
        self.assertEqual(self.api.handle("GET", ALERTS, "routes=286").status, 502)

        poll_once(self.store, self.upstream, self.clock)
        self.clock.advance(10)  # the retry gap after the failed read

        self.assertEqual(self.api.handle("GET", ALERTS, "routes=286").status, 200)
        self.assertEqual(self.api.handle("GET", PREDICTIONS, "feed=1734&trips=1001").status, 200)

    def test_a_shard_that_was_never_written_is_502_not_an_empty_answer(self):
        poll_once(self.store, self.upstream, self.clock)
        del self.store.records[shard_key("1001")]

        self.assertEqual(self.api.handle("GET", PREDICTIONS, "feed=1734&trips=1001").status, 502)


class NeverUpstreamTests(StoredTestCase):
    def test_predictions_alerts_and_the_version_never_reach_upstream(self):
        for _ in range(8):
            self.assertEqual(self.get(PREDICTIONS, "feed=1734&trips=1001,1002").status, 200)
            self.assertEqual(self.get(ALERTS, "routes=286").status, 200)
            self.assertEqual(self.get(PREDICTIONS, "feed=1&trips=1001").status, 409)
            self.clock.advance(97)

        self.assertEqual(self.upstream.calls, [])

    def test_answers_from_the_table_whatever_its_age(self):
        self.clock.advance(7 * 86400)

        response = self.get(PREDICTIONS, "feed=1734&trips=1001")

        self.assertEqual((response.status, response.body["as_of"]), (200, T))
        self.assertEqual(self.get(ALERTS, "routes=286").status, 200)

    def test_follows_the_poller_to_a_new_copy(self):
        self.get(PREDICTIONS, "feed=1734&trips=1001")
        self.upstream.feed = sample_feed(T + 60)
        self.clock.advance(60)
        Poller(self.upstream, self.clock, self.store).run()
        self.clock.advance(GRACE_SECONDS)

        self.assertEqual(self.get(PREDICTIONS, "feed=1734&trips=1001").body["as_of"], T + 60)


class VersionFromStorageTests(StoredTestCase):
    def test_409_carries_the_stored_version(self):
        response = self.get(PREDICTIONS, "feed=1733&trips=1001")

        self.assertEqual((response.status, response.body), (409, {"feed": 1734}))
        self.assertEqual(self.store.reads, [[VERSION_KEY]])  # and the feed itself is not read

    def test_follows_a_new_version_once_the_poller_stores_it(self):
        self.assertEqual(self.get(PREDICTIONS, "feed=1734&trips=1001").status, 200)

        self.store.write({VERSION_KEY: Record(b"1735", self.clock.now + 300)})
        self.clock.advance(300 + GRACE_SECONDS)

        self.assertEqual(self.get(PREDICTIONS, "feed=1734&trips=1001").body, {"feed": 1735})
        self.assertEqual(self.get(PREDICTIONS, "feed=1735&trips=1001").status, 200)

    def test_a_stored_version_that_is_not_a_number_is_502(self):
        self.store.write({VERSION_KEY: Record(b"oops", T)})

        self.assertEqual(self.get(PREDICTIONS, "feed=1734&trips=1001").status, 502)


class MemoryWindowTests(StoredTestCase):
    def reads_of(self, key: str) -> int:
        return self.store.keys_read().count(key)

    def test_a_request_reads_only_the_shards_its_trips_fall_in(self):
        self.get(PREDICTIONS, "feed=1734&trips=1001,1002")

        self.assertEqual(self.store.reads, [[VERSION_KEY], [shard_key("1001"), shard_key("1002")]])

    def test_twenty_trips_do_not_load_the_whole_network(self):
        trips = [str(1000 + n) for n in range(20)]

        self.get(PREDICTIONS, "feed=1734&trips=" + ",".join(trips))

        read = self.store.reads[-1]
        self.assertEqual(sorted(read), sorted({shard_key(trip) for trip in trips}))
        self.assertLessEqual(len(read), 20)
        self.assertLess(len(read), len(SHARD_KEYS))

    def test_many_requests_in_one_window_read_each_shard_once(self):
        for _ in range(12):
            self.assertEqual(self.get(PREDICTIONS, "feed=1734&trips=1001,1002").status, 200)
            self.clock.advance(5)  # 60 s in all, inside the window

        self.assertEqual(self.reads_of(shard_key("1001")), 1)
        self.assertEqual(self.reads_of(shard_key("1002")), 1)
        self.assertEqual(self.reads_of(VERSION_KEY), 1)
        self.assertEqual(self.api._feeds.outcome, "cached")

    def test_another_trip_in_a_shard_already_held_costs_no_read(self):
        self.get(PREDICTIONS, "feed=1734&trips=1001")
        same_shard = next(str(n) for n in range(2000, 9000) if shard_key(str(n)) == shard_key("1001"))
        self.store.reads.clear()

        self.get(PREDICTIONS, f"feed=1734&trips={same_shard}")

        self.assertEqual(self.store.reads, [])

    def test_a_trip_in_another_shard_reads_only_that_shard(self):
        self.get(PREDICTIONS, "feed=1734&trips=1001")
        self.store.reads.clear()

        self.get(PREDICTIONS, "feed=1734&trips=1001,1002")

        self.assertEqual(self.store.reads, [[shard_key("1002")]])

    def test_predictions_are_read_again_once_the_next_poll_is_due(self):
        self.clock.now = T + 40  # the copy in the table was fetched at T+2
        self.get(PREDICTIONS, "feed=1734&trips=1001")

        self.clock.now = T + 2 + 60 + GRACE_SECONDS - 1  # the next copy is due at T+62: give it 10 s
        self.get(PREDICTIONS, "feed=1734&trips=1001")
        self.assertEqual(self.reads_of(shard_key("1001")), 1)

        self.clock.now = T + 2 + 60 + GRACE_SECONDS
        self.get(PREDICTIONS, "feed=1734&trips=1001")
        self.assertEqual(self.reads_of(shard_key("1001")), 2)

    def test_a_copy_never_keeps_predictions_longer_than_the_window(self):
        self.get(PREDICTIONS, "feed=1734&trips=1001")  # read at T+2, the moment it was stored

        self.clock.now = T + 2 + 59
        self.get(PREDICTIONS, "feed=1734&trips=1001")
        self.assertEqual(self.reads_of(shard_key("1001")), 1)

        self.clock.now = T + 2 + 60
        self.get(PREDICTIONS, "feed=1734&trips=1001")
        self.assertEqual(self.reads_of(shard_key("1001")), 2)

    def test_when_the_poller_is_down_predictions_are_read_once_a_window(self):
        self.clock.advance(3600)
        for _ in range(60):  # five minutes, a request every 5 s
            self.get(PREDICTIONS, "feed=1734&trips=1001")
            self.clock.advance(5)

        self.assertEqual(self.reads_of(shard_key("1001")), 5)

    def test_alerts_are_read_once_every_two_minutes(self):
        for _ in range(24):  # 120 s
            self.assertEqual(self.get(ALERTS, "routes=286").status, 200)
            self.clock.advance(5)
        self.assertEqual(self.reads_of(ALERTS_KEY), 1)

        self.get(ALERTS, "routes=286")
        self.assertEqual(self.reads_of(ALERTS_KEY), 2)

    def test_the_version_is_read_once_every_five_minutes(self):
        for _ in range(60):  # 300 s
            self.get(PREDICTIONS, "feed=1&trips=1001")
            self.clock.advance(5)
        self.assertEqual(self.reads_of(VERSION_KEY), 1)

        self.clock.advance(GRACE_SECONDS)
        self.get(PREDICTIONS, "feed=1&trips=1001")
        self.assertEqual(self.reads_of(VERSION_KEY), 2)

    def test_each_copy_of_the_reader_has_its_own_memory(self):
        other = stored_api(self.store, self.upstream, self.clock)

        self.get(ALERTS, "routes=286")
        other.handle("GET", ALERTS, "routes=286")
        self.get(ALERTS, "routes=286")

        self.assertEqual(self.reads_of(ALERTS_KEY), 2)

    def test_a_request_that_catches_two_polls_carries_the_older_timestamp(self):
        newer = pack_trips(T + 60, {"1002": [{"seq": 1, "stop": 16281, "arrival": T + 90, "departure": None}]})
        self.store.write({shard_key("1002"): Record(newer[shard_key("1002")], T + 62)})

        body = self.get(PREDICTIONS, "feed=1734&trips=1001,1002").body

        self.assertEqual(body["as_of"], T)
        self.assertEqual(body["trips"]["1002"], [{"seq": 1, "stop": 16281, "arrival": T + 90, "departure": None}])
        self.assertEqual(body["trips"]["1001"][0]["arrival"], T + 60)


class TableFailureTests(StoredTestCase):
    def test_serves_what_is_in_memory_when_the_table_cannot_be_read(self):
        first = self.get(PREDICTIONS, "feed=1734&trips=1001").body
        self.get(ALERTS, "routes=286")

        self.store.fail_reads = True
        self.clock.advance(600)

        again = self.get(PREDICTIONS, "feed=1734&trips=1001")
        self.assertEqual((again.status, again.body), (200, first))
        self.assertEqual(again.note["upstream"], "stale")
        self.assertEqual(self.get(ALERTS, "routes=286").status, 200)

    def test_502_when_the_table_cannot_be_read_and_nothing_is_in_memory(self):
        self.store.fail_reads = True

        for path, query in ((PREDICTIONS, "feed=1734&trips=1001"), (ALERTS, "routes=286"), (VEHICLES, "feed=1734&routes=200")):
            with self.subTest(path=path):
                self.assertEqual(self.get(path, query).status, 502)
        self.assertEqual(self.upstream.calls, [])

    def test_waits_before_reading_a_failing_table_again_then_recovers(self):
        self.get(ALERTS, "routes=286")
        self.store.fail_reads = True
        self.clock.advance(120)
        self.store.reads.clear()

        for _ in range(10):  # 10 s
            self.assertEqual(self.get(ALERTS, "routes=286").status, 200)
            self.clock.advance(1)
        self.assertEqual(len(self.store.reads), 1)

        self.store.fail_reads = False
        self.assertEqual(self.get(ALERTS, "routes=286").note["upstream"], "stored")
        self.assertEqual(len(self.store.reads), 2)

    def test_a_stored_body_that_does_not_unpack_keeps_the_copy_in_memory(self):
        good = self.get(ALERTS, "routes=286").body

        self.store.write({ALERTS_KEY: Record(b"not gzip", self.clock.now)})
        self.clock.advance(120)

        response = self.get(ALERTS, "routes=286")
        self.assertEqual((response.status, response.body, response.note["upstream"]), (200, good, "stale"))

    def test_a_stored_body_that_does_not_unpack_is_502_with_nothing_in_memory(self):
        self.store.write({ALERTS_KEY: Record(pack({"unexpected": True}), self.clock.now)})

        self.assertEqual(self.get(ALERTS, "routes=286").status, 502)


class PositionsLeaseTests(StoredTestCase):
    """Vehicle positions: fetched from upstream by one reader copy at a time."""

    QUERY = "feed=1734&routes=200,H30,GLNELG"

    def fetches(self) -> int:
        return self.upstream.count(VEHICLE_POSITIONS_URL)

    def copies(self, count: int):
        return [stored_api(self.store, self.upstream, self.clock) for _ in range(count)]

    def test_the_first_request_fetches_and_stores_positions(self):
        response = self.get(VEHICLES, self.QUERY)

        self.assertEqual((response.status, response.note["upstream"]), (200, "fetched"))
        self.assertEqual(self.fetches(), 1)
        self.assertEqual(self.store.records[VEHICLES_KEY].fetched_at, T + 2)
        self.assertEqual(len(unpack(self.store.records[VEHICLES_KEY].body)["vehicles"]), 6)  # the one without a position is not stored

    def test_one_copy_serves_from_memory_for_15_seconds(self):
        for _ in range(15):
            self.assertEqual(self.get(VEHICLES, self.QUERY).status, 200)
            self.clock.advance(1)

        self.assertEqual(self.fetches(), 1)
        self.assertEqual(self.store.keys_read().count(VEHICLES_KEY), 1)
        self.get(VEHICLES, self.QUERY)
        self.assertEqual(self.fetches(), 2)

    def test_other_copies_use_a_stored_copy_that_is_fresh_enough(self):
        self.get(VEHICLES, self.QUERY)
        self.clock.advance(14)

        responses = [copy.handle("GET", VEHICLES, self.QUERY) for copy in self.copies(5)]

        self.assertEqual(self.fetches(), 1)
        self.assertEqual({response.note["upstream"] for response in responses}, {"stored"})
        self.assertEqual(self.store.lease_attempts, [T + 2])

    def test_a_copy_keeps_a_stored_copy_only_until_it_is_due(self):
        self.get(VEHICLES, self.QUERY)  # fetched at T+2
        other = stored_api(self.store, self.upstream, self.clock)
        self.clock.advance(10)
        other.handle("GET", VEHICLES, self.QUERY)  # reads a copy that is 10 s old

        self.clock.advance(4.9)
        self.assertEqual(other.handle("GET", VEHICLES, self.QUERY).note["upstream"], "cached")
        self.clock.advance(0.1)
        self.assertEqual(other.handle("GET", VEHICLES, self.QUERY).note["upstream"], "fetched")
        self.assertEqual(self.fetches(), 2)

    def test_many_copies_at_the_same_moment_make_one_fetch(self):
        self.get(VEHICLES, self.QUERY)
        self.clock.advance(20)
        slow = SlowUpstream(self.upstream)  # the fetch is still running while the others ask
        fetching = stored_api(self.store, slow, self.clock)
        others = self.copies(9)
        slow.during = lambda: [copy.handle("GET", VEHICLES, self.QUERY) for copy in others]

        first = fetching.handle("GET", VEHICLES, self.QUERY)

        self.assertEqual(self.fetches(), 2)  # one for the first copy long ago, one now
        self.assertEqual(first.note["upstream"], "fetched")
        self.assertEqual([response.status for response in slow.result], [200] * 9)
        self.assertEqual({response.note["upstream"] for response in slow.result}, {"stale"})
        self.assertEqual({response.body["as_of"] for response in slow.result}, {T})

    def test_the_waiting_copies_pick_up_the_new_copy_two_seconds_later(self):
        self.get(VEHICLES, self.QUERY)
        self.clock.advance(20)
        slow = SlowUpstream(self.upstream)
        self.upstream.vehicles = sample_vehicles(T + 20)
        waiting = stored_api(self.store, self.upstream, self.clock)
        slow.during = lambda: waiting.handle("GET", VEHICLES, self.QUERY)
        stored_api(self.store, slow, self.clock).handle("GET", VEHICLES, self.QUERY)

        self.clock.advance(1.9)
        self.assertEqual(waiting.handle("GET", VEHICLES, self.QUERY).body["as_of"], T)
        self.clock.advance(0.1)
        fresh = waiting.handle("GET", VEHICLES, self.QUERY)

        self.assertEqual((fresh.body["as_of"], fresh.note["upstream"]), (T + 20, "stored"))
        self.assertEqual(self.fetches(), 2)

    def test_at_most_four_fetches_a_minute_across_ten_copies(self):
        copies = self.copies(10)
        for second in range(60):
            for copy in copies:
                self.assertEqual(copy.handle("GET", VEHICLES, self.QUERY).status, 200)
            self.clock.advance(1)

        self.assertEqual(self.fetches(), 4)

    def test_nobody_watching_means_no_fetch(self):
        for _ in range(30):
            self.get(PREDICTIONS, "feed=1734&trips=1001")
            self.get(ALERTS, "routes=286")
            self.clock.advance(30)

        self.assertEqual(self.fetches(), 0)

    def test_a_failed_fetch_serves_the_stored_copy_and_holds_the_lease_until_it_runs_out(self):
        self.get(VEHICLES, self.QUERY)
        self.upstream.vehicles = OSError("timed out")
        self.clock.advance(15)
        copies = self.copies(3)

        for second in range(10):  # the lease lasts 10 s
            for copy in [self.api, *copies]:
                response = copy.handle("GET", VEHICLES, self.QUERY)
                self.assertEqual((response.status, response.body["as_of"], response.note["upstream"]), (200, T, "stale"))
            self.clock.advance(1)
        self.assertEqual(self.fetches(), 2)  # the first one, and one failed attempt

        self.upstream.vehicles = sample_vehicles(T + 30)
        recovered = self.get(VEHICLES, self.QUERY)
        self.assertEqual((recovered.body["as_of"], recovered.note["upstream"]), (T + 30, "fetched"))
        self.assertEqual(self.fetches(), 3)

    def test_a_feed_that_does_not_decode_counts_as_a_failed_fetch(self):
        self.get(VEHICLES, self.QUERY)
        self.upstream.vehicles = b"<html>"
        self.clock.advance(15)

        response = self.get(VEHICLES, self.QUERY)

        self.assertEqual((response.status, response.note["upstream"]), (200, "stale"))
        self.assertEqual(unpack(self.store.records[VEHICLES_KEY].body)["as_of"], T)

    def test_502_when_nothing_is_stored_and_the_fetch_fails(self):
        self.upstream.vehicles = OSError("timed out")

        self.assertEqual(self.get(VEHICLES, self.QUERY).status, 502)
        self.assertEqual(self.fetches(), 1)
        self.clock.advance(9)
        self.assertEqual(self.get(VEHICLES, self.QUERY).status, 502)
        self.assertEqual(self.fetches(), 1)  # the lease still stands
        self.clock.advance(1)
        self.upstream.vehicles = sample_vehicles()
        self.assertEqual(self.get(VEHICLES, self.QUERY).status, 200)

    def test_502_when_nothing_is_stored_and_another_copy_holds_the_lease(self):
        self.store.take_lease("vehicle_positions.lease", self.clock.now, self.clock.now + 10)

        self.assertEqual(self.get(VEHICLES, self.QUERY).status, 502)
        self.assertEqual(self.fetches(), 0)

    def test_a_lease_left_by_a_copy_that_died_runs_out(self):
        self.store.take_lease("vehicle_positions.lease", self.clock.now, self.clock.now + 10)
        self.clock.advance(10)

        self.assertEqual(self.get(VEHICLES, self.QUERY).note["upstream"], "fetched")

    def test_a_failed_write_still_answers_with_what_was_fetched(self):
        self.store.fail_writes = True

        response = self.get(VEHICLES, self.QUERY)

        self.assertEqual((response.status, response.note["upstream"]), (200, "fetched"))
        self.assertNotIn(VEHICLES_KEY, self.store.records)

    def test_an_older_copy_from_upstream_does_not_replace_the_stored_one(self):
        self.upstream.vehicles = sample_vehicles(T + 100)
        self.get(VEHICLES, self.QUERY)
        self.upstream.vehicles = sample_vehicles(T + 40)
        self.clock.advance(15)

        self.assertEqual(self.get(VEHICLES, self.QUERY).body["as_of"], T + 100)
        self.assertEqual(self.store.records[VEHICLES_KEY].fetched_at, T + 17)  # so nobody fetches again for 15 s

    def test_serves_memory_when_the_table_fails_and_does_not_hammer_upstream(self):
        self.get(VEHICLES, self.QUERY)
        self.store.fail_reads = True
        self.store.fail_leases = True
        self.clock.advance(15)

        for _ in range(20):
            response = self.get(VEHICLES, self.QUERY)
            self.assertEqual((response.status, response.note["upstream"]), (200, "stale"))
            self.clock.advance(1)

        self.assertEqual(self.fetches(), 1)

    def test_a_lease_that_cannot_be_written_is_not_taken(self):
        self.store.fail_leases = True

        self.assertEqual(self.get(VEHICLES, self.QUERY).status, 502)
        self.assertEqual(self.fetches(), 0)

    def test_the_version_check_comes_first(self):
        response = self.get(VEHICLES, "feed=1&routes=200")

        self.assertEqual(response.status, 409)
        self.assertEqual(self.fetches(), 0)
        self.assertEqual(self.store.lease_attempts, [])

    def test_only_positions_are_fetched_from_upstream(self):
        self.get(VEHICLES, self.QUERY)
        self.get(PREDICTIONS, "feed=1734&trips=1001")
        self.get(ALERTS, "routes=286")

        self.assertEqual(set(self.upstream.calls), {VEHICLE_POSITIONS_URL})
        for url in (TRIP_UPDATES_URL, SERVICE_ALERTS_URL, VERSION_URL):
            self.assertEqual(self.upstream.count(url), 0)


class SlowUpstream:
    """An upstream whose fetch lets other things happen before it returns."""

    def __init__(self, upstream: FakeUpstream):
        self.upstream = upstream
        self.during = lambda: None
        self.result = None

    def __call__(self, url: str) -> bytes:
        self.result = self.during()
        return self.upstream(url)


if __name__ == "__main__":
    unittest.main()

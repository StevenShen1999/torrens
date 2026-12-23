"""Choosing where the reader gets its feeds: TORRENS_MODE."""

import json
import sys
import unittest

import index
from tests.fakes import FakeClock, FakeUpstream, MemoryStore, poll_once
from tests.test_alerts_api import sample_alerts
from tests.test_api import T, sample_feed
from tests.test_index import url_event
from tests.test_vehicles_api import sample_vehicles
from torrens_realtime.feeds import OnDemandFeeds
from torrens_realtime.stored import StoredFeeds
from torrens_realtime.upstream import SERVICE_ALERTS_URL, VEHICLE_POSITIONS_URL

REQUESTS = (
    ("/v1/predictions", "feed=1734&trips=1001,1002"),
    ("/v1/vehicles", "feed=1734&routes=200"),
    ("/v1/alerts", "routes=286"),
)


class ModeTests(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock(T + 2)
        self.upstream = FakeUpstream(
            version=b"1734\n", feed=sample_feed(), vehicles=sample_vehicles(), alerts=sample_alerts()
        )
        self.store = MemoryStore()
        self.tables: list[str] = []

    def api(self, **environ):
        def store_for(table: str):
            self.tables.append(table)
            return self.store

        return index.make_api(environ, fetch=self.upstream, clock=self.clock, store_for=store_for)

    def test_on_demand_is_the_default(self):
        api = self.api()

        self.assertIsInstance(api._feeds, OnDemandFeeds)
        self.assertEqual(self.tables, [])  # no table is opened

    def test_on_demand_fetches_from_upstream(self):
        api = self.api(TORRENS_MODE="on-demand", TORRENS_TABLE="ignored")

        self.assertEqual(api.handle("GET", "/v1/alerts", "routes=286").status, 200)
        self.assertEqual(self.upstream.calls, [SERVICE_ALERTS_URL])
        self.assertEqual(self.store.reads, [])

    def test_poller_mode_answers_from_the_named_table(self):
        poll_once(self.store, self.upstream, self.clock)
        self.upstream.calls.clear()

        api = self.api(TORRENS_MODE="poller", TORRENS_TABLE="feeds-table")

        self.assertIsInstance(api._feeds, StoredFeeds)
        self.assertEqual(self.tables, ["feeds-table"])
        self.assertEqual(api.handle("GET", "/v1/alerts", "routes=286").status, 200)
        self.assertEqual(self.upstream.calls, [])

    def test_poller_mode_needs_a_table(self):
        with self.assertRaises(KeyError):
            self.api(TORRENS_MODE="poller")

    def test_an_unknown_mode_is_refused_at_start_up(self):
        for mode in ("", "stored", "Poller", "on_demand"):
            with self.subTest(mode=mode):
                with self.assertRaises(ValueError):
                    self.api(TORRENS_MODE=mode)

    def test_both_modes_give_the_same_answers(self):
        poll_once(self.store, self.upstream, self.clock)
        stored = self.api(TORRENS_MODE="poller", TORRENS_TABLE="feeds-table")
        fetched = self.api(TORRENS_MODE="on-demand")

        for path, query in REQUESTS:
            with self.subTest(path=path):
                one, other = stored.handle("GET", path, query), fetched.handle("GET", path, query)
                self.assertEqual((one.status, one.body), (200, other.body))

    def test_off_answers_503_to_everything_and_touches_nothing(self):
        lines: list[str] = []
        handler = index.make_handler(self.api(TORRENS_MODE="off"), log=lines.append)

        for path, query in (*REQUESTS, ("/", ""), ("/v1/predictions", "")):
            with self.subTest(path=path):
                result = handler(url_event(path=path, query=query) | {"headers": {"accept-encoding": "gzip"}}, None)
                self.assertEqual(result["statusCode"], 503)
                self.assertEqual(json.loads(result["body"]), {"error": "the service is switched off"})
                self.assertEqual(result["headers"]["Cache-Control"], "no-store")
        self.assertEqual(handler(url_event(method="POST"), None)["statusCode"], 503)

        self.assertEqual(self.upstream.calls, [])
        self.assertEqual(self.store.reads + self.store.writes, [])
        self.assertEqual(self.tables, [])
        self.assertEqual(len(lines), 6)

    def test_the_handler_works_in_poller_mode_and_fetches_only_positions(self):
        poll_once(self.store, self.upstream, self.clock)
        self.upstream.calls.clear()
        lines: list[str] = []
        handler = index.make_handler(self.api(TORRENS_MODE="poller", TORRENS_TABLE="t"), log=lines.append, timer=self.clock)

        results = [handler(url_event(path=path, query=query), None) for path, query in REQUESTS]

        self.assertEqual([result["statusCode"] for result in results], [200, 200, 200])
        self.assertEqual(self.upstream.calls, [VEHICLE_POSITIONS_URL])
        self.assertEqual([json.loads(line)["upstream"] for line in lines], ["stored", "fetched", "stored"])

    def test_importing_the_entry_points_loads_no_boto3_and_opens_no_table(self):
        self.assertTrue(callable(index.handler))
        self.assertTrue(callable(index.poll))
        self.assertNotIn("boto3", sys.modules)
        self.assertNotIn("botocore", sys.modules)


if __name__ == "__main__":
    unittest.main()

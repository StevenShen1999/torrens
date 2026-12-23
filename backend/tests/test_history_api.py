"""GET /v1/history and GET /v1/history/detail: how late trips ran on the days before."""

import base64
import gzip
import json
import unittest

import index
from tests.bundle import DAY, T
from tests.fakes import FakeClock, FakeUpstream, MemoryHistory, MemoryStore
from tests.test_index import url_event
from torrens_realtime.adelaide import add_days
from torrens_realtime.api import HISTORY_DETAIL_PATH, HISTORY_PATH, MAX_HISTORY_TRIPS, Api
from torrens_realtime.feeds import OnDemandFeeds
from torrens_realtime.history import MAX_DAYS_SERVED, SUMMARIES_HELD, SUMMARY_TTL_SECONDS, DayRecord, HistoryReader
from torrens_realtime.shapes import LATE_SECONDS, history_summary


def record(trip_id: str, day: int, late: int = 60, stops: int = 3, feed: int = 1734, route: str = "GAW") -> DayRecord:
    """A day on which the trip ran `late` seconds late at its first stop, a second more at each later one."""
    return DayRecord(trip_id, day, feed, route, {seq: (100 + seq, late + seq) for seq in range(stops)})


def on(back: int, **stops: int) -> DayRecord:
    """Trip 5001, `back` days ago, with delays given as s0=..., s1=..."""
    return DayRecord("5001", add_days(DAY, -back), 1734, "GAW", {int(name[1:]): (100 + int(name[1:]), delay) for name, delay in stops.items()})


class HistoryApiTestCase(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock(T)
        self.upstream = FakeUpstream()
        self.history = MemoryHistory()
        self.api = Api(OnDemandFeeds(self.upstream, self.clock), HistoryReader(self.history, self.clock))

    def keep(self, *records: DayRecord) -> None:
        for one in records:
            self.history.records[(one.trip_id, one.day)] = one

    def get(self, query: str, path: str = HISTORY_PATH, method: str = "GET"):
        return self.api.handle(method, path, query)

    def summary(self, query: str = "trips=5001") -> dict:
        response = self.get(query)
        self.assertEqual(response.status, 200, response.body)
        return response.body


class SummaryTests(HistoryApiTestCase):
    def test_the_shape_of_an_answer(self):
        self.keep(on(0, s0=60, s1=200, s2=-30), on(1, s0=120, s1=240, s2=30), on(2, s0=30, s1=100))

        self.assertEqual(
            self.summary(),
            {
                "days": 28,
                "trips": {
                    "5001": {
                        "n": 3,
                        # seq, stop, days observed, mean, median, days 180 s or more late
                        "stops": [[0, 100, 3, 70, 60, 0], [1, 101, 3, 180, 200, 2], [2, 102, 2, 0, 0, 0]],
                    }
                },
            },
        )

    def test_a_trip_with_nothing_recorded_is_absent(self):
        self.keep(record("5001", DAY))

        self.assertEqual(list(self.summary("trips=5002,5001,424242")["trips"]), ["5001"])
        self.assertEqual(self.summary("trips=424242"), {"days": 28, "trips": {}})

    def test_trips_come_back_in_the_order_asked(self):
        self.keep(record("5001", DAY), record("5002", DAY), record("5003", DAY))

        self.assertEqual(list(self.summary("trips=5003,5001,5002")["trips"]), ["5003", "5001", "5002"])

    def test_one_day_is_its_own_mean_and_median(self):
        self.keep(on(0, s0=-45, s4=180))

        self.assertEqual(self.summary()["trips"]["5001"], {"n": 1, "stops": [[0, 100, 1, -45, -45, 0], [4, 104, 1, 180, 180, 1]]})

    def test_stops_come_in_seq_order_and_each_counts_its_own_days(self):
        self.keep(on(0, s4=10, s0=20), on(1, s2=30, s0=40), on(2, s9=50))

        stops = self.summary()["trips"]["5001"]["stops"]

        self.assertEqual([(stop[0], stop[2]) for stop in stops], [(0, 2), (2, 1), (4, 1), (9, 1)])

    def test_late_counts_days_at_180_seconds_or_more(self):
        self.assertEqual(LATE_SECONDS, 180)
        self.keep(on(0, s0=179), on(1, s0=180), on(2, s0=181), on(3, s0=-600), on(4, s0=3600))

        self.assertEqual(self.summary()["trips"]["5001"]["stops"][0][5], 3)

    def test_the_median_of_an_even_number_of_days_is_between_the_middle_two(self):
        self.keep(on(0, s0=10), on(1, s0=20), on(2, s0=40), on(3, s0=1000))

        seq, stop, n, mean, median, late = self.summary()["trips"]["5001"]["stops"][0]

        self.assertEqual((n, mean, median, late), (4, 268, 30, 1))  # the mean is 267.5

    def test_means_and_medians_are_whole_seconds_with_a_half_going_away_from_zero(self):
        cases = {
            (1, 2): (2, 2),  # 1.5
            (-1, -2): (-2, -2),  # -1.5
            (1, 2, 2): (2, 2),  # 1.67
            (-1, -1, -2): (-1, -1),  # -1.33
            (0, 1): (1, 1),  # 0.5
            (0, -1): (-1, -1),  # -0.5
            (100, 101, 103): (101, 101),  # 101.33
        }
        for delays, expected in cases.items():
            with self.subTest(delays=delays):
                records = [on(back, s0=delay) for back, delay in enumerate(delays)]
                self.assertEqual(tuple(history_summary(records)["stops"][0][3:5]), expected)

    def test_every_number_is_a_whole_number(self):
        self.keep(*(record("5001", add_days(DAY, -back), late=37 * back - 200, stops=6) for back in range(11)))

        for stop in self.summary()["trips"]["5001"]["stops"]:
            self.assertEqual(len(stop), 6)
            self.assertTrue(all(type(number) is int for number in stop), stop)

    def test_the_default_is_28_days_counting_today(self):
        self.assertEqual(MAX_DAYS_SERVED, 28)
        self.keep(on(0, s0=10), on(27, s0=30), on(28, s0=5000))

        body = self.summary()

        self.assertEqual(body["days"], 28)
        self.assertEqual(body["trips"]["5001"], {"n": 2, "stops": [[0, 100, 2, 20, 20, 0]]})  # day 29 is kept, not counted

    def test_days_narrows_the_range_and_is_echoed(self):
        self.keep(*(on(back, s0=100 * back) for back in range(10)))

        for days, expected_n in ((1, 1), (2, 2), (7, 7), (28, 10)):
            with self.subTest(days=days):
                body = self.summary(f"trips=5001&days={days}")
                self.assertEqual((body["days"], body["trips"]["5001"]["n"]), (days, expected_n))
        self.assertEqual(self.summary("trips=5001&days=3")["trips"]["5001"]["stops"], [[0, 100, 3, 100, 100, 1]])

    def test_a_trip_whose_days_all_fall_outside_the_range_is_absent(self):
        self.keep(on(5, s0=10))

        self.assertEqual(self.summary("trips=5001&days=3"), {"days": 3, "trips": {}})

    def test_today_is_the_date_in_adelaide_not_in_utc(self):
        self.clock.now = T + 5 * 3600 + 1800  # midnight in Adelaide, still the 15th in UTC
        self.keep(DayRecord("5001", 20270116, 1734, "GAW", {0: (100, 7)}), DayRecord("5001", 20270115, 1734, "GAW", {0: (100, 900)}))

        self.assertEqual(self.summary("trips=5001&days=1")["trips"]["5001"]["stops"], [[0, 100, 1, 7, 7, 0]])

    def test_days_recorded_under_different_feed_versions_count_together(self):
        self.keep(record("5001", DAY, late=60, feed=1735), record("5001", add_days(DAY, -1), late=120, feed=1734))

        self.assertEqual(self.summary()["trips"]["5001"]["stops"][0], [0, 100, 2, 90, 90, 0])

    def test_a_position_whose_stop_changed_between_versions_lists_both_stops(self):
        self.keep(
            DayRecord("5001", DAY, 1735, "GAW", {0: (100, 10), 1: (555, 20)}),
            DayRecord("5001", add_days(DAY, -1), 1734, "GAW", {0: (100, 30), 1: (101, 40)}),
        )

        self.assertEqual(
            self.summary()["trips"]["5001"]["stops"],
            [[0, 100, 2, 20, 20, 0], [1, 101, 1, 40, 40, 0], [1, 555, 1, 20, 20, 0]],
        )

    def test_sixteen_trips_are_allowed(self):
        trips = [str(6000 + n) for n in range(MAX_HISTORY_TRIPS)]
        self.keep(*(record(trip, DAY) for trip in trips))

        body = self.summary("trips=" + ",".join(trips))

        self.assertEqual(MAX_HISTORY_TRIPS, 16)
        self.assertEqual(list(body["trips"]), trips)

    def test_seventeen_trips_are_refused_with_the_limit_in_the_message(self):
        trips = ",".join(str(6000 + n) for n in range(MAX_HISTORY_TRIPS + 1))

        response = self.get(f"trips={trips}")

        self.assertEqual((response.status, response.body), (400, {"error": "at most 16 trips"}))
        self.assertEqual(self.history.queries, [])

    def test_the_live_routes_keep_their_own_limits(self):
        from torrens_realtime.api import MAX_IDS, MAX_PREDICTION_TRIPS

        self.assertEqual((MAX_PREDICTION_TRIPS, MAX_IDS), (20, 50))

    def test_needs_no_feed_version_and_touches_neither_upstream_nor_the_feed_table(self):
        self.keep(record("5001", DAY))
        store = MemoryStore()
        api = index.make_api(
            {"TORRENS_MODE": "poller", "TORRENS_TABLE": "feeds", "TORRENS_HISTORY_TABLE": "history"},
            fetch=self.upstream, clock=self.clock, store_for=lambda table: store, history_for=lambda table: self.history,
        )  # fmt: skip

        self.assertEqual(api.handle("GET", HISTORY_PATH, "trips=5001").status, 200)
        self.assertEqual(api.handle("GET", HISTORY_PATH, "feed=1&trips=5001").status, 200)  # ignored: never a 409
        self.assertEqual(api.handle("GET", HISTORY_DETAIL_PATH, "feed=1&trip=5001").status, 200)
        self.assertEqual(self.upstream.calls, [])
        self.assertEqual(store.reads, [])


class DetailTests(HistoryApiTestCase):
    def detail(self, query: str = "trip=5001") -> dict:
        response = self.get(query, path=HISTORY_DETAIL_PATH)
        self.assertEqual(response.status, 200, response.body)
        return response.body

    def test_the_shape_of_an_answer(self):
        self.keep(record("5001", DAY, late=60), record("5001", add_days(DAY, -1), late=-20, stops=2, feed=1733), record("5002", DAY))

        self.assertEqual(
            self.detail(),
            {
                "trip": "5001",
                "days": [
                    # a stop is seq, stop, delay
                    {"day": 20270115, "feed": 1734, "route": "GAW", "stops": [[0, 100, 60], [1, 101, 61], [2, 102, 62]]},
                    {"day": 20270114, "feed": 1733, "route": "GAW", "stops": [[0, 100, -20], [1, 101, -19]]},
                ],
            },
        )

    def test_days_come_newest_first(self):
        days = [add_days(DAY, -back) for back in (9, 0, 3, 27, 1)]
        self.keep(*(record("5001", day) for day in days))

        self.assertEqual([one["day"] for one in self.detail()["days"]], sorted(days, reverse=True))

    def test_stops_come_in_seq_order_whatever_order_they_were_recorded_in(self):
        self.keep(DayRecord("5001", DAY, 1734, "GAW", {4: (104, 9), 0: (100, 5), 2: (102, 7)}))

        self.assertEqual(self.detail()["days"][0]["stops"], [[0, 100, 5], [2, 102, 7], [4, 104, 9]])

    def test_a_trip_with_nothing_recorded_has_no_days(self):
        self.assertEqual(self.detail("trip=424242"), {"trip": "424242", "days": []})

    def test_the_default_is_28_days_and_days_narrows_it(self):
        self.keep(*(record("5001", add_days(DAY, -back)) for back in (0, 1, 6, 7, 27, 28)))

        self.assertEqual(len(self.detail()["days"]), 5)
        self.assertEqual(len(self.detail("trip=5001&days=28")["days"]), 5)
        self.assertEqual([one["day"] for one in self.detail("trip=5001&days=7")["days"]], [DAY, add_days(DAY, -1), add_days(DAY, -6)])
        self.assertEqual(len(self.detail("trip=5001&days=1")["days"]), 1)

    def test_one_query_for_just_the_days_asked(self):
        self.detail("trip=5001&days=7")

        self.assertEqual(self.history.queries, [("5001", add_days(DAY, -6))])

    def test_the_detail_is_read_each_time(self):
        self.keep(record("5001", add_days(DAY, -1)))
        self.assertEqual(len(self.detail()["days"]), 1)

        self.keep(record("5001", DAY))  # today's record lands

        self.assertEqual(len(self.detail()["days"]), 2)
        self.assertEqual(len(self.history.queries), 2)

    def test_exactly_one_trip(self):
        queries = {
            "no query": "",
            "no trip": "days=7",
            "an empty trip": "trip=",
            "two trips in one": "trip=5001,5002",
            "trip given twice": "trip=5001&trip=5002",
            "the summary's parameter": "trips=5001",
            "a trip id with a letter": "trip=50x1",
            "a trip id that is too long": "trip=" + "9" * 21,
            "days is zero": "trip=5001&days=0",
            "days is 29": "trip=5001&days=29",
            "days is not a number": "trip=5001&days=all",
            "days given twice": "trip=5001&days=7&days=8",
        }
        for name, query in queries.items():
            with self.subTest(name):
                response = self.get(query, path=HISTORY_DETAIL_PATH)
                self.assertEqual((response.status, list(response.body)), (400, ["error"]))
                self.assertLess(len(response.body["error"]), 80)

        self.assertEqual(self.history.queries, [])

    def test_502_when_the_table_cannot_be_read(self):
        self.history.fail = True

        response = self.get("trip=5001", path=HISTORY_DETAIL_PATH)

        self.assertEqual((response.status, list(response.body)), (502, ["error"]))

    def test_404_and_405(self):
        for path in ("/v1/history/detail/", "/v1/history/details", "/v1/history/5001", "/v1/history/"):
            with self.subTest(path=path):
                self.assertEqual(self.get("trip=5001", path=path).status, 404)
        response = self.get("trip=5001", path=HISTORY_DETAIL_PATH, method="POST")
        self.assertEqual((response.status, response.headers), (405, {"Allow": "GET"}))
        self.assertEqual(self.history.queries, [])


class BadRequestTests(HistoryApiTestCase):
    def test_the_summary_refuses_these_queries(self):
        many = ",".join(str(6000 + n) for n in range(MAX_HISTORY_TRIPS + 1))
        queries = {
            "no query": "",
            "no trips": "days=7",
            "empty trips": "trips=",
            "the detail's parameter": "trip=5001",
            "a trip id with a letter": "trips=50x1",
            "a trailing comma": "trips=5001,",
            "trips given twice": "trips=5001&trips=5002",
            "more than sixteen trips": f"trips={many}",
            "days is zero": "trips=5001&days=0",
            "days is 29": "trips=5001&days=29",
            "days is 365": "trips=5001&days=365",
            "days is negative": "trips=5001&days=-1",
            "days is not a number": "trips=5001&days=week",
            "days is empty": "trips=5001&days=",
            "days is a fraction": "trips=5001&days=1.5",
            "days given twice": "trips=5001&days=7&days=8",
            "days in digits that are not ASCII": "trips=5001&days=%D9%A7",
        }
        for name, query in queries.items():
            with self.subTest(name):
                response = self.get(query)
                self.assertEqual(response.status, 400)
                self.assertEqual(list(response.body), ["error"])
                self.assertLess(len(response.body["error"]), 80)

        self.assertEqual(self.history.queries, [])  # a bad request never reaches the table

    def test_the_edges_of_days_are_allowed(self):
        for days, echoed in (("1", 1), ("28", 28), ("07", 7)):
            with self.subTest(days=days):
                self.assertEqual(self.summary(f"trips=5001&days={days}")["days"], echoed)

    def test_404_and_405(self):
        self.assertEqual(self.get("trips=5001", path="/v1/history/").status, 404)
        self.assertEqual(self.get("trips=5001", path="/v1/histories").status, 404)
        response = self.get("trips=5001", method="POST")
        self.assertEqual((response.status, response.headers), (405, {"Allow": "GET"}))
        self.assertEqual(self.history.queries, [])


class TableTests(HistoryApiTestCase):
    def test_one_query_a_trip_for_the_days_asked(self):
        self.get("trips=5001,5002&days=3")

        self.assertEqual(self.history.queries, [("5001", add_days(DAY, -2)), ("5002", add_days(DAY, -2))])

    def test_a_summary_asked_for_again_within_the_hour_costs_no_read(self):
        self.assertEqual(SUMMARY_TTL_SECONDS, 3600)
        self.keep(record("5001", DAY))
        for _ in range(12):  # an hour, every five minutes
            self.assertEqual(list(self.summary("trips=5001,5002")["trips"]), ["5001"])
            self.clock.advance(300)
        self.assertEqual(len(self.history.queries), 2)  # one for each trip, the empty one included

        self.summary("trips=5001,5002")
        self.assertEqual(len(self.history.queries), 4)

    def test_another_range_is_another_summary(self):
        self.keep(on(0, s0=10), on(5, s0=30))

        self.assertEqual(self.summary("trips=5001&days=28")["trips"]["5001"]["n"], 2)
        self.assertEqual(self.summary("trips=5001&days=3")["trips"]["5001"]["n"], 1)
        self.assertEqual(self.summary("trips=5001&days=28")["trips"]["5001"]["n"], 2)
        self.assertEqual(len(self.history.queries), 2)

    def test_the_summary_picks_up_a_new_day_after_the_hour(self):
        self.keep(on(1, s0=10))
        self.assertEqual(self.summary()["trips"]["5001"]["n"], 1)

        self.keep(on(0, s0=50))
        self.assertEqual(self.summary()["trips"]["5001"]["n"], 1)
        self.clock.advance(SUMMARY_TTL_SECONDS)
        self.assertEqual(self.summary()["trips"]["5001"], {"n": 2, "stops": [[0, 100, 2, 30, 30, 0]]})

    def test_502_when_the_table_cannot_be_read_and_nothing_is_held(self):
        self.history.fail = True

        response = self.get("trips=5001")

        self.assertEqual((response.status, list(response.body)), (502, ["error"]))

    def test_serves_what_is_in_memory_when_the_table_fails_later(self):
        self.keep(record("5001", DAY))
        first = self.summary()

        self.history.fail = True
        self.clock.advance(SUMMARY_TTL_SECONDS)

        self.assertEqual(self.summary(), first)
        self.assertEqual(self.get("trips=5001,5002").status, 502)  # 5002 was never read

    def test_waits_before_asking_a_failing_table_again(self):
        self.history.fail = True
        for _ in range(10):
            self.assertEqual(self.get("trips=5001").status, 502)
            self.assertEqual(self.get("trip=5001", path=HISTORY_DETAIL_PATH).status, 502)
            self.clock.advance(1)

        self.assertEqual(len(self.history.queries), 1)

    def test_502_when_no_history_table_is_set_up(self):
        api = index.make_api({}, fetch=self.upstream, clock=self.clock)

        for path, query in ((HISTORY_PATH, "trips=5001"), (HISTORY_DETAIL_PATH, "trip=5001")):
            with self.subTest(path=path):
                response = api.handle("GET", path, query)
                self.assertEqual((response.status, list(response.body)), (502, ["error"]))
        self.assertEqual(api.handle("GET", HISTORY_PATH, "trips=").status, 400)  # still checked first

    def test_a_reader_copy_does_not_hold_summaries_without_end(self):
        reader = HistoryReader(self.history, self.clock)
        for number in range(SUMMARIES_HELD + 5):
            reader.summaries([str(number)], 28, history_summary)

        self.assertLessEqual(len(reader._held), SUMMARIES_HELD)


class ThroughTheHandlerTests(HistoryApiTestCase):
    def setUp(self):
        super().setUp()
        self.lines: list[str] = []
        self.handler = index.make_handler(self.api, log=self.lines.append, timer=self.clock)

    def call(self, query: str, path: str = HISTORY_PATH, encoding: str | None = None, **event):
        headers = {"accept-encoding": encoding} if encoding else {}
        return self.handler(url_event(path=path, query=query, **event) | {"headers": headers}, None)

    def test_json_never_cached_and_one_log_line_each(self):
        self.keep(record("5001", DAY))

        summary = self.call("trips=5001,5002")
        detail = self.call("trip=5001", path=HISTORY_DETAIL_PATH)

        for result in (summary, detail):
            self.assertEqual(result["statusCode"], 200)
            self.assertEqual(result["headers"]["Content-Type"], "application/json; charset=utf-8")
            self.assertEqual(result["headers"]["Cache-Control"], "no-store")
        self.assertEqual(json.loads(summary["body"])["trips"]["5001"]["n"], 1)
        self.assertEqual(json.loads(detail["body"])["trip"], "5001")
        first, second = (json.loads(one) for one in self.lines)
        self.assertEqual((first["status"], first["path"], first["asked"], first["found"]), (200, "/v1/history", 2, 1))
        self.assertEqual((second["status"], second["path"], second["asked"], second["found"]), (200, "/v1/history/detail", 1, 1))

    def test_a_large_answer_is_compressed_for_a_client_that_accepts_gzip(self):
        for trip in ("5001", "5002", "5003"):
            self.keep(*(record(trip, add_days(DAY, -back), late=13 * back, stops=40) for back in range(28)))
        for path, query in ((HISTORY_PATH, "trips=5001,5002,5003"), (HISTORY_DETAIL_PATH, "trip=5001")):
            with self.subTest(path=path):
                plain = self.call(query, path=path)

                packed = self.call(query, path=path, encoding="gzip")

                self.assertGreater(len(plain["body"]), 1024)
                self.assertNotIn("isBase64Encoded", plain)
                self.assertIs(packed["isBase64Encoded"], True)
                self.assertEqual(packed["headers"]["Content-Encoding"], "gzip")
                self.assertEqual(packed["headers"]["Vary"], "Accept-Encoding")
                self.assertEqual(gzip.decompress(base64.b64decode(packed["body"])).decode(), plain["body"])

    def test_a_small_answer_and_an_error_are_not_compressed(self):
        self.keep(record("5001", DAY, stops=1))

        for query, status in (("trips=5001", 200), ("trips=", 400)):
            with self.subTest(query=query):
                result = self.call(query, encoding="gzip")
                self.assertEqual(result["statusCode"], status)
                self.assertNotIn("Content-Encoding", result["headers"])

    def test_502_is_json_and_never_cached(self):
        self.history.fail = True

        result = self.call("trips=5001")

        self.assertEqual((result["statusCode"], result["headers"]["Cache-Control"]), (502, "no-store"))
        self.assertEqual(list(json.loads(result["body"])), ["error"])

    def test_switched_off_both_answer_503_like_everything_else(self):
        off = index.make_api({"TORRENS_MODE": "off", "TORRENS_HISTORY_TABLE": "history"}, history_for=lambda table: self.history)
        handler = index.make_handler(off, log=self.lines.append)

        self.assertEqual(handler(url_event(path=HISTORY_PATH, query="trips=5001"), None)["statusCode"], 503)
        self.assertEqual(handler(url_event(path=HISTORY_DETAIL_PATH, query="trip=5001"), None)["statusCode"], 503)
        self.assertEqual(self.history.queries, [])

    def test_a_failing_history_table_does_not_touch_the_other_routes(self):
        from tests.test_alerts_api import sample_alerts
        from tests.test_api import sample_feed
        from tests.test_vehicles_api import sample_vehicles

        self.history.fail = True
        self.upstream.bodies.update(FakeUpstream(version=b"1734\n", feed=sample_feed(), vehicles=sample_vehicles(), alerts=sample_alerts()).bodies)

        self.assertEqual(self.call("trips=5001")["statusCode"], 502)
        self.assertEqual(self.call("trip=5001", path=HISTORY_DETAIL_PATH)["statusCode"], 502)
        for path, query in (("/v1/predictions", "feed=1734&trips=1001"), ("/v1/vehicles", "feed=1734&routes=200"), ("/v1/alerts", "routes=286")):
            with self.subTest(path=path):
                self.assertEqual(self.handler(url_event(path=path, query=query), None)["statusCode"], 200)


if __name__ == "__main__":
    unittest.main()

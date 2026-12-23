import unittest

from tests import pb
from tests.fakes import FakeClock, FakeUpstream, make_api
from torrens_realtime.api import MAX_IDS
from torrens_realtime.api import MAX_PREDICTION_TRIPS as MAX_TRIPS
from torrens_realtime.api import PREDICTIONS_PATH as PATH
from torrens_realtime.upstream import REFRESH_SECONDS, TRIP_UPDATES_URL, VERSION_TTL_SECONDS, VERSION_URL

T = 1_800_000_000


def sample_feed(timestamp: int = T) -> bytes:
    return pb.feed(
        timestamp,
        [
            pb.trip(
                "1001",
                [
                    pb.stop(14, "6702", arrival=T + 60),
                    pb.stop(15, "6683", arrival=T + 120, departure=T + 150),
                    pb.stop(999, "6665", departure=T + 300),
                ],
            ),
            pb.trip("1002", [pb.stop(1, "16281", arrival=T + 30)]),
            pb.trip("1003", relationship=3),
        ],
    )


class ApiTestCase(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock(T + 5)
        self.upstream = FakeUpstream(version=b"1734\n", feed=sample_feed())
        self.api = make_api(self.upstream, self.clock)

    def get(self, query: str, path: str = PATH, method: str = "GET"):
        return self.api.handle(method, path, query)


class OkTests(ApiTestCase):
    def test_returns_the_whole_of_each_requested_trip(self):
        response = self.get("feed=1734&trips=1001,1002")

        self.assertEqual(response.status, 200)
        self.assertEqual(
            response.body,
            {
                "feed": 1734,
                "as_of": T,
                "trips": {
                    "1001": [
                        {"seq": 14, "stop": 6702, "arrival": T + 60, "departure": None},
                        {"seq": 15, "stop": 6683, "arrival": T + 120, "departure": T + 150},
                        {"seq": 999, "stop": 6665, "arrival": None, "departure": T + 300},
                    ],
                    "1002": [{"seq": 1, "stop": 16281, "arrival": T + 30, "departure": None}],
                },
            },
        )

    def test_a_trip_the_feed_does_not_mention_is_absent(self):
        response = self.get("feed=1734&trips=1002,424242")

        self.assertEqual(response.status, 200)
        self.assertEqual(list(response.body["trips"]), ["1002"])

    def test_no_requested_trip_in_the_feed_is_still_ok(self):
        response = self.get("feed=1734&trips=424242")

        self.assertEqual((response.status, response.body["trips"]), (200, {}))

    def test_a_trip_with_no_stop_updates_has_an_empty_list(self):
        self.assertEqual(self.get("feed=1734&trips=1003").body["trips"], {"1003": []})

    def test_trips_come_back_in_the_order_asked_without_repeats(self):
        response = self.get("feed=1734&trips=1002,1001,1002")

        self.assertEqual(list(response.body["trips"]), ["1002", "1001"])

    def test_commas_may_be_percent_encoded_and_extra_parameters_are_ignored(self):
        response = self.get("trips=1001%2C1002&feed=1734&utm=x")

        self.assertEqual(list(response.body["trips"]), ["1001", "1002"])

    def test_a_stop_without_a_numeric_id_or_a_sequence_is_null(self):
        self.upstream.feed = pb.feed(T, [pb.trip("1001", [pb.stop(stop_id="PLAT-A"), pb.stop(seq=2)])])

        self.assertEqual(
            self.get("feed=1734&trips=1001").body["trips"]["1001"],
            [
                {"seq": None, "stop": None, "arrival": None, "departure": None},
                {"seq": 2, "stop": None, "arrival": None, "departure": None},
            ],
        )

    def test_twenty_trips_are_allowed(self):
        ids = ",".join(str(2000 + n) for n in range(MAX_TRIPS))

        self.assertEqual(MAX_TRIPS, 20)
        self.assertEqual(self.get(f"feed=1734&trips={ids}").status, 200)

    def test_twenty_one_trips_are_refused_with_the_limit_in_the_message(self):
        ids = ",".join(str(2000 + n) for n in range(MAX_TRIPS + 1))

        response = self.get(f"feed=1734&trips={ids}")

        self.assertEqual((response.status, response.body), (400, {"error": "at most 20 trips"}))
        self.assertEqual(self.upstream.calls, [])

    def test_the_other_routes_still_take_fifty_trips(self):
        ids = ",".join(str(2000 + n) for n in range(MAX_IDS))
        self.upstream.vehicles = pb.message(T)
        self.upstream.alerts = pb.message(T)

        self.assertEqual(MAX_IDS, 50)
        self.assertEqual(self.api.handle("GET", "/v1/vehicles", f"feed=1734&trips={ids}").status, 200)
        self.assertEqual(self.api.handle("GET", "/v1/alerts", f"trips={ids}").status, 200)
        self.assertEqual(self.api.handle("GET", "/v1/vehicles", f"feed=1734&trips={ids},1").status, 400)
        self.assertEqual(self.api.handle("GET", "/v1/alerts", f"trips={ids},1").status, 400)

    def test_many_requests_in_one_refresh_window_fetch_upstream_once(self):
        for _ in range(10):
            self.assertEqual(self.get("feed=1734&trips=1001").status, 200)
            self.clock.advance(5)

        self.assertEqual(self.upstream.calls, [VERSION_URL, TRIP_UPDATES_URL])


class VersionCheckTests(ApiTestCase):
    def test_another_feed_version_gets_the_current_one(self):
        response = self.get("feed=1733&trips=1001")

        self.assertEqual((response.status, response.body), (409, {"feed": 1734}))
        self.assertEqual(self.upstream.calls, [VERSION_URL])  # the big feed is not fetched

    def test_a_newer_feed_version_than_upstream_is_also_refused(self):
        self.assertEqual(self.get("feed=1735&trips=1001").status, 409)

    def test_leading_zeros_do_not_matter(self):
        self.assertEqual(self.get("feed=0001734&trips=1001").status, 200)

    def test_follows_upstream_to_a_new_version_after_the_ttl(self):
        self.assertEqual(self.get("feed=1734&trips=1001").status, 200)

        self.upstream.version = b"1735\n"
        self.clock.advance(VERSION_TTL_SECONDS)

        self.assertEqual(self.get("feed=1734&trips=1001").body, {"feed": 1735})
        self.assertEqual(self.get("feed=1735&trips=1001").status, 200)


class BadRequestTests(ApiTestCase):
    def test_refuses_these_queries(self):
        too_many = ",".join(str(2000 + n) for n in range(MAX_TRIPS + 1))
        queries = {
            "no query": "",
            "no feed": "trips=1001",
            "no trips": "feed=1734",
            "empty feed": "feed=&trips=1001",
            "empty trips": "feed=1734&trips=",
            "feed is not a number": "feed=latest&trips=1001",
            "feed is negative": "feed=-1&trips=1001",
            "feed is too long": "feed=1234567890&trips=1001",
            "feed given twice": "feed=1734&feed=1734&trips=1001",
            "trips given twice": "feed=1734&trips=1001&trips=1002",
            "a trip id with a letter": "feed=1734&trips=1001,10a2",
            "a trip id with a space": "feed=1734&trips=1001,+1002",
            "an empty trip id": "feed=1734&trips=1001,,1002",
            "a trailing comma": "feed=1734&trips=1001,",
            "digits that are not ASCII": "feed=1734&trips=%D9%A1%D9%A2%D9%A3",
            "a trip id that is too long": "feed=1734&trips=" + "9" * 21,
            "more than twenty trips": f"feed=1734&trips={too_many}",
            "the same trip more than twenty times": "feed=1734&trips=" + ",".join(["1001"] * (MAX_TRIPS + 1)),
            "too many parameters": "feed=1734&trips=1001&" + "&".join(f"p{n}=1" for n in range(30)),
        }
        for name, query in queries.items():
            with self.subTest(name):
                response = self.get(query)
                self.assertEqual(response.status, 400)
                self.assertEqual(list(response.body), ["error"])
                self.assertLess(len(response.body["error"]), 80)

        self.assertEqual(self.upstream.calls, [])  # a bad request never reaches upstream


class UpstreamFailureTests(ApiTestCase):
    def test_502_when_the_version_cannot_be_read(self):
        self.upstream.version = OSError("timed out")

        response = self.get("feed=1734&trips=1001")

        self.assertEqual(response.status, 502)
        self.assertEqual(list(response.body), ["error"])

    def test_502_when_the_feed_cannot_be_read_and_nothing_is_held(self):
        self.upstream.feed = OSError("timed out")

        response = self.get("feed=1734&trips=1001")

        self.assertEqual(response.status, 502)
        self.assertEqual(list(response.body), ["error"])

    def test_502_when_the_feed_does_not_decode_and_nothing_is_held(self):
        self.upstream.feed = b"<html>Service Unavailable</html>"

        self.assertEqual(self.get("feed=1734&trips=1001").status, 502)

    def test_serves_the_held_copy_when_upstream_fails_later(self):
        self.assertEqual(self.get("feed=1734&trips=1001").status, 200)

        self.upstream.feed = OSError("timed out")
        self.upstream.version = OSError("timed out")
        self.clock.advance(VERSION_TTL_SECONDS + REFRESH_SECONDS)
        response = self.get("feed=1734&trips=1001")

        self.assertEqual(response.status, 200)
        self.assertEqual(response.body["as_of"], T)  # the app sees how old it is
        self.assertEqual(response.note["upstream"], "stale")


class RoutingTests(ApiTestCase):
    def test_404_for_any_other_path(self):
        for path in ("/", "", "/v1", "/v1/predictions/", "/v1/predictions/1001", "/V1/PREDICTIONS", "/v2/predictions"):
            with self.subTest(path=path):
                response = self.get("feed=1734&trips=1001", path=path)
                self.assertEqual((response.status, list(response.body)), (404, ["error"]))

    def test_405_for_any_method_but_get(self):
        for method in ("POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "get", ""):
            with self.subTest(method=method):
                response = self.get("feed=1734&trips=1001", method=method)
                self.assertEqual((response.status, list(response.body)), (405, ["error"]))
                self.assertEqual(response.headers, {"Allow": "GET"})

    def test_an_unknown_path_is_404_whatever_the_method(self):
        self.assertEqual(self.get("", path="/nope", method="POST").status, 404)

    def test_routing_errors_never_reach_upstream(self):
        self.get("feed=1734&trips=1001", path="/nope")
        self.get("feed=1734&trips=1001", method="POST")

        self.assertEqual(self.upstream.calls, [])


if __name__ == "__main__":
    unittest.main()

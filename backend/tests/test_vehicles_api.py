import unittest

from tests import pb
from tests.fakes import FakeClock, FakeUpstream, make_api
from tests.test_api import sample_feed
from torrens_realtime.api import MAX_IDS, VEHICLES_PATH
from torrens_realtime.upstream import (
    RETRY_SECONDS,
    TRIP_UPDATES_URL,
    VEHICLE_POSITIONS_URL,
    VEHICLES_TTL_SECONDS,
    VERSION_URL,
)

T = 1_800_000_000


def sample_vehicles(timestamp: int = T) -> bytes:
    return pb.message(
        timestamp,
        [
            pb.vehicle(
                trip_id="1001", route_id="GLNELG", lat=-34.9500046, lon=138.599701, bearing=357.73, speed=6.4,
                seq=7, stop_id="6702", status=1, timestamp=T - 12, vehicle_id="1011", label="Tram 1011",
            ),
            pb.vehicle(trip_id="1002", route_id="200", lat=-34.9, lon=138.6, vehicle_id="2002"),
            pb.vehicle(route_id="200", lat=-34.8, lon=138.5),  # no trip
            pb.vehicle(trip_id="1003", route_id="200", position=False),  # no position
            pb.vehicle(trip_id="1004", route_id="H30", lat=-34.7, lon=138.4, status=0, stop_id="PLAT-A"),
            pb.vehicle(trip_id="1005", route_id="H30", lat=-34.6, lon=138.3, status=2),
            pb.vehicle(trip_id="1006", route_id="H30", lat=-34.5, lon=138.2, status=9, label=""),
        ],
    )  # fmt: skip


class VehiclesTestCase(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock(T + 5)
        self.upstream = FakeUpstream(version=b"1734\n", vehicles=sample_vehicles())
        self.api = make_api(self.upstream, self.clock)

    def get(self, query: str, path: str = VEHICLES_PATH, method: str = "GET"):
        return self.api.handle(method, path, query)

    def trips_of(self, query: str) -> list:
        response = self.get(query)
        self.assertEqual(response.status, 200, response.body)
        return [vehicle["trip"] for vehicle in response.body["vehicles"]]


class OkTests(VehiclesTestCase):
    def test_the_shape_of_a_vehicle_with_every_field(self):
        response = self.get("feed=1734&trips=1001")

        self.assertEqual(response.status, 200)
        self.assertEqual(
            response.body,
            {
                "feed": 1734,
                "as_of": T,
                "vehicles": [
                    {
                        "trip": "1001",
                        "route": "GLNELG",
                        "lat": -34.950005,
                        "lon": 138.5997,
                        "bearing": 357.73,
                        "speed": 6.4,
                        "seq": 7,
                        "stop": 6702,
                        "status": "stopped",
                        "at": T - 12,
                        "label": "Tram 1011",
                    }
                ],
            },
        )

    def test_the_shape_of_a_vehicle_with_only_a_route_and_a_position(self):
        (vehicle,) = [v for v in self.get("feed=1734&routes=200").body["vehicles"] if v["trip"] is None]

        self.assertEqual(
            vehicle,
            {
                "trip": None,
                "route": "200",
                "lat": -34.8,
                "lon": 138.5,
                "bearing": None,
                "speed": None,
                "seq": None,
                "stop": None,
                "status": None,
                "at": None,
                "label": None,
            },
        )

    def test_selects_by_trip(self):
        self.assertEqual(self.trips_of("feed=1734&trips=1002,1005,424242"), ["1002", "1005"])

    def test_selects_by_route_including_a_vehicle_with_no_trip(self):
        self.assertEqual(self.trips_of("feed=1734&routes=200"), ["1002", None])

    def test_trips_and_routes_together_list_each_vehicle_once_in_feed_order(self):
        self.assertEqual(self.trips_of("feed=1734&routes=H30,200&trips=1002,1001"), ["1001", "1002", None, "1004", "1005", "1006"])

    def test_a_vehicle_without_a_position_is_left_out(self):
        self.assertEqual(self.trips_of("feed=1734&trips=1003"), [])

    def test_nothing_matching_is_still_ok(self):
        self.assertEqual(self.get("feed=1734&routes=NOPE").body, {"feed": 1734, "as_of": T, "vehicles": []})

    def test_route_ids_are_case_sensitive(self):
        self.assertEqual(self.trips_of("feed=1734&routes=glnelg"), [])

    def test_status_names_and_what_is_null(self):
        by_trip = {v["trip"]: v for v in self.get("feed=1734&routes=H30,GLNELG,200").body["vehicles"]}

        self.assertEqual(by_trip["1004"]["status"], "incoming")
        self.assertEqual(by_trip["1001"]["status"], "stopped")
        self.assertEqual(by_trip["1005"]["status"], "in_transit")
        self.assertIsNone(by_trip["1006"]["status"])  # a number this version does not know
        self.assertIsNone(by_trip["1002"]["status"])  # the feed gave none
        self.assertIsNone(by_trip["1004"]["stop"])  # not a number

    def test_the_label_falls_back_to_the_vehicle_id(self):
        by_trip = {v["trip"]: v for v in self.get("feed=1734&routes=H30,200").body["vehicles"]}

        self.assertEqual(by_trip["1002"]["label"], "2002")
        self.assertIsNone(by_trip["1006"]["label"])  # an empty label and no id

    def test_numbers_are_the_shortest_that_match_the_feeds_32_bit_floats(self):
        self.upstream.vehicles = pb.message(T, [pb.vehicle(trip_id="1", lat=-34.92123, lon=138.599701, bearing=0.0, speed=28.2)])

        (vehicle,) = self.get("feed=1734&trips=1").body["vehicles"]

        self.assertEqual((vehicle["lat"], vehicle["lon"], vehicle["bearing"], vehicle["speed"]), (-34.92123, 138.5997, 0.0, 28.2))

    def test_fifty_of_each_are_allowed(self):
        trips = ",".join(str(2000 + n) for n in range(MAX_IDS))
        routes = ",".join(f"R{n}" for n in range(MAX_IDS))

        self.assertEqual(self.get(f"feed=1734&trips={trips}&routes={routes}").status, 200)


class BadRequestTests(VehiclesTestCase):
    def test_refuses_these_queries(self):
        queries = {
            "neither trips nor routes": "feed=1734",
            "no feed": "routes=200",
            "feed is not a number": "feed=x&routes=200",
            "empty routes": "feed=1734&routes=",
            "empty trips beside good routes": "feed=1734&routes=200&trips=",
            "a route id with a space": "feed=1734&routes=GLN+ELG",
            "a route id with a slash": "feed=1734&routes=GLN%2FELG",
            "a route id with a dot": "feed=1734&routes=100.B",
            "a route id with a quote": "feed=1734&routes=%22200%22",
            "a route id that is not ASCII": "feed=1734&routes=%C3%89TOILE",
            "an empty route id": "feed=1734&routes=200,,H30",
            "a route id that is too long": "feed=1734&routes=" + "R" * 33,
            "a trip id with a letter": "feed=1734&trips=10a1",
            "routes given twice": "feed=1734&routes=200&routes=H30",
            "more than fifty routes": "feed=1734&routes=" + ",".join(f"R{n}" for n in range(MAX_IDS + 1)),
            "more than fifty trips": "feed=1734&trips=" + ",".join(str(n) for n in range(MAX_IDS + 1)),
        }
        for name, query in queries.items():
            with self.subTest(name):
                response = self.get(query)
                self.assertEqual(response.status, 400)
                self.assertEqual(list(response.body), ["error"])
                self.assertLess(len(response.body["error"]), 80)

        self.assertEqual(self.upstream.calls, [])

    def test_letters_digits_underscore_and_hyphen_are_allowed_in_a_route_id(self):
        self.assertEqual(self.get("feed=1734&routes=GLNELG,100B,a_b-C9").status, 200)


class VersionAndFailureTests(VehiclesTestCase):
    def test_409_for_another_feed_version_without_fetching_positions(self):
        response = self.get("feed=1733&routes=200")

        self.assertEqual((response.status, response.body), (409, {"feed": 1734}))
        self.assertEqual(self.upstream.calls, [VERSION_URL])

    def test_502_when_the_version_cannot_be_read(self):
        self.upstream.version = OSError("timed out")

        self.assertEqual(self.get("feed=1734&routes=200").status, 502)

    def test_502_when_positions_cannot_be_read_and_nothing_is_held(self):
        for body in (OSError("timed out"), b"<html>"):
            with self.subTest(body=body):
                self.upstream.vehicles = body
                self.clock.advance(RETRY_SECONDS)

                response = self.get("feed=1734&routes=200")

                self.assertEqual((response.status, list(response.body)), (502, ["error"]))

    def test_serves_the_held_copy_when_upstream_fails_later(self):
        self.assertEqual(self.get("feed=1734&routes=200").status, 200)

        self.upstream.vehicles = OSError("timed out")
        self.clock.advance(600)
        response = self.get("feed=1734&routes=200")

        self.assertEqual(response.status, 200)
        self.assertEqual(response.body["as_of"], T)
        self.assertEqual(response.note["upstream"], "stale")

    def test_a_failure_of_another_feed_does_not_matter(self):
        self.upstream.feed = OSError("trip updates are down")
        self.upstream.alerts = OSError("alerts are down")

        self.assertEqual(self.get("feed=1734&routes=200").status, 200)
        self.assertEqual(self.upstream.calls, [VERSION_URL, VEHICLE_POSITIONS_URL])

    def test_predictions_still_work_when_positions_are_down(self):
        self.upstream.feed = sample_feed()
        self.upstream.vehicles = OSError("positions are down")

        self.assertEqual(self.get("feed=1734&routes=200").status, 502)
        self.assertEqual(self.api.handle("GET", "/v1/predictions", "feed=1734&trips=1001").status, 200)


class CacheTests(VehiclesTestCase):
    def fetches(self) -> int:
        return self.upstream.count(VEHICLE_POSITIONS_URL)

    def test_positions_are_fetched_at_most_once_every_15_seconds(self):
        for _ in range(VEHICLES_TTL_SECONDS):  # one request a second for 15 s
            self.assertEqual(self.get("feed=1734&routes=200").status, 200)
            self.clock.advance(1)
        self.assertEqual(self.fetches(), 1)

        self.upstream.vehicles = sample_vehicles(T + 15)
        self.assertEqual(self.get("feed=1734&routes=200").body["as_of"], T + 15)
        self.assertEqual(self.fetches(), 2)

    def test_a_map_left_open_for_a_minute_costs_four_fetches(self):
        for _ in range(60):
            self.get("feed=1734&routes=200")
            self.clock.advance(1)

        self.assertEqual(self.fetches(), 4)

    def test_each_feed_keeps_its_own_copy_and_clock(self):
        self.upstream.feed = sample_feed(T)
        self.get("feed=1734&routes=200")
        self.api.handle("GET", "/v1/predictions", "feed=1734&trips=1001")
        self.clock.advance(VEHICLES_TTL_SECONDS)
        self.get("feed=1734&routes=200")
        self.api.handle("GET", "/v1/predictions", "feed=1734&trips=1001")

        self.assertEqual(self.fetches(), 2)
        self.assertEqual(self.upstream.count(TRIP_UPDATES_URL), 1)
        self.assertEqual(self.upstream.count(VERSION_URL), 1)

    def test_waits_before_retrying_a_failed_fetch(self):
        self.get("feed=1734&routes=200")
        self.upstream.vehicles = OSError("timed out")
        self.clock.advance(VEHICLES_TTL_SECONDS)
        for _ in range(RETRY_SECONDS):
            self.assertEqual(self.get("feed=1734&routes=200").status, 200)
            self.clock.advance(1)
        self.assertEqual(self.fetches(), 2)

        self.get("feed=1734&routes=200")
        self.assertEqual(self.fetches(), 3)


class RoutingTests(VehiclesTestCase):
    def test_404_and_405(self):
        self.assertEqual(self.get("feed=1734&routes=200", path="/v1/vehicles/").status, 404)
        self.assertEqual(self.get("feed=1734&routes=200", path="/v1/vehicle").status, 404)
        response = self.get("feed=1734&routes=200", method="POST")
        self.assertEqual((response.status, response.headers), (405, {"Allow": "GET"}))
        self.assertEqual(self.upstream.calls, [])


if __name__ == "__main__":
    unittest.main()

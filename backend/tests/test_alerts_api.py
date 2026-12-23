import unittest

from tests import pb
from tests.fakes import FakeClock, FakeUpstream, make_api
from torrens_realtime.api import ALERTS_PATH, MAX_IDS
from torrens_realtime.upstream import ALERTS_TTL_SECONDS, RETRY_SECONDS, SERVICE_ALERTS_URL

T = 1_800_000_000
HEADER_TIME = T + 37800  # the publisher's header runs 10.5 hours ahead


def en(text: str) -> bytes:
    return pb.translated((text, "en"))


def sample_alerts(timestamp: int = HEADER_TIME) -> bytes:
    return pb.message(
        timestamp,
        [
            pb.alert(
                "A1",
                header=en("Detour on South Road"),
                description=en("<p>Buses 286, 287 and 288 turn left.</p>"),
                url=en("https://example.org/detour"),
                cause=10,
                effect=4,
                periods=[(T - 900, None), (None, T + 900)],
                informed=[pb.selector(route_id="286"), pb.selector(route_id="287"), pb.selector(route_id="288")],
            ),
            pb.alert(
                "A2",
                header=pb.translated(("Haltestelle geschlossen", "de"), ("Stop closed", "en")),
                periods=[(T - 5000, T - 4000)],  # long over: still listed
                informed=[pb.selector(stop_id="6702"), pb.selector(route_id="GLNELG", stop_id="100342")],
            ),
            pb.alert("A3", header=pb.translated(("Trajet annulé", "fr")), effect=1, informed=[pb.selector(trip_id="1001")]),
            pb.alert("A4", header=en("Public holiday timetable"), cause=7, effect=6, informed=[pb.selector(agency_id="4")]),
            pb.alert("A5", cause=99, effect=99, informed=[pb.selector(route_id="H30"), pb.selector(stop_id="PLAT-A")]),
        ],
    )


class AlertsTestCase(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock(T + 5)
        self.upstream = FakeUpstream(alerts=sample_alerts())
        self.api = make_api(self.upstream, self.clock)

    def get(self, query: str, path: str = ALERTS_PATH, method: str = "GET"):
        return self.api.handle(method, path, query)

    def ids_of(self, query: str) -> list:
        response = self.get(query)
        self.assertEqual(response.status, 200, response.body)
        return [alert["id"] for alert in response.body["alerts"]]


class OkTests(AlertsTestCase):
    def test_the_shape_of_an_alert(self):
        response = self.get("routes=287")

        self.assertEqual(response.status, 200)
        self.assertEqual(
            response.body,
            {
                "as_of": HEADER_TIME,
                "alerts": [
                    {
                        "id": "A1",
                        "header": "Detour on South Road",
                        "description": "Buses 286, 287 and 288 turn left.",
                        "url": "https://example.org/detour",
                        "cause": "construction",
                        "effect": "detour",
                        "periods": [{"start": T - 900, "end": T + 900}],
                        "routes": ["286", "287", "288"],
                        "stops": [],
                        "trips": [],
                        "network": False,
                    },
                    {
                        "id": "A4",
                        "header": "Public holiday timetable",
                        "description": None,
                        "url": None,
                        "cause": "holiday",
                        "effect": "modified_service",
                        "periods": [],
                        "routes": [],
                        "stops": [],
                        "trips": [],
                        "network": True,
                    },
                ],
            },
        )

    def test_selects_by_route_stop_or_trip_and_always_adds_network_wide_alerts(self):
        self.assertEqual(self.ids_of("routes=288"), ["A1", "A4"])
        self.assertEqual(self.ids_of("stops=6702"), ["A2", "A4"])
        self.assertEqual(self.ids_of("stops=100342"), ["A2", "A4"])
        self.assertEqual(self.ids_of("routes=GLNELG"), ["A2", "A4"])
        self.assertEqual(self.ids_of("trips=1001"), ["A3", "A4"])
        self.assertEqual(self.ids_of("routes=NOPE"), ["A4"])

    def test_the_three_selectors_add_up_and_each_alert_is_listed_once(self):
        self.assertEqual(self.ids_of("routes=286,287,GLNELG&stops=6702&trips=1001"), ["A1", "A2", "A3", "A4"])

    def test_an_alert_whose_period_is_over_is_still_listed(self):
        (alert, _) = self.get("stops=6702").body["alerts"]

        self.assertEqual(alert["periods"], [{"start": T - 5000, "end": T - 4000}])

    def test_takes_english_text_when_there_is_some_and_the_first_translation_when_not(self):
        by_id = {a["id"]: a for a in self.get("stops=6702&trips=1001").body["alerts"]}

        self.assertEqual(by_id["A2"]["header"], "Stop closed")
        self.assertEqual(by_id["A3"]["header"], "Trajet annulé")

    def test_an_alert_with_several_informed_entities(self):
        (alert, _) = self.get("stops=100342").body["alerts"]

        self.assertEqual((alert["routes"], alert["stops"], alert["trips"]), (["GLNELG"], [6702, 100342], []))
        self.assertFalse(alert["network"])

    def test_cause_and_effect_are_lower_case_names_or_null(self):
        by_id = {a["id"]: a for a in self.get("routes=H30&trips=1001&stops=6702").body["alerts"]}

        self.assertEqual((by_id["A3"]["cause"], by_id["A3"]["effect"]), (None, "no_service"))  # no cause in the feed
        self.assertEqual((by_id["A5"]["cause"], by_id["A5"]["effect"]), (None, None))  # numbers this version does not know
        self.assertEqual((by_id["A2"]["cause"], by_id["A2"]["effect"]), (None, None))

    def test_a_stop_id_that_is_not_a_number_is_left_out_but_the_alert_is_not_network_wide(self):
        (holiday, alert) = self.get("routes=H30").body["alerts"]

        self.assertEqual(holiday["id"], "A4")
        self.assertEqual((alert["id"], alert["stops"], alert["network"]), ("A5", [], False))

    def test_stop_ids_are_compared_as_numbers(self):
        self.assertEqual(self.ids_of("stops=006702"), ["A2", "A4"])

    def test_as_of_is_passed_through_even_when_it_is_in_the_future(self):
        self.assertEqual(self.get("routes=286").body["as_of"], HEADER_TIME)

    def test_needs_no_feed_version_and_never_asks_for_one(self):
        self.assertEqual(self.ids_of("routes=286"), ["A1", "A4"])
        self.assertEqual(self.ids_of("feed=1&routes=286"), ["A1", "A4"])  # ignored: never a 409
        self.assertEqual(self.upstream.calls, [SERVICE_ALERTS_URL])

    def test_fifty_of_each_are_allowed(self):
        routes = ",".join(f"R{n}" for n in range(MAX_IDS))
        numbers = ",".join(str(1000 + n) for n in range(MAX_IDS))

        self.assertEqual(self.get(f"routes={routes}&stops={numbers}&trips={numbers}").status, 200)

    def test_a_feed_with_no_alerts(self):
        self.upstream.alerts = pb.message(T)

        self.assertEqual(self.get("routes=286").body, {"as_of": T, "alerts": []})


class PlainTextTests(AlertsTestCase):
    def alert(self, **fields) -> dict:
        feed = pb.message(T, [pb.alert("A1", informed=[pb.selector(route_id="286")], **fields)])
        api = make_api(FakeUpstream(alerts=feed), self.clock)  # a fresh one: alerts are kept for two minutes
        (alert,) = api.handle("GET", ALERTS_PATH, "routes=286").body["alerts"]
        return alert

    def test_html_in_the_description_becomes_plain_text(self):
        html = (
            '<div id="c1"><p>From Tuesday 10 March&nbsp;until further notice, buses <strong>286</strong> &amp; 287 detour.</p>'
            "<ul><li>Stop 19 closed</li><li>Stop 20 closed</li></ul><p>See <a href='https://example.org'>the map</a>.</p></div>"
        )

        alert = self.alert(description=en(html))

        self.assertEqual(
            alert["description"],
            "From Tuesday 10 March until further notice, buses 286 & 287 detour.\n\n"
            "- Stop 19 closed\n- Stop 20 closed\n\nSee the map.",
        )

    def test_html_in_the_header_becomes_plain_text_too(self):
        self.assertEqual(self.alert(header=en("<b>Detour</b> &ndash; South&nbsp;Road "))["header"], "Detour – South Road")

    def test_text_without_markup_is_unchanged(self):
        alert = self.alert(header=en("Routes 170 & 171 - detour"), description=en("Line one.\nLine two."))

        self.assertEqual((alert["header"], alert["description"]), ("Routes 170 & 171 - detour", "Line one.\nLine two."))

    def test_text_that_is_only_markup_is_null(self):
        alert = self.alert(header=en("<p>&nbsp;</p>"), description=en("<div><br></div>"))

        self.assertEqual((alert["header"], alert["description"]), (None, None))

    def test_the_url_is_left_alone(self):
        self.assertEqual(self.alert(url=en("https://example.org/a?b=1&amp;c=2"))["url"], "https://example.org/a?b=1&amp;c=2")

    def test_a_long_description_is_cut_at_4000_characters_on_a_word_boundary(self):
        html = "<p>" + "Passengers are advised to use the alternative stops. " * 100 + "</p>"  # 5,299 characters of text

        description = self.alert(description=en(html))["description"]

        self.assertEqual(len(description), 3998)
        self.assertTrue(description.endswith(" Passengers are advised…"))

    def test_a_description_of_exactly_4000_characters_is_not_cut(self):
        text = ("word " * 800).strip() + "x"

        self.assertEqual(len(text), 4000)
        self.assertEqual(self.alert(description=en(f"<p>{text}</p>"))["description"], text)

    def test_the_header_is_not_cut(self):
        self.assertEqual(len(self.alert(header=en("Detour " * 1000))["header"]), 6999)

    def test_odd_markup_never_fails_the_request(self):
        for html in ("<p <p <<<", "</div></div>stray", "<a href='never closed", "&#99999999999;", "<![CDATA[x", "\x00<\x01>"):
            with self.subTest(html=html):
                self.upstream.alerts = pb.message(T, [pb.alert("A1", description=en(html), informed=[pb.selector(route_id="286")])])
                self.clock.advance(ALERTS_TTL_SECONDS)
                self.assertEqual(self.get("routes=286").status, 200)

    def test_the_text_is_converted_once_for_each_copy_of_the_feed(self):
        import torrens_realtime.shapes as api

        calls = []
        original = api.to_plain_text
        api.to_plain_text = lambda text, limit=None: calls.append(text) or original(text, limit)
        try:
            self.upstream.alerts = sample_alerts()
            for _ in range(5):
                self.get("routes=286,GLNELG&trips=1001")
            self.assertEqual(len(calls), 2 * 5)  # header and description of the five alerts, once
            self.clock.advance(ALERTS_TTL_SECONDS)
            self.get("routes=286")
            self.assertEqual(len(calls), 4 * 5)  # a new copy of the feed
        finally:
            api.to_plain_text = original


class PeriodTests(AlertsTestCase):
    def periods(self, *periods) -> list:
        feed = pb.message(T, [pb.alert("A1", periods=list(periods), informed=[pb.selector(route_id="286")])])
        api = make_api(FakeUpstream(alerts=feed), self.clock)  # a fresh one: alerts are kept for two minutes
        (alert,) = api.handle("GET", ALERTS_PATH, "routes=286").body["alerts"]
        return [(period["start"], period["end"]) for period in alert["periods"]]

    def test_a_start_followed_by_an_end_is_one_period(self):
        self.assertEqual(self.periods((100, None), (None, 200)), [(100, 200)])

    def test_a_start_equal_to_the_end_is_joined(self):
        self.assertEqual(self.periods((100, None), (None, 100)), [(100, 100)])

    def test_an_end_before_the_start_is_not_joined(self):
        self.assertEqual(self.periods((200, None), (None, 100)), [(200, None), (None, 100)])

    def test_an_end_followed_by_a_start_is_not_joined(self):
        self.assertEqual(self.periods((None, 200), (100, None)), [(None, 200), (100, None)])

    def test_two_starts_are_not_joined(self):
        self.assertEqual(self.periods((100, None), (150, None)), [(100, None), (150, None)])
        self.assertEqual(self.periods((100, None), (150, None), (None, 200)), [(100, None), (150, 200)])

    def test_two_ends_are_not_joined(self):
        self.assertEqual(self.periods((None, 150), (None, 200)), [(None, 150), (None, 200)])
        self.assertEqual(self.periods((100, None), (None, 150), (None, 200)), [(100, 150), (None, 200)])

    def test_a_full_period_next_to_a_half_one_is_not_joined(self):
        self.assertEqual(self.periods((100, 150), (None, 200)), [(100, 150), (None, 200)])
        self.assertEqual(self.periods((100, None), (150, 200)), [(100, None), (150, 200)])
        self.assertEqual(self.periods((100, 150), (160, None)), [(100, 150), (160, None)])

    def test_halves_that_are_not_next_to_each_other_are_not_joined(self):
        self.assertEqual(self.periods((100, None), (300, 400), (None, 200)), [(100, None), (300, 400), (None, 200)])
        self.assertEqual(self.periods((100, None), (None, None), (None, 200)), [(100, None), (None, None), (None, 200)])

    def test_several_split_periods_are_each_joined(self):
        self.assertEqual(
            self.periods((100, None), (None, 200), (300, None), (None, 400), (500, None)),
            [(100, 200), (300, 400), (500, None)],
        )

    def test_whole_periods_and_single_halves_pass_through(self):
        for periods in ([], [(100, 200)], [(100, None)], [(None, 200)], [(None, None)], [(100, 200), (300, 400)]):
            with self.subTest(periods=periods):
                self.assertEqual(self.periods(*periods), periods)

    def test_the_publishers_sample_is_joined(self):
        import pathlib

        from torrens_realtime.gtfsrt import decode_alerts
        from torrens_realtime.shapes import alert as _alert

        sample = pathlib.Path(__file__).parent / "fixtures" / "service_alerts_2_alerts.pb"
        first, second = (_alert(alert) for alert in decode_alerts(sample.read_bytes()).alerts)

        self.assertEqual(first["periods"], [{"start": 1773081000, "end": None}])
        self.assertEqual(second["periods"], [{"start": 1786901400, "end": 1803832200}])
        self.assertEqual((first["cause"], first["effect"]), (None, None))
        self.assertFalse("<" in first["description"] or "&nbsp;" in first["description"])
        self.assertTrue(first["description"].startswith("From the first bus service Tuesday 10 March until further notice,"))


class UnknownCauseAndEffectTests(AlertsTestCase):
    def test_unknown_cause_and_unknown_effect_are_null(self):
        self.upstream.alerts = pb.message(T, [pb.alert("A1", cause=1, effect=8, informed=[pb.selector(route_id="286")])])

        (alert,) = self.get("routes=286").body["alerts"]

        self.assertEqual((alert["cause"], alert["effect"]), (None, None))

    def test_every_other_name(self):
        causes = {
            2: "other_cause", 3: "technical_problem", 4: "strike", 5: "demonstration", 6: "accident", 7: "holiday",
            8: "weather", 9: "maintenance", 10: "construction", 11: "police_activity", 12: "medical_emergency",
        }  # fmt: skip
        effects = {
            1: "no_service", 2: "reduced_service", 3: "significant_delays", 4: "detour", 5: "additional_service",
            6: "modified_service", 7: "other_effect", 9: "stop_moved", 10: "no_effect", 11: "accessibility_issue",
        }  # fmt: skip
        entities = [pb.alert(f"C{n}", cause=n, informed=[pb.selector(route_id="286")]) for n in range(0, 14)]
        entities += [pb.alert(f"E{n}", effect=n, informed=[pb.selector(route_id="286")]) for n in range(0, 13)]
        self.upstream.alerts = pb.message(T, entities)

        by_id = {alert["id"]: alert for alert in self.get("routes=286").body["alerts"]}

        self.assertEqual({n: by_id[f"C{n}"]["cause"] for n in range(0, 14)}, {n: causes.get(n) for n in range(0, 14)})
        self.assertEqual({n: by_id[f"E{n}"]["effect"] for n in range(0, 13)}, {n: effects.get(n) for n in range(0, 13)})


class BadRequestTests(AlertsTestCase):
    def test_refuses_these_queries(self):
        many = ",".join(str(1000 + n) for n in range(MAX_IDS + 1))
        queries = {
            "no query": "",
            "none of the three": "feed=1734",
            "empty routes": "routes=",
            "empty stops beside good routes": "routes=286&stops=",
            "a route id with a space": "routes=28+6",
            "a route id with a percent sign": "routes=28%256",
            "a stop id with a letter": "stops=67a2",
            "a negative stop id": "stops=-6702",
            "a trip id with a letter": "trips=10x1",
            "stops given twice": "stops=6702&stops=6703",
            "a trailing comma": "routes=286,",
            "more than fifty routes": "routes=" + ",".join(f"R{n}" for n in range(MAX_IDS + 1)),
            "more than fifty stops": f"stops={many}",
            "more than fifty trips": f"trips={many}",
        }
        for name, query in queries.items():
            with self.subTest(name):
                response = self.get(query)
                self.assertEqual(response.status, 400)
                self.assertEqual(list(response.body), ["error"])
                self.assertLess(len(response.body["error"]), 80)

        self.assertEqual(self.upstream.calls, [])


class FailureAndCacheTests(AlertsTestCase):
    def fetches(self) -> int:
        return self.upstream.count(SERVICE_ALERTS_URL)

    def test_502_when_alerts_cannot_be_read_and_nothing_is_held(self):
        for body in (OSError("timed out"), b"\xff\xff"):
            with self.subTest(body=body):
                self.upstream.alerts = body
                self.clock.advance(RETRY_SECONDS)

                response = self.get("routes=286")

                self.assertEqual((response.status, list(response.body)), (502, ["error"]))

    def test_serves_the_held_copy_when_upstream_fails_later(self):
        self.assertEqual(self.ids_of("routes=286"), ["A1", "A4"])

        self.upstream.alerts = OSError("timed out")
        self.clock.advance(ALERTS_TTL_SECONDS * 10)
        response = self.get("routes=286")

        self.assertEqual(response.status, 200)
        self.assertEqual([a["id"] for a in response.body["alerts"]], ["A1", "A4"])
        self.assertEqual(response.note["upstream"], "stale")

    def test_alerts_are_fetched_at_most_once_every_two_minutes(self):
        for _ in range(ALERTS_TTL_SECONDS // 10):
            self.get("routes=286")
            self.clock.advance(10)
        self.assertEqual(self.fetches(), 1)

        self.get("routes=286")
        self.assertEqual(self.fetches(), 2)

    def test_the_window_ignores_the_header_timestamp(self):
        for timestamp in (HEADER_TIME, T - 86400, 0):
            with self.subTest(timestamp=timestamp):
                upstream = FakeUpstream(alerts=sample_alerts(timestamp))
                api = make_api(upstream, self.clock)
                api.handle("GET", ALERTS_PATH, "routes=286")
                self.clock.advance(ALERTS_TTL_SECONDS - 1)
                api.handle("GET", ALERTS_PATH, "routes=286")
                self.assertEqual(upstream.count(SERVICE_ALERTS_URL), 1)
                self.clock.advance(1)
                api.handle("GET", ALERTS_PATH, "routes=286")
                self.assertEqual(upstream.count(SERVICE_ALERTS_URL), 2)

    def test_a_new_copy_replaces_the_old_one_whatever_its_timestamp(self):
        self.get("routes=286")

        self.upstream.alerts = pb.message(T - 86400, [pb.alert("B1", informed=[pb.selector(route_id="286")])])
        self.clock.advance(ALERTS_TTL_SECONDS)

        self.assertEqual(self.ids_of("routes=286"), ["B1"])

    def test_a_failure_of_the_other_feeds_does_not_matter(self):
        self.upstream.version = OSError("version is down")
        self.upstream.feed = OSError("trip updates are down")
        self.upstream.vehicles = OSError("positions are down")

        self.assertEqual(self.ids_of("routes=286"), ["A1", "A4"])


class RoutingTests(AlertsTestCase):
    def test_404_and_405(self):
        self.assertEqual(self.get("routes=286", path="/v1/alerts/").status, 404)
        self.assertEqual(self.get("routes=286", path="/v1/alert").status, 404)
        response = self.get("routes=286", method="HEAD")
        self.assertEqual((response.status, response.headers), (405, {"Allow": "GET"}))
        self.assertEqual(self.upstream.calls, [])


if __name__ == "__main__":
    unittest.main()

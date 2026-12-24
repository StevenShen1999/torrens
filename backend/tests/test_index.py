import base64
import gzip
import json
import unittest

import index
from tests import pb
from tests.fakes import FakeClock, FakeUpstream, make_api
from tests.test_alerts_api import sample_alerts
from tests.test_api import T, sample_feed
from tests.test_vehicles_api import sample_vehicles


def url_event(method: str = "GET", path: str = "/v1/predictions", query: str = "") -> dict:
    """A Lambda function URL event (payload format 2.0), cut down to what matters."""
    return {
        "version": "2.0",
        "routeKey": "$default",
        "rawPath": path,
        "rawQueryString": query,
        "headers": {"host": "example.lambda-url.ap-southeast-2.on.aws", "user-agent": "Torrens/1"},
        "queryStringParameters": {"ignored": "the handler reads rawQueryString"},
        "requestContext": {"http": {"method": method, "path": path, "sourceIp": "203.0.113.9"}},
        "isBase64Encoded": False,
    }


class HandlerTests(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock(T + 5)
        self.upstream = FakeUpstream(
            version=b"1734\n", feed=sample_feed(), vehicles=sample_vehicles(), alerts=sample_alerts()
        )
        self.lines: list[str] = []
        self.handler = index.make_handler(make_api(self.upstream, self.clock), log=self.lines.append, timer=self.clock)

    def call(self, **event):
        return self.handler(url_event(**event), None)

    def test_answers_a_function_url_event(self):
        result = self.call(query="feed=1734&trips=1002")

        self.assertEqual(result["statusCode"], 200)
        self.assertEqual(
            json.loads(result["body"]),
            {
                "feed": 1734,
                "as_of": T,
                "trips": {"1002": [{"seq": 1, "stop": 16281, "arrival": T + 30, "departure": None}]},
            },
        )
        self.assertEqual(set(result), {"statusCode", "headers", "body"})

    def test_every_status_is_json_and_never_cached(self):
        self.assertEqual(self.call(query="feed=1734&trips=1001")["statusCode"], 200)
        cases = {
            200: {"query": "feed=1734&trips=1001"},
            400: {"query": "feed=1734"},
            404: {"path": "/"},
            405: {"method": "POST"},
            409: {"query": "feed=1&trips=1001"},
        }
        for status, event in cases.items():
            with self.subTest(status=status):
                result = self.call(**event)
                self.assertEqual(result["statusCode"], status)
                self.assertEqual(result["headers"]["Content-Type"], "application/json; charset=utf-8")
                self.assertEqual(result["headers"]["Cache-Control"], "no-store")
                self.assertIsInstance(json.loads(result["body"]), dict)

    def test_502_is_json_and_never_cached(self):
        self.upstream.feed = OSError("timed out")

        result = self.call(query="feed=1734&trips=1001")

        self.assertEqual(result["statusCode"], 502)
        self.assertEqual(result["headers"]["Cache-Control"], "no-store")
        self.assertEqual(list(json.loads(result["body"])), ["error"])

    def test_every_endpoint_answers_through_the_handler(self):
        cases = {
            "/v1/predictions": ("feed=1734&trips=1001", "trips"),
            "/v1/vehicles": ("feed=1734&routes=200", "vehicles"),
            "/v1/alerts": ("routes=286", "alerts"),
        }
        for path, (query, key) in cases.items():
            with self.subTest(path=path):
                result = self.call(path=path, query=query)
                self.assertEqual(result["statusCode"], 200)
                self.assertEqual(result["headers"]["Cache-Control"], "no-store")
                self.assertEqual(result["headers"]["Content-Type"], "application/json; charset=utf-8")
                self.assertTrue(json.loads(result["body"])[key])
                for bad, status in ((self.call(path=path), 400), (self.call(path=path, method="POST", query=query), 405)):
                    self.assertEqual(bad["statusCode"], status)
                    self.assertEqual(bad["headers"]["Cache-Control"], "no-store")
                    self.assertEqual(list(json.loads(bad["body"])), ["error"])

        logged = [json.loads(line) for line in self.lines]
        self.assertEqual(len(logged), 9)  # one line per request
        self.assertEqual({line["path"] for line in logged}, set(cases))

    def test_text_outside_ascii_survives_the_trip_to_json(self):
        result = self.call(path="/v1/alerts", query="trips=1001")

        self.assertEqual(json.loads(result["body"])["alerts"][0]["header"], "Trajet annulé")

    def test_the_log_line_never_holds_alert_text_or_positions(self):
        self.call(path="/v1/alerts", query="routes=286")
        self.call(path="/v1/vehicles", query="feed=1734&routes=200")

        for line in self.lines:
            for secret in ("Detour", "Buses", "example.org", "34.9", "138.6", "routes="):
                self.assertNotIn(secret, line)
            self.assertLess(len(line), 300)

    def test_405_says_which_method_is_allowed_and_is_never_compressed(self):
        result = self.handler(url_event(method="DELETE") | {"headers": {"accept-encoding": "gzip"}}, None)

        self.assertEqual(result["headers"]["Allow"], "GET")
        self.assertNotIn("Content-Encoding", result["headers"])

    def test_405_says_which_method_is_allowed(self):
        self.assertEqual(self.call(method="DELETE")["headers"]["Allow"], "GET")

    def test_writes_one_log_line_per_request(self):
        answered = self.call(query="feed=1734&trips=1001,1002,424242")
        self.clock.advance(0.25)
        self.call(path="/nope")

        self.assertEqual(len(self.lines), 2)
        first, second = (json.loads(line) for line in self.lines)
        self.assertEqual(
            first,
            {
                "level": "INFO",
                "status": 200,
                "method": "GET",
                "path": "/v1/predictions",
                "ms": 0,
                "cold": True,
                "bytes": len(answered["body"]),
                "asked": 3,
                "found": 2,
                "as_of": T,
                "upstream": "fetched",
            },
        )
        self.assertEqual(
            second,
            {"level": "INFO", "status": 404, "method": "GET", "path": "/nope", "ms": 0, "cold": False, "bytes": 21},
        )

    def test_the_log_line_never_holds_the_feed_or_the_query(self):
        self.call(query="feed=1734&trips=1001,1002")

        (line,) = self.lines
        self.assertNotIn("\n", line)
        self.assertLess(len(line), 300)
        for secret in ("6702", "16281", "1001", "1002", "trips=", "203.0.113.9"):
            self.assertNotIn(secret, line)

    def test_a_long_path_is_cut_in_the_log(self):
        self.call(path="/" + "a" * 5000)

        self.assertLess(len(self.lines[0]), 200)

    def test_an_event_that_is_not_a_url_event_is_a_404(self):
        for event in ({}, {"requestContext": None}, {"rawPath": None, "requestContext": {"http": None}}):
            with self.subTest(event=event):
                self.assertEqual(self.handler(event, None)["statusCode"], 404)

    def test_a_bug_becomes_a_500_with_one_short_log_line(self):
        class Broken:
            def handle(self, method, path, raw_query):
                raise KeyError("a secret from the feed")

        lines: list[str] = []
        result = index.make_handler(Broken(), log=lines.append)(url_event(), None)

        self.assertEqual(result["statusCode"], 500)
        self.assertEqual(json.loads(result["body"]), {"error": "internal error"})
        self.assertEqual(result["headers"]["Cache-Control"], "no-store")
        self.assertEqual(len(lines), 1)
        self.assertEqual(json.loads(lines[0])["error"], "KeyError")
        self.assertEqual(json.loads(lines[0])["level"], "ERROR")
        self.assertNotIn("secret", lines[0])

    def test_the_module_exposes_the_handler_lambda_calls(self):
        self.assertTrue(callable(index.handler))
        self.assertTrue(callable(index.poll))
        # The builder is made on its first run, so importing index does not load it.
        self.assertTrue(callable(index.build))
        self.assertIsNone(index._build)


class SizedApi:
    """Answers every request with a 200 whose JSON body is exactly `size` bytes."""

    def __init__(self, size: int, status: int = 200):
        self.size = size
        self.status = status

    def handle(self, method, path, raw_query):
        padding = self.size - len('{"pad":""}')
        return self.status, {"pad": "x" * padding}, {}, {}


def event_accepting(encoding: str | None, name: str = "accept-encoding") -> dict:
    event = url_event(query="feed=1734&trips=1001")
    event["headers"] = {"host": "example", **({name: encoding} if encoding is not None else {})}
    return event


class CompressionTests(unittest.TestCase):
    def answer(self, size: int, encoding: str | None = "gzip", status: int = 200, **event):
        self.lines: list[str] = []
        handler = index.make_handler(SizedApi(size, status), log=self.lines.append)
        return handler(event_accepting(encoding, **event), None)

    def assert_gzip(self, result, size: int):
        self.assertIs(result["isBase64Encoded"], True)
        self.assertEqual(result["headers"]["Content-Encoding"], "gzip")
        self.assertEqual(result["headers"]["Vary"], "Accept-Encoding")
        self.assertEqual(result["headers"]["Content-Type"], "application/json; charset=utf-8")
        self.assertEqual(result["headers"]["Cache-Control"], "no-store")
        body = gzip.decompress(base64.b64decode(result["body"], validate=True))
        self.assertEqual(len(body), size)
        self.assertEqual(json.loads(body)["pad"], "x" * (size - 10))

    def assert_plain(self, result, size: int):
        self.assertNotIn("isBase64Encoded", result)
        self.assertNotIn("Content-Encoding", result["headers"])
        self.assertNotIn("Vary", result["headers"])
        self.assertEqual(len(result["body"]), size)
        self.assertEqual(json.loads(result["body"])["pad"], "x" * (size - 10))

    def test_a_large_answer_is_compressed_for_a_client_that_accepts_gzip(self):
        self.assert_gzip(self.answer(5000), 5000)

    def test_the_threshold_is_more_than_1024_bytes(self):
        self.assert_plain(self.answer(1024), 1024)
        self.assert_gzip(self.answer(1025), 1025)

    def test_a_client_that_does_not_ask_gets_plain_json(self):
        self.assert_plain(self.answer(5000, encoding=None), 5000)
        handler = index.make_handler(SizedApi(5000), log=lambda line: None)
        for event in (url_event() | {"headers": None}, {k: v for k, v in url_event().items() if k != "headers"}):
            self.assert_plain(handler(event, None), 5000)

    def test_reads_the_accept_encoding_header(self):
        accepted = ["gzip", "GZIP", "gzip, deflate, br", "br;q=1.0, gzip;q=0.8, *;q=0.1", "deflate,gzip", " gzip ; q=0.5", "gzip;q=1"]
        refused = ["", "identity", "br", "deflate", "gzip;q=0", "gzip; q=0.0", "*", "x-gzip", "gzipped", "gzip;q=abc"]
        for encoding in accepted:
            with self.subTest(accepted=encoding):
                self.assert_gzip(self.answer(5000, encoding=encoding), 5000)
        for encoding in refused:
            with self.subTest(refused=encoding):
                self.assert_plain(self.answer(5000, encoding=encoding), 5000)

    def test_the_header_name_may_be_in_any_case(self):
        self.assert_gzip(self.answer(5000, name="Accept-Encoding"), 5000)

    def test_error_bodies_stay_uncompressed(self):
        for status in (400, 404, 405, 409, 500, 502):
            with self.subTest(status=status):
                self.assert_plain(self.answer(5000, status=status), 5000)

    def test_the_log_line_counts_the_bytes_sent(self):
        self.answer(5000)
        packed = json.loads(self.lines[0])["bytes"]
        self.answer(5000, encoding=None)
        plain = json.loads(self.lines[0])["bytes"]

        self.assertEqual(plain, 5000)
        self.assertLess(packed, 200)

    def test_the_same_answer_always_compresses_to_the_same_bytes(self):
        self.assertEqual(self.answer(5000)["body"], self.answer(5000)["body"])

    def test_a_real_answer_survives_compression(self):
        clock = FakeClock(T + 5)
        fleet = [pb.vehicle(trip_id=str(n), route_id="200", lat=-34.9 - n / 1000, lon=138.6, label=f"Bus {n}") for n in range(20)]
        upstream = FakeUpstream(version=b"1734\n", vehicles=pb.message(T, fleet))
        handler = index.make_handler(make_api(upstream, clock), log=lambda line: None)
        event = url_event(path="/v1/vehicles", query="feed=1734&routes=200")
        plain = handler(event, None)

        packed = handler(event | {"headers": {"accept-encoding": "gzip, deflate, br"}}, None)

        self.assertGreater(len(plain["body"]), index.COMPRESS_OVER_BYTES)
        self.assertEqual(gzip.decompress(base64.b64decode(packed["body"])).decode("utf-8"), plain["body"])
        self.assertLess(len(base64.b64decode(packed["body"])), len(plain["body"]) / 2)


if __name__ == "__main__":
    unittest.main()

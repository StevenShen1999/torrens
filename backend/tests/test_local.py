"""The local server must answer as a function URL would, compression included."""

import gzip
import http.client
import json
import threading
import unittest

import index
from tests import pb
from tests.fakes import FakeClock, FakeUpstream, make_api
from torrens_realtime.local import make_server

T = 1_800_000_000


class LocalServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        fleet = [pb.vehicle(trip_id=str(n), route_id="200", lat=-34.9, lon=138.6, label=f"Bus {n}") for n in range(20)]
        upstream = FakeUpstream(version=b"1734\n", vehicles=pb.message(T, fleet), alerts=pb.message(T))
        handler = index.make_handler(make_api(upstream, FakeClock(T + 5)), log=lambda line: None)
        try:
            cls.server = make_server(handler, 0)  # port 0: any free port
        except OSError as error:
            raise unittest.SkipTest(f"cannot listen on 127.0.0.1: {error}")
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=5)

    def request(self, path: str, headers: dict | None = None, method: str = "GET"):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=10)
        self.addCleanup(connection.close)
        connection.request(method, path, headers=headers or {})
        response = connection.getresponse()
        return response, response.read()

    def test_answers_plain_json_to_a_client_that_does_not_ask_for_gzip(self):
        response, body = self.request("/v1/vehicles?feed=1734&routes=200")

        self.assertEqual(response.status, 200)
        self.assertIsNone(response.getheader("Content-Encoding"))
        self.assertEqual(response.getheader("Cache-Control"), "no-store")
        self.assertEqual(response.getheader("Content-Length"), str(len(body)))
        self.assertEqual(len(json.loads(body)["vehicles"]), 20)

    def test_answers_gzip_to_a_client_that_asks(self):
        _, plain = self.request("/v1/vehicles?feed=1734&routes=200")

        response, body = self.request("/v1/vehicles?feed=1734&routes=200", {"Accept-Encoding": "gzip, deflate, br"})

        self.assertEqual(response.status, 200)
        self.assertEqual(response.getheader("Content-Encoding"), "gzip")
        self.assertEqual(response.getheader("Vary"), "Accept-Encoding")
        self.assertEqual(response.getheader("Content-Length"), str(len(body)))
        self.assertLess(len(body), len(plain) / 2)
        self.assertEqual(gzip.decompress(body), plain)

    def test_small_answers_and_errors_are_not_compressed(self):
        for path, status in (("/v1/alerts?routes=286", 200), ("/v1/vehicles?feed=1&routes=200", 409), ("/v1/vehicles", 400), ("/", 404)):
            with self.subTest(path=path):
                response, body = self.request(path, {"Accept-Encoding": "gzip"})
                self.assertEqual(response.status, status)
                self.assertIsNone(response.getheader("Content-Encoding"))
                self.assertIsInstance(json.loads(body), dict)

    def test_other_methods_get_405(self):
        response, body = self.request("/v1/alerts?routes=286", method="POST")

        self.assertEqual((response.status, response.getheader("Allow")), (405, "GET"))
        self.assertEqual(list(json.loads(body)), ["error"])


if __name__ == "__main__":
    unittest.main()

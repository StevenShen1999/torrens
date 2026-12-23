import unittest

from tests import pb
from tests.fakes import FakeClock, FakeUpstream
from torrens_realtime.upstream import (
    REFRESH_SECONDS,
    RETRY_SECONDS,
    TRIP_UPDATES_URL,
    VERSION_TTL_SECONDS,
    VERSION_URL,
    FeedSource,
    UpstreamError,
    VersionSource,
)


def feed_at(timestamp: float, trip_id: str = "1001") -> bytes:
    return pb.feed(int(timestamp), [pb.trip(trip_id)])


class FeedSourceTests(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock()
        self.upstream = FakeUpstream()
        self.source = FeedSource(self.upstream, self.clock)

    def fetches(self) -> int:
        return self.upstream.count(TRIP_UPDATES_URL)

    def test_fetches_once_per_upstream_refresh(self):
        published = self.clock.now - 5
        self.upstream.feed = feed_at(published)

        first = self.source.get()
        self.assertEqual(self.source.outcome, "fetched")
        for _ in range(20):
            self.clock.advance(2.7)  # 54 s in all: still inside the window
            self.assertIs(self.source.get(), first)
            self.assertEqual(self.source.outcome, "cached")
        self.assertEqual(self.fetches(), 1)

        self.upstream.feed = feed_at(published + REFRESH_SECONDS)
        self.clock.advance(1)  # 55 s after the fetch, 60 s after the copy was published
        second = self.source.get()

        self.assertEqual(self.fetches(), 2)
        self.assertEqual(second.timestamp, int(published) + REFRESH_SECONDS)
        self.assertEqual(self.source.outcome, "fetched")

    def test_waits_before_asking_again_when_upstream_has_not_refreshed_yet(self):
        self.upstream.feed = feed_at(self.clock.now - 5)
        self.source.get()

        self.clock.advance(REFRESH_SECONDS)  # due, but upstream still serves the same copy
        self.source.get()
        self.clock.advance(RETRY_SECONDS - 1)
        self.source.get()
        self.assertEqual(self.fetches(), 2)

        self.clock.advance(1)
        self.source.get()
        self.assertEqual(self.fetches(), 3)

    def test_an_old_copy_is_not_fetched_on_every_request(self):
        self.upstream.feed = feed_at(self.clock.now - 3600)

        for _ in range(5):
            self.source.get()
            self.clock.advance(1)

        self.assertEqual(self.fetches(), 1)

    def test_a_timestamp_in_the_future_cannot_freeze_the_cache(self):
        self.upstream.feed = feed_at(self.clock.now + 37800)  # 10.5 hours ahead
        self.source.get()

        self.clock.advance(REFRESH_SECONDS - 1)
        self.source.get()
        self.assertEqual(self.fetches(), 1)
        self.clock.advance(1)
        self.source.get()
        self.assertEqual(self.fetches(), 2)

    def test_serves_the_earlier_copy_when_upstream_fails(self):
        self.upstream.feed = feed_at(self.clock.now)
        good = self.source.get()

        self.upstream.feed = OSError("connection reset")
        self.clock.advance(REFRESH_SECONDS)

        self.assertIs(self.source.get(), good)
        self.assertEqual(self.source.outcome, "stale")
        self.assertEqual(self.fetches(), 2)

    def test_waits_before_retrying_a_failed_fetch_then_recovers(self):
        self.upstream.feed = feed_at(self.clock.now)
        good = self.source.get()
        self.upstream.feed = OSError("timed out")
        self.clock.advance(REFRESH_SECONDS)
        self.source.get()

        self.clock.advance(RETRY_SECONDS - 1)
        self.assertIs(self.source.get(), good)
        self.assertEqual(self.fetches(), 2)

        self.upstream.feed = feed_at(self.clock.now)
        self.clock.advance(1)
        self.assertIsNot(self.source.get(), good)
        self.assertEqual(self.source.outcome, "fetched")
        self.assertEqual(self.fetches(), 3)

    def test_a_body_that_does_not_decode_counts_as_a_failure(self):
        self.upstream.feed = feed_at(self.clock.now)
        good = self.source.get()

        self.upstream.feed = feed_at(self.clock.now)[:-3]
        self.clock.advance(REFRESH_SECONDS)

        self.assertIs(self.source.get(), good)
        self.assertEqual(self.source.outcome, "stale")

    def test_raises_when_upstream_fails_and_nothing_is_held(self):
        self.upstream.feed = OSError("no route to host")

        with self.assertRaises(UpstreamError):
            self.source.get()
        self.assertEqual(self.source.outcome, "failed")

        self.clock.advance(RETRY_SECONDS - 1)
        with self.assertRaises(UpstreamError):
            self.source.get()
        self.assertEqual(self.fetches(), 1)  # no second attempt inside the retry gap

        self.upstream.feed = feed_at(self.clock.now)
        self.clock.advance(1)
        self.assertEqual(list(self.source.get().trips), ["1001"])
        self.assertEqual(self.fetches(), 2)

    def test_an_undecodable_first_body_raises(self):
        self.upstream.feed = b"\xff\xff\xff"

        with self.assertRaises(UpstreamError):
            self.source.get()

    def test_keeps_the_newer_copy_when_upstream_hands_back_an_older_one(self):
        self.upstream.feed = feed_at(self.clock.now, "new")
        self.source.get()

        self.upstream.feed = feed_at(self.clock.now - 120, "old")
        self.clock.advance(REFRESH_SECONDS)

        self.assertEqual(list(self.source.get().trips), ["new"])


class VersionSourceTests(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock()
        self.upstream = FakeUpstream(version=b"1734\n")
        self.source = VersionSource(self.upstream, self.clock)

    def test_reads_the_number_and_keeps_it_for_the_ttl(self):
        self.assertEqual(self.source.get(), 1734)

        self.upstream.version = b"1735\n"
        self.clock.advance(VERSION_TTL_SECONDS - 1)
        self.assertEqual(self.source.get(), 1734)
        self.assertEqual(self.upstream.count(VERSION_URL), 1)

        self.clock.advance(1)
        self.assertEqual(self.source.get(), 1735)
        self.assertEqual(self.upstream.count(VERSION_URL), 2)

    def test_accepts_surrounding_whitespace(self):
        self.upstream.version = b" 1734 \r\n"

        self.assertEqual(self.source.get(), 1734)

    def test_refuses_a_body_that_is_not_a_number(self):
        for body in (b"", b"v1734", b"<html>", b"17 34", b"1" * 10, "１７３４".encode(), b"\xff"):
            with self.subTest(body=body):
                source = VersionSource(FakeUpstream(version=body), self.clock)
                with self.assertRaises(UpstreamError):
                    source.get()

    def test_keeps_the_earlier_version_when_upstream_fails(self):
        self.source.get()

        self.upstream.version = OSError("timed out")
        self.clock.advance(VERSION_TTL_SECONDS)

        self.assertEqual(self.source.get(), 1734)
        self.assertEqual(self.source.outcome, "stale")


if __name__ == "__main__":
    unittest.main()

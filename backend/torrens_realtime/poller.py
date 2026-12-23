"""The poller: fetches the publisher's feeds and stores the latest copy of each.

It runs once a minute. Every run fetches trip updates. Every fifth run, and the
first run of a new copy of the function, also fetches the alerts and the static
feed version. Vehicle positions are not polled: the reader fetches them when
somebody is looking (stored.py).

What it stores is already decoded and shaped, so the reader does none of that.
"""

from . import shapes
from .gtfsrt import decode_alerts, decode_trip_updates
from .store import Record, Store, StoreError
from .stored import ALERTS_KEY, SLOW_POLL_SECONDS, POLL_SECONDS, VERSION_KEY, pack, pack_trips
from .upstream import SERVICE_ALERTS_URL, TRIP_UPDATES_URL, VERSION_URL, Clock, Fetch, parse_version

SLOW_EVERY = SLOW_POLL_SECONDS // POLL_SECONDS  # runs between two polls of the slow feeds


class Poller:
    def __init__(self, fetch: Fetch, clock: Clock, store: Store):
        self._fetch = fetch
        self._clock = clock
        self._store = store
        # The slow feeds this copy has not stored yet. A new copy stores them on
        # its first run, so a first deploy does not wait five minutes for them.
        self._owed = {"service_alerts", "version"}
        self._newest_trip_updates = 0  # the header timestamp of the last copy stored

    def run(self, minute: int | None = None) -> dict[str, str]:
        """Polls what is due in this minute (minutes since 1970; default: now).

        Returns what happened to each feed: "stored", "skipped", "older copy",
        "fetch failed", "bad feed" or "store failed". A failure leaves the copy
        already in the table in place, and never stops the other feeds.
        """
        if minute is None:
            minute = int(self._clock() // POLL_SECONDS)
        slow = minute % SLOW_EVERY == 0
        report = {"trip_updates": self._poll(TRIP_UPDATES_URL, self._trip_updates)}
        for name, url, pack_it in (
            ("service_alerts", SERVICE_ALERTS_URL, self._alerts),
            ("version", VERSION_URL, self._version),
        ):
            if slow or name in self._owed:
                report[name] = self._poll(url, pack_it)
                if report[name] == "stored":
                    self._owed.discard(name)
            else:
                report[name] = "skipped"
        return report

    def _poll(self, url: str, pack_it) -> str:
        fetched_at = self._clock()
        try:
            body = self._fetch(url)
        except OSError:
            return "fetch failed"
        try:
            bodies = pack_it(body)
        except ValueError:
            return "bad feed"
        if bodies is None:
            return "older copy"
        try:
            self._store.write({key: Record(packed, fetched_at) for key, packed in bodies.items()})
        except StoreError:
            return "store failed"
        return "stored"

    def _trip_updates(self, body: bytes) -> dict[str, bytes] | None:
        feed = decode_trip_updates(body)
        if feed.timestamp < self._newest_trip_updates:
            return None  # a CDN can hand back an older copy than the one stored
        self._newest_trip_updates = feed.timestamp
        return pack_trips(feed.timestamp, {trip_id: shapes.trip(update) for trip_id, update in feed.trips.items()})

    def _alerts(self, body: bytes) -> dict[str, bytes]:
        feed = decode_alerts(body)
        return {ALERTS_KEY: pack({"as_of": feed.timestamp, "alerts": shapes.alerts(feed)})}

    def _version(self, body: bytes) -> dict[str, bytes]:
        return {VERSION_KEY: str(parse_version(body)).encode("ascii")}

"""Reads the four upstream resources and keeps each in memory between requests.

Each source has its own copy, its own refresh time and its own fallback, so a
failure of one never touches the others. All sources take a `fetch(url) -> bytes` function and a `clock() -> float`
(Unix seconds), so tests never touch the network or wait for real time.
`fetch` must raise OSError when it cannot return the body.
"""

import http.client
import urllib.request
from typing import Callable

from .gtfsrt import (
    AlertFeed,
    Feed,
    VehicleFeed,
    decode_alerts,
    decode_trip_updates,
    decode_vehicle_positions,
)

TRIP_UPDATES_URL = "https://gtfs.adelaidemetro.com.au/v1/realtime/trip_updates"
VEHICLE_POSITIONS_URL = "https://gtfs.adelaidemetro.com.au/v1/realtime/vehicle_positions"
SERVICE_ALERTS_URL = "https://gtfs.adelaidemetro.com.au/v1/realtime/service_alerts"
VERSION_URL = "https://gtfs.adelaidemetro.com.au/v1/static/latest/version.txt"

# Upstream rebuilds trip_updates every 60 seconds. A copy is fresh until its own
# header timestamp is that old.
REFRESH_SECONDS = 60
# The shortest gap between two upstream requests for the same resource. It
# applies after a failure, and when upstream has not published its next copy yet.
RETRY_SECONDS = 10
# Upstream rebuilds vehicle_positions every 15 seconds: at most four fetches a minute.
VEHICLES_TTL_SECONDS = 15
# Alerts change rarely. Their header timestamp is not trusted (see the README),
# so they are refreshed on the clock alone.
ALERTS_TTL_SECONDS = 120
# How long the static feed version is trusted. Upstream releases about twice a week.
VERSION_TTL_SECONDS = 300

FETCH_TIMEOUT_SECONDS = 4
MAX_BODY_BYTES = 8 * 1024 * 1024

Fetch = Callable[[str], bytes]
Clock = Callable[[], float]


class UpstreamError(Exception):
    """Upstream could not be read and there is no earlier copy to serve."""


class _Source:
    """One upstream resource, parsed, with the time of the next allowed fetch."""

    url: str

    def __init__(self, fetch: Fetch, clock: Clock):
        self._fetch = fetch
        self._clock = clock
        self._value = None
        self._next_fetch = 0.0
        # What the last get() did: "fetched", "cached", "stale" or "failed".
        self.outcome = "failed"

    def get(self):
        """Returns the value, fetching it if the copy in memory is due for a refresh.

        When the fetch fails, returns the earlier copy if there is one and raises
        UpstreamError if not. Either way it waits RETRY_SECONDS before trying again.
        """
        now = self._clock()
        if now < self._next_fetch:
            if self._value is None:
                self.outcome = "failed"
                raise UpstreamError(f"{self.url} failed less than {RETRY_SECONDS} s ago")
            self.outcome = "cached"
            return self._value
        try:
            value = self._parse(self._fetch(self.url))
        except (OSError, ValueError) as error:
            self._next_fetch = now + RETRY_SECONDS
            if self._value is None:
                self.outcome = "failed"
                raise UpstreamError(f"{self.url}: {type(error).__name__}") from error
            self.outcome = "stale"
            return self._value
        self._value = self._newer(self._value, value)
        self._next_fetch = self._fresh_until(self._value, now)
        self.outcome = "fetched"
        return self._value

    def _parse(self, body: bytes):
        raise NotImplementedError

    def _fresh_until(self, value, now: float) -> float:
        raise NotImplementedError

    def _newer(self, old, new):
        return new


class FeedSource(_Source):
    """The decoded trip_updates feed, fetched at most once per upstream refresh."""

    url = TRIP_UPDATES_URL

    def _parse(self, body: bytes) -> Feed:
        return decode_trip_updates(body)

    def _fresh_until(self, feed: Feed, now: float) -> float:
        # Fresh until upstream's next copy is due. Never less than RETRY_SECONDS,
        # so a copy that is already old is not fetched again on every request.
        # Never more than REFRESH_SECONDS, so a header timestamp that is wrong
        # and in the future cannot freeze the cache.
        due = feed.timestamp + REFRESH_SECONDS
        return min(max(due, now + RETRY_SECONDS), now + REFRESH_SECONDS)

    def _newer(self, old: Feed | None, new: Feed) -> Feed:
        return _later(old, new)


class VehicleSource(_Source):
    """The decoded vehicle_positions feed, fetched at most once every 15 seconds."""

    url = VEHICLE_POSITIONS_URL

    def _parse(self, body: bytes) -> VehicleFeed:
        return decode_vehicle_positions(body)

    def _fresh_until(self, feed: VehicleFeed, now: float) -> float:
        return now + VEHICLES_TTL_SECONDS

    def _newer(self, old: VehicleFeed | None, new: VehicleFeed) -> VehicleFeed:
        return _later(old, new)


class AlertSource(_Source):
    """The decoded service_alerts feed, fetched at most once every two minutes."""

    url = SERVICE_ALERTS_URL

    def _parse(self, body: bytes) -> AlertFeed:
        return decode_alerts(body)

    def _fresh_until(self, feed: AlertFeed, now: float) -> float:
        return now + ALERTS_TTL_SECONDS


def _later(old, new):
    # A CDN can hand back an older copy than the one already held.
    return old if old is not None and old.timestamp > new.timestamp else new


class VersionSource(_Source):
    """Upstream's current static feed version, from version.txt."""

    url = VERSION_URL

    def _parse(self, body: bytes) -> int:
        return parse_version(body)

    def _fresh_until(self, version: int, now: float) -> float:
        return now + VERSION_TTL_SECONDS


def parse_version(body: bytes) -> int:
    """The number in version.txt. Raises ValueError if it is not one."""
    text = body.decode("ascii").strip()
    if not (text.isdigit() and len(text) <= 9):
        raise ValueError("version.txt is not a number")
    return int(text)


def http_fetch(url: str, limit: int = MAX_BODY_BYTES, timeout: float = FETCH_TIMEOUT_SECONDS) -> bytes:
    """Fetches a URL over HTTPS. Raises OSError on any failure, including a body
    larger than `limit`."""
    request = urllib.request.Request(url, headers={"User-Agent": "torrens-realtime/1"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body = response.read(limit + 1)
    except http.client.HTTPException as error:
        raise OSError(f"{type(error).__name__} from {url}") from error
    if len(body) > limit:
        raise OSError(f"{url} returned more than {limit} bytes")
    return body

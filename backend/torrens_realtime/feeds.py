"""Where the reader gets the feeds from: one interface, two implementations.

    OnDemandFeeds  fetches the publisher's feeds itself, when a request needs them
                   (this module).
    StoredFeeds    reads what the poller wrote to the table (stored.py).

Both hand back the same shaped items (shapes.py), so the answers are the same.
"""

from typing import NamedTuple, Protocol

from . import shapes
from .upstream import AlertSource, Clock, Fetch, FeedSource, UpstreamError, VehicleSource, VersionSource


class Unavailable(Exception):
    """A feed cannot be answered: it could not be read and no earlier copy is held."""


class Predictions(NamedTuple):
    as_of: int
    trips: dict[str, list[dict]]  # only the trips that were asked for and are in the feed


class Vehicles(NamedTuple):
    as_of: int
    vehicles: list[dict]  # every vehicle with a position, in feed order


class Alerts(NamedTuple):
    as_of: int
    alerts: list[dict]  # every alert, in feed order


class Feeds(Protocol):
    # What the last call did, for the log line: "fetched", "cached", "stale" or
    # "failed", and for StoredFeeds also "stored".
    outcome: str

    def version(self) -> int:
        """Upstream's current static feed version. Raises Unavailable."""

    def predictions(self, trip_ids: list[str]) -> Predictions:
        """Raises Unavailable."""

    def vehicles(self) -> Vehicles:
        """Raises Unavailable."""

    def alerts(self) -> Alerts:
        """Raises Unavailable."""


class OnDemandFeeds:
    """Fetches each feed from upstream when asked and keeps it in memory until
    it is due for a refresh (upstream.py)."""

    def __init__(self, fetch: Fetch, clock: Clock):
        self._version = VersionSource(fetch, clock)
        self._trip_updates = FeedSource(fetch, clock)
        self._vehicles = VehicleSource(fetch, clock)
        self._alerts = AlertSource(fetch, clock)
        # Shaping is the costly part, above all turning alert HTML into text:
        # do it once for each copy of a feed.
        self._shaped_vehicles: tuple[object, list[dict]] = (None, [])
        self._shaped_alerts: tuple[object, list[dict]] = (None, [])
        self.outcome = "failed"

    def version(self) -> int:
        return self._get(self._version)

    def predictions(self, trip_ids: list[str]) -> Predictions:
        feed = self._get(self._trip_updates)
        trips = {trip_id: shapes.trip(feed.trips[trip_id]) for trip_id in trip_ids if trip_id in feed.trips}
        return Predictions(feed.timestamp, trips)

    def vehicles(self) -> Vehicles:
        feed = self._get(self._vehicles)
        if self._shaped_vehicles[0] is not feed:
            self._shaped_vehicles = (feed, shapes.vehicles(feed))
        return Vehicles(feed.timestamp, self._shaped_vehicles[1])

    def alerts(self) -> Alerts:
        feed = self._get(self._alerts)
        if self._shaped_alerts[0] is not feed:
            self._shaped_alerts = (feed, shapes.alerts(feed))
        return Alerts(feed.timestamp, self._shaped_alerts[1])

    def _get(self, source):
        try:
            return source.get()
        except UpstreamError as error:
            raise Unavailable(str(error)) from error
        finally:
            self.outcome = source.outcome

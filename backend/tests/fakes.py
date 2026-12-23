"""Stand-ins for the network and the clock."""

from torrens_realtime.api import Api
from torrens_realtime.upstream import (
    SERVICE_ALERTS_URL,
    TRIP_UPDATES_URL,
    VEHICLE_POSITIONS_URL,
    VERSION_URL,
    AlertSource,
    FeedSource,
    VehicleSource,
    VersionSource,
)


class FakeUpstream:
    """A fetch function that serves what the test put there and counts calls."""

    def __init__(
        self,
        version: bytes | Exception | None = None,
        feed: bytes | Exception | None = None,
        vehicles: bytes | Exception | None = None,
        alerts: bytes | Exception | None = None,
    ):
        self.bodies = {
            VERSION_URL: version,
            TRIP_UPDATES_URL: feed,
            VEHICLE_POSITIONS_URL: vehicles,
            SERVICE_ALERTS_URL: alerts,
        }
        self.calls: list[str] = []

    def __call__(self, url: str) -> bytes:
        self.calls.append(url)
        body = self.bodies[url]
        if isinstance(body, Exception):
            raise body
        return body

    @property
    def version(self):
        return self.bodies[VERSION_URL]

    @version.setter
    def version(self, body):
        self.bodies[VERSION_URL] = body

    @property
    def feed(self):
        return self.bodies[TRIP_UPDATES_URL]

    @feed.setter
    def feed(self, body):
        self.bodies[TRIP_UPDATES_URL] = body

    @property
    def vehicles(self):
        return self.bodies[VEHICLE_POSITIONS_URL]

    @vehicles.setter
    def vehicles(self, body):
        self.bodies[VEHICLE_POSITIONS_URL] = body

    @property
    def alerts(self):
        return self.bodies[SERVICE_ALERTS_URL]

    @alerts.setter
    def alerts(self, body):
        self.bodies[SERVICE_ALERTS_URL] = body

    def count(self, url: str) -> int:
        return self.calls.count(url)


class FakeClock:
    def __init__(self, now: float = 1_800_000_000.0):
        self.now = now

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


def make_api(upstream: FakeUpstream, clock: FakeClock) -> Api:
    return Api(*(source(upstream, clock) for source in (VersionSource, FeedSource, VehicleSource, AlertSource)))

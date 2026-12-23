"""Stand-ins for the network and the clock."""

from torrens_realtime.api import Api
from torrens_realtime.feeds import OnDemandFeeds
from torrens_realtime.poller import Poller
from torrens_realtime.store import Record, StoreError
from torrens_realtime.stored import StoredFeeds
from torrens_realtime.upstream import SERVICE_ALERTS_URL, TRIP_UPDATES_URL, VEHICLE_POSITIONS_URL, VERSION_URL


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
        body = self.bodies.get(url, OSError("HTTP Error 404: Not Found"))
        if body is None or isinstance(body, Exception):
            raise body or OSError("nothing is set for this address")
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
    """An Api that fetches on demand from the fake upstream."""
    return Api(OnDemandFeeds(upstream, clock))


class MemoryStore:
    """The Store interface in memory. It counts what is asked of it and can be
    told to fail."""

    def __init__(self):
        self.records: dict[str, Record] = {}
        self.leases: dict[str, float] = {}
        self.reads: list[list[str]] = []  # the keys of each read
        self.writes: list[list[str]] = []  # the keys of each write
        self.lease_attempts: list[float] = []
        self.fail_reads = False
        self.fail_writes = False
        self.fail_leases = False

    def read(self, keys: list[str]) -> dict[str, Record]:
        self.reads.append(list(keys))
        if self.fail_reads:
            raise StoreError("the table cannot be read")
        return {key: self.records[key] for key in keys if key in self.records}

    def write(self, records: dict[str, Record]) -> None:
        self.writes.append(list(records))
        if self.fail_writes:
            raise StoreError("the table cannot be written")
        self.records.update(records)

    def take_lease(self, key: str, now: float, until: float) -> bool:
        self.lease_attempts.append(now)
        if self.fail_leases:
            raise StoreError("the lease cannot be written")
        if self.leases.get(key, 0) > now:
            return False
        self.leases[key] = until
        return True

    def keys_read(self) -> list[str]:
        return [key for keys in self.reads for key in keys]


def stored_api(store: MemoryStore, upstream: FakeUpstream, clock: FakeClock) -> Api:
    """An Api for one reader copy that answers from the store."""
    return Api(StoredFeeds(store, upstream, clock))


def poll_once(store: MemoryStore, upstream: FakeUpstream, clock: FakeClock) -> dict[str, str]:
    """The first run of a new poller copy: it stores every feed it can fetch."""
    return Poller(upstream, clock, store).run()


class MemoryHistory:
    """The HistoryStore interface in memory. It counts what is asked of it and
    can be told to fail."""

    def __init__(self):
        self.records: dict[tuple[str, int], object] = {}
        self.adds: list[tuple[str, int]] = []
        self.gets: list[tuple[str, int]] = []
        self.replaces: list[tuple[str, int]] = []
        self.queries: list[tuple[str, int]] = []
        self.fail = False

    def add(self, record) -> bool:
        self.adds.append((record.trip_id, record.day))
        self._check()
        if (record.trip_id, record.day) in self.records:
            return False
        self.records[(record.trip_id, record.day)] = record
        return True

    def get(self, trip_id: str, day: int):
        self.gets.append((trip_id, day))
        self._check()
        return self.records.get((trip_id, day))

    def replace(self, record) -> None:
        self.replaces.append((record.trip_id, record.day))
        self._check()
        self.records[(record.trip_id, record.day)] = record

    def since(self, trip_id: str, first_day: int) -> list:
        self.queries.append((trip_id, first_day))
        self._check()
        found = [record for (trip, day), record in self.records.items() if trip == trip_id and day >= first_day]
        return sorted(found, key=lambda record: -record.day)

    def _check(self) -> None:
        if self.fail:
            raise StoreError("the history table is not answering")

    def delays(self, trip_id: str, day: int) -> dict[int, int]:
        """seq -> delay of one stored record."""
        return {seq: delay for seq, (_, delay) in self.records[(trip_id, day)].stops.items()}

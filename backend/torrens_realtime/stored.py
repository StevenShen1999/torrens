"""The feeds as the poller stored them, and how the reader gets them back.

The table holds the latest copy of each feed, already decoded and shaped:

    version                  upstream's static feed version, as digits
    service_alerts           every alert, as served
    vehicle_positions        every vehicle with a position, as served
    vehicle_positions.lease  who may fetch positions from upstream right now
    trip_updates.32.00 ...   predictions, split into 32 shards by trip id
    trip_updates.32.31
    history.state            the delays held for trips still running

Each body but the last is gzip-compressed JSON. A request for a few trips reads only the
shards those trips fall in.
"""

import gzip
import json
import zlib

from . import shapes
from .feeds import Alerts, Predictions, Unavailable, Vehicles
from .gtfsrt import decode_vehicle_positions
from .store import Record, Store, StoreError
from .upstream import (
    ALERTS_TTL_SECONDS,
    REFRESH_SECONDS,
    RETRY_SECONDS,
    VEHICLE_POSITIONS_URL,
    VEHICLES_TTL_SECONDS,
    VERSION_TTL_SECONDS,
    Clock,
    Fetch,
)

VERSION_KEY = "version"
ALERTS_KEY = "service_alerts"
VEHICLES_KEY = "vehicle_positions"
VEHICLES_LEASE_KEY = "vehicle_positions.lease"
HISTORY_STATE_KEY = "history.state"  # what the recorder carries between polls (recorder.py)

# The shard count is part of the key, so a reader and a poller that disagree
# about it never read each other's shards as if they were their own.
SHARDS = 32
SHARD_KEYS = [f"trip_updates.{SHARDS}.{number:02d}" for number in range(SHARDS)]

# How often the poller replaces each feed.
POLL_SECONDS = 60
SLOW_POLL_SECONDS = 300  # alerts and the version: every fifth run
# How long after a copy is due the next one is given to arrive.
GRACE_SECONDS = 10
# How long one reader copy may take to fetch positions and write them back.
# Nobody else fetches meanwhile; after a failed fetch this is the gap before
# the next attempt.
LEASE_SECONDS = RETRY_SECONDS
# How soon a copy looks again when another copy holds the lease.
LEASE_WAIT_SECONDS = 2


def shard_key(trip_id: str) -> str:
    return SHARD_KEYS[zlib.crc32(trip_id.encode("utf-8")) % SHARDS]


def pack(value) -> bytes:
    return gzip.compress(json.dumps(value, separators=(",", ":")).encode("utf-8"), compresslevel=6, mtime=0)


def unpack(body: bytes):
    """Raises ValueError if the body is not what pack() wrote."""
    try:
        return json.loads(gzip.decompress(body))
    except (OSError, EOFError, zlib.error) as error:
        raise ValueError(f"a stored body does not unpack: {type(error).__name__}") from error


def pack_trips(as_of: int, trips: dict[str, list[dict]]) -> dict[str, bytes]:
    """One body for every shard, including the empty ones.

    A trip is stored as a flat list, four numbers a stop: seq, stop, arrival,
    departure. Times are seconds after `as_of`, which keeps them short.
    """
    shards: dict[str, dict[str, list]] = {key: {} for key in SHARD_KEYS}
    for trip_id, stops in trips.items():
        flat: list = []
        for stop in stops:
            flat += [stop["seq"], stop["stop"], _relative(stop["arrival"], as_of), _relative(stop["departure"], as_of)]
        shards[shard_key(trip_id)][trip_id] = flat
    return {key: pack({"as_of": as_of, "trips": held}) for key, held in shards.items()}


def unpack_trip(as_of: int, flat: list) -> list[dict]:
    """The stops of one trip, as served."""
    return [
        {
            "seq": flat[at],
            "stop": flat[at + 1],
            "arrival": _absolute(flat[at + 2], as_of),
            "departure": _absolute(flat[at + 3], as_of),
        }
        for at in range(0, len(flat), 4)
    ]


def _relative(time: int | None, as_of: int) -> int | None:
    return None if time is None else time - as_of


def _absolute(offset: int | None, as_of: int) -> int | None:
    return None if offset is None else as_of + offset


def keep_until(now: float, fetched_at: float, window: float, period: float) -> float:
    """Until when a reader copy keeps a stored copy in memory.

    Never longer than the feed's window. Shorter when the poller is about to
    replace the stored copy, so the reader picks the new one up soon after it
    lands instead of a whole window later.
    """
    due = fetched_at + period + GRACE_SECONDS
    return min(now + window, due) if due > now else now + window


class _Held:
    """What one reader copy has in memory for one key."""

    def __init__(self, value, until: float, stale: bool = False):
        self.value = value
        self.until = until
        self.stale = stale  # kept past its time because nothing newer could be had


class StoredFeeds:
    """Answers from the table. Only vehicle positions are ever fetched from
    upstream, by one reader copy at a time, and written back for the others."""

    def __init__(self, store: Store, fetch: Fetch, clock: Clock):
        self._store = store
        self._fetch = fetch
        self._clock = clock
        self._held: dict[str, _Held] = {}
        self._no_read_before = 0.0  # after the table failed: when to try it again
        self.outcome = "failed"

    def version(self) -> int:
        return self._get([VERSION_KEY], _version, VERSION_TTL_SECONDS, SLOW_POLL_SECONDS)[VERSION_KEY]

    def alerts(self) -> Alerts:
        return self._get([ALERTS_KEY], _alerts, ALERTS_TTL_SECONDS, SLOW_POLL_SECONDS)[ALERTS_KEY]

    def predictions(self, trip_ids: list[str]) -> Predictions:
        keys = list(dict.fromkeys(shard_key(trip_id) for trip_id in trip_ids))
        shards = self._get(keys, _shard, REFRESH_SECONDS, POLL_SECONDS)
        trips = {}
        for trip_id in trip_ids:
            as_of, held = shards[shard_key(trip_id)]
            if trip_id in held:
                trips[trip_id] = unpack_trip(as_of, held[trip_id])
        # A poll writes the shards one after another. If a request catches two
        # polls, the answer carries the older timestamp.
        return Predictions(min(as_of for as_of, _ in shards.values()), trips)

    def vehicles(self) -> Vehicles:
        now = self._clock()
        held = self._held.get(VEHICLES_KEY)
        if held is not None and now < held.until:
            self.outcome = "stale" if held.stale else "cached"
            return held.value
        record = self._read_vehicles(now)
        if record is not None and now - record.fetched_at < VEHICLES_TTL_SECONDS:
            value = _parsed(_vehicles, record)
            if value is not None:
                self.outcome = "stored"
                return self._hold(VEHICLES_KEY, value, record.fetched_at + VEHICLES_TTL_SECONDS)
        # The stored copy is missing or due. One copy fetches; the lease says which.
        if self._take_lease(now):
            fetched = self._fetch_vehicles(now, record)
            if fetched is not None:
                self.outcome = "fetched"
                return self._hold(VEHICLES_KEY, fetched, now + VEHICLES_TTL_SECONDS)
            wait = LEASE_SECONDS  # our own fetch failed: nobody tries again until the lease runs out
        else:
            wait = LEASE_WAIT_SECONDS  # another copy is fetching: look again shortly
        stale = _parsed(_vehicles, record) if record is not None else None
        if stale is None and held is not None:
            stale = held.value
        if stale is None:
            self.outcome = "failed"
            raise Unavailable("no vehicle positions are stored and upstream could not be fetched")
        self.outcome = "stale"
        return self._hold(VEHICLES_KEY, stale, now + wait, stale=True)

    def _get(self, keys: list[str], parse, window: float, period: float) -> dict:
        """The parsed value under each key, from memory where it is still fresh
        and from the table where it is not."""
        now = self._clock()
        due = [key for key in keys if key not in self._held or now >= self._held[key].until]
        if not due:
            self.outcome = "stale" if any(self._held[key].stale for key in keys) else "cached"
        elif now < self._no_read_before:
            self._serve_stale(due, now)
        else:
            try:
                records = self._store.read(due)
            except StoreError:
                self._no_read_before = now + RETRY_SECONDS
                self._serve_stale(due, now)
            else:
                self.outcome = "stored"
                for key in due:
                    value = _parsed(parse, records[key]) if key in records else None
                    if value is not None:
                        self._hold(key, value, keep_until(now, records[key].fetched_at, window, period))
                    elif key in self._held:
                        self._keep(key, now + RETRY_SECONDS)
                        self.outcome = "stale"
                    else:
                        self.outcome = "failed"
                        raise Unavailable(f"nothing is stored under {key} yet")
        return {key: self._held[key].value for key in keys}

    def _serve_stale(self, keys: list[str], now: float) -> None:
        """The table cannot be read: go on with what is in memory, if every key is there."""
        if not all(key in self._held for key in keys):
            self.outcome = "failed"
            raise Unavailable("the table cannot be read and nothing is held in memory")
        for key in keys:
            self._keep(key, self._no_read_before)
        self.outcome = "stale"

    def _hold(self, key: str, value, until: float, stale: bool = False):
        self._held[key] = _Held(value, until, stale)
        return value

    def _keep(self, key: str, until: float) -> None:
        """Goes on with the copy in memory, past its time, until `until`."""
        self._held[key].until = until
        self._held[key].stale = True

    def _read_vehicles(self, now: float) -> Record | None:
        if now < self._no_read_before:
            return None
        try:
            return self._store.read([VEHICLES_KEY]).get(VEHICLES_KEY)
        except StoreError:
            self._no_read_before = now + RETRY_SECONDS
            return None

    def _take_lease(self, now: float) -> bool:
        if now < self._no_read_before:
            return False  # the table is failing: do not fetch upstream on every request
        try:
            return self._store.take_lease(VEHICLES_LEASE_KEY, now, now + LEASE_SECONDS)
        except StoreError:
            self._no_read_before = now + RETRY_SECONDS
            return False

    def _fetch_vehicles(self, now: float, stored: Record | None) -> Vehicles | None:
        """Fetches positions from upstream and writes them back. None if the fetch failed."""
        try:
            feed = decode_vehicle_positions(self._fetch(VEHICLE_POSITIONS_URL))
        except (OSError, ValueError):
            return None
        value = Vehicles(feed.timestamp, shapes.vehicles(feed))
        earlier = _parsed(_vehicles, stored) if stored is not None else None
        if earlier is not None and earlier.as_of > value.as_of:
            value = earlier  # a CDN can hand back an older copy than the one stored
        try:
            body = pack({"as_of": value.as_of, "vehicles": value.vehicles})
            self._store.write({VEHICLES_KEY: Record(body, now)})
        except StoreError:
            pass  # this copy still has what it fetched; the others will fetch for themselves
        return value


def _parsed(parse, record: Record):
    """The value in a record, or None if the body is not what was expected."""
    try:
        return parse(record.body)
    except (ValueError, KeyError, TypeError, IndexError):
        return None


def _version(body: bytes) -> int:
    return int(body.decode("ascii"))


def _alerts(body: bytes) -> Alerts:
    value = unpack(body)
    return Alerts(int(value["as_of"]), list(value["alerts"]))


def _vehicles(body: bytes) -> Vehicles:
    value = unpack(body)
    return Vehicles(int(value["as_of"]), list(value["vehicles"]))


def _shard(body: bytes) -> tuple[int, dict[str, list]]:
    value = unpack(body)
    return int(value["as_of"]), dict(value["trips"])

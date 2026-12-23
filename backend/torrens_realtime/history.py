"""What is recorded about a trip on one service day, and the table it is kept in.

One item per trip per service day:

    trip (S, partition key)   the trip id
    day (N, sort key)         the service day, yyyymmdd
    feed (N)                  the static feed version the trip id belongs to
    route (S)                 the GTFS route_id
    stops (B)                 the delays, packed (see pack_stops)
    expires (N)               when DynamoDB may delete the item: 366 days after the service day

"One trip, the last N days" is one query on that key, newest day first.

A delay is the last predicted arrival the feed gave for a stop before the stop
left the trip's list, minus the timetabled arrival, in seconds. The feed never
confirms an arrival, so this is a last prediction, not a measured arrival.
"""

from typing import Callable, NamedTuple, Protocol

from .adelaide import add_days, service_day_at, service_day_zero
from .feeds import Unavailable
from .store import StoreError, _error_code, dynamo_client

KEEP_DAYS = 366
MAX_DAYS_SERVED = 28  # longer ranges are kept, not served yet
# How long a reader copy keeps a trip's summary in memory. A trip gains at most
# one record a day, so an hour costs nothing in freshness.
SUMMARY_TTL_SECONDS = 3600
SUMMARIES_HELD = 2000  # summaries a reader copy keeps in memory at most; one is a few kilobytes
RETRY_SECONDS = 10
MAX_DELAY_SECONDS = 3 * 3600  # a delay beyond this either way is not believed


class DayRecord(NamedTuple):
    trip_id: str
    day: int  # yyyymmdd
    feed: int
    route: str
    stops: dict[int, tuple[int, int]]  # the bundle's 0-based seq -> (stop id, delay in seconds)


def expires_at(day: int) -> int:
    """Unix seconds after which an item for this service day may be deleted."""
    return service_day_zero(day) + KEEP_DAYS * 86400


def merged(earlier: DayRecord, later: DayRecord) -> DayRecord:
    """What to keep when a trip that was already recorded is recorded again.

    Within one feed version the two are joined, and a stop recorded twice keeps
    the later delay. A different feed version numbers stops its own way, so the
    later record replaces the earlier one.
    """
    if earlier.feed != later.feed:
        return later
    return later._replace(stops={**earlier.stops, **later.stops})


def pack_stops(stops: dict[int, tuple[int, int]]) -> bytes:
    """Three small numbers a stop, in seq order: how far seq moved on from the
    stop before, the stop id, and the delay. About six bytes a stop."""
    out = bytearray()
    before = -1
    for seq in sorted(stops):
        stop_id, delay = stops[seq]
        _put(out, seq - before - 1)
        _put(out, stop_id)
        _put(out, (delay << 1) ^ (delay >> 63))  # zigzag: small either side of zero
        before = seq
    return bytes(out)


def unpack_stops(packed: bytes) -> dict[int, tuple[int, int]]:
    """Raises ValueError if the bytes are not what pack_stops wrote."""
    stops: dict[int, tuple[int, int]] = {}
    at = 0
    seq = -1
    while at < len(packed):
        gap, at = _get(packed, at)
        stop_id, at = _get(packed, at)
        zigzag, at = _get(packed, at)
        seq += gap + 1
        stops[seq] = (stop_id, (zigzag >> 1) ^ -(zigzag & 1))
    return stops


def _put(out: bytearray, number: int) -> None:
    if number < 0:
        raise ValueError("only whole numbers from zero up can be packed")
    while number >= 0x80:
        out.append((number & 0x7F) | 0x80)
        number >>= 7
    out.append(number)


def _get(packed: bytes, at: int) -> tuple[int, int]:
    number = shift = 0
    while True:
        if at >= len(packed) or shift > 63:
            raise ValueError("packed stops are cut short or malformed")
        byte = packed[at]
        at += 1
        number |= (byte & 0x7F) << shift
        if byte < 0x80:
            return number, at
        shift += 7


class HistoryStore(Protocol):
    def add(self, record: DayRecord) -> bool:
        """Stores a record for a trip and day that has none yet. False, and
        nothing stored, if one is already there. Raises StoreError."""

    def get(self, trip_id: str, day: int) -> DayRecord | None:
        """Raises StoreError."""

    def replace(self, record: DayRecord) -> None:
        """Stores a record whatever is there. Raises StoreError."""

    def since(self, trip_id: str, first_day: int) -> list[DayRecord]:
        """A trip's records from `first_day` on, newest day first. Raises StoreError."""


class DynamoHistory:
    """The history table on DynamoDB."""

    def __init__(self, table: str, client=None):
        self._table = table
        self._client = client

    def _client_for(self):
        if self._client is None:
            self._client = dynamo_client()
        return self._client

    def add(self, record: DayRecord) -> bool:
        try:
            self._client_for().put_item(
                TableName=self._table, Item=_item(record), ConditionExpression="attribute_not_exists(trip)"
            )
        except Exception as error:
            if _error_code(error) == "ConditionalCheckFailedException":
                return False
            raise StoreError(f"writing the history table: {type(error).__name__}") from error
        return True

    def get(self, trip_id: str, day: int) -> DayRecord | None:
        try:
            reply = self._client_for().get_item(TableName=self._table, Key=_key(trip_id, day), ConsistentRead=True)
            return _record(reply["Item"]) if "Item" in reply else None
        except Exception as error:
            raise StoreError(f"reading the history table: {type(error).__name__}") from error

    def replace(self, record: DayRecord) -> None:
        try:
            self._client_for().put_item(TableName=self._table, Item=_item(record))
        except Exception as error:
            raise StoreError(f"writing the history table: {type(error).__name__}") from error

    def since(self, trip_id: str, first_day: int) -> list[DayRecord]:
        request = {
            "TableName": self._table,
            "KeyConditionExpression": "trip = :trip AND #day >= :first",
            "ExpressionAttributeNames": {"#day": "day"},
            "ExpressionAttributeValues": {":trip": {"S": trip_id}, ":first": {"N": str(first_day)}},
            "ScanIndexForward": False,  # newest day first
            "ConsistentRead": False,
        }
        records: list[DayRecord] = []
        try:
            while True:
                reply = self._client_for().query(**request)
                records += [_record(item) for item in reply.get("Items", [])]
                if "LastEvaluatedKey" not in reply:
                    return records
                request["ExclusiveStartKey"] = reply["LastEvaluatedKey"]
        except Exception as error:
            raise StoreError(f"reading the history table: {type(error).__name__}") from error


def _key(trip_id: str, day: int) -> dict:
    return {"trip": {"S": trip_id}, "day": {"N": str(day)}}


def _item(record: DayRecord) -> dict:
    return {
        **_key(record.trip_id, record.day),
        "feed": {"N": str(record.feed)},
        "route": {"S": record.route},
        "stops": {"B": pack_stops(record.stops)},
        "expires": {"N": str(expires_at(record.day))},
    }


def _record(item: dict) -> DayRecord:
    return DayRecord(
        item["trip"]["S"],
        int(item["day"]["N"]),
        int(item["feed"]["N"]),
        item["route"]["S"],
        unpack_stops(bytes(item["stops"]["B"])),
    )


class HistoryReader:
    """Answers the two history routes from the table.

    A summary is kept in memory per reader copy for up to an hour: a trip gains
    at most one record a day, so that costs nothing in freshness. The detail of
    one trip is read each time it is asked for.
    """

    def __init__(self, history: HistoryStore, clock: Callable[[], float]):
        self._history = history
        self._clock = clock
        # (trip id, days) -> (until, the records' summary or None if the trip has none)
        self._held: dict[tuple[str, int], tuple[float, object]] = {}
        self._no_read_before = 0.0

    def summaries(self, trip_ids: list[str], days: int, summarise: Callable[[list[DayRecord]], object]) -> dict[str, object]:
        """`summarise(records)` for each trip that has records in the last
        `days` service days, today included. A trip with none is absent.
        Raises Unavailable."""
        now = self._clock()
        found = {}
        for trip_id in trip_ids:
            held = self._held.get((trip_id, days))
            if held is None or now >= held[0]:
                try:
                    records = self._read(trip_id, days, now)
                except Unavailable:
                    if held is None:
                        raise
                    # Go on with what is in memory.
                else:
                    if len(self._held) >= SUMMARIES_HELD:
                        self._held.clear()
                    held = self._held[(trip_id, days)] = (now + SUMMARY_TTL_SECONDS, summarise(records) if records else None)
            if held[1] is not None:
                found[trip_id] = held[1]
        return found

    def detail(self, trip_id: str, days: int) -> list[DayRecord]:
        """One trip's records for the last `days` service days, newest first.
        Raises Unavailable."""
        return self._read(trip_id, days, self._clock())

    def _read(self, trip_id: str, days: int, now: float) -> list[DayRecord]:
        if now < self._no_read_before:
            raise Unavailable("the history table cannot be read")
        try:
            return self._history.since(trip_id, add_days(service_day_at(now), 1 - days))
        except (StoreError, ValueError, KeyError, TypeError) as error:
            self._no_read_before = now + RETRY_SECONDS
            raise Unavailable("the history table cannot be read") from error

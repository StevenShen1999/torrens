"""The shape of the items in an answer: one stop of a trip, one vehicle, one alert.

Both ways of getting the feeds use these: the on-demand reader shapes what it
fetches, and the poller shapes what it stores. So an answer is the same
whichever way the feed came.
"""

import math
import re
import statistics
import struct

from .gtfsrt import Alert, AlertFeed, StopTime, TripUpdate, Vehicle, VehicleFeed
from .plaintext import to_plain_text

MAX_DESCRIPTION_CHARS = 4000
LATE_SECONDS = 180  # a stop this late or later counts as a late day in a history summary

_STOP_ID = re.compile(r"[0-9]{1,18}")

# GTFS-Realtime's own names, in lower case. A number missing here is served as
# null: one the format gained later, or UNKNOWN_CAUSE (1) and UNKNOWN_EFFECT (8),
# which say nothing and are all the publisher sends.
_VEHICLE_STATUS = {0: "incoming", 1: "stopped", 2: "in_transit"}
_CAUSE = {
    2: "other_cause", 3: "technical_problem", 4: "strike", 5: "demonstration",
    6: "accident", 7: "holiday", 8: "weather", 9: "maintenance", 10: "construction",
    11: "police_activity", 12: "medical_emergency",
}  # fmt: skip
_EFFECT = {
    1: "no_service", 2: "reduced_service", 3: "significant_delays", 4: "detour",
    5: "additional_service", 6: "modified_service", 7: "other_effect",
    9: "stop_moved", 10: "no_effect", 11: "accessibility_issue",
}  # fmt: skip


def stop(stop_time: StopTime) -> dict:
    return {
        "seq": stop_time.seq,
        "stop": _stop_number(stop_time.stop_id),
        "arrival": stop_time.arrival,
        "departure": stop_time.departure,
    }


def trip(update: TripUpdate) -> list[dict]:
    return [stop(stop_time) for stop_time in update.stops]


def vehicle(one: Vehicle) -> dict:
    return {
        "trip": one.trip_id,
        "route": one.route_id,
        "lat": _shortest(one.lat),
        "lon": _shortest(one.lon),
        "bearing": _shortest(one.bearing),
        "speed": _shortest(one.speed),
        "seq": one.seq,
        "stop": _stop_number(one.stop_id),
        "status": _VEHICLE_STATUS.get(one.status),
        "at": one.timestamp,
        "label": one.label or one.vehicle_id or None,
    }


def vehicles(feed: VehicleFeed) -> list[dict]:
    """Every vehicle that has a position, in feed order."""
    return [vehicle(one) for one in feed.vehicles if one.lat is not None and one.lon is not None]


def alert(one: Alert) -> dict:
    return {
        "id": one.id,
        "header": to_plain_text(one.header),
        "description": to_plain_text(one.description, MAX_DESCRIPTION_CHARS),
        "url": one.url,
        "cause": _CAUSE.get(one.cause),
        "effect": _EFFECT.get(one.effect),
        "periods": [{"start": start, "end": end} for start, end in _join_split(one.periods)],
        "routes": list(one.routes),
        "stops": [int(stop_id) for stop_id in one.stops if _STOP_ID.fullmatch(stop_id)],
        "trips": list(one.trips),
        "network": not (one.routes or one.stops or one.trips),
    }


def alerts(feed: AlertFeed) -> list[dict]:
    return [alert(one) for one in feed.alerts]


def history_summary(records: list) -> dict:
    """How late a trip usually runs at each stop, from its records
    (history.DayRecord) for the days asked about.

    A stop is a list of six numbers, to keep the answer small:

        [seq, stop, n, mean, median, late]

        seq     the bundle's 0-based stop sequence
        stop    the stop id
        n       the days this stop has a recorded delay
        mean    the mean delay, in whole seconds; negative is early
        median  the median delay, in whole seconds
        late    the days it was 180 s or more late

    Stops come in seq order. If a new static version changed which stop a
    trip calls at in some position, both stops are listed for that position.
    """
    delays: dict[tuple[int, int], list[int]] = {}
    for record in records:
        for seq, (stop_id, delay) in record.stops.items():
            delays.setdefault((seq, stop_id), []).append(delay)
    stops = []
    for (seq, stop_id), seen in sorted(delays.items()):
        late = sum(1 for delay in seen if delay >= LATE_SECONDS)
        stops.append([seq, stop_id, len(seen), _whole(statistics.fmean(seen)), _whole(statistics.median(seen)), late])
    return {"n": len(records), "stops": stops}


def history_day(record) -> dict:
    """One service day of a trip's history (history.DayRecord), as served.
    A stop is [seq, stop, delay]."""
    return {
        "day": record.day,
        "feed": record.feed,
        "route": record.route,
        "stops": [[seq, stop_id, delay] for seq, (stop_id, delay) in sorted(record.stops.items())],
    }


def _whole(seconds: float) -> int:
    """The nearest whole second; a half goes away from zero, whatever its sign."""
    return int(math.floor(abs(seconds) + 0.5)) * (1 if seconds >= 0 else -1)


def _join_split(periods: tuple[tuple[int | None, int | None], ...]) -> list[tuple[int | None, int | None]]:
    """Joins a period with only a start to the period right after it with only an end.

    The publisher writes "from S until E" as those two periods. Read by the
    letter, they mean "from S on" or "until E", which is always. Every other
    combination is left as the feed gives it.
    """
    joined: list[tuple[int | None, int | None]] = []
    index = 0
    while index < len(periods):
        start, end = periods[index]
        if index + 1 < len(periods) and start is not None and end is None:
            next_start, next_end = periods[index + 1]
            if next_start is None and next_end is not None and start <= next_end:
                joined.append((start, next_end))
                index += 2
                continue
        joined.append((start, end))
        index += 1
    return joined


def _shortest(number: float | None) -> float | None:
    """The shortest decimal that is still the same 32-bit float.

    The feed holds these numbers as 32-bit floats. Written out in full, 6.4
    becomes 6.400000095367432; this gives back 6.4 and loses nothing.
    """
    if number is None:
        return None
    exact = struct.pack("<f", number)
    for digits in range(10):
        rounded = round(number, digits)
        if struct.pack("<f", rounded) == exact:
            return rounded
    return number


def _stop_number(stop_id: str | None) -> int | None:
    return int(stop_id) if stop_id is not None and _STOP_ID.fullmatch(stop_id) else None

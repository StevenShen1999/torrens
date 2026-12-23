"""Decodes GTFS-Realtime feeds: trip updates, vehicle positions and alerts.
Standard library only.

GTFS-Realtime is a protobuf message. This module reads the protobuf wire format
directly and keeps only the fields the backend serves:

    FeedMessage      1 header, 2 entity (repeated)
    FeedHeader       3 timestamp
    FeedEntity       1 id, 3 trip_update, 4 vehicle, 5 alert
    TripDescriptor   1 trip_id, 3 start_date, 4 schedule_relationship, 5 route_id

    TripUpdate       1 trip, 2 stop_time_update (repeated)
    StopTimeUpdate   1 stop_sequence, 2 arrival, 3 departure, 4 stop_id,
                     5 schedule_relationship
    StopTimeEvent    2 time

    VehiclePosition  1 trip, 2 position, 3 current_stop_sequence,
                     4 current_status, 5 timestamp, 7 stop_id, 8 vehicle
    Position         1 latitude, 2 longitude, 3 bearing, 5 speed (32-bit floats)
    VehicleDescriptor  1 id, 2 label

    Alert            1 active_period (repeated), 5 informed_entity (repeated),
                     6 cause, 7 effect, 8 url, 10 header_text, 11 description_text
    TimeRange        1 start, 2 end
    EntitySelector   2 route_id, 4 trip, 5 stop_id
    TranslatedString 1 translation (repeated): 1 text, 2 language

Every other field, including ones added to the format later, is skipped.
Field numbers: https://gtfs.org/documentation/realtime/proto/
"""

import math
import struct
from typing import Iterator, NamedTuple

_VARINT, _FIXED64, _LEN, _FIXED32 = 0, 1, 2, 5


class DecodeError(ValueError):
    """The bytes are not a usable GTFS-Realtime feed."""


class StopTime(NamedTuple):
    seq: int | None  # stop_sequence as the feed gives it
    stop_id: str | None
    arrival: int | None  # Unix seconds
    departure: int | None  # Unix seconds
    relationship: int  # 0 scheduled, 1 skipped, 2 no data


class TripUpdate(NamedTuple):
    trip_id: str
    start_date: str | None  # YYYYMMDD
    relationship: int  # 0 scheduled, 1 added, 2 unscheduled, 3 cancelled
    stops: tuple[StopTime, ...]


class Feed(NamedTuple):
    timestamp: int  # Unix seconds, from the feed header
    trips: dict[str, TripUpdate]


class Vehicle(NamedTuple):
    trip_id: str | None
    route_id: str | None
    lat: float | None  # None when the feed gives no usable position
    lon: float | None
    bearing: float | None  # degrees clockwise from north
    speed: float | None  # metres per second
    seq: int | None  # current_stop_sequence
    stop_id: str | None
    status: int | None  # 0 incoming at, 1 stopped at, 2 in transit to
    timestamp: int | None  # when the vehicle measured its position, Unix seconds
    vehicle_id: str | None
    label: str | None


class VehicleFeed(NamedTuple):
    timestamp: int
    vehicles: tuple[Vehicle, ...]


class Alert(NamedTuple):
    id: str | None  # the feed entity's id
    header: str | None
    description: str | None
    url: str | None
    cause: int | None
    effect: int | None
    periods: tuple[tuple[int | None, int | None], ...]  # (start, end), Unix seconds
    routes: tuple[str, ...]  # what the informed entities name, in feed order
    stops: tuple[str, ...]
    trips: tuple[str, ...]


class AlertFeed(NamedTuple):
    timestamp: int
    alerts: tuple[Alert, ...]


def decode_trip_updates(data: bytes) -> Feed:
    """Decodes a FeedMessage. Raises DecodeError if it is malformed or cut short."""
    timestamp, entities = _feed(data)
    trips: dict[str, TripUpdate] = {}
    for start, end in entities:
        for f, w, v in _fields(data, start, end):
            if f == 3 and w == _LEN:
                trip = _trip_update(data, *v)
                if trip is not None:
                    trips[trip.trip_id] = trip  # a repeated trip_id: the last one wins
    return Feed(timestamp, trips)


def decode_vehicle_positions(data: bytes) -> VehicleFeed:
    """Decodes a FeedMessage. Raises DecodeError if it is malformed or cut short."""
    timestamp, entities = _feed(data)
    vehicles = []
    for start, end in entities:
        for f, w, v in _fields(data, start, end):
            if f == 4 and w == _LEN:
                vehicles.append(_vehicle(data, *v))
    return VehicleFeed(timestamp, tuple(vehicles))


def decode_alerts(data: bytes) -> AlertFeed:
    """Decodes a FeedMessage. Raises DecodeError if it is malformed or cut short."""
    timestamp, entities = _feed(data)
    alerts = []
    for start, end in entities:
        entity_id = None
        found = None
        for f, w, v in _fields(data, start, end):
            if f == 1 and w == _LEN:
                entity_id = _text(data, *v)
            elif f == 5 and w == _LEN:
                found = v
        if found is not None:
            alerts.append(_alert(data, entity_id, *found))
    return AlertFeed(timestamp, tuple(alerts))


def _feed(data: bytes) -> tuple[int, list[tuple[int, int]]]:
    """The header timestamp and the byte range of each entity."""
    timestamp = None
    entities = []
    for field, wire, value in _fields(data, 0, len(data)):
        if field == 1 and wire == _LEN:
            for f, w, v in _fields(data, *value):
                if f == 3 and w == _VARINT:
                    timestamp = v
        elif field == 2 and wire == _LEN:
            entities.append(value)
    if timestamp is None:
        raise DecodeError("the feed header has no timestamp")
    return timestamp, entities


def _trip_update(data: bytes, start: int, end: int) -> TripUpdate | None:
    trip_id = start_date = None
    relationship = 0
    stops = []
    for field, wire, value in _fields(data, start, end):
        if field == 1 and wire == _LEN:
            for f, w, v in _fields(data, *value):
                if f == 1 and w == _LEN:
                    trip_id = _text(data, *v)
                elif f == 3 and w == _LEN:
                    start_date = _text(data, *v)
                elif f == 4 and w == _VARINT:
                    relationship = v
        elif field == 2 and wire == _LEN:
            stops.append(_stop_time(data, *value))
    if not trip_id:
        return None  # nothing to look it up by
    return TripUpdate(trip_id, start_date, relationship, tuple(stops))


def _stop_time(data: bytes, start: int, end: int) -> StopTime:
    seq = stop_id = arrival = departure = None
    relationship = 0
    for field, wire, value in _fields(data, start, end):
        if field == 1 and wire == _VARINT:
            seq = value
        elif field == 2 and wire == _LEN:
            arrival = _event_time(data, *value)
        elif field == 3 and wire == _LEN:
            departure = _event_time(data, *value)
        elif field == 4 and wire == _LEN:
            stop_id = _text(data, *value)
        elif field == 5 and wire == _VARINT:
            relationship = value
    return StopTime(seq, stop_id, arrival, departure, relationship)


def _event_time(data: bytes, start: int, end: int) -> int | None:
    time = None
    for field, wire, value in _fields(data, start, end):
        if field == 2 and wire == _VARINT:
            time = value - (1 << 64) if value >= (1 << 63) else value  # int64
    return time


def _vehicle(data: bytes, start: int, end: int) -> Vehicle:
    trip_id = route_id = lat = lon = bearing = speed = None
    seq = stop_id = status = timestamp = vehicle_id = label = None
    for field, wire, value in _fields(data, start, end):
        if field == 1 and wire == _LEN:
            for f, w, v in _fields(data, *value):
                if f == 1 and w == _LEN:
                    trip_id = _text(data, *v)
                elif f == 5 and w == _LEN:
                    route_id = _text(data, *v)
        elif field == 2 and wire == _LEN:
            for f, w, v in _fields(data, *value):
                if w != _FIXED32:
                    continue
                number = _float32(data, v)
                if f == 1:
                    lat = number
                elif f == 2:
                    lon = number
                elif f == 3:
                    bearing = number
                elif f == 5:
                    speed = number
        elif field == 3 and wire == _VARINT:
            seq = value
        elif field == 4 and wire == _VARINT:
            status = value
        elif field == 5 and wire == _VARINT:
            timestamp = value
        elif field == 7 and wire == _LEN:
            stop_id = _text(data, *value)
        elif field == 8 and wire == _LEN:
            for f, w, v in _fields(data, *value):
                if f == 1 and w == _LEN:
                    vehicle_id = _text(data, *v)
                elif f == 2 and w == _LEN:
                    label = _text(data, *v)
    return Vehicle(trip_id, route_id, lat, lon, bearing, speed, seq, stop_id, status, timestamp, vehicle_id, label)


def _alert(data: bytes, entity_id: str | None, start: int, end: int) -> Alert:
    header = description = url = cause = effect = None
    periods = []
    routes: list[str] = []
    stops: list[str] = []
    trips: list[str] = []
    for field, wire, value in _fields(data, start, end):
        if field == 1 and wire == _LEN:
            period_start = period_end = None
            for f, w, v in _fields(data, *value):
                if f == 1 and w == _VARINT:
                    period_start = v
                elif f == 2 and w == _VARINT:
                    period_end = v
            periods.append((period_start, period_end))
        elif field == 5 and wire == _LEN:
            for f, w, v in _fields(data, *value):
                if f == 2 and w == _LEN:
                    routes.append(_text(data, *v))
                elif f == 5 and w == _LEN:
                    stops.append(_text(data, *v))
                elif f == 4 and w == _LEN:
                    for f2, w2, v2 in _fields(data, *v):
                        if f2 == 1 and w2 == _LEN:
                            trips.append(_text(data, *v2))
        elif field == 6 and wire == _VARINT:
            cause = value
        elif field == 7 and wire == _VARINT:
            effect = value
        elif field == 8 and wire == _LEN:
            url = _translated(data, *value)
        elif field == 10 and wire == _LEN:
            header = _translated(data, *value)
        elif field == 11 and wire == _LEN:
            description = _translated(data, *value)
    return Alert(
        entity_id, header, description, url, cause, effect, tuple(periods),
        tuple(dict.fromkeys(routes)), tuple(dict.fromkeys(stops)), tuple(dict.fromkeys(trips)),
    )  # fmt: skip


def _translated(data: bytes, start: int, end: int) -> str | None:
    """The English translation if there is one, else the first."""
    first = None
    for field, wire, value in _fields(data, start, end):
        if field != 1 or wire != _LEN:
            continue
        text = language = None
        for f, w, v in _fields(data, *value):
            if f == 1 and w == _LEN:
                text = _text(data, *v)
            elif f == 2 and w == _LEN:
                language = _text(data, *v)
        if text is None:
            continue
        if language is not None and language.lower().replace("_", "-").split("-")[0] == "en":
            return text
        if first is None:
            first = text
    return first


def _float32(data: bytes, pos: int) -> float | None:
    (number,) = struct.unpack_from("<f", data, pos)
    return number if math.isfinite(number) else None


def _text(data: bytes, start: int, end: int) -> str:
    try:
        return data[start:end].decode("utf-8")
    except UnicodeDecodeError:
        raise DecodeError("a text field is not UTF-8") from None


def _fields(data: bytes, pos: int, end: int) -> Iterator[tuple[int, int, object]]:
    """Yields (field number, wire type, value) for the message in data[pos:end].

    The value is an int for a varint, a (start, end) pair for a length-delimited
    field, and the position of the first byte for the fixed-width types.
    """
    while pos < end:
        key, pos = _varint(data, pos, end)
        field, wire = key >> 3, key & 7
        if field == 0:
            raise DecodeError("field number 0")
        if wire == _VARINT:
            value, pos = _varint(data, pos, end)
            yield field, wire, value
        elif wire == _LEN:
            length, pos = _varint(data, pos, end)
            if length > end - pos:
                raise DecodeError("a field runs past the end of its message")
            yield field, wire, (pos, pos + length)
            pos += length
        elif wire == _FIXED64 or wire == _FIXED32:
            width = 8 if wire == _FIXED64 else 4
            if width > end - pos:
                raise DecodeError("a field runs past the end of its message")
            yield field, wire, pos
            pos += width
        else:
            raise DecodeError(f"unsupported wire type {wire}")


def _varint(data: bytes, pos: int, end: int) -> tuple[int, int]:
    result = shift = 0
    while True:
        if pos >= end:
            raise DecodeError("the input ends inside a number")
        byte = data[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if byte < 0x80:
            break
        shift += 7
        if shift >= 70:
            raise DecodeError("a number is longer than 10 bytes")
    if result >= 1 << 64:
        raise DecodeError("a number does not fit in 64 bits")
    return result, pos

"""A small protobuf encoder for building GTFS-Realtime feeds in tests.

It writes the wire format by hand, so the suite needs no protobuf package and
the decoder is checked against bytes it did not produce itself.
"""

import struct

VARINT, FIXED64, LEN, FIXED32 = 0, 1, 2, 5


def varint(value: int) -> bytes:
    value &= (1 << 64) - 1  # negative numbers are sent as 64-bit two's complement
    out = bytearray()
    while value >= 0x80:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


def tag(field: int, wire: int) -> bytes:
    return varint((field << 3) | wire)


def number(field: int, value: int) -> bytes:
    return tag(field, VARINT) + varint(value)


def blob(field: int, payload: bytes | str) -> bytes:
    if isinstance(payload, str):
        payload = payload.encode("utf-8")
    return tag(field, LEN) + varint(len(payload)) + payload


def fixed32(field: int, payload: bytes = b"\x01\x02\x03\x04") -> bytes:
    return tag(field, FIXED32) + payload


def fixed64(field: int, payload: bytes = b"\x01\x02\x03\x04\x05\x06\x07\x08") -> bytes:
    return tag(field, FIXED64) + payload


def float32(field: int, value: float) -> bytes:
    return tag(field, FIXED32) + struct.pack("<f", value)


def event(time: int | None = None, delay: int | None = None, extra: bytes = b"") -> bytes:
    """StopTimeEvent."""
    out = b""
    if delay is not None:
        out += number(1, delay)
    if time is not None:
        out += number(2, time)
    return out + extra


def stop(
    seq: int | None = None,
    stop_id: str | None = None,
    arrival: int | None = None,
    departure: int | None = None,
    relationship: int | None = None,
    extra: bytes = b"",
) -> bytes:
    """StopTimeUpdate. arrival and departure are Unix seconds."""
    out = b""
    if seq is not None:
        out += number(1, seq)
    if arrival is not None:
        out += blob(2, event(arrival))
    if departure is not None:
        out += blob(3, event(departure))
    if stop_id is not None:
        out += blob(4, stop_id)
    if relationship is not None:
        out += number(5, relationship)
    return out + extra


def trip(
    trip_id: str | None,
    stops: list[bytes] = (),
    start_date: str | None = None,
    relationship: int | None = None,
    extra: bytes = b"",
    descriptor_extra: bytes = b"",
) -> bytes:
    """TripUpdate."""
    descriptor = b""
    if trip_id is not None:
        descriptor += blob(1, trip_id)
    if start_date is not None:
        descriptor += blob(3, start_date)
    if relationship is not None:
        descriptor += number(4, relationship)
    out = blob(1, descriptor + descriptor_extra)
    for one in stops:
        out += blob(2, one)
    return out + extra


def entity(entity_id: str, trip_update: bytes | None = None, extra: bytes = b"") -> bytes:
    """FeedEntity."""
    out = blob(1, entity_id)
    if trip_update is not None:
        out += blob(3, trip_update)
    return out + extra


def header(timestamp: int | None, extra: bytes = b"") -> bytes:
    """FeedHeader."""
    out = blob(1, "1.0") + number(2, 0)
    if timestamp is not None:
        out += number(3, timestamp)
    return out + extra


def feed(timestamp: int | None, trips: list[bytes] = (), extra: bytes = b"", header_extra: bytes = b"") -> bytes:
    """FeedMessage with one entity per trip update."""
    out = blob(1, header(timestamp, header_extra))
    for index, one in enumerate(trips):
        out += blob(2, entity(str(index), one))
    return out + extra


def message(timestamp: int | None, entities: list[bytes] = (), extra: bytes = b"") -> bytes:
    """FeedMessage from ready-made entities."""
    out = blob(1, header(timestamp))
    for one in entities:
        out += blob(2, one)
    return out + extra


def vehicle(
    trip_id: str | None = None,
    route_id: str | None = None,
    lat: float | None = None,
    lon: float | None = None,
    bearing: float | None = None,
    speed: float | None = None,
    seq: int | None = None,
    stop_id: str | None = None,
    status: int | None = None,
    timestamp: int | None = None,
    vehicle_id: str | None = None,
    label: str | None = None,
    position: bool = True,
    entity_id: str = "V1",
    extra: bytes = b"",
    position_extra: bytes = b"",
) -> bytes:
    """FeedEntity holding a VehiclePosition. position=False leaves the Position out."""
    out = b""
    if trip_id is not None or route_id is not None:
        descriptor = b""
        if trip_id is not None:
            descriptor += blob(1, trip_id)
        if route_id is not None:
            descriptor += blob(5, route_id)
        out += blob(1, descriptor)
    if position:
        where = b""
        for field, value in ((1, lat), (2, lon), (3, bearing), (5, speed)):
            if value is not None:
                where += float32(field, value)
        out += blob(2, where + position_extra)
    if seq is not None:
        out += number(3, seq)
    if status is not None:
        out += number(4, status)
    if timestamp is not None:
        out += number(5, timestamp)
    if stop_id is not None:
        out += blob(7, stop_id)
    if vehicle_id is not None or label is not None:
        descriptor = b""
        if vehicle_id is not None:
            descriptor += blob(1, vehicle_id)
        if label is not None:
            descriptor += blob(2, label)
        out += blob(8, descriptor)
    return blob(1, entity_id) + blob(4, out + extra)


def translated(*translations: tuple[str, str | None]) -> bytes:
    """TranslatedString from (text, language) pairs; language may be None."""
    out = b""
    for text, language in translations:
        one = blob(1, text)
        if language is not None:
            one += blob(2, language)
        out += blob(1, one)
    return out


def selector(
    route_id: str | None = None,
    stop_id: str | None = None,
    trip_id: str | None = None,
    agency_id: str | None = None,
    route_type: int | None = None,
) -> bytes:
    """EntitySelector."""
    out = b""
    if agency_id is not None:
        out += blob(1, agency_id)
    if route_id is not None:
        out += blob(2, route_id)
    if route_type is not None:
        out += number(3, route_type)
    if trip_id is not None:
        out += blob(4, blob(1, trip_id))
    if stop_id is not None:
        out += blob(5, stop_id)
    return out


def alert(
    entity_id: str = "A1",
    header: bytes | None = None,
    description: bytes | None = None,
    url: bytes | None = None,
    cause: int | None = None,
    effect: int | None = None,
    periods: list[tuple[int | None, int | None]] = (),
    informed: list[bytes] = (),
    extra: bytes = b"",
) -> bytes:
    """FeedEntity holding an Alert. header, description and url are translated() bytes."""
    out = b""
    for start, end in periods:
        period = b""
        if start is not None:
            period += number(1, start)
        if end is not None:
            period += number(2, end)
        out += blob(1, period)
    for one in informed:
        out += blob(5, one)
    if cause is not None:
        out += number(6, cause)
    if effect is not None:
        out += number(7, effect)
    if url is not None:
        out += blob(8, url)
    if header is not None:
        out += blob(10, header)
    if description is not None:
        out += blob(11, description)
    return blob(1, entity_id) + blob(5, out + extra)

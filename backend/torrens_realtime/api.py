"""The HTTP contract: three routes, their checks and the shape of every response.

    GET /v1/predictions?feed=<feed_version>&trips=<trip_id>,...
    GET /v1/vehicles?feed=<feed_version>&trips=<trip_id>,...&routes=<route_id>,...
    GET /v1/alerts?routes=<route_id>,...&stops=<stop_id>,...&trips=<trip_id>,...

This is the only module that knows the contract. It does not know about Lambda.
"""

import re
import struct
import urllib.parse
from typing import NamedTuple

from .gtfsrt import Alert, AlertFeed, StopTime, Vehicle
from .plaintext import to_plain_text
from .upstream import AlertSource, FeedSource, UpstreamError, VehicleSource, VersionSource

PREDICTIONS_PATH = "/v1/predictions"
VEHICLES_PATH = "/v1/vehicles"
ALERTS_PATH = "/v1/alerts"
MAX_IDS = 50  # of each kind, in one request
# Whole trips are the largest answers, so predictions take fewer. The app splits
# a longer list into several requests.
MAX_PREDICTION_TRIPS = 20
MAX_DESCRIPTION_CHARS = 4000

_FEED = re.compile(r"[0-9]{1,9}")
_TRIP_ID = re.compile(r"[0-9]{1,20}")
_STOP_ID = re.compile(r"[0-9]{1,18}")
_ROUTE_ID = re.compile(r"[A-Za-z0-9_-]{1,32}")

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


class Response(NamedTuple):
    status: int
    body: dict
    headers: dict[str, str]  # in addition to the ones every response carries
    note: dict  # facts for the log line; never part of the response


class _BadRequest(Exception):
    pass


class Api:
    def __init__(self, version: VersionSource, trip_updates: FeedSource, vehicles: VehicleSource, alerts: AlertSource):
        self._version = version
        self._trip_updates = trip_updates
        self._vehicles = vehicles
        self._alerts = alerts
        self._shaped_alerts: tuple[AlertFeed | None, list[dict]] = (None, [])
        self._routes = {
            PREDICTIONS_PATH: self._get_predictions,
            VEHICLES_PATH: self._get_vehicles,
            ALERTS_PATH: self._get_alerts,
        }

    def handle(self, method: str, path: str, raw_query: str) -> Response:
        route = self._routes.get(path)
        if route is None:
            return _error(404, "not found")
        if method != "GET":
            return _error(405, "method not allowed", {"Allow": "GET"})
        try:
            return route(_parse_query(raw_query))
        except _BadRequest as error:
            return _error(400, str(error))

    def _get_predictions(self, query: dict[str, list[str]]) -> Response:
        asked_feed = _feed(query)
        trip_ids = _ids(query, "trips", _TRIP_ID, MAX_PREDICTION_TRIPS)
        if not trip_ids:
            raise _BadRequest("trips must be given once")
        note = {"asked": len(trip_ids)}
        refused = self._check_version(asked_feed, note)
        if refused:
            return refused
        try:
            feed = self._trip_updates.get()
        except UpstreamError:
            return _error(502, "the upstream feed is unavailable", note=note)
        trips = {
            trip_id: [_stop(stop) for stop in feed.trips[trip_id].stops]
            for trip_id in trip_ids
            if trip_id in feed.trips
        }
        note |= {"found": len(trips), "as_of": feed.timestamp, "upstream": self._trip_updates.outcome}
        return Response(200, {"feed": asked_feed, "as_of": feed.timestamp, "trips": trips}, {}, note)

    def _get_vehicles(self, query: dict[str, list[str]]) -> Response:
        asked_feed = _feed(query)
        trip_ids = set(_ids(query, "trips", _TRIP_ID))
        route_ids = set(_ids(query, "routes", _ROUTE_ID))
        if not (trip_ids or route_ids):
            raise _BadRequest("give trips or routes")
        note = {"asked": len(trip_ids) + len(route_ids)}
        refused = self._check_version(asked_feed, note)
        if refused:
            return refused
        try:
            feed = self._vehicles.get()
        except UpstreamError:
            return _error(502, "the upstream feed is unavailable", note=note)
        vehicles = [
            _vehicle(vehicle)
            for vehicle in feed.vehicles
            if vehicle.lat is not None
            and vehicle.lon is not None
            and (vehicle.trip_id in trip_ids or vehicle.route_id in route_ids)
        ]
        note |= {"found": len(vehicles), "as_of": feed.timestamp, "upstream": self._vehicles.outcome}
        return Response(200, {"feed": asked_feed, "as_of": feed.timestamp, "vehicles": vehicles}, {}, note)

    def _get_alerts(self, query: dict[str, list[str]]) -> Response:
        route_ids = set(_ids(query, "routes", _ROUTE_ID))
        stop_ids = {int(stop_id) for stop_id in _ids(query, "stops", _STOP_ID)}
        trip_ids = set(_ids(query, "trips", _TRIP_ID))
        if not (route_ids or stop_ids or trip_ids):
            raise _BadRequest("give routes, stops or trips")
        note = {"asked": len(route_ids) + len(stop_ids) + len(trip_ids)}
        try:
            feed = self._alerts.get()
        except UpstreamError:
            return _error(502, "the upstream feed is unavailable", note=note)
        if self._shaped_alerts[0] is not feed:
            # Turning HTML into text is the costly part: do it once per copy of the feed.
            self._shaped_alerts = (feed, [_alert(alert) for alert in feed.alerts])
        alerts = [
            shaped
            for shaped in self._shaped_alerts[1]
            if shaped["network"]
            or not route_ids.isdisjoint(shaped["routes"])
            or not stop_ids.isdisjoint(shaped["stops"])
            or not trip_ids.isdisjoint(shaped["trips"])
        ]
        note |= {"found": len(alerts), "as_of": feed.timestamp, "upstream": self._alerts.outcome}
        return Response(200, {"as_of": feed.timestamp, "alerts": alerts}, {}, note)

    def _check_version(self, asked_feed: int, note: dict) -> Response | None:
        """A 409 or 502 response, or None when asked_feed is upstream's current version."""
        try:
            current = self._version.get()
        except UpstreamError:
            return _error(502, "the upstream feed version is unavailable", note=note)
        if asked_feed != current:
            return Response(409, {"feed": current}, {}, note)
        return None


def _stop(stop: StopTime) -> dict:
    return {
        "seq": stop.seq,
        "stop": _stop_number(stop.stop_id),
        "arrival": stop.arrival,
        "departure": stop.departure,
    }


def _vehicle(vehicle: Vehicle) -> dict:
    return {
        "trip": vehicle.trip_id,
        "route": vehicle.route_id,
        "lat": _shortest(vehicle.lat),
        "lon": _shortest(vehicle.lon),
        "bearing": _shortest(vehicle.bearing),
        "speed": _shortest(vehicle.speed),
        "seq": vehicle.seq,
        "stop": _stop_number(vehicle.stop_id),
        "status": _VEHICLE_STATUS.get(vehicle.status),
        "at": vehicle.timestamp,
        "label": vehicle.label or vehicle.vehicle_id or None,
    }


def _alert(alert: Alert) -> dict:
    return {
        "id": alert.id,
        "header": to_plain_text(alert.header),
        "description": to_plain_text(alert.description, MAX_DESCRIPTION_CHARS),
        "url": alert.url,
        "cause": _CAUSE.get(alert.cause),
        "effect": _EFFECT.get(alert.effect),
        "periods": [{"start": start, "end": end} for start, end in _join_split(alert.periods)],
        "routes": list(alert.routes),
        "stops": [int(stop_id) for stop_id in alert.stops if _STOP_ID.fullmatch(stop_id)],
        "trips": list(alert.trips),
        "network": not (alert.routes or alert.stops or alert.trips),
    }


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


def _parse_query(raw_query: str) -> dict[str, list[str]]:
    try:
        return urllib.parse.parse_qs(raw_query, keep_blank_values=True, max_num_fields=20)
    except ValueError:
        raise _BadRequest("too many query parameters") from None


def _feed(query: dict[str, list[str]]) -> int:
    values = query.get("feed", [])
    if len(values) != 1:
        raise _BadRequest("feed must be given once")
    if not _FEED.fullmatch(values[0]):
        raise _BadRequest("feed must be a whole number")
    return int(values[0])


def _ids(query: dict[str, list[str]], name: str, pattern: re.Pattern, limit: int = MAX_IDS) -> list[str]:
    """The ids in a comma-separated parameter, without repeats, in the order given.
    An absent parameter is an empty list; a present one must hold 1 to `limit` ids."""
    values = query.get(name)
    if values is None:
        return []
    if len(values) != 1:
        raise _BadRequest(f"{name} must be given once")
    ids = values[0].split(",")
    if len(ids) > limit:
        raise _BadRequest(f"at most {limit} {name}")
    if not all(pattern.fullmatch(one) for one in ids):
        raise _BadRequest(f"{name} holds an id that is empty or has a character that is not allowed")
    return list(dict.fromkeys(ids))


def _error(status: int, message: str, headers: dict | None = None, note: dict | None = None) -> Response:
    return Response(status, {"error": message}, headers or {}, note or {})

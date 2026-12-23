"""The HTTP contract: three routes, their checks and the body of every response.

    GET /v1/predictions?feed=<feed_version>&trips=<trip_id>,...
    GET /v1/vehicles?feed=<feed_version>&trips=<trip_id>,...&routes=<route_id>,...
    GET /v1/alerts?routes=<route_id>,...&stops=<stop_id>,...&trips=<trip_id>,...

This module knows the routes, the limits and the status codes. The shape of a
stop, a vehicle and an alert is in shapes.py. Neither knows about Lambda, and
neither knows where the feeds come from (feeds.py).
"""

import re
import urllib.parse
from typing import NamedTuple

from .feeds import Feeds, Unavailable

PREDICTIONS_PATH = "/v1/predictions"
VEHICLES_PATH = "/v1/vehicles"
ALERTS_PATH = "/v1/alerts"
MAX_IDS = 50  # of each kind, in one request
# Whole trips are the largest answers, so predictions take fewer. The app splits
# a longer list into several requests.
MAX_PREDICTION_TRIPS = 20

_FEED = re.compile(r"[0-9]{1,9}")
_TRIP_ID = re.compile(r"[0-9]{1,20}")
_STOP_ID = re.compile(r"[0-9]{1,18}")
_ROUTE_ID = re.compile(r"[A-Za-z0-9_-]{1,32}")


class Response(NamedTuple):
    status: int
    body: dict
    headers: dict[str, str]  # in addition to the ones every response carries
    note: dict  # facts for the log line; never part of the response


class _BadRequest(Exception):
    pass


class Api:
    def __init__(self, feeds: Feeds):
        self._feeds = feeds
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
            found = self._feeds.predictions(trip_ids)
        except Unavailable:
            return _error(502, "the upstream feed is unavailable", note=note)
        note |= {"found": len(found.trips), "as_of": found.as_of, "upstream": self._feeds.outcome}
        return Response(200, {"feed": asked_feed, "as_of": found.as_of, "trips": found.trips}, {}, note)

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
            feed = self._feeds.vehicles()
        except Unavailable:
            return _error(502, "the upstream feed is unavailable", note=note)
        vehicles = [one for one in feed.vehicles if one["trip"] in trip_ids or one["route"] in route_ids]
        note |= {"found": len(vehicles), "as_of": feed.as_of, "upstream": self._feeds.outcome}
        return Response(200, {"feed": asked_feed, "as_of": feed.as_of, "vehicles": vehicles}, {}, note)

    def _get_alerts(self, query: dict[str, list[str]]) -> Response:
        route_ids = set(_ids(query, "routes", _ROUTE_ID))
        stop_ids = {int(stop_id) for stop_id in _ids(query, "stops", _STOP_ID)}
        trip_ids = set(_ids(query, "trips", _TRIP_ID))
        if not (route_ids or stop_ids or trip_ids):
            raise _BadRequest("give routes, stops or trips")
        note = {"asked": len(route_ids) + len(stop_ids) + len(trip_ids)}
        try:
            feed = self._feeds.alerts()
        except Unavailable:
            return _error(502, "the upstream feed is unavailable", note=note)
        alerts = [
            one
            for one in feed.alerts
            if one["network"]
            or not route_ids.isdisjoint(one["routes"])
            or not stop_ids.isdisjoint(one["stops"])
            or not trip_ids.isdisjoint(one["trips"])
        ]
        note |= {"found": len(alerts), "as_of": feed.as_of, "upstream": self._feeds.outcome}
        return Response(200, {"as_of": feed.as_of, "alerts": alerts}, {}, note)

    def _check_version(self, asked_feed: int, note: dict) -> Response | None:
        """A 409 or 502 response, or None when asked_feed is upstream's current version."""
        try:
            current = self._feeds.version()
        except Unavailable:
            return _error(502, "the upstream feed version is unavailable", note=note)
        if asked_feed != current:
            return Response(409, {"feed": current}, {}, note)
        return None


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

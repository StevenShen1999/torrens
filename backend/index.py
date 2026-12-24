"""The Lambda entry points: thin adapters around torrens_realtime.

    index.handler  the reader. Turns a function URL event into a call to the
                   API, writes one log line and returns what Lambda expects.
    index.poll     the poller. Runs once a minute from the schedule.

Both live in index.py because the deploy template first creates each function
with inline code, which CloudFormation always names index.py.

The reader gets its feeds in the way TORRENS_MODE says:

    poller     from the table the poller fills (needs TORRENS_TABLE)
    on-demand  from upstream, fetched when a request needs them (the default)
    off        not at all: every request is answered 503

With TORRENS_HISTORY_TABLE set, the poller records how late trips run and the
reader serves it. Without it neither happens. Recording measures against the
published timetable, which the poller reads from TORRENS_MANIFEST_URL.

    index.build    the builder. Runs every five minutes from its own schedule:
                   when the publisher has a new static feed, it builds the
                   timetable bundle and puts it in TORRENS_BUCKET (builder.py).
"""

import base64
import gzip
import calendar
import json
import os
import re
import time
from typing import Callable

from torrens_realtime.api import Api, Response
from torrens_realtime.feeds import OnDemandFeeds
from torrens_realtime.history import DynamoHistory, HistoryReader
from torrens_realtime.poller import History, Poller
from torrens_realtime.hosting import ENV_MANIFEST_URL
from torrens_realtime.recorder import Recorder
from torrens_realtime.store import DynamoStore
from torrens_realtime.stored import POLL_SECONDS, StoredFeeds
from torrens_realtime.timetable import TimetableSource, bundle_fetcher
from torrens_realtime.upstream import http_fetch

MODES = ("poller", "on-demand", "off")
FEEDS = ("trip_updates", "service_alerts", "version")

BASE_HEADERS = {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
}
# A 200 body larger than this is sent gzip-compressed to a client that accepts it.
COMPRESS_OVER_BYTES = 1024


def make_handler(api: Api, log: Callable[[str], None] = print, timer: Callable[[], float] = time.monotonic):
    first = True

    def handler(event, context):
        nonlocal first
        started = timer()
        http = (event.get("requestContext") or {}).get("http") or {}
        method = str(http.get("method", ""))
        path = str(event.get("rawPath", ""))
        try:
            response = api.handle(method, path, str(event.get("rawQueryString", "")))
            status, body, headers, note = response
        except Exception as error:  # never let a bug print a traceback full of feed data
            status, body, headers = 500, {"error": "internal error"}, {}
            note = {"error": type(error).__name__}
        text = json.dumps(body, separators=(",", ":"))
        result = {"statusCode": status, "headers": BASE_HEADERS | headers, "body": text}
        raw = text.encode("utf-8")
        sent = len(raw)
        if status == 200 and len(raw) > COMPRESS_OVER_BYTES and _accepts_gzip(event.get("headers")):
            packed = gzip.compress(raw, compresslevel=6, mtime=0)
            sent = len(packed)
            # A function URL sends bytes only when the body is base64 and says so.
            result["body"] = base64.b64encode(packed).decode("ascii")
            result["isBase64Encoded"] = True
            result["headers"] |= {"Content-Encoding": "gzip", "Vary": "Accept-Encoding"}
        line = {"level": "ERROR" if status == 500 else "INFO", "status": status, "method": method[:8]}
        line |= {"path": path[:40], "ms": round((timer() - started) * 1000), "cold": first, "bytes": sent, **note}
        first = False
        log(json.dumps(line, separators=(",", ":")))
        return result

    return handler


def _accepts_gzip(headers) -> bool:
    """True when the request's Accept-Encoding lists gzip with a quality above 0."""
    if not isinstance(headers, dict):
        return False
    for name, value in headers.items():
        if str(name).lower() != "accept-encoding":
            continue
        for part in str(value).split(","):
            coding, _, parameters = part.partition(";")
            if coding.strip().lower() != "gzip":
                continue
            quality = parameters.replace(" ", "").lower()
            if quality.startswith("q="):
                try:
                    return float(quality[2:]) > 0
                except ValueError:
                    return False
            return True
    return False


class SwitchedOff:
    """Stands in for the API when the backend is switched off."""

    def handle(self, method: str, path: str, raw_query: str) -> Response:
        return Response(503, {"error": "the service is switched off"}, {}, {})


def make_api(environ, fetch=http_fetch, clock=time.time, store_for=DynamoStore, history_for=DynamoHistory):
    """The API for the mode the environment asks for. An unknown mode is an
    error at start-up, not a guess."""
    mode = environ.get("TORRENS_MODE", "on-demand")
    if mode == "off":
        return SwitchedOff()
    table = environ.get("TORRENS_HISTORY_TABLE")
    history = HistoryReader(history_for(table), clock) if table else None
    if mode == "on-demand":
        return Api(OnDemandFeeds(fetch, clock), history)
    if mode == "poller":
        return Api(StoredFeeds(store_for(environ["TORRENS_TABLE"]), fetch, clock), history)
    raise ValueError(f"TORRENS_MODE must be one of {', '.join(MODES)}")


def make_poller(environ, fetch=http_fetch, clock=time.time, store_for=DynamoStore, history_for=DynamoHistory, fetch_bundle=None):
    """The poller, with the recorder if the environment names a history table.
    The recorder measures against the timetable published at TORRENS_MANIFEST_URL;
    without that address it records nothing and says so."""
    store = store_for(environ["TORRENS_TABLE"])
    table = environ.get("TORRENS_HISTORY_TABLE")
    history = None
    if table:
        timetables = TimetableSource(environ.get(ENV_MANIFEST_URL) or None, fetch, clock, fetch_bundle or bundle_fetcher(fetch))
        history = History(timetables, Recorder(history_for(table)), store, clock)
    return Poller(fetch, clock, store, history)


_SCHEDULED = re.compile(r"(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):\d\d(?:\.\d+)?Z")


def scheduled_minute(event) -> int | None:
    """The minute the schedule meant this run for, in minutes since 1970.

    The schedule passes its own time, which is exact however late the run
    starts. None when the event does not carry one.
    """
    match = _SCHEDULED.fullmatch(str(event.get("scheduled_time", ""))) if isinstance(event, dict) else None
    if match is None:
        return None
    year, month, day, hour, minute = (int(part) for part in match.groups())
    try:
        return calendar.timegm((year, month, day, hour, minute, 0)) // POLL_SECONDS
    except (ValueError, OverflowError):
        return None


def make_poll(poller: Poller, log: Callable[[str], None] = print, timer: Callable[[], float] = time.monotonic):
    def poll(event, context):
        started = timer()
        minute = scheduled_minute(event)
        try:
            report = poller.run(minute)
        except Exception as error:  # a bug must not print a traceback full of feed data
            report = {"error": type(error).__name__}
        failed = any(
            (name in FEEDS and result not in ("stored", "skipped", "older copy"))
            or (name in ("history", "error") and (name == "error" or str(result).startswith("failed")))
            for name, result in report.items()
        )
        line = {"level": "ERROR" if failed else "INFO", "poll": minute, "ms": round((timer() - started) * 1000), **report}
        log(json.dumps(line, separators=(",", ":")))
        return report

    return poll


handler = make_handler(make_api(os.environ))


def poll(event, context):
    # Built on the first run, so the reader never pays for it.
    global _poll
    if _poll is None:
        _poll = make_poll(make_poller(os.environ))
    return _poll(event, context)


_poll = None


def build(event, context):
    # Built on the first run. The builder brings the pipeline with it, which
    # neither the reader nor the poller should pay for.
    global _build
    if _build is None:
        from torrens_realtime.builder import make_build

        _build = make_build(os.environ)
    return _build(event, context)


_build = None

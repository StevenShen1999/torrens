"""The Lambda entry point. A thin adapter between a function URL event and
torrens_realtime.api: it reads three values from the event, writes one log line
and turns the response into the shape Lambda expects.

The handler name is index.handler because the deploy template first creates the
function with inline code, which CloudFormation always names index.py.
"""

import base64
import gzip
import json
import time
from typing import Callable

from torrens_realtime.api import Api
from torrens_realtime.upstream import AlertSource, FeedSource, VehicleSource, VersionSource, http_fetch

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


handler = make_handler(Api(*(source(http_fetch, time.time) for source in (VersionSource, FeedSource, VehicleSource, AlertSource))))

"""Has the timetable published as soon as upstream has a new static feed.

The app reads this project's timetable bundle, which a GitHub workflow builds
and publishes. The workflow looks for a new feed once an hour; the poller sees
one within minutes. While the published bundle is not built from upstream's
current feed, the reader answers 409 and the app has no live times, so the
poller starts the workflow itself instead of waiting for its schedule.

Starting it needs a GitHub token that may start workflows in this one
repository. It is kept in a Systems Manager parameter and read only at the
moment it is used. It is never logged, and no error text from GitHub or AWS
is: an outcome is one of a few fixed words, or a status code.

Without the token nothing breaks: the workflow's own schedule still runs.
"""

import http.client
import json
import urllib.error
import urllib.request
from typing import Callable

from .store import Record, Store, StoreError
from .timetable import TimetableSource
from .upstream import Clock

WORKFLOW_URL = "https://api.github.com/repos/StevenShen1999/torrens/actions/workflows/timetable.yml/dispatches"
WORKFLOW_REF = "main"
PUBLISH_KEY = "publish.attempt"  # in the feed table: the last attempt, as "<feed version> <started|failed>"
# The workflow publishes within a minute or two, and the poller reads the
# manifest every five. If the bundle is still not there after this long, the
# run did not publish (the feed failed its checks, say): start another.
STARTED_WAIT_SECONDS = 30 * 60
# After an attempt that did not start a run.
FAILED_WAIT_SECONDS = 5 * 60
POST_TIMEOUT_SECONDS = 8

Post = Callable[[str, dict[str, str], bytes], int]
"""Sends a POST and returns the status code. Raises OSError when there is no answer."""


class Publisher:
    def __init__(self, timetables: TimetableSource, store: Store, clock: Clock, token: Callable[[], str | None], post: Post | None = None):
        self._timetables = timetables
        self._store = store
        self._clock = clock
        self._token = token
        self._post = post or http_post
        self._attempt: tuple[int, bool, float] | None = None  # feed version, whether a run started, when
        self._asked_store = False

    def catch_up(self, upstream_version: int | None) -> dict:
        """Starts the workflow if the published timetable is not built from
        upstream's feed and no attempt was made lately. Returns what to log:
        nothing when the two are in step or either is unknown."""
        if upstream_version is None:
            return {}
        timetable, _ = self._timetables.current()
        if timetable is None or timetable.feed_version == upstream_version:
            return {}
        now = self._clock()
        attempt = self._last_attempt()
        if attempt is not None and attempt[0] == upstream_version:
            wait = STARTED_WAIT_SECONDS if attempt[1] else FAILED_WAIT_SECONDS
            if 0 <= now - attempt[2] < wait:
                return {"publish": "waiting"}
        outcome = self._start()
        self._remember(upstream_version, outcome == "started", now)
        return {"publish": outcome, "published": timetable.feed_version, "upstream": upstream_version}

    def _start(self) -> str:
        try:
            token = self._token()
        except Exception:  # nothing AWS says about the parameter belongs in a log
            return "failed: the token cannot be read"
        if not token:
            return "no token"
        headers = {
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "Content-Type": "application/json",
            "User-Agent": "torrens-realtime/1",
        }
        try:
            status = self._post(WORKFLOW_URL, headers, json.dumps({"ref": WORKFLOW_REF}).encode("utf-8"))
        except OSError:
            return "failed: no answer"
        return "started" if 200 <= status < 300 else f"failed: {status}"

    def _last_attempt(self) -> tuple[int, bool, float] | None:
        """The last attempt by this copy of the poller or, the first time, by
        the copy before it: a new copy must not start a second run."""
        if self._attempt is None and not self._asked_store:
            self._asked_store = True
            try:
                record = self._store.read([PUBLISH_KEY]).get(PUBLISH_KEY)
                if record is not None:
                    version, word = record.body.decode("ascii").split(" ", 1)
                    self._attempt = (int(version), word == "started", float(record.fetched_at))
            except (StoreError, ValueError):
                pass  # at worst one run too many, and a run that finds nothing new does nothing
        return self._attempt

    def _remember(self, version: int, started: bool, at: float) -> None:
        self._attempt = (version, started, at)
        if not started:
            return  # only a started run is worth telling the next copy about
        try:
            self._store.write({PUBLISH_KEY: Record(f"{version} started".encode("ascii"), at)})
        except StoreError:
            pass


def http_post(url: str, headers: dict[str, str], body: bytes, timeout: float = POST_TIMEOUT_SECONDS) -> int:
    """Sends a POST over HTTPS and returns the status code, also for a 4xx or
    5xx. Raises OSError when there is no answer. The error carries no part of
    the request, so a header cannot end up in a log."""
    request = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return int(response.status)
    except urllib.error.HTTPError as error:
        return int(error.code)
    except (OSError, http.client.HTTPException) as error:
        raise OSError(type(error).__name__) from None


def parameter_reader(name: str, client=None) -> Callable[[], str | None]:
    """Reads a SecureString parameter each time it is called. None when the
    parameter does not exist or is empty. boto3 comes with the Lambda runtime;
    it is imported only when the parameter is first read."""

    def read() -> str | None:
        ssm = client
        if ssm is None:
            import boto3  # provided by the Lambda runtime

            ssm = boto3.client("ssm")
        try:
            reply = ssm.get_parameter(Name=name, WithDecryption=True)
        except Exception as error:
            code = getattr(error, "response", {}).get("Error", {}).get("Code") if hasattr(error, "response") else None
            if code == "ParameterNotFound":
                return None
            raise
        return str(reply["Parameter"]["Value"]).strip() or None

    return read

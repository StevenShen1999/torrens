"""The timetable the recorder measures against: this project's own bundle.

The published manifest names an xz-compressed SQLite file (schema/bundle.sql).
This module downloads it, checks it against the manifest, keeps it in /tmp and
answers one question from it: when is trip T due at each of its stops?

Standard library only. Nothing here may stop a poll: every failure comes back
as "no timetable" and a reason, never as an exception.
"""

import hashlib
import json
import lzma
import os
import sqlite3
import urllib.parse
from typing import Callable, NamedTuple

from .upstream import Clock, Fetch

SCHEMA_VERSIONS = (1, 2)  # the tables read here are the same in both
MANIFEST_TTL_SECONDS = 300
MAX_BUNDLE_BYTES = 64 * 1024 * 1024  # compressed
MAX_UNPACKED_BYTES = 256 * 1024 * 1024
BUNDLE_FETCH_TIMEOUT_SECONDS = 15
PLANS_HELD = 4000  # trip plans kept in memory; the feed holds about 650 trips at once


class TripPlan(NamedTuple):
    route: str  # GTFS route_id
    stops: tuple[int, ...]  # stop id at each position; the position is the bundle's 0-based seq
    arrivals: tuple[int, ...]  # timetabled arrival at each position, in seconds after the service day's zero


class Timetable:
    """One bundle file, open for reading."""

    def __init__(self, path: str):
        self.path = path
        self._db = sqlite3.connect(f"file:{urllib.parse.quote(path)}?mode=ro", uri=True)
        meta = dict(self._db.execute("SELECT key, value FROM meta"))
        self.schema_version = int(meta["schema_version"])
        self.feed_version = int(meta["feed_version"])
        if self.schema_version not in SCHEMA_VERSIONS:
            raise ValueError(f"bundle schema {self.schema_version} is not one this code reads")
        # Fail now, not in the middle of a poll, if a table is not as expected.
        self._db.execute("SELECT id, route, pattern, timing, start FROM trip LIMIT 1").fetchall()
        self._db.execute("SELECT stop_id, pattern_id, seq FROM pattern_stop LIMIT 1").fetchall()
        self._db.execute("SELECT timing_id, seq, arr FROM timing_offset LIMIT 1").fetchall()
        self._db.execute("SELECT id, gtfs_id FROM route LIMIT 1").fetchall()
        self._plans: dict[str, TripPlan | None] = {}

    def trip(self, trip_id: str) -> TripPlan | None:
        """The plan of a trip, or None if the bundle does not have it."""
        if trip_id in self._plans:
            return self._plans[trip_id]
        plan = self._load(trip_id)
        if len(self._plans) >= PLANS_HELD:
            self._plans.clear()
        self._plans[trip_id] = plan
        return plan

    def close(self) -> None:
        self._db.close()

    def _load(self, trip_id: str) -> TripPlan | None:
        if not (trip_id.isascii() and trip_id.isdigit() and len(trip_id) <= 18):
            return None
        row = self._db.execute(
            "SELECT r.gtfs_id, t.pattern, t.timing, t.start FROM trip t JOIN route r ON r.id = t.route WHERE t.id = ?",
            (int(trip_id),),
        ).fetchone()
        if row is None:
            return None
        route, pattern, timing, start = row
        stops = self._db.execute("SELECT seq, stop_id FROM pattern_stop WHERE pattern_id = ? ORDER BY seq", (pattern,)).fetchall()
        offsets = self._db.execute("SELECT seq, arr FROM timing_offset WHERE timing_id = ? ORDER BY seq", (timing,)).fetchall()
        expected = list(range(len(stops)))
        if not stops or [seq for seq, _ in stops] != expected or [seq for seq, _ in offsets] != expected:
            return None  # not the dense 0-based numbering the schema promises
        return TripPlan(str(route), tuple(stop for _, stop in stops), tuple(start + arr for _, arr in offsets))


class TimetableSource:
    """The timetable the manifest currently names, downloaded when it changes."""

    def __init__(
        self,
        manifest_url: str | None,
        fetch: Fetch,
        clock: Clock,
        fetch_bundle: Fetch | None = None,
        directory: str = "/tmp",
    ):
        """`manifest_url` is where the published manifest is read from, over
        HTTPS (hosting.py says what is published where). Without one there is
        never a timetable."""
        self._fetch = fetch
        self._fetch_bundle = fetch_bundle or fetch
        self._clock = clock
        self._directory = directory
        self._manifest_url = manifest_url
        self._timetable: Timetable | None = None
        self._loaded_sha: str | None = None
        self._refused_sha: str | None = None  # a bundle that did not verify: not downloaded again
        self._next_check = 0.0
        self._reason = "no timetable yet" if manifest_url else "no manifest address"

    def current(self) -> tuple[Timetable | None, str]:
        """The timetable to use now, or None and why not.

        Looks for a new manifest at most every five minutes. A manifest that
        cannot be fetched leaves the timetable already loaded in use.
        """
        now = self._clock()
        if self._manifest_url and now >= self._next_check:
            self._next_check = now + MANIFEST_TTL_SECONDS
            try:
                self._refresh()
            except Exception as error:  # never let a timetable problem reach the poll
                if self._timetable is None:
                    self._reason = f"no timetable: {_why(error)}"
        return self._timetable, ("ok" if self._timetable is not None else self._reason)

    def _refresh(self) -> None:
        try:
            body = self._fetch(self._manifest_url)
        except OSError as error:
            raise _Problem("the manifest cannot be fetched") from error
        try:
            manifest = json.loads(body)
            bundle = manifest["bundle"]
            url, sha, size = str(bundle["url"]), str(bundle["sha256"]).lower(), int(bundle["bytes"])
            version = int(manifest["feed_version"])
        except (ValueError, KeyError, TypeError) as error:
            raise _Problem("the manifest is not as expected") from error
        if sha == self._loaded_sha:
            return
        if sha == self._refused_sha:
            raise _Problem("the bundle did not verify")
        if not 0 < size <= MAX_BUNDLE_BYTES:
            raise _Problem("the bundle is too large")
        try:
            packed = self._fetch_bundle(urllib.parse.urljoin(self._manifest_url, url))
        except OSError as error:
            raise _Problem("the bundle cannot be fetched") from error
        try:
            timetable = self._open(packed, sha, size, version, bundle.get("uncompressed_sha256"))
        except Exception:
            self._refused_sha = sha
            raise
        previous = self._timetable
        self._timetable, self._loaded_sha = timetable, sha
        if previous is not None:
            previous.close()
            _remove(previous.path)

    def _open(self, packed: bytes, sha: str, size: int, version: int, unpacked_sha) -> Timetable:
        if len(packed) != size or hashlib.sha256(packed).hexdigest() != sha:
            raise _Problem("the bundle does not match the manifest's checksum")
        try:
            raw = lzma.LZMADecompressor(format=lzma.FORMAT_XZ).decompress(packed, max_length=MAX_UNPACKED_BYTES + 1)
        except lzma.LZMAError as error:
            raise _Problem("the bundle does not unpack") from error
        if len(raw) > MAX_UNPACKED_BYTES:
            raise _Problem("the bundle unpacks to too much")
        if unpacked_sha is not None and hashlib.sha256(raw).hexdigest() != str(unpacked_sha).lower():
            raise _Problem("the unpacked bundle does not match the manifest's checksum")
        path = os.path.join(self._directory, f"torrens-timetable-{sha[:16]}.sqlite")
        with open(path + ".part", "wb") as file:
            file.write(raw)
        os.replace(path + ".part", path)
        try:
            timetable = Timetable(path)
        except (sqlite3.Error, ValueError, KeyError, TypeError) as error:
            _remove(path)
            raise _Problem("the bundle is not a timetable this code reads") from error
        if timetable.feed_version != version:
            timetable.close()
            _remove(path)
            raise _Problem("the bundle's feed version is not the manifest's")
        return timetable


class _Problem(Exception):
    """Why there is no timetable, in words fit for the poller's log."""


def _why(error: Exception) -> str:
    return str(error) if isinstance(error, _Problem) else type(error).__name__


def _remove(path: str) -> None:
    try:
        os.remove(path)
    except OSError:
        pass


def bundle_fetcher(fetch_with: Callable[..., bytes]) -> Fetch:
    """A fetch for the bundle: the same function with room for a larger body."""
    return lambda url: fetch_with(url, limit=MAX_BUNDLE_BYTES, timeout=BUNDLE_FETCH_TIMEOUT_SECONDS)

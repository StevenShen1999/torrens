"""The poller: fetches the publisher's feeds and stores the latest copy of each.

It runs once a minute. Every run fetches trip updates. Every fifth run, and the
first run of a new copy of the function, also fetches the alerts and the static
feed version. Vehicle positions are not polled: the reader fetches them when
somebody is looking (stored.py).

What it stores is already decoded and shaped, so the reader does none of that.

After the live feeds are stored, it records how late each trip ran (History,
below). That step can never fail a poll: whatever goes wrong in it is one word
in the log line.
"""

from . import shapes
from .gtfsrt import Feed, StopTime, TripUpdate, decode_alerts, decode_trip_updates
from .publisher import Publisher
from .recorder import Recorder
from .store import Record, Store, StoreError
from .stored import (
    ALERTS_KEY,
    HISTORY_STATE_KEY,
    POLL_SECONDS,
    SHARD_KEYS,
    SLOW_POLL_SECONDS,
    VERSION_KEY,
    pack,
    pack_trips,
    unpack,
    unpack_trip,
)
from .timetable import TimetableSource
from .upstream import SERVICE_ALERTS_URL, TRIP_UPDATES_URL, VERSION_URL, Clock, Fetch, parse_version

SLOW_EVERY = SLOW_POLL_SECONDS // POLL_SECONDS  # runs between two polls of the slow feeds


class History:
    """Records delays from the polls, as long as there is a timetable to
    measure against and it is the one upstream is running."""

    def __init__(self, timetables: TimetableSource, recorder: Recorder, store: Store, clock: Clock):
        self._timetables = timetables
        self._recorder = recorder
        self._store = store
        self._clock = clock
        self._left: dict[str, Record] | None = None  # what the last copy of the poller left in the feed table
        self._recording = False

    def remember(self) -> None:
        """Reads what the last copy of the poller left, before this copy's first
        poll overwrites it: its state, and its last poll."""
        try:
            self._left = self._store.read([HISTORY_STATE_KEY, *SHARD_KEYS])
        except StoreError:
            self._left = {}

    def record(self, feed: Feed | None, upstream_version: int | None) -> dict:
        """Takes this run's poll, if there was one. Returns what to log."""
        timetable, why = self._timetables.current()
        if timetable is None:
            return self._off(f"off: {why}")
        if upstream_version is None:
            return self._off("off: the upstream version is not known")
        if timetable.feed_version != upstream_version:
            return self._off(f"off: timetable {timetable.feed_version}, upstream {upstream_version}")
        if feed is None:
            return {"history": "waiting: no new poll"}
        if not self._recording:
            left, self._left = self._left or {}, None
            state = left[HISTORY_STATE_KEY].body if HISTORY_STATE_KEY in left else None
            self._recorder.restore(state, _last_poll(left), timetable)
            self._recording = True
        outcome = self._recorder.observe(feed, timetable)
        report = {
            "history": "recording",
            "passed": outcome.passed,
            "written": outcome.written,
            "open": outcome.open,
        }
        if outcome.failed:
            report |= {"history": "failed: the history table", "waiting": outcome.failed}
        if not self._save_state():
            report["history"] = "failed: the state"
        return report

    def _off(self, why: str) -> dict:
        report: dict = {"history": why}
        if self._recording:
            # Write what is held for the trips still running, and leave no state
            # behind that a later copy could mistake for current.
            self._recording = False
            outcome = self._recorder.stop()
            report |= {"written": outcome.written}
            if outcome.failed:
                report |= {"waiting": outcome.failed}
            self._save_state()
        return report

    def _save_state(self) -> bool:
        try:
            self._store.write({HISTORY_STATE_KEY: Record(self._recorder.state(), self._clock())})
        except StoreError:
            return False
        return True


def _last_poll(left: dict[str, Record]) -> Feed | None:
    """The poll the last copy of the poller stored, rebuilt from its shards.
    None unless every shard is there and reads."""
    try:
        shards = [unpack(left[key].body) for key in SHARD_KEYS]
        trips = {}
        for shard in shards:
            for trip_id, flat in shard["trips"].items():
                stops = tuple(
                    StopTime(stop["seq"], None if stop["stop"] is None else str(stop["stop"]), stop["arrival"], stop["departure"], 0)
                    for stop in unpack_trip(shard["as_of"], flat)
                )
                trips[trip_id] = TripUpdate(trip_id, None, 0, stops)
        return Feed(min(int(shard["as_of"]) for shard in shards), trips)
    except (KeyError, ValueError, TypeError, IndexError, AttributeError):
        return None


class Poller:
    def __init__(self, fetch: Fetch, clock: Clock, store: Store, history: History | None = None, publisher: Publisher | None = None):
        self._fetch = fetch
        self._clock = clock
        self._store = store
        self._history = history
        self._publisher = publisher
        self._first_run = True
        self._poll_now: Feed | None = None  # this run's trip updates, if they are new
        self._version: int | None = None  # upstream's static feed version, as last read
        # The slow feeds this copy has not stored yet. A new copy stores them on
        # its first run, so a first deploy does not wait five minutes for them.
        self._owed = {"service_alerts", "version"}
        self._newest_trip_updates = 0  # the header timestamp of the last copy stored

    def run(self, minute: int | None = None) -> dict:
        """Polls what is due in this minute (minutes since 1970; default: now).

        Returns what happened to each feed: "stored", "skipped", "older copy",
        "fetch failed", "bad feed" or "store failed". A failure leaves the copy
        already in the table in place, and never stops the other feeds. With a
        History, the result also says what the recorder did; with a Publisher,
        whether the timetable workflow was started.
        """
        if minute is None:
            minute = int(self._clock() // POLL_SECONDS)
        slow = minute % SLOW_EVERY == 0
        if self._first_run and self._history is not None:
            self._guarded(self._history.remember)
        self._first_run = False
        self._poll_now = None
        report = {"trip_updates": self._poll(TRIP_UPDATES_URL, self._trip_updates)}
        for name, url, pack_it in (
            ("service_alerts", SERVICE_ALERTS_URL, self._alerts),
            ("version", VERSION_URL, self._pack_version),
        ):
            if slow or name in self._owed:
                report[name] = self._poll(url, pack_it)
                if report[name] == "stored":
                    self._owed.discard(name)
            else:
                report[name] = "skipped"
        if self._history is not None:
            # Last, and guarded: the live feeds are stored whatever happens here.
            report |= self._guarded(lambda: self._history.record(self._poll_now, self._version)) or {}
        if self._publisher is not None:
            # Guarded too: the feeds are stored and the delays recorded by now.
            try:
                report |= self._publisher.catch_up(self._version)
            except Exception as error:
                report |= {"publish": f"failed: {type(error).__name__}"}
        return report

    @staticmethod
    def _guarded(step) -> dict | None:
        try:
            return step()
        except Exception as error:
            return {"history": f"failed: {type(error).__name__}"}

    def _poll(self, url: str, pack_it) -> str:
        fetched_at = self._clock()
        try:
            body = self._fetch(url)
        except OSError:
            return "fetch failed"
        try:
            bodies = pack_it(body)
        except ValueError:
            return "bad feed"
        if bodies is None:
            return "older copy"
        try:
            self._store.write({key: Record(packed, fetched_at) for key, packed in bodies.items()})
        except StoreError:
            return "store failed"
        return "stored"

    def _trip_updates(self, body: bytes) -> dict[str, bytes] | None:
        feed = decode_trip_updates(body)
        if feed.timestamp < self._newest_trip_updates:
            return None  # a CDN can hand back an older copy than the one stored
        self._newest_trip_updates = feed.timestamp
        self._poll_now = feed
        return pack_trips(feed.timestamp, {trip_id: shapes.trip(update) for trip_id, update in feed.trips.items()})

    def _alerts(self, body: bytes) -> dict[str, bytes]:
        feed = decode_alerts(body)
        return {ALERTS_KEY: pack({"as_of": feed.timestamp, "alerts": shapes.alerts(feed)})}

    def _pack_version(self, body: bytes) -> dict[str, bytes]:
        self._version = parse_version(body)
        return {VERSION_KEY: str(self._version).encode("ascii")}

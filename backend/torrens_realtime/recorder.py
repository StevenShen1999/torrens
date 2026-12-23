"""Records how late each trip ran at each stop.

The feed never says "arrived". A stop simply leaves a trip's list once the
vehicle has passed it. So the recorder watches consecutive polls:

    a stop was listed in the last poll and is not listed now
    and its last predicted arrival was at most 120 s after that poll
        -> that prediction, minus the timetabled arrival, is the stop's delay

The second condition matters when a trip vanishes mid-route: its far-ahead
predictions are not arrivals, and are dropped.

A trip is written to the history table once, when it leaves the feed. Until
then its delays are held here, and carried between polls in one state item so
they survive a new copy of the poller.
"""

import zlib
from typing import NamedTuple

from .adelaide import add_days, service_day_at, service_day_zero
from .gtfsrt import Feed, StopTime
from .history import MAX_DELAY_SECONDS, DayRecord, HistoryStore, _get, _put, merged, pack_stops, unpack_stops
from .store import StoreError
from .timetable import Timetable, TripPlan

# A stop that left the list counts as passed only if its last prediction was no
# further ahead than this, measured from the poll that last listed it.
IMMINENT_SECONDS = 120
STATE_FORMAT = 1
# Finished trips whose write failed are tried again on later polls. Beyond this
# many, the oldest are given up, so the state item cannot grow without end.
PENDING_HELD = 2000


class Outcome(NamedTuple):
    """What one poll did, for the log line."""

    passed: int  # stops whose delay was taken in this poll
    written: int  # trips written to the history table
    open: int  # trips still running that have delays held
    failed: int  # trips whose write failed and will be tried again


class _Open:
    """A trip that is in the feed, or was at the last poll."""

    __slots__ = ("plan", "day", "seen", "done")

    def __init__(self, plan: TripPlan, day: int):
        self.plan = plan
        self.day = day
        self.seen: dict[int, int] = {}  # seq -> the arrival predicted at the last poll
        self.done: dict[int, int] = {}  # seq -> delay, for stops that have passed

    def record(self, trip_id: str, feed_version: int) -> DayRecord:
        stops = {seq: (self.plan.stops[seq], delay) for seq, delay in self.done.items()}
        return DayRecord(trip_id, self.day, feed_version, self.plan.route, stops)


class Recorder:
    def __init__(self, history: HistoryStore):
        self._history = history
        self._feed_version: int | None = None
        self._as_of = 0  # the header timestamp of the last poll observed
        self._open: dict[str, _Open] = {}
        self._pending: list[DayRecord] = []

    @property
    def feed_version(self) -> int | None:
        """The static feed version the held observations belong to."""
        return self._feed_version

    def observe(self, feed: Feed, timetable: Timetable) -> Outcome:
        """Takes one poll. Must be given every poll, in order."""
        finished: list[DayRecord] = []
        if self._feed_version != timetable.feed_version:
            # What is held was measured against another timetable, whose trip ids
            # and stop numbers mean something else: write it as it stands.
            finished = self._close_all()
            self._feed_version = timetable.feed_version
        listed = _listed(feed, timetable)
        today = service_day_at(feed.timestamp)
        passed = 0

        for trip_id, trip in list(self._open.items()):
            now = listed.get(trip_id, {})
            zero = service_day_zero(trip.day)
            for seq, arrival in trip.seen.items():
                if seq in now or arrival - self._as_of > IMMINENT_SECONDS:
                    continue
                delay = arrival - (zero + trip.plan.arrivals[seq])
                if abs(delay) <= MAX_DELAY_SECONDS:
                    trip.done[seq] = delay
                    passed += 1
            if not now:  # the trip has left the feed
                del self._open[trip_id]
                if trip.done:
                    finished.append(trip.record(trip_id, timetable.feed_version))

        for trip_id, now in listed.items():
            trip = self._open.get(trip_id)
            if trip is None:
                plan = timetable.trip(trip_id)
                trip = self._open[trip_id] = _Open(plan, _service_day(plan, now, today))
            for seq in now:
                trip.done.pop(seq, None)  # listed again: it had not passed after all
            trip.seen = now

        self._as_of = feed.timestamp
        return self._write(finished, passed)

    def stop(self) -> Outcome:
        """Recording cannot go on: there is no timetable, or it is not upstream's
        version. Writes what is held for the trips still running, as it
        stands, and starts again from nothing when recording resumes."""
        finished = self._close_all()
        self._feed_version = None
        return self._write(finished, 0)

    def _close_all(self) -> list[DayRecord]:
        version = self._feed_version or 0
        finished = [trip.record(trip_id, version) for trip_id, trip in self._open.items() if trip.done]
        self._open.clear()
        self._as_of = 0
        return finished

    # The state carried between polls ------------------------------------------------

    def state(self) -> bytes:
        """What a new copy of the poller needs to go on: the delays held for
        running trips, and finished trips still waiting to be written. The last
        poll's predictions are not here; they are in the feed table already.

        Packed small, because it is written with every poll: for each trip its
        id, its day and its delays in seq order, each delay as the difference
        from the one before, then compressed.
        """
        out = bytearray()
        held = {trip_id: trip for trip_id, trip in self._open.items() if trip.done and _plain_number(trip_id)}
        for number in (STATE_FORMAT, self._feed_version or 0, self._as_of, len(held)):
            _put(out, number)
        for trip_id, trip in held.items():
            _put(out, int(trip_id))
            _put(out, trip.day)
            _put(out, len(trip.done))
            before_seq, before_delay = -1, 0
            for seq in sorted(trip.done):
                _put(out, seq - before_seq - 1)
                _put(out, _zigzag(trip.done[seq] - before_delay))
                before_seq, before_delay = seq, trip.done[seq]
        waiting = [record for record in self._pending if _plain_number(record.trip_id)]
        _put(out, len(waiting))
        for record in waiting:
            route = record.route.encode("utf-8")
            for number in (int(record.trip_id), record.day, record.feed, len(route)):
                _put(out, number)
            out += route
            packed = pack_stops(record.stops)
            _put(out, len(packed))
            out += packed
        return zlib.compress(bytes(out), 6)

    def restore(self, state: bytes | None, last_poll: Feed | None, timetable: Timetable) -> None:
        """Picks up where the last copy of the poller stopped.

        `last_poll` is the poll that copy stored in the feed table; `state` is
        the state it stored with it. Either may be missing or unusable, and
        then that part starts empty.
        """
        self._open.clear()
        self._pending = []
        self._feed_version = timetable.feed_version
        self._as_of = 0
        try:
            feed_version, done, self._pending = _unpack_state(state) if state else (None, {}, [])
        except (ValueError, IndexError, zlib.error, UnicodeDecodeError):
            feed_version, done, self._pending = None, {}, []
        if feed_version != timetable.feed_version:
            done = {}  # held under another timetable
        if last_poll is not None:
            self._as_of = last_poll.timestamp
        listed = _listed(last_poll, timetable) if last_poll is not None else {}
        today = service_day_at(self._as_of)
        for trip_id in {*listed, *done}:
            plan = timetable.trip(trip_id)
            if plan is None:
                continue
            seen = listed.get(trip_id, {})
            day, held_done = done.get(trip_id, (None, {}))
            trip = self._open[trip_id] = _Open(plan, day if day is not None else _service_day(plan, seen, today))
            trip.seen = seen
            trip.done = {seq: delay for seq, delay in held_done.items() if seq < len(plan.stops) and seq not in seen}

    # ---------------------------------------------------------------------------------

    def _write(self, finished: list[DayRecord], passed: int) -> Outcome:
        waiting = self._pending + finished
        self._pending = []
        written = 0
        for index, record in enumerate(waiting):
            try:
                if not self._history.add(record):
                    # The trip was written earlier today and has come back: join the two.
                    earlier = self._history.get(record.trip_id, record.day)
                    self._history.replace(merged(earlier, record) if earlier is not None else record)
                written += 1
            except StoreError:
                # The table is not answering: keep this and the rest for the next poll.
                self._pending = waiting[index:][-PENDING_HELD:]
                break
        return Outcome(passed, written, sum(1 for trip in self._open.values() if trip.done), len(self._pending))


def _plain_number(trip_id: str) -> bool:
    """True for a trip id the state can carry as a number and get back unchanged."""
    return trip_id.isascii() and trip_id.isdigit() and len(trip_id) <= 18 and str(int(trip_id)) == trip_id


def _zigzag(number: int) -> int:
    return (number << 1) ^ (number >> 63)


def _unpack_state(state: bytes) -> tuple[int, dict[str, tuple[int, dict[int, int]]], list[DayRecord]]:
    """The feed version, the held delays of running trips and the waiting records."""
    raw = zlib.decompress(state)
    at = 0

    def take() -> int:
        nonlocal at
        number, at = _get(raw, at)
        return number

    if take() != STATE_FORMAT:
        raise ValueError("a state format this code does not read")
    feed_version = take()
    take()  # the time of the poll the state was written with
    trips = take()
    done: dict[str, tuple[int, dict[int, int]]] = {}
    for _ in range(trips):
        trip_id, day, count = str(take()), take(), take()
        seq, delay, held = -1, 0, {}
        for _ in range(count):
            seq += take() + 1
            step = take()
            delay += (step >> 1) ^ -(step & 1)
            held[seq] = delay
        done[trip_id] = (day, held)
    pending = []
    for _ in range(take()):
        trip_id, day, feed, length = str(take()), take(), take(), take()
        route = raw[at : at + length].decode("utf-8")
        at += length
        length = take()
        if at + length > len(raw):
            raise ValueError("the state is cut short")
        pending.append(DayRecord(trip_id, day, feed, route, unpack_stops(raw[at : at + length])))
        at += length
    return feed_version, done, pending


def _listed(feed: Feed, timetable: Timetable) -> dict[str, dict[int, int]]:
    """For each trip the timetable knows: seq -> predicted arrival, for the stops
    the poll lists with an arrival time."""
    listed = {}
    for trip_id, update in feed.trips.items():
        plan = timetable.trip(trip_id)
        if plan is None:
            continue
        seen = {seq: stop.arrival for seq, stop in match(plan.stops, update.stops) if stop.arrival is not None}
        if seen:
            listed[trip_id] = seen
    return listed


def match(plan_stops: tuple[int, ...], live: tuple[StopTime, ...]) -> list[tuple[int, StopTime]]:
    """Pairs each live stop with its position in the trip's timetable.

    Stops are matched by stop id, in order: the bundle numbers stops from 0 and
    the feed does not. Where a trip calls at the same stop twice, the feed's
    own sequence number decides which call is meant. A live stop the timetable
    does not have at or after the last match is left out.
    """
    matched = []
    cursor = 0
    last = len(plan_stops) - 1
    for stop in live:
        if stop.stop_id is None or not (stop.stop_id.isascii() and stop.stop_id.isdigit()):
            continue
        stop_id = int(stop.stop_id)
        try:
            place = plan_stops.index(stop_id, cursor)
        except ValueError:
            continue
        if stop.seq is not None:
            # The feed counts from 1 and calls the last stop 999.
            hint = last if stop.seq == 999 else stop.seq - 1
            later = place
            while abs(later - hint) > 0:  # is a later call at this stop nearer the feed's number?
                try:
                    later = plan_stops.index(stop_id, later + 1)
                except ValueError:
                    break
                if abs(later - hint) < abs(place - hint):
                    place = later
        matched.append((place, stop))
        cursor = place + 1
    return matched


def _service_day(plan: TripPlan, seen: dict[int, int], today: int) -> int:
    """Today or yesterday in Adelaide: whichever puts the trip's first listed
    stop nearest its timetabled time. A trip that started before midnight
    belongs to yesterday's service day."""
    seq = min(seen)
    return min(
        (today, add_days(today, -1)),
        key=lambda day: abs(seen[seq] - (service_day_zero(day) + plan.arrivals[seq])),
    )

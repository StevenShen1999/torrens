"""The recorder: which predictions become recorded delays, and when a trip is written."""

import calendar
import os
import tempfile
import unittest

from tests import bundle, pb
from tests.bundle import DAY, NOW, PATTERNS, T, TIMINGS, TRIPS, ZERO
from tests.fakes import MemoryHistory
from torrens_realtime.adelaide import service_day_zero
from torrens_realtime.gtfsrt import StopTime, decode_trip_updates
from torrens_realtime.history import DayRecord
from torrens_realtime.recorder import IMMINENT_SECONDS, PENDING_HELD, Outcome, Recorder, match
from torrens_realtime.timetable import Timetable


def scheduled(trip_id: int, seq: int, day: int = DAY) -> int:
    """When the timetable has this trip at this stop, in Unix seconds."""
    _, timing, start = TRIPS[trip_id]
    return service_day_zero(day) + start + TIMINGS[timing][1][seq]


def listing(trip_id: int, first: int = 0, late: int | dict = 0, day: int = DAY, last: int | None = None, feed_seq=None) -> bytes:
    """A trip update that lists the trip's stops from position `first` on, each
    predicted `late` seconds after its timetabled time (or per position, from a dict).

    The feed numbers stops from 1 and calls a trip's last stop 999.
    """
    stops = PATTERNS[TIMINGS[TRIPS[trip_id][1]][0]]
    end = len(stops) - 1 if last is None else last
    listed = []
    for seq in range(first, end + 1):
        delay = late.get(seq, 0) if isinstance(late, dict) else late
        number = feed_seq(seq) if feed_seq else (999 if seq == len(stops) - 1 else seq + 1)
        listed.append(pb.stop(number, str(stops[seq]), arrival=scheduled(trip_id, seq, day) + delay))
    return pb.trip(str(trip_id), listed)


def poll(as_of: int, *trips: bytes):
    return decode_trip_updates(pb.feed(as_of, list(trips)))


class RecorderTestCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.folder.cleanup)
        bundle.build_sqlite(os.path.join(cls.folder.name, "1734.sqlite"), 1734)
        bundle.build_sqlite(os.path.join(cls.folder.name, "1735.sqlite"), 1735)
        cls.timetable = Timetable(os.path.join(cls.folder.name, "1734.sqlite"))
        cls.next_timetable = Timetable(os.path.join(cls.folder.name, "1735.sqlite"))

    def setUp(self):
        self.history = MemoryHistory()
        self.recorder = Recorder(self.history)

    def see(self, as_of: int, *trips: bytes, recorder: Recorder | None = None) -> Outcome:
        return (recorder or self.recorder).observe(poll(as_of, *trips), self.timetable)

    def held(self, trip_id: int) -> dict[int, int]:
        """The delays held for a trip that is still running."""
        return dict(self.recorder._open[str(trip_id)].done)


class FinalisationTests(RecorderTestCase):
    def test_a_stop_that_leaves_the_list_is_recorded_with_its_last_prediction(self):
        self.see(T - 30, listing(5001, late=45))
        outcome = self.see(T + 30, listing(5001, first=1, late=45))

        self.assertEqual(self.held(5001), {0: 45})
        self.assertEqual(outcome, Outcome(passed=1, written=0, open=1, failed=0))
        self.assertEqual(self.history.adds, [])  # nothing is written while the trip runs

    def test_early_is_negative(self):
        self.see(T - 90, listing(5001, late=-40))
        self.see(T - 30, listing(5001, first=1, late=-40))

        self.assertEqual(self.held(5001), {0: -40})

    def test_the_first_poll_records_nothing(self):
        outcome = self.see(T, listing(5001, first=2))

        self.assertEqual(outcome, Outcome(passed=0, written=0, open=0, failed=0))
        self.assertEqual(self.held(5001), {})  # stops that passed before the first poll are unknown

    def test_a_prediction_that_changes_between_polls_the_last_one_counts(self):
        self.see(T - 60, listing(5001, late=45))
        self.see(T, listing(5001, late=70))
        self.see(T + 60, listing(5001, late={0: 95, 1: 95, 2: 80, 3: 80, 4: 80}))
        self.see(T + 120, listing(5001, first=1, late=100))

        self.assertEqual(self.held(5001), {0: 95})

    def test_a_trip_that_ends_is_written_once_with_every_stop_it_passed(self):
        late = {0: 30, 1: 40, 2: 50, 3: 60, 4: 70}
        as_of = T - 30
        outcomes = []
        for first in range(6):  # 0..4 list the trip from that stop; 5 lists nothing
            trips = [listing(5001, first=first, late=late)] if first < 5 else []
            outcomes.append(self.see(as_of, *trips))
            as_of = scheduled(5001, min(first + 1, 4)) + 10  # the next poll: the next stop is due within 2 minutes

        self.assertEqual(self.history.adds, [("5001", DAY)])
        self.assertEqual(
            self.history.records[("5001", DAY)],
            DayRecord("5001", DAY, 1734, "GAW", {0: (100, 30), 1: (101, 40), 2: (102, 50), 3: (103, 60), 4: (104, 70)}),
        )
        self.assertEqual(outcomes[-1], Outcome(passed=1, written=1, open=0, failed=0))
        self.assertNotIn("5001", self.recorder._open)

    def test_a_trip_listed_with_no_stops_has_ended(self):
        self.see(T + 590, listing(5001, first=4, late=20))
        self.see(T + 650, pb.trip("5001", []))

        self.assertEqual(self.history.delays("5001", DAY), {4: 20})

    def test_a_trip_that_vanishes_mid_route_records_only_the_stop_it_was_about_to_reach(self):
        # Stop 1 is due in 90 s; stops 2 to 4 are three to eight minutes away.
        self.see(T + 30, listing(5001, first=1))
        outcome = self.see(T + 90)

        self.assertEqual(outcome, Outcome(passed=1, written=1, open=0, failed=0))
        self.assertEqual(self.history.delays("5001", DAY), {1: 0})

    def test_a_trip_that_vanishes_with_everything_far_ahead_is_not_written(self):
        self.see(T - 600, listing(5001))  # the first stop is ten minutes away
        outcome = self.see(T - 540)

        self.assertEqual(outcome, Outcome(passed=0, written=0, open=0, failed=0))
        self.assertEqual(self.history.adds, [])

    def test_a_stop_missing_from_one_poll_and_back_in_the_next_is_not_recorded_twice(self):
        self.see(T - 30, listing(5001, late=45))
        self.see(T + 30, listing(5001, first=1, late=45))
        self.assertEqual(self.held(5001), {0: 45})

        self.see(T + 90, listing(5001, late={0: 200, 1: 150, 2: 150, 3: 150, 4: 150}))  # stop 0 is back
        self.assertEqual(self.held(5001), {})  # it had not passed after all

        self.see(T + 150, listing(5001, first=1, late=150))
        self.assertEqual(self.held(5001), {0: 200})

    def test_a_stop_that_comes_back_and_then_vanishes_far_ahead_stays_unrecorded(self):
        self.see(T - 30, listing(5001, late=45))
        self.see(T + 30, listing(5001, first=1, late=45))
        self.see(T + 90, listing(5001, late=3000))  # everything pushed 50 minutes out
        self.see(T + 150)

        self.assertEqual(self.history.adds, [])

    def test_two_trips_are_kept_apart(self):
        self.see(T - 30, listing(5001, late=45), listing(5002, late=-20))
        outcome = self.see(T + 30, listing(5001, first=1, late=45), listing(5002, first=1, late=-20))

        self.assertEqual((self.held(5001), self.held(5002)), ({0: 45}, {0: -20}))
        self.assertEqual(outcome.passed, 2)

    def test_the_same_poll_twice_changes_nothing(self):
        self.see(T - 30, listing(5001, late=45))
        self.see(T + 30, listing(5001, first=1, late=45))
        again = self.see(T + 30, listing(5001, first=1, late=45))

        self.assertEqual(again, Outcome(passed=0, written=0, open=1, failed=0))
        self.assertEqual(self.held(5001), {0: 45})


class LimitTests(RecorderTestCase):
    def passed_with(self, ahead: int) -> dict[int, int]:
        """Stop 0 was last predicted `ahead` seconds after the poll that listed it."""
        as_of = scheduled(5001, 0) - ahead
        self.see(as_of, listing(5001))
        self.see(as_of + 60, listing(5001, first=1))
        return self.held(5001)

    def test_a_prediction_120_seconds_ahead_counts_as_an_arrival(self):
        self.assertEqual(IMMINENT_SECONDS, 120)
        self.assertEqual(self.passed_with(120), {0: 0})

    def test_a_prediction_121_seconds_ahead_does_not(self):
        self.assertEqual(self.passed_with(121), {})

    def test_a_prediction_already_in_the_past_counts(self):
        self.assertEqual(self.passed_with(-5), {0: 0})

    def delay_of(self, late: int) -> dict[int, int]:
        as_of = scheduled(5001, 0) + late - 30
        self.see(as_of, listing(5001, late=late))
        self.see(as_of + 60, listing(5001, first=1, late=late))
        return self.held(5001)

    def test_three_hours_late_is_kept(self):
        self.assertEqual(self.delay_of(10_800), {0: 10_800})

    def test_a_second_more_than_three_hours_late_is_discarded(self):
        self.assertEqual(self.delay_of(10_801), {})

    def test_three_hours_early_is_kept(self):
        self.assertEqual(self.delay_of(-10_800), {0: -10_800})

    def test_a_second_more_than_three_hours_early_is_discarded(self):
        self.assertEqual(self.delay_of(-10_801), {})

    def test_a_stop_with_no_arrival_time_is_not_recorded(self):
        departing = pb.trip("5001", [pb.stop(1, "100", departure=T + 20), pb.stop(2, "101", arrival=T + 120)])
        self.see(T - 30, departing)
        self.see(T + 30, listing(5001, first=1))

        self.assertEqual(self.held(5001), {})

    def test_a_trip_the_timetable_does_not_have_is_ignored(self):
        unknown = pb.trip("777", [pb.stop(1, "100", arrival=T + 20)])
        outcome = self.see(T - 30, unknown, listing(5001, late=45))
        self.see(T + 30, listing(5001, first=1, late=45))

        self.assertEqual(outcome.open, 0)
        self.assertEqual(list(self.recorder._open), ["5001"])
        self.assertEqual(self.history.adds, [])


class MatchingTests(RecorderTestCase):
    def live(self, *stops) -> tuple:
        return tuple(StopTime(seq, stop_id, T, None, 0) for seq, stop_id in stops)

    def places(self, plan: tuple, *stops) -> list[int]:
        return [place for place, _ in match(plan, self.live(*stops))]

    def test_stops_are_matched_by_stop_id_not_by_the_feeds_numbers(self):
        plan = (100, 101, 102, 103, 104)

        self.assertEqual(self.places(plan, (1, "100"), (2, "101"), (3, "102"), (4, "103"), (999, "104")), [0, 1, 2, 3, 4])
        # The feed left a stop out and numbered the rest one lower.
        self.assertEqual(self.places(plan, (1, "100"), (2, "102"), (3, "103"), (4, "104")), [0, 2, 3, 4])
        self.assertEqual(self.places(plan, (40, "102"), (41, "103")), [2, 3])

    def test_a_loop_the_second_call_at_a_stop_is_told_from_the_first_by_the_feeds_number(self):
        loop = (200, 201, 202, 200, 203)

        self.assertEqual(self.places(loop, (1, "200"), (2, "201"), (3, "202"), (4, "200"), (999, "203")), [0, 1, 2, 3, 4])
        self.assertEqual(self.places(loop, (4, "200"), (999, "203")), [3, 4])  # the vehicle is past the first call
        self.assertEqual(self.places(loop, (1, "200"), (2, "201")), [0, 1])
        self.assertEqual(self.places(loop, (3, "200"), (4, "203")), [3, 4])  # numbered one lower: still the nearer call

    def test_a_loop_without_feed_numbers_takes_the_first_call_still_ahead(self):
        loop = (200, 201, 202, 200, 203)

        self.assertEqual(self.places(loop, (None, "200"), (None, "203")), [0, 4])
        self.assertEqual(self.places(loop, (None, "202"), (None, "200"), (None, "203")), [2, 3, 4])

    def test_a_loop_ending_where_it_began(self):
        circle = (300, 301, 302, 300)

        self.assertEqual(self.places(circle, (1, "300"), (2, "301"), (3, "302"), (999, "300")), [0, 1, 2, 3])
        self.assertEqual(self.places(circle, (999, "300")), [3])

    def test_stops_the_timetable_does_not_have_are_left_out(self):
        plan = (100, 101, 102, 103, 104)

        self.assertEqual(self.places(plan, (1, "100"), (2, "999"), (3, "102"), (4, "PLAT-A"), (5, None), (6, "104")), [0, 2, 4])
        self.assertEqual(self.places(plan, (1, "102"), (2, "100")), [2])  # out of order: not matched backwards
        self.assertEqual(self.places(plan), [])

    def test_the_second_call_of_a_loop_is_recorded_at_its_own_place(self):
        # The loop trip, with the vehicle between its third stop and the second call at stop 200.
        self.see(T + 250, listing(5002, first=3, late=25))
        self.see(T + 330, listing(5002, first=4, late=25))

        self.assertEqual(self.held(5002), {3: 25})  # not seq 0, the first call at stop 200

    def test_the_whole_loop_is_recorded_in_order(self):
        as_of = T - 30
        for first in range(6):
            trips = [listing(5002, first=first, late=10 * first)] if first < 5 else []
            self.see(as_of, *trips)
            as_of += 100

        record = self.history.records[("5002", DAY)]
        self.assertEqual(record.route, "GLNELG")
        self.assertEqual(record.stops, {0: (200, 0), 1: (201, 10), 2: (202, 20), 3: (200, 30), 4: (203, 40)})

    def test_a_trip_whose_feed_numbers_run_one_lower_is_still_recorded_at_the_bundles_places(self):
        one_lower = listing(5001, first=2, late=15, feed_seq=lambda seq: seq)  # the bundle's 2 is the feed's 2, not 3
        self.see(T + 250, one_lower)
        self.see(T + 310, listing(5001, first=3, late=15, feed_seq=lambda seq: seq))

        self.assertEqual(self.held(5001), {2: 15})


class ServiceDayTests(RecorderTestCase):
    def day_of(self, trip_id: int) -> int:
        return self.recorder._open[str(trip_id)].day

    def test_a_daytime_trip_belongs_to_today(self):
        self.see(T - 30, listing(5001))

        self.assertEqual(self.day_of(5001), DAY)

    def test_a_trip_timetabled_after_24_hours_belongs_to_the_day_before(self):
        # 24:10 on the 15th's timetable is ten past midnight on the 16th.
        due = ZERO + 87_000
        self.see(due - 30, listing(5004, late=20))
        self.see(due + 30, listing(5004, first=1, late=20))

        self.assertEqual(self.day_of(5004), DAY)
        self.assertEqual(self.held(5004), {0: 20})

    def test_a_trip_just_after_midnight_on_its_own_timetable_belongs_to_the_new_day(self):
        # 00:10 on the 16th's timetable: the same moment as the trip above.
        due = ZERO + 87_000
        self.see(due - 30, listing(5006, late=20, day=20270116))
        self.see(due + 30, listing(5006, first=1, late=20, day=20270116))

        self.assertEqual(self.day_of(5006), 20270116)
        self.assertEqual(self.held(5006), {0: 20})

    def test_a_trip_that_runs_across_midnight_keeps_the_day_it_started_on(self):
        # Leaves at 23:50; its last stop is due at 00:00.
        self.see(ZERO + 85_790, listing(5005, late=30))
        self.assertEqual(self.day_of(5005), DAY)
        for first, as_of in ((1, ZERO + 85_900), (2, ZERO + 86_080), (3, ZERO + 86_260), (4, ZERO + 86_390)):
            self.see(as_of, listing(5005, first=first, late=30))  # the last of these is after midnight
        self.see(ZERO + 86_460)

        self.assertEqual(self.history.records[("5005", DAY)].stops, {seq: (100 + seq, 30) for seq in range(5)})
        self.assertNotIn(("5005", 20270116), self.history.records)

    def test_first_seen_after_midnight_a_trip_from_before_midnight_still_gets_its_own_day(self):
        self.see(ZERO + 86_400 + 30, listing(5005, first=3, late=240))  # 00:00:30 on the 16th

        self.assertEqual(self.day_of(5005), DAY)

    def test_a_very_late_trip_is_not_given_tomorrows_day(self):
        # Two and a half hours late at 23:00: nearer today's timetable than yesterday's.
        self.see(ZERO + 82_800 - 30, listing(5001, late=82_800 - NOW))

        self.assertEqual(self.day_of(5001), DAY)

    def test_on_the_day_the_clocks_go_forward(self):
        noon = calendar.timegm((2026, 10, 4, 1, 30, 0))  # 12:00 daylight time on Sunday 4 October 2026
        self.assertEqual(scheduled(5007, 0, 20261004), noon)

        self.see(noon - 30, listing(5007, late=60, day=20261004))
        self.see(noon + 60, listing(5007, first=1, late=60, day=20261004))

        self.assertEqual(self.day_of(5007), 20261004)
        self.assertEqual(self.held(5007), {0: 60})

    def test_the_night_before_the_clocks_go_forward(self):
        # 24:10 on Saturday 3 October's timetable: 00:10 on Sunday, before the clocks change at 2 am.
        due = calendar.timegm((2026, 10, 3, 14, 40, 0))
        self.assertEqual(scheduled(5004, 0, 20261003), due)

        self.see(due - 30, listing(5004, late=15, day=20261003))
        self.see(due + 45, listing(5004, first=1, late=15, day=20261003))

        self.assertEqual(self.day_of(5004), 20261003)
        self.assertEqual(self.held(5004), {0: 15})

    def test_on_the_day_the_clocks_go_back(self):
        noon = calendar.timegm((2027, 4, 4, 2, 30, 0))  # 12:00 standard time on Sunday 4 April 2027
        self.assertEqual(scheduled(5007, 0, 20270404), noon)

        self.see(noon - 30, listing(5007, late=-45, day=20270404))
        self.see(noon + 30, listing(5007, first=1, late=-45, day=20270404))

        self.assertEqual(self.day_of(5007), 20270404)
        self.assertEqual(self.held(5007), {0: -45})


class WritingTests(RecorderTestCase):
    def run_trip(self, trip_id: int = 5001, first: int = 0, late: int = 30, start: int | None = None, recorder=None) -> int:
        """Polls a trip from stop `first` to its end. Returns the time of the last poll."""
        as_of = (scheduled(trip_id, first) - 30) if start is None else start
        for at in range(first, 6):
            trips = [listing(trip_id, first=at, late=late)] if at < 5 else []
            self.see(as_of, *trips, recorder=recorder)
            as_of = scheduled(trip_id, min(at + 1, 4)) + late + 5
        return as_of

    def test_one_write_for_one_trip(self):
        self.run_trip()

        self.assertEqual((self.history.adds, self.history.gets, self.history.replaces), ([("5001", DAY)], [], []))

    def test_a_trip_that_reappears_is_merged_into_its_record(self):
        self.see(T - 30, listing(5001, late=30))
        self.see(T + 40, listing(5001, first=1, late=30))
        self.see(T + 100)  # gone for one poll: written with stops 0 and 1
        self.assertEqual(self.history.delays("5001", DAY), {0: 30, 1: 30})

        self.run_trip(first=2, late=50)  # back, and it runs to its end

        self.assertEqual(self.history.adds, [("5001", DAY), ("5001", DAY)])
        self.assertEqual((self.history.gets, self.history.replaces), ([("5001", DAY)], [("5001", DAY)]))
        self.assertEqual(self.history.delays("5001", DAY), {0: 30, 1: 30, 2: 50, 3: 50, 4: 50})

    def test_a_stop_recorded_again_after_a_reappearance_keeps_the_later_delay(self):
        self.see(T - 30, listing(5001, late=30))
        self.see(T + 40)  # written with stop 0 at +30
        self.run_trip(late=75, start=T + 100)  # the whole trip again, later

        self.assertEqual(self.history.delays("5001", DAY)[0], 75)

    def test_the_same_trip_on_another_day_is_another_record(self):
        self.run_trip(5007, late=10)
        for at in range(6):
            trips = [listing(5007, first=at, late=20, day=20270116)] if at < 5 else []
            self.see(scheduled(5007, min(at, 4), 20270116) - 25, *trips)

        self.assertEqual(sorted(self.history.records), [("5007", DAY), ("5007", 20270116)])
        self.assertEqual(self.history.delays("5007", 20270116), {seq: 20 for seq in range(4)} | {4: 20})

    def test_a_failed_write_is_kept_and_tried_again_on_the_next_poll(self):
        self.history.fail = True
        self.see(T - 30, listing(5001, late=30))
        failed = self.see(T + 40)

        self.assertEqual(failed, Outcome(passed=1, written=0, open=0, failed=1))
        self.assertEqual(self.history.records, {})

        self.history.fail = False
        recovered = self.see(T + 100)

        self.assertEqual(recovered, Outcome(passed=0, written=1, open=0, failed=0))
        self.assertEqual(self.history.delays("5001", DAY), {0: 30})

    def test_a_failed_merge_is_tried_again_too(self):
        self.see(T - 30, listing(5001, late=30))
        self.see(T + 40)
        self.see(T + 100, listing(5001, first=1, late=30))
        original_get = self.history.get
        self.history.get = lambda trip_id, day: (_ for _ in ()).throw(__import__("torrens_realtime.store", fromlist=["StoreError"]).StoreError("no"))
        self.assertEqual(self.see(T + 160).failed, 1)

        self.history.get = original_get
        self.assertEqual(self.see(T + 220).written, 1)
        self.assertEqual(self.history.delays("5001", DAY), {0: 30, 1: 30})

    def test_trips_that_cannot_be_written_do_not_pile_up_without_end(self):
        self.history.fail = True
        self.recorder._pending = [DayRecord(str(n), DAY, 1734, "GAW", {0: (100, 1)}) for n in range(PENDING_HELD + 50)]
        self.see(T)

        self.assertEqual(len(self.recorder._pending), PENDING_HELD)
        self.assertEqual(self.recorder._pending[-1].trip_id, str(PENDING_HELD + 49))  # the newest are kept


class ColdStartTests(RecorderTestCase):
    POLLS = [
        (T - 30, lambda: [listing(5001, late=40), listing(5002, late=-15), listing(5003, first=18, late=200)]),
        (T + 50, lambda: [listing(5001, first=1, late=40), listing(5002, first=1, late=-15), listing(5003, first=19, late=200)]),
        (T + 170, lambda: [listing(5001, first=2, late=55), listing(5002, first=2, late=-15), listing(5003, first=20, late=210)]),
        (T + 260, lambda: [listing(5001, first=2, late=55), listing(5002, first=3, late=-10), listing(5003, first=21, late=210)]),
        (T + 370, lambda: [listing(5001, first=3, late=55), listing(5002, first=4, late=-10), listing(5003, first=22, late=220)]),
        (T + 450, lambda: [listing(5001, first=3, late=55), listing(5003, first=23, late=220)]),
        (T + 560, lambda: [listing(5001, first=4, late=60), listing(5003, first=24, late=220)]),
        (T + 680, lambda: [listing(5003, first=25, late=230)]),
    ]

    def run_all(self, restart_after: int | None = None):
        """Runs the polls. With `restart_after`, a new recorder takes over after
        that many polls, given only the state and the last poll, as a new copy
        of the poller would be."""
        history = MemoryHistory()
        recorder = Recorder(history)
        for index, (as_of, trips) in enumerate(self.POLLS):
            if index == restart_after:
                state = recorder.state()
                last_as_of, last_trips = self.POLLS[index - 1]
                recorder = Recorder(history)
                recorder.restore(state, poll(last_as_of, *last_trips()), self.timetable)
            recorder.observe(poll(as_of, *trips()), self.timetable)
        return history, recorder

    def test_a_new_copy_carries_on_as_if_nothing_had_happened(self):
        expected, straight = self.run_all()
        self.assertEqual(sorted(expected.records), [("5001", DAY), ("5002", DAY)])
        self.assertEqual(expected.delays("5001", DAY), {0: 40, 1: 40, 2: 55, 3: 55, 4: 60})

        for restart_after in range(1, len(self.POLLS)):
            with self.subTest(restart_after=restart_after):
                history, recorder = self.run_all(restart_after)
                self.assertEqual(history.records, expected.records)
                self.assertEqual(history.adds, expected.adds)  # still one write per trip
                self.assertEqual(
                    {trip: (o.day, o.done, o.seen) for trip, o in recorder._open.items()},
                    {trip: (o.day, o.done, o.seen) for trip, o in straight._open.items()},
                )

    def test_the_state_is_small_and_holds_no_predictions(self):
        _, recorder = self.run_all()

        self.assertLess(len(recorder.state()), 100)

    def test_without_the_state_a_new_copy_loses_what_was_held_and_nothing_else(self):
        last_as_of, last_trips = self.POLLS[3]
        recorder = Recorder(self.history)
        recorder.restore(None, poll(last_as_of, *last_trips()), self.timetable)
        for as_of, trips in self.POLLS[4:]:
            recorder.observe(poll(as_of, *trips()), self.timetable)

        self.assertEqual(self.history.delays("5001", DAY), {2: 55, 3: 55, 4: 60})  # stops 0 and 1 were only in the state

    def test_without_the_last_poll_a_new_copy_keeps_what_was_held(self):
        straight, _ = self.run_all()
        history = MemoryHistory()
        first = Recorder(history)
        for as_of, trips in self.POLLS[:4]:
            first.observe(poll(as_of, *trips()), self.timetable)
        second = Recorder(history)
        second.restore(first.state(), None, self.timetable)
        for as_of, trips in self.POLLS[4:]:
            second.observe(poll(as_of, *trips()), self.timetable)

        # The stop that passed during the restart is missing; the rest is there.
        self.assertEqual(history.delays("5001", DAY), {0: 40, 1: 40, 3: 55, 4: 60})
        self.assertEqual(straight.delays("5001", DAY), {0: 40, 1: 40, 2: 55, 3: 55, 4: 60})

    def test_a_trip_that_ended_during_the_restart_is_still_written(self):
        history = MemoryHistory()
        first = Recorder(history)
        for as_of, trips in self.POLLS[:5]:
            first.observe(poll(as_of, *trips()), self.timetable)
        second = Recorder(history)
        second.restore(first.state(), poll(self.POLLS[4][0], *self.POLLS[4][1]()), self.timetable)
        second.observe(poll(T + 5000), self.timetable)  # much later: every trip is gone

        # Stops 0 to 3 were held in the state; stop 4 was about to be reached in the last poll.
        self.assertEqual(history.delays("5002", DAY), {0: -15, 1: -15, 2: -15, 3: -10, 4: -10})

    def test_trips_waiting_to_be_written_survive_too(self):
        history = MemoryHistory()
        history.fail = True
        first = Recorder(history)
        first.observe(poll(T - 30, listing(5001, late=30)), self.timetable)
        first.observe(poll(T + 40), self.timetable)
        self.assertEqual(history.records, {})

        history.fail = False
        second = Recorder(history)
        second.restore(first.state(), poll(T + 40), self.timetable)
        outcome = second.observe(poll(T + 100), self.timetable)

        self.assertEqual(outcome.written, 1)
        self.assertEqual(history.records[("5001", DAY)], DayRecord("5001", DAY, 1734, "GAW", {0: (100, 30)}))

    def test_a_state_that_does_not_read_is_ignored(self):
        self.see(T - 30, listing(5001, late=30))
        self.see(T + 40, listing(5001, first=1, late=30))
        good = self.recorder.state()
        for state in (b"", b"not a state", good[:-4], good[: len(good) // 2], b"\x00" * 40):
            with self.subTest(state=state[:8]):
                recorder = Recorder(MemoryHistory())
                recorder.restore(state, poll(T + 40, listing(5001, first=1, late=30)), self.timetable)  # must not raise
                self.assertEqual({trip: o.done for trip, o in recorder._open.items()}, {"5001": {}})

    def test_a_state_from_another_timetable_is_not_used(self):
        self.see(T - 30, listing(5001, late=30))
        self.see(T + 40, listing(5001, first=1, late=30))
        recorder = Recorder(MemoryHistory())

        recorder.restore(self.recorder.state(), poll(T + 40, listing(5001, first=1, late=30)), self.next_timetable)

        self.assertEqual(recorder._open["5001"].done, {})
        self.assertEqual(recorder.feed_version, 1735)


class TimetableChangeTests(RecorderTestCase):
    def test_stopping_writes_what_is_held_and_starts_again_from_nothing(self):
        self.see(T - 30, listing(5001, late=30), listing(5002, late=5))
        self.see(T + 40, listing(5001, first=1, late=30), listing(5002, first=1, late=5))

        outcome = self.recorder.stop()

        self.assertEqual(outcome, Outcome(passed=0, written=2, open=0, failed=0))
        self.assertEqual(self.history.records[("5001", DAY)], DayRecord("5001", DAY, 1734, "GAW", {0: (100, 30)}))
        self.assertEqual(self.recorder._open, {})
        self.assertIsNone(self.recorder.feed_version)

        again = self.see(T + 100, listing(5001, first=1, late=30))  # recording resumes: this poll only primes
        self.assertEqual(again, Outcome(passed=0, written=0, open=0, failed=0))

    def test_a_new_timetable_closes_the_trips_measured_against_the_old_one(self):
        self.see(T - 30, listing(5001, late=30))
        self.see(T + 40, listing(5001, first=1, late=30))

        outcome = self.recorder.observe(poll(T + 100, listing(5001, first=1, late=30)), self.next_timetable)

        self.assertEqual(outcome.written, 1)
        self.assertEqual(self.history.records[("5001", DAY)].feed, 1734)
        self.assertEqual(self.recorder.feed_version, 1735)
        self.assertEqual(self.recorder._open["5001"].done, {})  # nothing carried across

    def test_under_the_new_timetable_a_trip_recorded_under_the_old_one_is_replaced(self):
        self.see(T - 30, listing(5001, late=30))
        self.see(T + 40, listing(5001, first=1, late=30))
        self.recorder.observe(poll(T + 100, listing(5001, first=1, late=44)), self.next_timetable)
        self.recorder.observe(poll(T + 160, listing(5001, first=2, late=44)), self.next_timetable)
        self.recorder.observe(poll(T + 220), self.next_timetable)

        self.assertEqual(self.history.records[("5001", DAY)], DayRecord("5001", DAY, 1735, "GAW", {1: (101, 44)}))


if __name__ == "__main__":
    unittest.main()

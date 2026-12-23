import pathlib
import unittest

from tests import pb
from torrens_realtime.gtfsrt import DecodeError, StopTime, TripUpdate, decode_trip_updates

FIXTURES = pathlib.Path(__file__).parent / "fixtures"
T = 1_800_000_000


def two_trip_feed() -> bytes:
    return pb.feed(
        T,
        [
            pb.trip(
                "1001",
                [pb.stop(1, "6702", arrival=T + 60), pb.stop(2, "6683", arrival=T + 120, departure=T + 130)],
                start_date="20270104",
            ),
            pb.trip("1002", [pb.stop(999, "16281", departure=T + 300)]),
        ],
    )


class DecodeTests(unittest.TestCase):
    def test_reads_header_trips_and_stop_times(self):
        feed = decode_trip_updates(two_trip_feed())

        self.assertEqual(feed.timestamp, T)
        self.assertEqual(list(feed.trips), ["1001", "1002"])
        self.assertEqual(
            feed.trips["1001"],
            TripUpdate(
                "1001",
                "20270104",
                0,
                (StopTime(1, "6702", T + 60, None, 0), StopTime(2, "6683", T + 120, T + 130, 0)),
            ),
        )
        self.assertEqual(feed.trips["1002"].stops, (StopTime(999, "16281", None, T + 300, 0),))

    def test_a_feed_with_no_trips_is_valid(self):
        feed = decode_trip_updates(pb.feed(T))

        self.assertEqual(feed.timestamp, T)
        self.assertEqual(feed.trips, {})

    def test_optional_fields_may_be_missing(self):
        data = pb.feed(T, [pb.trip("1001", [pb.stop(), pb.stop(seq=4), pb.stop(stop_id="6702")])])

        trip = decode_trip_updates(data).trips["1001"]

        self.assertIsNone(trip.start_date)
        self.assertEqual(trip.relationship, 0)
        self.assertEqual(
            trip.stops,
            (
                StopTime(None, None, None, None, 0),
                StopTime(4, None, None, None, 0),
                StopTime(None, "6702", None, None, 0),
            ),
        )

    def test_an_event_with_a_delay_but_no_time_has_no_time(self):
        delay_only = pb.number(1, 4) + pb.blob(2, pb.event(delay=90)) + pb.blob(4, "6702")

        trip = decode_trip_updates(pb.feed(T, [pb.trip("1001", [delay_only])])).trips["1001"]

        self.assertEqual(trip.stops, (StopTime(4, "6702", None, None, 0),))

    def test_keeps_cancellations_and_skipped_stops_in_the_model(self):
        data = pb.feed(
            T,
            [
                pb.trip("1001", relationship=3),
                pb.trip("1002", [pb.stop(1, "6702", relationship=1)]),
            ],
        )

        trips = decode_trip_updates(data).trips

        self.assertEqual(trips["1001"], TripUpdate("1001", None, 3, ()))
        self.assertEqual(trips["1002"].stops[0].relationship, 1)

    def test_negative_times_are_signed_64_bit(self):
        data = pb.feed(T, [pb.trip("1001", [pb.stop(1, "6702", arrival=-5)])])

        self.assertEqual(decode_trip_updates(data).trips["1001"].stops[0].arrival, -5)

    def test_unknown_fields_are_skipped_at_every_level(self):
        junk = pb.number(1999, 7) + pb.fixed32(1998) + pb.fixed64(1997) + pb.blob(1996, b"\x10\x01")
        with_junk = pb.blob(1, pb.header(T, extra=junk))
        with_junk += pb.blob(
            2,
            pb.entity(
                "0",
                pb.trip(
                    "1001",
                    [
                        pb.number(1, 1)
                        + pb.blob(2, pb.event(T + 60, delay=30, extra=junk))
                        + pb.blob(4, "6702")
                        + junk
                    ],
                    extra=junk + pb.blob(3, pb.blob(1, "bus 4003") + junk) + pb.number(4, T),
                    descriptor_extra=junk + pb.blob(5, "GAW") + pb.number(6, 1),
                ),
                extra=junk,
            ),
        )
        with_junk += junk
        plain = pb.feed(T, [pb.trip("1001", [pb.stop(1, "6702", arrival=T + 60)])])

        self.assertEqual(decode_trip_updates(with_junk), decode_trip_updates(plain))

    def test_entities_that_are_not_trip_updates_are_ignored(self):
        vehicle = pb.blob(2, pb.blob(1, "v1") + pb.blob(4, pb.blob(1, pb.blob(1, "1001"))))
        alert = pb.blob(2, pb.blob(1, "a1") + pb.blob(5, pb.blob(11, "detour")))
        data = pb.feed(T, [pb.trip("1002")], extra=vehicle + alert)

        self.assertEqual(list(decode_trip_updates(data).trips), ["1002"])

    def test_a_trip_update_without_a_trip_id_is_ignored(self):
        data = pb.feed(T, [pb.trip(None, [pb.stop(1, "6702", arrival=T)]), pb.trip("1002")])

        self.assertEqual(list(decode_trip_updates(data).trips), ["1002"])

    def test_a_known_field_with_the_wrong_wire_type_is_skipped(self):
        trip_id_as_number = pb.blob(1, pb.number(1, 1001))
        data = pb.feed(T, [trip_id_as_number, pb.trip("1002", [pb.blob(1, b"\x01") + pb.blob(4, "6702")])])

        trips = decode_trip_updates(data).trips

        self.assertEqual(list(trips), ["1002"])
        self.assertEqual(trips["1002"].stops, (StopTime(None, "6702", None, None, 0),))

    def test_the_last_update_wins_when_a_trip_id_repeats(self):
        data = pb.feed(T, [pb.trip("1001", [pb.stop(1, "1")]), pb.trip("1001", [pb.stop(2, "2")])])

        self.assertEqual(decode_trip_updates(data).trips["1001"].stops, (StopTime(2, "2", None, None, 0),))


class MalformedInputTests(unittest.TestCase):
    def assert_fails(self, data: bytes):
        with self.assertRaises(DecodeError):
            decode_trip_updates(data)

    def test_empty_input_has_no_header(self):
        self.assert_fails(b"")

    def test_a_header_without_a_timestamp_is_refused(self):
        self.assert_fails(pb.feed(None, [pb.trip("1001")]))

    def test_every_cut_fails_cleanly_or_decodes_a_shorter_feed(self):
        data = two_trip_feed()
        # A protobuf message cut between two top-level fields is itself a valid,
        # shorter message. These are the only cuts that may decode.
        header_end = len(pb.blob(1, pb.header(T)))
        first_entity_end = header_end + len(
            pb.blob(
                2,
                pb.entity(
                    "0",
                    pb.trip(
                        "1001",
                        [
                            pb.stop(1, "6702", arrival=T + 60),
                            pb.stop(2, "6683", arrival=T + 120, departure=T + 130),
                        ],
                        start_date="20270104",
                    ),
                ),
            )
        )
        whole = {header_end: 0, first_entity_end: 1, len(data): 2}

        for cut in range(len(data) + 1):
            with self.subTest(cut=cut):
                if cut in whole:
                    self.assertEqual(len(decode_trip_updates(data[:cut]).trips), whole[cut])
                else:
                    self.assert_fails(data[:cut])

    def test_a_length_that_runs_past_the_end_of_its_parent(self):
        inner = pb.tag(1, pb.LEN) + pb.varint(200) + b"short"
        self.assert_fails(pb.feed(T, extra=pb.blob(2, inner)))

    def test_a_fixed_width_field_cut_short(self):
        self.assert_fails(pb.feed(T) + pb.tag(9, pb.FIXED64) + b"\x00\x00\x00")
        self.assert_fails(pb.feed(T) + pb.tag(9, pb.FIXED32) + b"\x00")

    def test_group_and_reserved_wire_types(self):
        for wire in (3, 4, 6, 7):
            with self.subTest(wire=wire):
                self.assert_fails(pb.feed(T) + pb.tag(9, wire))

    def test_field_number_zero(self):
        self.assert_fails(pb.feed(T) + b"\x00\x00")

    def test_a_number_longer_than_ten_bytes(self):
        self.assert_fails(pb.feed(T) + pb.tag(9, pb.VARINT) + b"\x80" * 10 + b"\x01")

    def test_a_number_that_does_not_fit_in_64_bits(self):
        self.assert_fails(pb.feed(T) + pb.tag(9, pb.VARINT) + b"\xff" * 9 + b"\x7f")

    def test_text_that_is_not_utf8(self):
        self.assert_fails(pb.feed(T, [pb.trip("1001", [pb.blob(4, b"\xff\xfe")])]))
        self.assert_fails(pb.feed(T, [pb.blob(1, pb.blob(1, b"\xc3"))]))

    def test_random_bytes(self):
        self.assert_fails(bytes(range(256)))


class RealSampleTests(unittest.TestCase):
    """Three trips cut from the publisher's feed of 23 December 2026 (see the README)."""

    def setUp(self):
        self.feed = decode_trip_updates((FIXTURES / "trip_updates_3_trips.pb").read_bytes())

    def test_header_and_trip_ids(self):
        self.assertEqual(self.feed.timestamp, 1797990308)
        self.assertEqual(list(self.feed.trips), ["1086155", "1205068", "1206940"])

    def test_a_trip_near_its_end(self):
        trip = self.feed.trips["1086155"]

        self.assertEqual(trip.start_date, "20261223")
        self.assertEqual(trip.relationship, 0)
        self.assertEqual([stop.seq for stop in trip.stops], [14, 15, 16, 999])
        self.assertEqual(trip.stops[0], StopTime(14, "6702", 1797990328, None, 0))
        self.assertEqual(trip.stops[-1], StopTime(999, "6665", 1797990870, None, 0))

    def test_predictions_carry_an_arrival_and_no_departure(self):
        stops = [stop for trip in self.feed.trips.values() for stop in trip.stops]

        self.assertEqual(len(stops), 4 + 19 + 32)
        self.assertTrue(all(stop.arrival is not None and stop.departure is None for stop in stops))
        self.assertTrue(all(stop.stop_id.isdigit() for stop in stops))


if __name__ == "__main__":
    unittest.main()

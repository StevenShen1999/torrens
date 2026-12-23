import math
import pathlib
import struct
import unittest

from tests import pb
from torrens_realtime.gtfsrt import (
    Alert,
    DecodeError,
    Vehicle,
    decode_alerts,
    decode_trip_updates,
    decode_vehicle_positions,
)

FIXTURES = pathlib.Path(__file__).parent / "fixtures"
T = 1_800_000_000


def f32(value: float) -> float:
    """The value a 32-bit float holds, as the decoder will read it back."""
    return struct.unpack("<f", struct.pack("<f", value))[0]


def full_vehicle(**changes) -> bytes:
    fields = dict(
        trip_id="1001", route_id="GLNELG", lat=-34.95, lon=138.5997, bearing=357.73, speed=6.4,
        seq=7, stop_id="6702", status=1, timestamp=T - 12, vehicle_id="1011", label="Tram 1011",
    )  # fmt: skip
    return pb.vehicle(**(fields | changes))


class VehicleDecodeTests(unittest.TestCase):
    def one(self, entity: bytes) -> Vehicle:
        (vehicle,) = decode_vehicle_positions(pb.message(T, [entity])).vehicles
        return vehicle

    def test_reads_every_field(self):
        feed = decode_vehicle_positions(pb.message(T, [full_vehicle()]))

        self.assertEqual(feed.timestamp, T)
        self.assertEqual(
            feed.vehicles,
            (
                Vehicle(
                    "1001", "GLNELG", f32(-34.95), f32(138.5997), f32(357.73), f32(6.4),
                    7, "6702", 1, T - 12, "1011", "Tram 1011",
                ),
            ),
        )  # fmt: skip

    def test_a_vehicle_with_only_a_position(self):
        vehicle = self.one(pb.vehicle(lat=-34.9, lon=138.6))

        self.assertEqual(
            vehicle, Vehicle(None, None, f32(-34.9), f32(138.6), None, None, None, None, None, None, None, None)
        )

    def test_a_vehicle_with_no_trip(self):
        vehicle = self.one(full_vehicle(trip_id=None, route_id=None))

        self.assertIsNone(vehicle.trip_id)
        self.assertIsNone(vehicle.route_id)
        self.assertEqual(vehicle.label, "Tram 1011")

    def test_a_vehicle_with_no_position(self):
        vehicle = self.one(full_vehicle(position=False))

        self.assertIsNone(vehicle.lat)
        self.assertIsNone(vehicle.lon)
        self.assertEqual(vehicle.trip_id, "1001")

    def test_a_position_with_one_coordinate_missing(self):
        self.assertIsNone(self.one(full_vehicle(lon=None)).lon)
        self.assertIsNone(self.one(full_vehicle(lat=None)).lat)

    def test_numbers_that_are_not_finite_are_missing(self):
        vehicle = self.one(full_vehicle(lat=math.nan, lon=math.inf, bearing=-math.inf, speed=math.nan))

        self.assertEqual((vehicle.lat, vehicle.lon, vehicle.bearing, vehicle.speed), (None, None, None, None))

    def test_a_status_of_zero_is_not_the_same_as_no_status(self):
        self.assertEqual(self.one(full_vehicle(status=0)).status, 0)
        self.assertIsNone(self.one(full_vehicle(status=None)).status)

    def test_unknown_fields_are_skipped(self):
        junk = pb.number(1999, 7) + pb.fixed32(1998) + pb.fixed64(1997) + pb.blob(1996, b"\x10\x01")
        noisy = full_vehicle(
            extra=junk + pb.number(6, 2) + pb.number(9, 3),  # congestion, occupancy
            position_extra=pb.fixed64(4) + junk,  # odometer is a 64-bit double
        )

        self.assertEqual(self.one(noisy), self.one(full_vehicle()))

    def test_a_coordinate_with_the_wrong_wire_type_is_missing(self):
        entity = pb.blob(1, "V1") + pb.blob(4, pb.blob(2, pb.number(1, 35) + pb.float32(2, 138.6)))

        vehicle = self.one(entity)

        self.assertIsNone(vehicle.lat)
        self.assertEqual(vehicle.lon, f32(138.6))

    def test_other_entities_are_ignored(self):
        data = pb.message(T, [pb.entity("0", pb.trip("1001")), full_vehicle(), pb.alert()])

        self.assertEqual(len(decode_vehicle_positions(data).vehicles), 1)
        self.assertEqual(len(decode_alerts(data).alerts), 1)
        self.assertEqual(list(decode_trip_updates(data).trips), ["1001"])

    def test_keeps_feed_order(self):
        data = pb.message(T, [full_vehicle(trip_id=str(n)) for n in (3, 1, 2)])

        self.assertEqual([v.trip_id for v in decode_vehicle_positions(data).vehicles], ["3", "1", "2"])

    def test_a_feed_with_no_vehicles_is_valid(self):
        self.assertEqual(decode_vehicle_positions(pb.message(T)).vehicles, ())

    def test_malformed_input_fails_cleanly(self):
        whole = pb.message(T, [full_vehicle(), full_vehicle(trip_id="1002")])
        boundaries = {len(pb.message(T)), len(pb.message(T, [full_vehicle()])), len(whole)}
        for cut in range(len(whole) + 1):
            with self.subTest(cut=cut):
                if cut in boundaries:
                    decode_vehicle_positions(whole[:cut])
                else:
                    with self.assertRaises(DecodeError):
                        decode_vehicle_positions(whole[:cut])
        for bad in (b"", pb.message(None, [full_vehicle()]), pb.message(T, [full_vehicle(label=None, extra=pb.blob(7, b"\xff"))])):
            with self.subTest(bad=bad[:12]):
                with self.assertRaises(DecodeError):
                    decode_vehicle_positions(bad)

    def test_real_sample(self):
        """Three vehicles cut from the publisher's feed of 23 December 2026."""
        feed = decode_vehicle_positions((FIXTURES / "vehicle_positions_3_vehicles.pb").read_bytes())

        self.assertEqual(feed.timestamp, 1797990262)
        self.assertEqual(len(feed.vehicles), 3)
        self.assertEqual(
            feed.vehicles[0],
            Vehicle(
                "1202905", "200", f32(-34.9500046), f32(138.599701), f32(357.73), f32(6.4),
                None, None, None, 1797990250, "1011", "1011",
            ),
        )  # fmt: skip
        # The publisher's feed gives no stop, stop sequence or status for a vehicle.
        self.assertTrue(all((v.seq, v.stop_id, v.status) == (None, None, None) for v in feed.vehicles))


def english(text: str) -> bytes:
    return pb.translated((text, "en"))


class AlertDecodeTests(unittest.TestCase):
    def one(self, entity: bytes) -> Alert:
        (alert,) = decode_alerts(pb.message(T, [entity])).alerts
        return alert

    def test_reads_every_field(self):
        entity = pb.alert(
            "A7",
            header=english("Detour on South Road"),
            description=english("<p>Buses turn left.</p>"),
            url=english("https://example.org/detour"),
            cause=10,
            effect=4,
            periods=[(T - 100, T + 100)],
            informed=[pb.selector(route_id="286"), pb.selector(stop_id="6702"), pb.selector(trip_id="1001")],
        )

        feed = decode_alerts(pb.message(T, [entity]))

        self.assertEqual(feed.timestamp, T)
        self.assertEqual(
            feed.alerts,
            (
                Alert(
                    "A7", "Detour on South Road", "<p>Buses turn left.</p>", "https://example.org/detour",
                    10, 4, ((T - 100, T + 100),), ("286",), ("6702",), ("1001",),
                ),
            ),
        )  # fmt: skip

    def test_an_alert_with_nothing_in_it(self):
        self.assertEqual(self.one(pb.alert("A1")), Alert("A1", None, None, None, None, None, (), (), (), ()))

    def test_an_entity_without_an_id(self):
        self.assertIsNone(self.one(pb.blob(5, pb.number(7, 1))).id)

    def test_periods_may_lack_a_start_an_end_or_both(self):
        alert = self.one(pb.alert(periods=[(T, None), (None, T + 5), (None, None), (T, T + 5)]))

        self.assertEqual(alert.periods, ((T, None), (None, T + 5), (None, None), (T, T + 5)))

    def test_several_informed_entities_are_collected_in_order_without_repeats(self):
        alert = self.one(
            pb.alert(
                informed=[
                    pb.selector(route_id="287"),
                    pb.selector(route_id="286", stop_id="100342"),
                    pb.selector(route_id="287"),
                    pb.selector(stop_id="6702"),
                    pb.selector(trip_id="1002"),
                    pb.selector(trip_id="1001", route_id="GLNELG"),
                    pb.selector(agency_id="4", route_type=3),
                ]
            )
        )

        self.assertEqual(alert.routes, ("287", "286", "GLNELG"))
        self.assertEqual(alert.stops, ("100342", "6702"))
        self.assertEqual(alert.trips, ("1002", "1001"))

    def test_an_alert_that_names_only_an_agency_names_no_route_stop_or_trip(self):
        alert = self.one(pb.alert(informed=[pb.selector(agency_id="4"), pb.selector(route_type=0)]))

        self.assertEqual((alert.routes, alert.stops, alert.trips), ((), (), ()))

    def test_takes_the_english_translation_wherever_it_is(self):
        cases = {
            "en": [("Umleitung", "de"), ("Detour", "en")],
            "en-AU": [("Umleitung", "de"), ("Detour", "en-AU"), ("Detour (US)", "en-US")],
            "EN": [("Détour", "fr"), ("Detour", "EN")],
            "en_GB": [("Détour", "fr"), ("Detour", "en_GB")],
        }
        for name, translations in cases.items():
            with self.subTest(language=name):
                self.assertEqual(self.one(pb.alert(header=pb.translated(*translations))).header, "Detour")

    def test_takes_the_first_translation_when_none_is_english(self):
        alert = self.one(
            pb.alert(
                header=pb.translated(("Umleitung", "de"), ("Détour", "fr")),
                description=pb.translated(("Sans langue", None), ("Ohne Sprache", None)),
                url=pb.translated(("https://example.org/ende", "end")),  # "end" is not English
            )
        )

        self.assertEqual(alert.header, "Umleitung")
        self.assertEqual(alert.description, "Sans langue")
        self.assertEqual(alert.url, "https://example.org/ende")

    def test_english_beats_an_earlier_translation_with_no_language(self):
        alert = self.one(pb.alert(header=pb.translated(("Sans langue", None), ("Detour", "en"))))

        self.assertEqual(alert.header, "Detour")

    def test_text_with_no_translation_is_missing(self):
        alert = self.one(pb.alert(header=pb.translated(), description=pb.blob(1, pb.blob(2, "en"))))

        self.assertIsNone(alert.header)
        self.assertIsNone(alert.description)

    def test_unknown_fields_are_skipped(self):
        junk = pb.number(1999, 7) + pb.fixed32(1998) + pb.fixed64(1997) + pb.blob(1996, b"\x10\x01")
        plain = dict(header=english("Detour"), cause=1, effect=8, informed=[pb.selector(route_id="286")])
        noisy = pb.alert(**plain, extra=junk + pb.blob(12, english("spoken header")) + pb.number(14, 2))

        self.assertEqual(self.one(noisy), self.one(pb.alert(**plain)))

    def test_malformed_input_fails_cleanly(self):
        entity = pb.alert("A1", header=english("Detour"), periods=[(T, None)], informed=[pb.selector(route_id="286")])
        whole = pb.message(T, [entity, pb.alert("A2")])
        boundaries = {len(pb.message(T)), len(pb.message(T, [entity])), len(whole)}
        for cut in range(len(whole) + 1):
            with self.subTest(cut=cut):
                if cut in boundaries:
                    decode_alerts(whole[:cut])
                else:
                    with self.assertRaises(DecodeError):
                        decode_alerts(whole[:cut])
        for bad in (b"", pb.message(None, [entity]), pb.message(T, [pb.alert(header=pb.translated((b"\xff\xfe", "en")))])):
            with self.subTest(bad=bad[:12]):
                with self.assertRaises(DecodeError):
                    decode_alerts(bad)

    def test_real_sample(self):
        """Two alerts cut from the publisher's feed of 23 December 2026."""
        feed = decode_alerts((FIXTURES / "service_alerts_2_alerts.pb").read_bytes())

        self.assertEqual(feed.timestamp, 1798028139)
        first, second = feed.alerts
        self.assertEqual(first.id, "A1798028149")
        self.assertEqual(first.header, "Detour - South Road and West Thebarton Road - From Tuesday 10 March")
        self.assertTrue(first.description.startswith("<div"))  # the publisher's text is HTML
        self.assertTrue(first.url.startswith("https://www.adelaidemetro.com.au/service-disruptions/"))
        self.assertEqual((first.cause, first.effect), (1, 8))  # unknown cause, unknown effect
        self.assertEqual(first.periods, ((1773081000, None),))
        self.assertEqual((first.routes, first.stops, first.trips), (("286", "287", "288"), (), ()))
        # The publisher writes a start and an end as two separate periods.
        self.assertEqual(second.periods, ((1786901400, None), (None, 1803832200)))


if __name__ == "__main__":
    unittest.main()

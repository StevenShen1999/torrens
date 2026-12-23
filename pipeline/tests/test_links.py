import math
import random
import unittest

from torrens_pipeline.links import LINK_METRES, build_links, distance_m

ORIGIN = (-34.9, 138.6)
METRES_PER_DEGREE = 2 * math.pi * 6371008.8 / 360


def north(metres, origin=ORIGIN):
    """The point this many metres due north of origin: along a meridian, so the distance is exact."""
    return (origin[0] + metres / METRES_PER_DEGREE, origin[1])


class DistanceTests(unittest.TestCase):
    def test_distance_along_a_meridian(self):
        self.assertAlmostEqual(distance_m(ORIGIN, north(400)), 400, places=6)
        self.assertEqual(distance_m(ORIGIN, ORIGIN), 0)

    def test_distance_along_a_parallel_shrinks_with_latitude(self):
        at_equator = distance_m((0, 138.6), (0, 138.61))
        at_adelaide = distance_m((-34.9, 138.6), (-34.9, 138.61))
        self.assertAlmostEqual(at_adelaide / at_equator, math.cos(math.radians(34.9)), places=6)


class LinkTests(unittest.TestCase):
    def links(self, positions, served=None, parents=None, **kwargs):
        return build_links(positions, positions if served is None else served, parents or {}, **kwargs)

    def test_the_limit_is_400_metres(self):
        self.assertEqual(LINK_METRES, 400)

    def test_stops_within_the_limit_are_linked_both_ways(self):
        rows = self.links({1: ORIGIN, 2: north(399.5), 3: north(900)})
        self.assertEqual(rows, [(1, 2, 399), (2, 1, 399)])

    def test_a_pair_just_over_the_limit_is_not_linked(self):
        # 400.4 m is 400 whole metres, and still too far.
        self.assertEqual(self.links({1: ORIGIN, 2: north(400.4)}), [])
        self.assertEqual(self.links({1: ORIGIN, 2: north(399.9)}), [(1, 2, 399), (2, 1, 399)])
        self.assertEqual(self.links({1: ORIGIN, 2: north(99.9)}, limit_m=99), [])

    def test_metres_are_rounded_down(self):
        self.assertEqual(self.links({1: ORIGIN, 2: north(28.75)}), [(1, 2, 28), (2, 1, 28)])
        self.assertEqual(self.links({1: ORIGIN, 2: ORIGIN}), [(1, 2, 0), (2, 1, 0)])

    def test_rows_are_sorted_and_every_pair_has_both_directions(self):
        positions = {5: ORIGIN, 3: north(100.5), 9: north(201), 1: north(551.5)}
        rows = self.links(positions)
        self.assertEqual(rows, sorted(rows))
        self.assertEqual(rows, [(1, 9, 350), (3, 5, 100), (3, 9, 100), (5, 3, 100), (5, 9, 201), (9, 1, 350), (9, 3, 100), (9, 5, 201)])
        self.assertEqual({(b, a, metres) for a, b, metres in rows}, set(rows))
        self.assertEqual(len({(a, b) for a, b, _ in rows}), len(rows))

    def test_platforms_of_one_station_are_linked_whatever_their_distance(self):
        # Station 10 has platforms 11 and 12, 900 m apart. Stop 21 is 900 m from 12 and has no station.
        positions = {10: north(450), 11: ORIGIN, 12: north(900.5), 21: north(1800)}
        rows = self.links(positions, served=[11, 12, 21], parents={11: 10, 12: 10})
        self.assertEqual(rows, [(11, 12, 900), (12, 11, 900)])

    def test_platforms_that_are_also_close_are_linked_once(self):
        rows = self.links({10: ORIGIN, 11: ORIGIN, 12: north(30.5)}, served=[11, 12], parents={11: 10, 12: 10})
        self.assertEqual(rows, [(11, 12, 30), (12, 11, 30)])

    def test_station_parents_and_unserved_stops_are_never_linked(self):
        # 10 is a station right between its platforms; 30 is a stop no trip calls at.
        positions = {10: north(15), 11: ORIGIN, 12: north(30), 30: north(60)}
        rows = self.links(positions, served=[11, 12], parents={11: 10, 12: 10})
        self.assertEqual({stop for a, b, _ in rows for stop in (a, b)}, {11, 12})

    def test_an_unserved_platform_is_not_linked_to_its_siblings(self):
        rows = self.links({11: ORIGIN, 12: north(30.5), 13: north(60)}, served=[11, 12], parents={11: 10, 12: 10, 13: 10})
        self.assertEqual(rows, [(11, 12, 30), (12, 11, 30)])

    def test_a_served_stop_without_a_position_is_skipped(self):
        self.assertEqual(self.links({1: ORIGIN, 2: north(50.5)}, served=[1, 2, 3], parents={3: 9}), [(1, 2, 50), (2, 1, 50)])

    def test_no_stops_no_links(self):
        self.assertEqual(self.links({}), [])
        self.assertEqual(self.links({1: ORIGIN}), [])

    def test_matches_a_comparison_of_every_pair(self):
        # Clusters in Adelaide, far south and far north of it, and across the equator and Greenwich:
        # the search grid must not miss a pair anywhere.
        rng = random.Random(1734)
        positions = {}
        for centre in ((-34.9, 138.6), (-37.85, 140.78), (-32.1, 133.7), (0.0, 0.0), (64.1, -21.9)):
            for _ in range(120):
                positions[len(positions) + 1] = (centre[0] + rng.uniform(-0.012, 0.012), centre[1] + rng.uniform(-0.012, 0.012))
        expected = []
        for a in positions:
            for b in positions:
                metres = distance_m(positions[a], positions[b])
                if a != b and metres <= 400:
                    expected.append((a, b, int(metres)))
        self.assertGreater(len(expected), 500)
        self.assertEqual(self.links(positions), sorted(expected))


if __name__ == "__main__":
    unittest.main()

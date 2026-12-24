import hashlib
import json
import os
import tempfile
import unittest

from tests import bundle
from tests.bundle import MANIFEST_URL, NOW
from tests.fakes import FakeClock, FakeUpstream
from torrens_realtime.timetable import MANIFEST_TTL_SECONDS, Timetable, TimetableSource


class TimetableTestCase(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name
        self.work = os.path.join(self.folder, "tmp")
        os.mkdir(self.work)
        self.clock = FakeClock()
        self.upstream = FakeUpstream()

    def publish(self, **options) -> dict[str, bytes]:
        files = bundle.published(self.folder, **options)
        self.upstream.bodies.update(files)
        return files

    def source(self) -> TimetableSource:
        return TimetableSource(MANIFEST_URL, self.upstream, self.clock, directory=self.work)


class TimetableTests(TimetableTestCase):
    def test_reads_schema_1_and_schema_2(self):
        for schema in (1, 2):
            with self.subTest(schema=schema):
                path = os.path.join(self.folder, f"schema{schema}.sqlite")
                bundle.build_sqlite(path, 1734, schema)

                timetable = Timetable(path)

                self.assertEqual((timetable.feed_version, timetable.schema_version), (1734, schema))
                plan = timetable.trip("5001")
                self.assertEqual(plan.route, "GAW")
                self.assertEqual(plan.stops, (100, 101, 102, 103, 104))
                self.assertEqual(plan.arrivals, (NOW, NOW + 120, NOW + 300, NOW + 480, NOW + 600))
                timetable.close()

    def test_refuses_a_schema_it_does_not_know(self):
        path = os.path.join(self.folder, "schema3.sqlite")
        bundle.build_sqlite(path, 1734, 3)

        with self.assertRaises(ValueError):
            Timetable(path)

    def test_a_trip_it_does_not_have_is_none(self):
        path = os.path.join(self.folder, "t.sqlite")
        bundle.build_sqlite(path)
        timetable = Timetable(path)

        for trip_id in ("9999", "", "50x1", "-5001", "５００１", "1" * 30):
            with self.subTest(trip_id=trip_id):
                self.assertIsNone(timetable.trip(trip_id))

    def test_a_loop_keeps_both_calls_at_the_same_stop(self):
        path = os.path.join(self.folder, "t.sqlite")
        bundle.build_sqlite(path)

        self.assertEqual(Timetable(path).trip("5002").stops, (200, 201, 202, 200, 203))

    def test_opens_the_file_read_only(self):
        path = os.path.join(self.folder, "t.sqlite")
        bundle.build_sqlite(path)
        before = open(path, "rb").read()
        timetable = Timetable(path)
        timetable.trip("5001")

        with self.assertRaises(Exception):
            timetable._db.execute("DELETE FROM trip")
        self.assertEqual(open(path, "rb").read(), before)


class SourceTests(TimetableTestCase):
    def test_downloads_checks_and_opens_the_bundle_the_manifest_names(self):
        files = self.publish()

        timetable, why = self.source().current()

        self.assertEqual((why, timetable.feed_version), ("ok", 1734))
        self.assertEqual(self.upstream.calls, list(files))  # the manifest, then the bundle beside it
        self.assertEqual(timetable.trip("5001").route, "GAW")
        self.assertEqual(len(os.listdir(self.work)), 1)

    def test_a_schema_1_bundle_loads_too(self):
        self.publish(schema_version=1)

        timetable, why = self.source().current()

        self.assertEqual((why, timetable.schema_version), ("ok", 1))

    def test_follows_an_absolute_address_in_the_manifest(self):
        address = "https://example.org/releases/download/feed-1734/torrens-1734.sqlite.xz"
        self.publish(url=address)

        self.assertEqual(self.source().current()[1], "ok")
        self.assertEqual(self.upstream.calls, [MANIFEST_URL, address])

    def test_no_manifest_is_no_timetable_and_a_reason(self):
        for failure in (OSError("HTTP Error 404: Not Found"), TimeoutError("timed out")):
            with self.subTest(failure=failure):
                self.upstream.bodies[MANIFEST_URL] = failure

                self.assertEqual(self.source().current(), (None, "no timetable: the manifest cannot be fetched"))

    def test_a_manifest_that_is_not_as_expected(self):
        for body in (b"<html>", b"{}", b'{"feed_version": 1734}', b'{"feed_version": "x", "bundle": {"url": "a", "sha256": "b", "bytes": 1}}', b"[]"):
            with self.subTest(body=body):
                self.upstream.bodies[MANIFEST_URL] = body

                self.assertEqual(self.source().current(), (None, "no timetable: the manifest is not as expected"))

    def test_a_bundle_that_cannot_be_fetched(self):
        files = self.publish()
        self.upstream.bodies[list(files)[1]] = OSError("connection reset")

        self.assertEqual(self.source().current(), (None, "no timetable: the bundle cannot be fetched"))

    def test_a_bundle_with_the_wrong_checksum_is_refused_and_not_downloaded_again(self):
        files = self.publish(sha256="0" * 64)
        source = self.source()

        self.assertEqual(source.current(), (None, "no timetable: the bundle does not match the manifest's checksum"))
        self.clock.advance(MANIFEST_TTL_SECONDS)
        self.assertEqual(source.current(), (None, "no timetable: the bundle did not verify"))

        self.assertEqual(self.upstream.count(list(files)[1]), 1)
        self.assertEqual(os.listdir(self.work), [])

    def test_a_bundle_of_the_wrong_size_is_refused(self):
        files = self.publish()
        self.upstream.bodies[list(files)[1]] += b"\x00"

        self.assertEqual(self.source().current()[1], "no timetable: the bundle does not match the manifest's checksum")

    def test_a_bundle_that_is_not_xz_is_refused(self):
        body = b"this is not an xz file"
        self.publish(sha256=hashlib.sha256(body).hexdigest(), bytes=len(body))
        self.upstream.bodies[MANIFEST_URL.rsplit("/", 1)[0] + "/torrens-1734.sqlite.xz"] = body

        self.assertEqual(self.source().current()[1], "no timetable: the bundle does not unpack")

    def test_an_unpacked_bundle_with_the_wrong_checksum_is_refused(self):
        self.publish(uncompressed_sha256="1" * 64)

        self.assertEqual(
            self.source().current()[1], "no timetable: the unpacked bundle does not match the manifest's checksum"
        )

    def test_a_bundle_whose_version_is_not_the_manifests_is_refused(self):
        files = self.publish()
        manifest = json.loads(files[MANIFEST_URL])
        manifest["feed_version"] = 1735
        self.upstream.bodies[MANIFEST_URL] = json.dumps(manifest).encode()

        self.assertEqual(self.source().current()[1], "no timetable: the bundle's feed version is not the manifest's")
        self.assertEqual(os.listdir(self.work), [])

    def test_a_bundle_that_is_not_a_timetable_is_refused(self):
        import lzma

        body = lzma.compress(b"not a database", format=lzma.FORMAT_XZ)
        self.publish(sha256=hashlib.sha256(body).hexdigest(), bytes=len(body), uncompressed_sha256=hashlib.sha256(b"not a database").hexdigest())
        self.upstream.bodies[MANIFEST_URL.rsplit("/", 1)[0] + "/torrens-1734.sqlite.xz"] = body

        self.assertEqual(self.source().current()[1], "no timetable: the bundle is not a timetable this code reads")
        self.assertEqual(os.listdir(self.work), [])

    def test_a_bundle_said_to_be_too_large_is_not_downloaded(self):
        files = self.publish(bytes=10**9)

        self.assertEqual(self.source().current()[1], "no timetable: the bundle is too large")
        self.assertEqual(self.upstream.count(list(files)[1]), 0)

    def test_looks_for_a_new_manifest_every_five_minutes(self):
        self.publish()
        source = self.source()
        for _ in range(MANIFEST_TTL_SECONDS // 10):
            source.current()
            self.clock.advance(10)
        self.assertEqual(self.upstream.count(MANIFEST_URL), 1)

        source.current()
        self.assertEqual(self.upstream.count(MANIFEST_URL), 2)
        self.assertEqual(len(self.upstream.calls), 3)  # the same bundle is not downloaded again

    def test_loads_a_new_version_when_the_manifest_names_one_and_drops_the_old_file(self):
        self.publish()
        source = self.source()
        first, _ = source.current()
        (old_file,) = os.listdir(self.work)

        self.publish(feed_version=1735)
        self.clock.advance(MANIFEST_TTL_SECONDS)
        second, why = source.current()

        self.assertEqual((why, first.feed_version, second.feed_version), ("ok", 1734, 1735))
        self.assertEqual(len(os.listdir(self.work)), 1)
        self.assertNotIn(old_file, os.listdir(self.work))

    def test_keeps_the_loaded_timetable_when_a_later_manifest_fails(self):
        self.publish()
        source = self.source()
        first, _ = source.current()

        for failure in (OSError("timed out"), b"<html>"):
            self.upstream.bodies[MANIFEST_URL] = failure
            self.clock.advance(MANIFEST_TTL_SECONDS)
            self.assertEqual(source.current(), (first, "ok"))

    def test_keeps_the_loaded_timetable_when_the_next_bundle_does_not_verify(self):
        self.publish()
        source = self.source()
        first, _ = source.current()

        self.publish(feed_version=1735, sha256="0" * 64)
        self.clock.advance(MANIFEST_TTL_SECONDS)

        self.assertEqual(source.current(), (first, "ok"))
        self.assertEqual(first.trip("5001").route, "GAW")  # still open and usable

    def test_starts_working_once_a_release_appears(self):
        source = self.source()
        self.assertIsNone(source.current()[0])

        self.publish()
        self.clock.advance(MANIFEST_TTL_SECONDS - 1)
        self.assertIsNone(source.current()[0])
        self.clock.advance(1)
        self.assertEqual(source.current()[1], "ok")


if __name__ == "__main__":
    unittest.main()

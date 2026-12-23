import functools
import http.server
import json
import tempfile
import threading
import unittest
import zipfile
from pathlib import Path
from unittest import mock

from torrens_pipeline import fetch
from torrens_pipeline.fetch import FetchError

FIXTURE = Path(__file__).resolve().parents[1] / "fixtures" / "gtfs-mini"
READ_FILES = fetch.GTFS_FILES + fetch.OPTIONAL_GTFS_FILES


def zip_feed(path, *, skip=(), extra=()):
    """Zip the mini feed the way upstream does: flat, with files we ignore."""
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        for source in sorted(FIXTURE.iterdir()):
            if source.name not in skip:
                archive.write(source, source.name)
        archive.writestr("Release Notes.txt", "Nothing to see here.\n")
        archive.writestr("transfers.txt", "from_stop_id,to_stop_id,transfer_type\n")
        for name, content in extra:
            archive.writestr(name, content)
    return path


class _Handler(http.server.SimpleHTTPRequestHandler):
    user_agents = []

    def do_GET(self):
        self.user_agents.append(self.headers.get("User-Agent"))
        if self.path == "/broken":
            self.send_error(500)
        else:
            super().do_GET()

    def log_message(self, *args):
        pass


class TempDirTestCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)

    def serve(self, directory):
        """Serve directory on a random local port and return its base URL."""
        # Keep urllib away from any proxy configured on the machine.
        patch = mock.patch.dict("os.environ", {"no_proxy": "*"})
        patch.start()
        self.addCleanup(patch.stop)
        _Handler.user_agents.clear()
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(_Handler, directory=str(directory)))
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}"


class ExtractTests(TempDirTestCase):
    def setUp(self):
        super().setUp()
        self.dest = self.tmp / "gtfs"

    def assert_refused(self, zip_path, message, **kwargs):
        with self.assertRaisesRegex(FetchError, message):
            fetch.extract_gtfs(zip_path, self.dest, **kwargs)
        self.assertEqual(list(self.dest.glob("*")) if self.dest.exists() else [], [])

    def test_extracts_only_the_needed_files(self):
        fetch.extract_gtfs(zip_feed(self.tmp / "feed.zip"), self.dest)
        self.assertEqual(sorted(p.name for p in self.dest.iterdir()), sorted(READ_FILES))
        for name in READ_FILES:
            self.assertEqual((self.dest / name).read_bytes(), (FIXTURE / name).read_bytes())

    def test_shapes_are_optional(self):
        self.assertEqual(fetch.OPTIONAL_GTFS_FILES, ("shapes.txt",))
        fetch.extract_gtfs(zip_feed(self.tmp / "feed.zip", skip=["shapes.txt"]), self.dest)
        self.assertEqual(sorted(p.name for p in self.dest.iterdir()), sorted(fetch.GTFS_FILES))

    def test_refuses_duplicate_shapes(self):
        with self.assertWarns(UserWarning):
            path = zip_feed(self.tmp / "feed.zip", extra=[("shapes.txt", "shape_id\n")])
        self.assert_refused(path, "shapes.txt appears more than once")

    def test_refuses_a_parent_directory_member(self):
        path = zip_feed(self.tmp / "feed.zip", extra=[("../evil.txt", "x")])
        self.assert_refused(path, r"unsafe member path '\.\./evil\.txt'")
        self.assertFalse((self.tmp / "evil.txt").exists())

    def test_refuses_other_unsafe_member_paths(self):
        for name in ("/etc/evil.txt", "sub/../../evil.txt", "..\\evil.txt", "C:\\evil.txt"):
            with self.subTest(name=name):
                self.assert_refused(zip_feed(self.tmp / "feed.zip", extra=[(name, "x")]), "unsafe member path")

    def test_refuses_a_missing_required_file(self):
        for name in fetch.GTFS_FILES:
            with self.subTest(name=name):
                path = zip_feed(self.tmp / "feed.zip", skip=[name])
                self.assert_refused(path, rf"missing required file\(s\): {name}$")

    def test_a_file_in_a_subfolder_does_not_count(self):
        path = zip_feed(self.tmp / "feed.zip", skip=["stops.txt"], extra=[("google_transit/stops.txt", "stop_id\n")])
        self.assert_refused(path, "missing required file")

    def test_refuses_a_duplicate_member(self):
        with self.assertWarns(UserWarning):  # zipfile itself warns when writing one
            path = zip_feed(self.tmp / "feed.zip", extra=[("stops.txt", "stop_id\n")])
        self.assert_refused(path, "stops.txt appears more than once")

    def test_refuses_more_than_the_size_limit(self):
        path = zip_feed(self.tmp / "feed.zip")
        total = sum((FIXTURE / name).stat().st_size for name in READ_FILES)
        self.assert_refused(path, "more than the limit", max_bytes=total - 1)
        fetch.extract_gtfs(path, self.dest, max_bytes=total)

    def test_size_limit_holds_when_the_declared_size_lies(self):
        path = zip_feed(self.tmp / "feed.zip")
        total = sum((FIXTURE / name).stat().st_size for name in READ_FILES)
        check_declared = fetch._wanted_members
        # Skip the check of the sizes the zip declares, so only the count of bytes read can stop it.
        with mock.patch.object(fetch, "_wanted_members", lambda archive, label, _: check_declared(archive, label, 1 << 40)):
            self.assert_refused(path, "more than the limit", max_bytes=total - 1)

    def test_refuses_a_file_that_is_not_a_zip(self):
        path = self.tmp / "feed.zip"
        path.write_bytes(b"<html>503 Service Unavailable</html>")
        self.assert_refused(path, "cannot read the zip")
        self.assert_refused(self.tmp / "absent.zip", "cannot read the zip")


class ReadTests(TempDirTestCase):
    def test_version_from_a_path_and_a_file_url(self):
        path = self.tmp / "version.txt"
        path.write_bytes(b" 1733\r\n")
        self.assertEqual(fetch.fetch_version(str(path)), 1733)
        self.assertEqual(fetch.fetch_version(path.as_uri()), 1733)

    def test_version_must_be_a_number(self):
        path = self.tmp / "version.txt"
        for body in (b"", b"<html>", b"17.33", b"-1", b"1" * 100):
            with self.subTest(body=body):
                path.write_bytes(body)
                with self.assertRaises(FetchError):
                    fetch.fetch_version(str(path))

    def test_missing_version_is_an_error(self):
        with self.assertRaises(fetch.NotFound):
            fetch.fetch_version(str(self.tmp / "version.txt"))

    def test_manifest_from_a_path_and_a_file_url(self):
        path = self.tmp / "with space" / "manifest.json"
        path.parent.mkdir()
        path.write_text(json.dumps({"feed_version": 9001}))
        self.assertEqual(fetch.load_manifest(str(path)), {"feed_version": 9001})
        self.assertEqual(fetch.load_manifest(path.as_uri()), {"feed_version": 9001})

    def test_missing_manifest_is_none(self):
        path = self.tmp / "manifest.json"
        self.assertIsNone(fetch.load_manifest(str(path)))
        self.assertIsNone(fetch.load_manifest(path.as_uri()))

    def test_bad_manifest_is_an_error(self):
        path = self.tmp / "manifest.json"
        for body in ("not json", "[1, 2]", ""):
            with self.subTest(body=body):
                path.write_text(body)
                with self.assertRaises(FetchError):
                    fetch.load_manifest(str(path))

    def test_other_url_schemes_are_refused(self):
        for source in ("ftp://example.invalid/manifest.json", "file://elsewhere.invalid/manifest.json"):
            with self.subTest(source=source), self.assertRaises(FetchError) as caught:
                fetch.load_manifest(source)
            self.assertNotIsInstance(caught.exception, fetch.NotFound)


class HttpTests(TempDirTestCase):
    def setUp(self):
        super().setUp()
        (self.tmp / "version.txt").write_bytes(b"1733")
        (self.tmp / "manifest.json").write_text(json.dumps({"feed_version": 1733}))
        zip_feed(self.tmp / "google_transit.zip")
        self.base = self.serve(self.tmp)

    def test_version_and_manifest_over_http(self):
        self.assertEqual(fetch.fetch_version(f"{self.base}/version.txt"), 1733)
        self.assertEqual(fetch.load_manifest(f"{self.base}/manifest.json"), {"feed_version": 1733})
        self.assertEqual(_Handler.user_agents, ["torrens-pipeline", "torrens-pipeline"])

    def test_http_404_is_a_missing_manifest(self):
        self.assertIsNone(fetch.load_manifest(f"{self.base}/absent/manifest.json"))

    def test_other_http_errors_are_not_a_missing_manifest(self):
        with self.assertRaisesRegex(FetchError, "HTTP 500") as caught:
            fetch.load_manifest(f"{self.base}/broken")
        self.assertNotIsInstance(caught.exception, fetch.NotFound)

    def test_unreachable_server_is_an_error(self):
        closed = http.server.HTTPServer(("127.0.0.1", 0), _Handler)
        port = closed.server_address[1]
        closed.server_close()
        with self.assertRaises(FetchError) as caught:
            fetch.load_manifest(f"http://127.0.0.1:{port}/manifest.json")
        self.assertNotIsInstance(caught.exception, fetch.NotFound)

    def test_download(self):
        dest = self.tmp / "copy.zip"
        size = fetch.download(f"{self.base}/google_transit.zip", dest)
        self.assertEqual(size, dest.stat().st_size)
        self.assertEqual(dest.read_bytes(), (self.tmp / "google_transit.zip").read_bytes())

    def test_download_over_the_limit_leaves_no_file(self):
        dest = self.tmp / "copy.zip"
        with self.assertRaisesRegex(FetchError, "larger than the limit"):
            fetch.download(f"{self.base}/google_transit.zip", dest, max_bytes=100)
        self.assertFalse(dest.exists())

    def test_failed_download_leaves_no_file(self):
        dest = self.tmp / "copy.zip"
        with self.assertRaises(fetch.NotFound):
            fetch.download(f"{self.base}/absent.zip", dest)
        self.assertFalse(dest.exists())


if __name__ == "__main__":
    unittest.main()

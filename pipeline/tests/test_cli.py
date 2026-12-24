import contextlib
import hashlib
import io
import json
import lzma
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from datetime import date, datetime, timezone
from pathlib import Path
from unittest import mock

from torrens_pipeline import fetch
from torrens_pipeline.__main__ import EXIT_ERROR, EXIT_REFUSED, main
from torrens_pipeline.compile import compile_bundle
from torrens_pipeline.validate import adelaide_today

PIPELINE = Path(__file__).resolve().parents[1]
FIXTURE = PIPELINE / "fixtures" / "gtfs-mini"
TODAY = date(2027, 1, 4)
NOW = datetime(2027, 1, 4, 3, 30, tzinfo=timezone.utc)
OUTPUT_NAMES = ["manifest.json", "torrens-9001.sqlite.xz"]


def zip_feed(path, *, skip=(), extra=()):
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        for source in sorted(FIXTURE.iterdir()):
            if source.name not in skip:
                archive.write(source, source.name)
        for name, content in extra:
            archive.writestr(name, content)
    return path


class CliTestCase(unittest.TestCase):
    today = TODAY  # a test can move the clock by setting self.today

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.out = self.tmp / "out"
        # Never write to a real $GITHUB_OUTPUT, and fail loudly on any attempt to reach the network.
        patches = [
            mock.patch.dict("os.environ"),
            mock.patch("urllib.request.urlopen", side_effect=AssertionError("network access in a test")),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        os.environ.pop("GITHUB_OUTPUT", None)

    def run_cli(self, *argv):
        """Run the CLI with a pinned clock. Returns (exit code, stdout, stderr)."""
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            try:
                code = main([str(arg) for arg in argv], today=self.today, now=NOW)
            except SystemExit as exit_:  # argparse usage errors
                code = exit_.code
        return code, stdout.getvalue(), stderr.getvalue()

    def out_names(self):
        return sorted(p.name for p in self.out.iterdir()) if self.out.exists() else []

    def assert_no_output(self):
        self.assertEqual(self.out_names(), [])

    def direct_bundle(self):
        path = self.tmp / "direct.sqlite"
        compile_bundle(FIXTURE, path)
        return path.read_bytes()

    def assert_built(self):
        """The out folder holds exactly a manifest and the bundle it describes."""
        self.assertEqual(self.out_names(), OUTPUT_NAMES)
        manifest = json.loads((self.out / "manifest.json").read_text())
        compressed = (self.out / "torrens-9001.sqlite.xz").read_bytes()
        bundle = lzma.decompress(compressed, format=lzma.FORMAT_XZ)
        self.assertEqual(bundle, self.direct_bundle())
        self.assertEqual(
            manifest,
            {
                "schema_version": 2,
                "feed_version": 9001,
                "valid_from": "2027-01-04",
                "valid_to": "2027-04-30",
                "generated_at": "2027-01-04T03:30:00Z",
                "bundle": {
                    "url": "torrens-9001.sqlite.xz",
                    "bytes": len(compressed),
                    "sha256": hashlib.sha256(compressed).hexdigest(),
                    "uncompressed_bytes": len(bundle),
                    "uncompressed_sha256": hashlib.sha256(bundle).hexdigest(),
                },
                "stats": {
                    "trips": 15,
                    "stops": 14,
                    "routes": 4,
                    "patterns": 5,
                    "timings": 6,
                    "links": 8,
                    "shapes": 5,
                    "trips_with_line": 14,
                },
            },
        )
        return manifest


class BuildTests(CliTestCase):
    def test_build_from_a_gtfs_folder(self):
        code, stdout, stderr = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out)
        self.assertEqual((code, stderr), (0, ""))
        self.assertIn("compiled feed 9001: 15 trips, 14 stops", stdout)
        self.assertIn("8 links, 5 route lines (14 trips have one)", stdout)
        self.assert_built()

    def test_build_from_a_zip(self):
        code, _, stderr = self.run_cli("build", "--zip", zip_feed(self.tmp / "feed.zip"), "--out", self.out)
        self.assertEqual((code, stderr), (0, ""))
        self.assert_built()

    def test_build_downloads_the_latest_zip_by_default(self):
        zip_path = zip_feed(self.tmp / "feed.zip")
        with mock.patch.object(fetch, "ZIP_URL", zip_path.as_uri()):
            code, stdout, stderr = self.run_cli("build", "--out", self.out)
        self.assertEqual((code, stderr), (0, ""))
        self.assertIn(f"downloaded {zip_path.as_uri()}", stdout)
        self.assert_built()

    def test_build_creates_the_out_folder_and_leaves_other_files_alone(self):
        self.out = self.tmp / "a" / "b"
        self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out)
        self.assert_built()
        (self.out / "torrens-9000.sqlite.xz").write_bytes(b"old")
        self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out)
        self.assertEqual((self.out / "torrens-9000.sqlite.xz").read_bytes(), b"old")

    def test_build_reports_the_version_to_the_workflow(self):
        os.environ["GITHUB_OUTPUT"] = str(self.tmp / "github_output")
        self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out)
        self.assertEqual((self.tmp / "github_output").read_text(), "publish=true\nversion=9001\nbundle=torrens-9001.sqlite.xz\nschema=2\n")

    def test_zip_with_a_path_traversal_member_is_rejected(self):
        zip_path = zip_feed(self.tmp / "feed.zip", extra=[("../evil.txt", "x")])
        code, _, stderr = self.run_cli("build", "--zip", zip_path, "--out", self.out)
        self.assertEqual(code, EXIT_ERROR)
        self.assertIn("unsafe member path '../evil.txt'", stderr)
        self.assert_no_output()
        self.assertFalse((self.tmp / "evil.txt").exists())

    def test_zip_with_a_missing_file_is_rejected(self):
        zip_path = zip_feed(self.tmp / "feed.zip", skip=["stop_times.txt"])
        code, _, stderr = self.run_cli("build", "--zip", zip_path, "--out", self.out)
        self.assertEqual(code, EXIT_ERROR)
        self.assertIn("missing required file(s): stop_times.txt", stderr)
        self.assert_no_output()

    def test_gtfs_dir_and_zip_are_mutually_exclusive(self):
        code, _, stderr = self.run_cli("build", "--gtfs-dir", FIXTURE, "--zip", "feed.zip", "--out", self.out)
        self.assertEqual(code, 2)
        self.assertIn("not allowed with argument", stderr)
        self.assert_no_output()

    def test_max_trip_drop_must_be_a_fraction(self):
        for value in ("30", "-0.1", "lots"):
            with self.subTest(value=value):
                code, _, stderr = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--max-trip-drop", value)
                self.assertEqual(code, 2)
                self.assertIn("not a fraction between 0 and 1", stderr)
        self.assert_no_output()

    def test_runs_as_a_module(self):
        # The real entry point. --today stands in for the clock: the mini feed only covers early 2027.
        command = [sys.executable, "-m", "torrens_pipeline", "build", "--gtfs-dir", "fixtures/gtfs-mini", "--out", str(self.out)]
        result = subprocess.run([*command, "--max-trip-drop", "0.3", "--today", "2027-01-04"], cwd=PIPELINE, capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(self.out_names(), OUTPUT_NAMES)

    def test_today_must_be_a_date(self):
        code, _, stderr = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--today", "tomorrow")
        self.assertEqual(code, 2)
        self.assertIn("is not a date like 2027-01-04", stderr)
        self.assert_no_output()

    def test_bundle_url_base_makes_the_bundle_address_absolute(self):
        base = "https://example.test/releases/download/feed-{version}-v{schema}/"
        code, _, _ = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--bundle-url-base", base)
        self.assertEqual(code, 0)
        manifest = json.loads((self.out / "manifest.json").read_text())
        self.assertEqual(manifest["bundle"]["url"], "https://example.test/releases/download/feed-9001-v2/torrens-9001.sqlite.xz")

    def test_the_same_feed_is_published_again_when_the_published_bundle_is_in_an_older_format(self):
        previous = self.tmp / "previous.json"
        previous.write_text(json.dumps({"schema_version": 1, "feed_version": 9001, "stats": {"trips": 15}}))
        code, stdout, _ = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--previous-manifest", previous)
        self.assertEqual(code, 0)
        self.assertNotIn("nothing to publish", stdout)
        self.assert_built()
        # The same feed in the current format is not published twice.
        shutil.rmtree(self.out)
        previous.write_text(json.dumps({"schema_version": 2, "feed_version": 9001, "stats": {"trips": 15}}))
        code, stdout, _ = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--previous-manifest", previous)
        self.assertEqual(code, 0)
        self.assertIn("nothing to publish", stdout)
        self.assert_no_output()

    def test_a_version_that_is_already_published_is_not_published_again(self):
        os.environ["GITHUB_OUTPUT"] = str(self.tmp / "github_output")
        for published in (9001, 9002):  # the same version, and an upstream rollback
            with self.subTest(published=published):
                previous = self.tmp / f"previous-{published}.json"
                previous.write_text(json.dumps({"feed_version": published, "stats": {"trips": 15}}))
                code, stdout, _ = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--previous-manifest", previous)
                self.assertEqual(code, 0)
                self.assertIn(f"feed 9001 is not newer than the published {published}: nothing to publish", stdout)
                self.assert_no_output()
        self.assertEqual((self.tmp / "github_output").read_text(), "publish=false\nversion=9001\n" * 2)

    def test_a_feed_the_compiler_cannot_read_is_a_one_line_error(self):
        feed = self.tmp / "feed"
        shutil.copytree(FIXTURE, feed)
        lines = (feed / "stop_times.txt").read_text().splitlines(keepends=True)
        (feed / "stop_times.txt").write_text("".join(lines + [lines[1]]))  # the first call of a trip, twice
        code, _, stderr = self.run_cli("build", "--gtfs-dir", feed, "--out", self.out)
        self.assertEqual(code, EXIT_ERROR)
        self.assertRegex(stderr, r"^error: could not compile the feed: trip \d+ repeats a stop_sequence")
        self.assertEqual(len(stderr.splitlines()), 1)
        self.assert_no_output()


class ValidationRefusalTests(CliTestCase):
    def feed_with(self, name, keep_lines):
        """A copy of the mini feed with one file cut down to its first lines."""
        feed = self.tmp / "feed"
        shutil.copytree(FIXTURE, feed)
        lines = (feed / name).read_text().splitlines(keepends=True)
        (feed / name).write_text("".join(lines[:keep_lines]))
        return feed

    def previous_manifest(self, **stats):
        path = self.tmp / "previous.json"
        path.write_text(json.dumps({"feed_version": 9000, "stats": stats} if stats else {"feed_version": 9000}))
        return path

    def assert_refused(self, message, *argv):
        code, _, stderr = self.run_cli("build", "--out", self.out, *argv)
        self.assertEqual(code, EXIT_REFUSED)
        self.assertIn("refusing to publish:", stderr)
        self.assertIn(message, stderr)
        self.assert_no_output()

    def test_refuses_a_bundle_with_no_trips(self):
        self.assert_refused("the bundle has no trips", "--gtfs-dir", self.feed_with("trips.txt", 1))

    def test_refuses_a_bundle_with_no_stops(self):
        self.assert_refused("the bundle has no stops", "--gtfs-dir", self.feed_with("stops.txt", 1))

    def test_refuses_an_expired_feed(self):
        self.today = date(2027, 5, 1)
        self.assert_refused("the feed ended on 2027-04-30, before today in Adelaide (2027-05-01)", "--gtfs-dir", FIXTURE)

    def test_refuses_a_feed_that_has_not_started(self):
        self.today = date(2027, 1, 3)
        self.assert_refused("the feed starts on 2027-01-04, after today in Adelaide (2027-01-03)", "--gtfs-dir", FIXTURE)

    def test_refuses_a_bundle_whose_services_never_run(self):
        feed = self.feed_with("calendar.txt", 1)
        (feed / "calendar_dates.txt").write_text((feed / "calendar_dates.txt").read_text().splitlines(keepends=True)[0])
        self.assert_refused("no trip has a service that ever runs", "--gtfs-dir", feed)

    def test_refuses_a_bundle_whose_stops_are_missing(self):
        self.assert_refused("stop calls refer to a stop that is not in the bundle", "--gtfs-dir", self.feed_with("stops.txt", 2))

    def test_refuses_a_bundle_with_nothing_running_this_week(self):
        # Service 4 runs only on 2027-01-26; cut every other calendar away.
        feed = self.feed_with("calendar.txt", 1)
        self.today = date(2027, 2, 1)
        self.assert_refused("no trip runs in the 7 days from 2027-02-01", "--gtfs-dir", feed)

    def test_refuses_a_feed_without_shapes(self):
        # shapes.txt is optional in the zip and for the compiler, but a release without route lines is not published.
        message = "only 0 of 15 trips (0.0%) have a route line; the limit is 90% (is shapes.txt missing?)"
        feed = self.tmp / "feed"
        shutil.copytree(FIXTURE, feed)
        (feed / "shapes.txt").unlink()
        self.assert_refused(message, "--gtfs-dir", feed)
        self.assert_refused(message, "--zip", zip_feed(self.tmp / "feed.zip", skip=["shapes.txt"]))

    def test_refuses_a_bundle_with_no_walking_links(self):
        # Every stop a kilometre or more from the next, and no stations.
        feed = self.tmp / "feed"
        shutil.copytree(FIXTURE, feed)
        lines = (feed / "stops.txt").read_text().splitlines()
        rows = [line.split(",") for line in lines[1:]]
        spread = [lines[0]] + [f"{row[0]},,Stop {row[0]},,{-34.0 - index / 100},138.6,,,,,," for index, row in enumerate(rows)]
        (feed / "stops.txt").write_text("\n".join(spread) + "\n")
        self.assert_refused("the bundle has no walking links between stops", "--gtfs-dir", feed)

    def test_refuses_a_large_drop_in_stops_or_routes(self):
        previous = self.previous_manifest(trips=15, stops=30, routes=10)
        self.assert_refused("stops dropped by 53.3% since the previous release (30 to 14)", "--gtfs-dir", FIXTURE, "--previous-manifest", previous)
        self.assert_refused("routes dropped by 60.0% since the previous release (10 to 4)", "--gtfs-dir", FIXTURE, "--previous-manifest", previous)

    def test_today_defaults_to_the_date_in_adelaide(self):
        self.today = None
        with mock.patch("torrens_pipeline.__main__.adelaide_today", return_value=date(2027, 5, 1)) as today:
            self.assert_refused("before today in Adelaide (2027-05-01)", "--gtfs-dir", FIXTURE)
        today.assert_called_once_with(NOW)

    def test_a_build_that_is_given_the_date_never_looks_up_the_time_zone(self):
        # The builder on AWS passes today itself: its machine may have no time-zone database.
        with mock.patch("torrens_pipeline.validate.ZoneInfo", side_effect=AssertionError("looked up a time zone")):
            code, _, stderr = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out)
        self.assertEqual((code, stderr), (0, ""))
        self.assert_built()

    def test_refuses_a_large_trip_drop(self):
        previous = self.previous_manifest(trips=22)  # 15 trips now: a 31.8% drop
        self.assert_refused(
            "trips dropped by 31.8% since the previous release (22 to 15); the limit is 30.0%",
            "--gtfs-dir", FIXTURE, "--previous-manifest", previous,
        )
        self.assert_refused("the limit is 30.0%", "--gtfs-dir", FIXTURE, "--previous-manifest", previous.as_uri())

    def test_max_trip_drop_overrides_the_threshold(self):
        previous = self.previous_manifest(trips=22)
        code, _, _ = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--previous-manifest", previous, "--max-trip-drop", "0.32")
        self.assertEqual(code, 0)
        self.assert_built()
        shutil.rmtree(self.out)
        self.assert_refused("the limit is 10.0%", "--gtfs-dir", FIXTURE, "--previous-manifest", self.previous_manifest(trips=17), "--max-trip-drop", "0.1")

    def test_previous_manifest_without_stats_skips_the_comparison(self):
        code, _, _ = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--previous-manifest", self.previous_manifest())
        self.assertEqual(code, 0)
        self.assert_built()

    def test_missing_previous_manifest_skips_the_comparison(self):
        code, stdout, _ = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--previous-manifest", self.tmp / "absent.json")
        self.assertEqual(code, 0)
        self.assertIn("skipping the trip count comparison", stdout)
        self.assert_built()

    def test_unreadable_previous_manifest_is_an_error(self):
        previous = self.tmp / "previous.json"
        previous.write_text("<html>")
        code, _, stderr = self.run_cli("build", "--gtfs-dir", FIXTURE, "--out", self.out, "--previous-manifest", previous)
        self.assertEqual(code, EXIT_ERROR)
        self.assertIn("not valid JSON", stderr)
        self.assert_no_output()


class CheckTests(CliTestCase):
    def setUp(self):
        super().setUp()
        self.github_output = self.tmp / "github_output"
        os.environ["GITHUB_OUTPUT"] = str(self.github_output)
        self.version = self.tmp / "version.txt"
        self.version.write_text("1733\n")
        self.manifest = self.tmp / "manifest.json"

    def check(self, *argv):
        self.github_output.unlink(missing_ok=True)
        code, stdout, stderr = self.run_cli("check", "--version-url", self.version.as_uri(), *argv)
        self.assertEqual(stderr, "")
        return code, stdout.splitlines(), self.github_output.read_text()

    def test_newer_upstream_is_changed(self):
        self.manifest.write_text(json.dumps({"feed_version": 1730}))
        self.assertEqual(
            self.check("--manifest", self.manifest),
            (0, ["upstream feed_version: 1733", "published feed_version: 1730", "changed: true"], "changed=true\nversion=1733\n"),
        )

    def test_an_older_bundle_format_is_changed_even_for_the_same_feed(self):
        self.manifest.write_text(json.dumps({"schema_version": 1, "feed_version": 1733}))
        self.assertEqual(
            self.check("--manifest", self.manifest),
            (
                0,
                [
                    "upstream feed_version: 1733",
                    "published feed_version: 1733",
                    "published schema_version: 1 (this pipeline writes 2)",
                    "changed: true",
                ],
                "changed=true\nversion=1733\n",
            ),
        )
        # The current format, or a manifest that states none, is not a reason to publish again.
        for manifest in ({"schema_version": 2, "feed_version": 1733}, {"feed_version": 1733}):
            self.manifest.write_text(json.dumps(manifest))
            self.assertEqual(self.check("--manifest", self.manifest)[2], "changed=false\nversion=1733\n")

    def test_same_version_is_unchanged(self):
        self.manifest.write_text(json.dumps({"feed_version": 1733}))
        self.assertEqual(
            self.check("--manifest", self.manifest.as_uri()),
            (0, ["upstream feed_version: 1733", "published feed_version: 1733", "changed: false"], "changed=false\nversion=1733\n"),
        )

    def test_missing_manifest_is_changed(self):
        expected = (0, ["upstream feed_version: 1733", "published feed_version: none", "changed: true"], "changed=true\nversion=1733\n")
        self.assertEqual(self.check("--manifest", self.manifest), expected)
        self.assertEqual(self.check("--manifest", self.manifest.as_uri()), expected)
        self.assertEqual(self.check(), expected)

    def test_works_without_github_output(self):
        del os.environ["GITHUB_OUTPUT"]
        code, stdout, _ = self.run_cli("check", "--version-url", self.version.as_uri())
        self.assertEqual(code, 0)
        self.assertIn("changed: true", stdout)
        self.assertFalse(self.github_output.exists())

    def test_github_output_is_appended_to(self):
        self.github_output.write_text("earlier=1\n")
        self.run_cli("check", "--version-url", self.version.as_uri())
        self.assertEqual(self.github_output.read_text(), "earlier=1\nchanged=true\nversion=1733\n")

    def test_unreadable_upstream_version_is_an_error(self):
        self.version.write_text("<html>503</html>")
        code, stdout, stderr = self.run_cli("check", "--version-url", self.version.as_uri())
        self.assertEqual((code, stdout), (EXIT_ERROR, ""))
        self.assertIn("expected a version number", stderr)
        self.assertFalse(self.github_output.exists())

    def test_unreadable_manifest_is_an_error(self):
        self.manifest.write_text("<html>")
        code, _, stderr = self.run_cli("check", "--version-url", self.version.as_uri(), "--manifest", self.manifest)
        self.assertEqual(code, EXIT_ERROR)
        self.assertIn("not valid JSON", stderr)
        self.assertFalse(self.github_output.exists())


if __name__ == "__main__":
    unittest.main()

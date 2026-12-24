"""The builder: what a run decides, what it puts in the bucket and what it logs.

Most tests stand a fake in for the pipeline. RealPipelineTests run the
pipeline itself on its small fixture feed. No AWS, no boto3, no network.
"""

import calendar
import contextlib
import datetime
import hashlib
import io
import json
import logging
import lzma
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
import zipfile
from unittest import mock

from tests.fakes import FakeClock, FakeUpstream, MemoryStore
from torrens_realtime import builder, hosting
from torrens_realtime.builder import BucketError, Pipeline, S3Bucket, make_build, needs_building, pipeline_folder

BACKEND = pathlib.Path(__file__).resolve().parents[1]
REPO = BACKEND.parent
FIXTURE = REPO / "pipeline" / "fixtures" / "gtfs-mini"  # feed 9001, valid from 2027-01-04 to 2027-04-30

# 2 pm on 4 January 2027 in Adelaide.
T = float(calendar.timegm((2027, 1, 4, 3, 30, 0)))
ENVIRON = {hosting.ENV_BUCKET: "the-bucket", hosting.ENV_TABLE: "the-feed-table"}
ADDRESS = "https://files.example.invalid/google_transit.zip"


def manifest_of(version: int, schema: int = 2, **stats) -> bytes:
    """A published manifest, as the pipeline writes one."""
    manifest = {"schema_version": schema, "feed_version": version, "bundle": {"url": f"bundles/feed-{version}-v{schema}/torrens-{version}.sqlite.xz"}}
    if stats:
        manifest["stats"] = stats
    return (json.dumps(manifest, indent=2) + "\n").encode()


class MemoryBucket:
    """The Bucket interface in memory. It keeps what is asked of it and can be told to fail."""

    def __init__(self):
        self.objects: dict[str, bytes] = {}
        self.headers: dict[str, tuple[str, str]] = {}  # key -> (content type, cache control)
        self.gets: list[str] = []
        self.puts: list[str] = []
        self.fail_gets = False
        self.fail_puts: set[str] = set()

    def get(self, key: str, limit: int) -> bytes | None:
        self.gets.append(key)
        if self.fail_gets:
            raise BucketError("the bucket cannot be read")
        return self.objects.get(key)

    def put(self, key: str, body: bytes, content_type: str, cache_control: str) -> None:
        self.puts.append(key)
        if key in self.fail_puts:
            raise BucketError("the bucket cannot be written")
        self.objects[key] = body
        self.headers[key] = (content_type, cache_control)


class FakePipeline:
    """Stands in for the pipeline's main(). It keeps what it was asked and
    does what the test told it: write a bundle and a manifest for `version`,
    write nothing, refuse, or fail."""

    def __init__(self, version: int | None = 1735, schema: int = 2):
        self.version = version  # the feed it "compiles"; None: it finds the feed not newer and writes nothing
        self.schema = schema
        self.code = 0
        self.refuses: list[str] = []
        self.raises: BaseException | None = None
        self.spoil = None  # called with the out folder after the files are written
        self.calls: list[dict] = []
        self.loads = 0

    def load(self) -> Pipeline:
        self.loads += 1
        return Pipeline(2, self.main)

    def main(self, argv, *, today=None, now=None):
        options = {argv[index]: argv[index + 1] for index in range(1, len(argv), 2)}
        previous = options.get("--previous-manifest")
        work = pathlib.Path(options["--out"]).parent
        self.calls.append(
            {
                "argv": list(argv),
                "options": options,
                "today": today,
                "now": now,
                "previous": pathlib.Path(previous).read_bytes() if previous else None,
                "work_before": sorted(path.name for path in work.iterdir()),
                "tempdir": tempfile.gettempdir(),
                "github_output": os.environ.get("GITHUB_OUTPUT"),
            }
        )
        # What the real one prints must never reach the log.
        print(f"downloaded {ADDRESS} (23000000 bytes)")
        if self.raises is not None:
            raise self.raises
        if self.refuses:
            print("refusing to publish:", file=sys.stderr)
            for problem in self.refuses:
                print(f"  - {problem}", file=sys.stderr)
            return 3
        if self.code:
            print(f"error: {ADDRESS}: HTTP 503", file=sys.stderr)
            return self.code
        if self.version is None:
            print("feed 1735 is not newer than the published 1735: nothing to publish")
            return 0
        out = pathlib.Path(options["--out"])
        out.mkdir(parents=True)
        name = f"torrens-{self.version}.sqlite.xz"
        bundle = f"the bundle of feed {self.version}".encode()
        base = options["--bundle-url-base"].replace("{version}", str(self.version)).replace("{schema}", str(self.schema))
        manifest = {
            "schema_version": self.schema,
            "feed_version": self.version,
            "bundle": {"url": f"{base}/{name}", "bytes": len(bundle), "sha256": hashlib.sha256(bundle).hexdigest()},
        }
        (out / name).write_bytes(bundle)
        (out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        if self.spoil:
            self.spoil(out)
        print(f"wrote {out / name}")
        return 0


class BuilderTestCase(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.work = pathlib.Path(folder.name) / "work"
        self.clock = FakeClock(T)
        self.upstream = FakeUpstream(version=b"1735\n")
        self.store = MemoryStore()
        self.bucket = MemoryBucket()
        self.pipeline = FakePipeline()
        self.lines: list[str] = []
        self.named: list[tuple[str, str]] = []  # the bucket and the table the builder asked for
        self.build = self.make()

    def make(self, environ=ENVIRON, **dependencies):
        def store_for(name):
            self.named.append(("table", name))
            return self.store

        def bucket_for(name):
            self.named.append(("bucket", name))
            return self.bucket

        defaults = dict(
            fetch=self.upstream,
            clock=self.clock,
            store_for=store_for,
            bucket_for=bucket_for,
            pipeline=self.pipeline.load,
            log=self.lines.append,
            timer=self.clock,
            work_folder=self.work,
        )
        return make_build(environ, **(defaults | dependencies))

    def run_build(self, event=None):
        """One run. Nothing but the one log line may be printed."""
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            report = self.build({} if event is None else event, None)
        self.assertEqual((stdout.getvalue(), stderr.getvalue()), ("", ""))
        return report

    def publish(self, version: int, schema: int = 2, **stats) -> bytes:
        """Puts a manifest in the bucket, as an earlier run would have left it."""
        self.bucket.objects[hosting.MANIFEST_KEY] = manifest_of(version, schema, **stats)
        return self.bucket.objects[hosting.MANIFEST_KEY]

    def line(self) -> dict:
        self.assertEqual(len(self.lines), 1)
        return json.loads(self.lines[0])


class PublishTests(BuilderTestCase):
    def test_the_first_run_ever_builds_and_publishes(self):
        report = self.run_build()

        self.assertEqual(report, {"build": "published", "published": 1735, "upstream": 1735})
        key = "bundles/feed-1735-v2/torrens-1735.sqlite.xz"
        self.assertEqual(self.bucket.objects[key], b"the bundle of feed 1735")
        manifest = json.loads(self.bucket.objects["manifest.json"])
        self.assertEqual(manifest["feed_version"], 1735)
        self.assertEqual(hosting.bundle_key(manifest), key)

    def test_the_bundle_goes_up_before_the_manifest(self):
        self.run_build()

        self.assertEqual(self.bucket.puts, ["bundles/feed-1735-v2/torrens-1735.sqlite.xz", "manifest.json"])

    def test_each_object_carries_its_type_and_how_long_it_may_be_cached(self):
        self.run_build()

        self.assertEqual(
            self.bucket.headers,
            {
                "bundles/feed-1735-v2/torrens-1735.sqlite.xz": ("application/x-xz", "public, max-age=31536000, immutable"),
                "manifest.json": ("application/json", "public, max-age=60"),
            },
        )

    def test_the_manifest_is_uploaded_byte_for_byte_as_the_pipeline_wrote_it(self):
        written = []
        self.pipeline.spoil = lambda out: written.append((out / "manifest.json").read_bytes())

        self.run_build()

        self.assertEqual(self.bucket.objects["manifest.json"], written[0])

    def test_runs_the_pipelines_build_into_the_work_folder(self):
        self.run_build()

        call = self.pipeline.calls[0]
        self.assertEqual(call["argv"], ["build", "--out", str(self.work / "out"), "--bundle-url-base", "bundles/feed-{version}-v{schema}"])
        self.assertIsNone(call["previous"])

    def test_gives_the_pipeline_the_date_in_adelaide_and_the_time(self):
        self.run_build()

        self.assertEqual(self.pipeline.calls[0]["today"], datetime.date(2027, 1, 4))
        self.assertEqual(self.pipeline.calls[0]["now"], datetime.datetime(2027, 1, 4, 3, 30, tzinfo=datetime.timezone.utc))

    def test_the_date_is_adelaides_not_utcs(self):
        self.clock.now = float(calendar.timegm((2027, 1, 4, 13, 30, 0)))  # half past midnight on the 5th in Adelaide

        self.run_build()

        self.assertEqual(self.pipeline.calls[0]["today"], datetime.date(2027, 1, 5))

    def test_a_newer_feed_replaces_the_published_one(self):
        before = self.publish(1734, trips=15000)

        report = self.run_build()

        self.assertEqual(report, {"build": "published", "published": 1735, "upstream": 1735})
        self.assertEqual(json.loads(self.bucket.objects["manifest.json"])["feed_version"], 1735)
        # The pipeline compares its counts with the manifest that was published.
        call = self.pipeline.calls[0]
        self.assertEqual(call["options"]["--previous-manifest"], str(self.work / "published.json"))
        self.assertEqual(call["previous"], before)

    def test_old_bundles_stay_in_the_bucket(self):
        self.publish(1734)
        self.bucket.objects["bundles/feed-1734-v2/torrens-1734.sqlite.xz"] = b"the bundle of feed 1734"

        self.run_build()

        self.assertEqual(self.bucket.objects["bundles/feed-1734-v2/torrens-1734.sqlite.xz"], b"the bundle of feed 1734")

    def test_the_same_feed_is_built_again_when_the_published_bundle_is_in_an_older_format(self):
        self.publish(1735, schema=1)

        report = self.run_build()

        self.assertEqual(report, {"build": "published", "published": 1735, "upstream": 1735})
        self.assertIn("bundles/feed-1735-v2/torrens-1735.sqlite.xz", self.bucket.objects)

    def test_takes_the_build_lease_for_long_enough_to_outlast_the_build(self):
        self.run_build()

        self.assertEqual(self.store.leases["build.lease"], T + 270)
        self.assertEqual(self.named, [("bucket", "the-bucket"), ("table", "the-feed-table")])

    def test_max_trip_drop_from_the_event_reaches_the_pipeline(self):
        self.run_build({"max_trip_drop": 0.5})

        self.assertEqual(self.pipeline.calls[0]["options"]["--max-trip-drop"], "0.5")

    def test_the_schedules_event_asks_for_the_pipelines_own_limit(self):
        self.run_build({"scheduled_time": "2027-01-04T03:30:00Z"})

        self.assertNotIn("--max-trip-drop", self.pipeline.calls[0]["options"])

    def test_logs_one_line(self):
        report = self.run_build()

        self.assertEqual(self.line(), {"level": "INFO", "ms": 0, **report})


class NothingNewTests(BuilderTestCase):
    def test_a_published_feed_that_is_the_publishers_is_left_alone(self):
        before = self.publish(1735)

        report = self.run_build()

        self.assertEqual(report, {"build": "nothing new", "published": 1735, "upstream": 1735})
        self.assertEqual(self.pipeline.calls, [])
        self.assertEqual(self.bucket.puts, [])
        self.assertEqual(self.bucket.objects, {"manifest.json": before})
        self.assertEqual(self.line()["level"], "INFO")

    def test_the_routine_run_never_touches_the_lease_or_the_table(self):
        self.publish(1735)

        self.run_build()

        self.assertEqual(self.store.lease_attempts, [])
        self.assertEqual(self.named, [("bucket", "the-bucket")])

    def test_the_routine_run_reads_the_manifest_and_the_version_once_each(self):
        self.publish(1735)

        self.run_build()

        self.assertEqual(self.bucket.gets, ["manifest.json"])
        self.assertEqual(len(self.upstream.calls), 1)

    def test_a_publishers_version_that_went_back_starts_no_build(self):
        # A stale copy of the version file from the publisher's CDN, or a rollback.
        before = self.publish(1735)
        self.upstream.version = b"1734\n"

        report = self.run_build()

        self.assertEqual(report, {"build": "nothing new", "published": 1735, "upstream": 1734})
        self.assertEqual((self.pipeline.calls, self.store.lease_attempts, self.bucket.puts), ([], [], []))
        self.assertEqual(self.bucket.objects, {"manifest.json": before})

    def test_a_feed_the_pipeline_finds_not_newer_publishes_nothing(self):
        # The publisher's version file says 1736 while its zip still holds 1735.
        before = self.publish(1735)
        self.upstream.version = b"1736\n"
        self.pipeline.version = None

        report = self.run_build()

        self.assertEqual(report, {"build": "nothing new", "published": 1735, "upstream": 1736})
        self.assertEqual(len(self.pipeline.calls), 1)
        self.assertEqual(self.bucket.puts, [])
        self.assertEqual(self.bucket.objects, {"manifest.json": before})
        self.assertEqual(self.line()["level"], "INFO")


class BusyTests(BuilderTestCase):
    def test_a_build_that_another_copy_is_running_is_left_to_it(self):
        self.store.leases["build.lease"] = T + 100

        report = self.run_build()

        self.assertEqual(report, {"build": "busy", "published": None, "upstream": 1735})
        self.assertEqual(self.pipeline.calls, [])
        self.assertEqual(self.bucket.puts, [])
        self.assertEqual(self.line()["level"], "INFO")

    def test_a_lease_that_has_run_out_is_taken(self):
        self.store.leases["build.lease"] = T - 1

        self.assertEqual(self.run_build()["build"], "published")

    def test_two_runs_by_hand_inside_the_build_lease_build_once(self):
        self.pipeline.version = None  # so the second run still has something to build

        first, second = self.run_build({"force": True})["build"], self.run_build({"force": True})["build"]

        self.assertEqual((first, second), ("nothing new", "busy"))
        self.assertEqual(len(self.pipeline.calls), 1)

    def test_a_run_by_hand_is_busy_only_while_the_build_lease_lasts(self):
        self.pipeline.version = None
        self.run_build({"force": True})
        self.clock.advance(hosting.BUILD_LEASE_SECONDS)

        self.assertEqual(self.run_build({"force": True})["build"], "nothing new")
        self.assertEqual(len(self.pipeline.calls), 2)


class WaitingTests(BuilderTestCase):
    """The schedule builds at most once in half an hour, whatever the last build ended in."""

    def test_a_scheduled_build_takes_the_retry_lease_for_half_an_hour(self):
        self.run_build()

        self.assertEqual(self.store.leases, {"build.retry": T + 1770, "build.lease": T + 270})
        self.assertEqual(self.store.lease_attempts, [T, T])

    def test_the_schedule_waits_after_an_attempt_of_any_kind_and_then_builds_again(self):
        def published():
            self.upstream.version = b"1736\n"  # the publisher is already one feed further on

        attempts = {
            "published": published,
            "refused": lambda: vars(self.pipeline).update(refuses=["the bundle has no trips"]),
            "nothing new": lambda: vars(self.pipeline).update(version=None),
            "failed: pipeline": lambda: vars(self.pipeline).update(code=1),
            "failed: bundle": lambda: vars(self.bucket).update(fail_puts={"bundles/feed-1735-v2/torrens-1735.sqlite.xz"}),
            "failed: publish": lambda: vars(self.bucket).update(fail_puts={"manifest.json"}),
            "failed: output": lambda: vars(self.pipeline).update(spoil=lambda out: (out / "manifest.json").write_text("{")),
            "busy": lambda: self.store.leases.update({"build.lease": self.clock.now + 200}),
        }
        for outcome, arrange in attempts.items():
            with self.subTest(after=outcome):
                self.setUp()
                self.publish(1734)
                arrange()
                self.assertEqual(self.run_build()["build"], outcome)
                builds = len(self.pipeline.calls)

                for _ in range(5):  # every five minutes, up to 25 minutes on
                    self.clock.advance(300)
                    self.assertEqual(self.run_build()["build"], "waiting")
                self.assertEqual(len(self.pipeline.calls), builds)

                self.clock.advance(300)  # half an hour after the attempt
                self.assertNotEqual(self.run_build()["build"], "waiting")
                self.assertEqual(len(self.pipeline.calls), builds + 1)

    def test_a_waiting_run_reports_both_versions_at_info(self):
        self.publish(1734)
        self.store.leases["build.retry"] = T + 100

        report = self.run_build()

        self.assertEqual(report, {"build": "waiting", "published": 1734, "upstream": 1735})
        self.assertEqual(self.line(), {"level": "INFO", "ms": 0, **report})

    def test_a_waiting_run_leaves_the_build_lease_alone(self):
        self.store.leases["build.retry"] = T + 100

        self.run_build()

        self.assertEqual(self.store.leases, {"build.retry": T + 100})
        self.assertEqual(self.store.lease_attempts, [T])

    def test_a_waiting_run_fetches_nothing_but_the_manifest_and_the_version(self):
        self.publish(1734)
        self.store.leases["build.retry"] = T + 100

        self.run_build()

        self.assertEqual(self.bucket.gets, ["manifest.json"])
        self.assertEqual(len(self.upstream.calls), 1)
        self.assertEqual((self.pipeline.calls, self.bucket.puts), ([], []))
        self.assertFalse(self.work.exists())

    def test_the_retry_lease_is_taken_before_the_build_lease(self):
        taken = []
        take = self.store.take_lease
        self.store.take_lease = lambda key, now, until: taken.append(key) or take(key, now, until)

        self.run_build()

        self.assertEqual(taken, ["build.retry", "build.lease"])

    def test_a_retry_lease_that_cannot_be_taken_is_a_failure_not_a_wait(self):
        self.store.fail_leases = True

        self.assertEqual(self.run_build()["build"], "failed: lease")
        self.assertEqual(self.pipeline.calls, [])

    def test_while_nothing_is_new_the_schedule_takes_no_retry_lease(self):
        self.publish(1735)

        self.run_build()

        self.assertEqual(self.store.leases, {})


class ByHandTests(BuilderTestCase):
    """A run whose event gives max_trip_drop or "force": true does not wait
    for the schedule's half hour, and does not start one."""

    EVENTS = ({"max_trip_drop": 0.5}, {"force": True}, {"force": True, "max_trip_drop": 0.3}, {"force": False, "max_trip_drop": 0})

    def test_builds_while_the_retry_lease_is_held_and_leaves_it_alone(self):
        for event in self.EVENTS:
            with self.subTest(event=event):
                self.setUp()
                self.publish(1734)
                self.store.leases["build.retry"] = T + 100

                report = self.run_build(event)

                self.assertEqual(report, {"build": "published", "published": 1735, "upstream": 1735})
                self.assertEqual(self.store.leases, {"build.retry": T + 100, "build.lease": T + 270})

    def test_does_not_take_the_retry_lease(self):
        for event in self.EVENTS:
            with self.subTest(event=event):
                self.setUp()

                self.run_build(event)

                self.assertEqual(self.store.leases, {"build.lease": T + 270})
                self.assertEqual(self.store.lease_attempts, [T])

    def test_gets_through_right_after_the_schedule_was_refused(self):
        self.publish(1734, trips=15000)
        self.pipeline.refuses = ["trips dropped by 35.0% since the previous release (15000 to 9750); the limit is 30.0%"]
        self.assertEqual(self.run_build()["build"], "refused")
        self.pipeline.refuses = []
        self.clock.advance(hosting.BUILD_LEASE_SECONDS)  # the scheduled build's own lease has run out

        self.assertEqual(self.run_build({"max_trip_drop": 0.5})["build"], "published")

    def test_is_busy_while_a_build_is_running(self):
        self.store.leases["build.lease"] = T + 100

        for event in self.EVENTS:
            with self.subTest(event=event):
                self.assertEqual(self.run_build(event)["build"], "busy")
        self.assertEqual(self.pipeline.calls, [])

    def test_still_builds_nothing_when_nothing_is_new(self):
        self.publish(1735)

        self.assertEqual(self.run_build({"force": True})["build"], "nothing new")
        self.assertEqual((self.pipeline.calls, self.store.lease_attempts), ([], []))

    def test_force_that_is_false_is_a_run_from_the_schedule(self):
        self.store.leases["build.retry"] = T + 100

        self.assertEqual(self.run_build({"force": False})["build"], "waiting")

    def test_force_reaches_the_pipeline_as_nothing(self):
        self.run_build({"force": True})

        self.assertEqual(self.pipeline.calls[0]["argv"], ["build", "--out", str(self.work / "out"), "--bundle-url-base", "bundles/feed-{version}-v{schema}"])

    def test_force_that_is_not_true_or_false_fails_before_anything_is_read(self):
        for value in ("true", 1, 0, None, "yes", [True]):
            with self.subTest(value=value):
                self.lines.clear()

                report = self.run_build({"force": value})

                self.assertEqual(report, {"build": "failed: event", "published": None, "upstream": None})
                self.assertEqual(self.line()["level"], "ERROR")
        self.assertEqual((self.bucket.gets, self.upstream.calls, self.pipeline.calls), ([], [], []))


class RefusedTests(BuilderTestCase):
    def setUp(self):
        super().setUp()
        self.before = self.publish(1734, trips=15000)
        self.pipeline.refuses = ["trips dropped by 35.0% since the previous release (15000 to 9750); the limit is 30.0%"]

    def test_a_feed_the_pipeline_refuses_is_not_published(self):
        report = self.run_build()

        self.assertEqual(report["build"], "refused")
        self.assertEqual((report["published"], report["upstream"]), (1734, 1735))
        self.assertEqual(self.bucket.puts, [])
        self.assertEqual(self.bucket.objects, {"manifest.json": self.before})

    def test_says_why_in_the_report_and_the_log(self):
        report = self.run_build()

        self.assertEqual(report["problems"], self.pipeline.refuses)
        self.assertEqual(self.line(), {"level": "INFO", "ms": 0, **report})

    def test_a_long_list_of_long_reasons_is_cut_short(self):
        self.pipeline.refuses = [f"reason {index} " + "x" * 500 for index in range(20)]

        problems = self.run_build()["problems"]

        self.assertEqual(len(problems), builder.MAX_PROBLEMS)
        self.assertEqual({len(problem) for problem in problems}, {builder.MAX_PROBLEM_LENGTH})
        self.assertTrue(problems[0].startswith("reason 0 "))

    def test_a_reason_that_could_hold_an_address_or_a_path_is_left_out(self):
        self.pipeline.refuses = [f"could not read {ADDRESS}", "the bundle has no trips", "nothing at /tmp/torrens-build/out", "bad \\\\share"]

        self.assertEqual(self.run_build()["problems"], ["the bundle has no trips"])


class EventTests(BuilderTestCase):
    def test_a_whole_number_is_a_fraction_too(self):
        self.run_build({"max_trip_drop": 1})

        self.assertEqual(self.pipeline.calls[0]["options"]["--max-trip-drop"], "1.0")

    def test_a_max_trip_drop_the_pipeline_would_turn_down_fails_before_anything_is_read(self):
        for value in (1.5, -0.1, "0.5", True, float("nan"), [0.5]):
            with self.subTest(value=value):
                self.lines.clear()

                report = self.run_build({"max_trip_drop": value})

                self.assertEqual(report, {"build": "failed: event", "published": None, "upstream": None})
                self.assertEqual(self.line()["level"], "ERROR")
        self.assertEqual((self.bucket.gets, self.upstream.calls, self.pipeline.calls), ([], [], []))

    def test_an_event_that_is_not_an_object_is_the_schedules(self):
        self.assertEqual(self.run_build("run")["build"], "published")


class FailureTests(BuilderTestCase):
    def assert_failed(self, word: str, published=None, upstream=None, event=None):
        report = self.run_build(event)
        self.assertEqual(report, {"build": f"failed: {word}", "published": published, "upstream": upstream})
        self.assertEqual(self.line(), {"level": "ERROR", "ms": 0, **report})
        return report

    def test_without_a_bucket_or_a_table_in_the_environment(self):
        for environ in ({}, {hosting.ENV_BUCKET: "the-bucket"}, {hosting.ENV_TABLE: "the-feed-table"}, {hosting.ENV_BUCKET: "", hosting.ENV_TABLE: "t"}):
            with self.subTest(environ=environ):
                self.lines.clear()
                self.build = self.make(environ)

                self.assert_failed("settings")
        self.assertEqual(self.named, [])

    def test_a_manifest_that_cannot_be_read_is_not_taken_for_none(self):
        self.publish(1734)
        self.bucket.fail_gets = True

        self.assert_failed("manifest")
        self.assertEqual((self.upstream.calls, self.store.lease_attempts, self.pipeline.calls, self.bucket.puts), ([], [], [], []))

    def test_a_published_manifest_that_is_not_a_json_object(self):
        for body in (b"<html>", b"[1735]", b"\xff\xfe", b""):
            with self.subTest(body=body):
                self.lines.clear()
                self.bucket.objects["manifest.json"] = body

                self.assert_failed("manifest")
        self.assertEqual(self.pipeline.calls, [])

    def test_a_version_that_cannot_be_fetched(self):
        self.publish(1734)
        self.upstream.version = OSError("timed out")

        self.assert_failed("version", published=1734)
        self.assertEqual((self.store.lease_attempts, self.pipeline.calls, self.bucket.puts), ([], [], []))

    def test_a_version_that_is_not_a_number(self):
        self.upstream.version = b"<html>Service Unavailable</html>"

        self.assert_failed("version")

    def test_a_pipeline_that_cannot_be_loaded(self):
        def missing():
            raise ModuleNotFoundError("No module named 'torrens_pipeline'")

        self.build = self.make(pipeline=missing)

        self.assert_failed("pipeline", upstream=1735)
        self.assertEqual(self.store.lease_attempts, [])

    def test_a_lease_that_cannot_be_taken(self):
        self.store.fail_leases = True

        self.assert_failed("lease", upstream=1735)
        self.assertEqual((self.pipeline.calls, self.bucket.puts), ([], []))

    def test_a_work_folder_that_cannot_be_made(self):
        blocker = self.work.parent / "a-file"
        blocker.write_bytes(b"")
        self.build = self.make(work_folder=blocker / "work")

        self.assert_failed("disk", upstream=1735)
        self.assertEqual(self.pipeline.calls, [])

    def test_a_pipeline_that_ends_in_an_error(self):
        before = self.publish(1734)
        self.pipeline.code = 1

        self.assert_failed("pipeline", published=1734, upstream=1735)
        self.assertEqual(self.bucket.objects, {"manifest.json": before})

    def test_a_pipeline_that_raises(self):
        for error in (MemoryError(), RuntimeError(ADDRESS), SystemExit(2)):
            with self.subTest(error=error):
                self.lines.clear()
                self.store.leases.clear()
                self.pipeline.raises = error

                self.assert_failed("pipeline", upstream=1735)
        self.assertEqual(self.bucket.puts, [])

    def test_an_exit_code_the_builder_does_not_know(self):
        self.pipeline.code = 2

        self.assert_failed("pipeline", upstream=1735)

    def test_a_bundle_that_cannot_be_uploaded_leaves_the_old_manifest_published(self):
        before = self.publish(1734)
        self.bucket.fail_puts = {"bundles/feed-1735-v2/torrens-1735.sqlite.xz"}

        self.assert_failed("bundle", published=1734, upstream=1735)
        self.assertEqual(self.bucket.puts, ["bundles/feed-1735-v2/torrens-1735.sqlite.xz"])  # the manifest was never tried
        self.assertEqual(self.bucket.objects, {"manifest.json": before})

    def test_a_manifest_that_cannot_be_uploaded_leaves_the_old_one_published(self):
        before = self.publish(1734)
        self.bucket.fail_puts = {"manifest.json"}

        self.assert_failed("publish", published=1734, upstream=1735)
        self.assertEqual(self.bucket.objects["manifest.json"], before)
        # The new bundle is there already, which harms nothing: no manifest names it.
        self.assertIn("bundles/feed-1735-v2/torrens-1735.sqlite.xz", self.bucket.objects)

    def test_a_failed_upload_is_made_good_by_the_next_run(self):
        self.publish(1734)
        self.bucket.fail_puts = {"manifest.json"}
        self.run_build()
        self.bucket.fail_puts = set()
        self.clock.advance(hosting.BUILD_RETRY_SECONDS)

        self.assertEqual(self.run_build(), {"build": "published", "published": 1735, "upstream": 1735})

    def test_output_the_manifest_does_not_describe_is_not_uploaded(self):
        def another_bundle(out):
            (out / "torrens-1735.sqlite.xz").write_bytes(b"not the bundle the manifest describes")

        def no_bundle(out):
            (out / "torrens-1735.sqlite.xz").unlink()

        def rewrite(change):
            def spoil(out):
                manifest = json.loads((out / "manifest.json").read_text())
                change(manifest)
                (out / "manifest.json").write_text(json.dumps(manifest))

            return spoil

        spoils = {
            "another bundle": another_bundle,
            "no bundle": no_bundle,
            "an absolute address": rewrite(lambda manifest: manifest["bundle"].update(url="https://example.invalid/torrens-1735.sqlite.xz")),
            "an address outside the layout": rewrite(lambda manifest: manifest["bundle"].update(url="../torrens-1735.sqlite.xz")),
            "no feed version": rewrite(lambda manifest: manifest.pop("feed_version")),
            "not json": lambda out: (out / "manifest.json").write_text("{"),
            "not an object": lambda out: (out / "manifest.json").write_text("[]"),
        }
        before = self.publish(1734)
        for name, spoil in spoils.items():
            with self.subTest(name):
                self.lines.clear()
                self.store.leases.clear()
                self.pipeline.spoil = spoil

                self.assert_failed("output", published=1734, upstream=1735)
        self.assertEqual(self.bucket.puts, [])
        self.assertEqual(self.bucket.objects, {"manifest.json": before})

    def test_a_bug_is_a_failure_that_names_its_type_and_nothing_else(self):
        def broken_clock():
            raise ZeroDivisionError(f"while reading {ADDRESS}")

        self.build = self.make(clock=broken_clock)

        report = self.run_build()

        self.assertEqual(report, {"build": "failed: internal", "published": None, "upstream": 1735, "error": "ZeroDivisionError"})
        self.assertEqual(self.line(), {"level": "ERROR", "ms": 0, **report})

    def test_never_raises_and_always_logs_one_line(self):
        self.bucket.fail_gets = True

        for _ in range(3):
            self.run_build()

        self.assertEqual(len(self.lines), 3)


class LogTests(BuilderTestCase):
    def test_nothing_the_pipeline_prints_reaches_the_log(self):
        self.publish(1734)
        outcomes = []
        for setting in ({"code": 1}, {"refuses": ["the bundle has no trips"]}, {"version": None}, {}):
            self.store.leases.clear()
            vars(self.pipeline).update({"code": 0, "refuses": [], "version": 1735} | setting)
            outcomes.append(self.run_build()["build"])  # run_build checks that nothing was printed

        self.assertEqual(outcomes, ["failed: pipeline", "refused", "nothing new", "published"])
        everything = "\n".join(self.lines)
        for secret in ("example.invalid", "downloaded", "the-bucket", "the-feed-table", str(self.work)):
            self.assertNotIn(secret, everything)

    def test_a_failure_carries_no_text_from_the_error(self):
        self.upstream.version = OSError(f"HTTP Error 503 from {ADDRESS}")

        self.run_build()

        self.assertEqual(self.line(), {"level": "ERROR", "ms": 0, "build": "failed: version", "published": None, "upstream": None})

    def test_the_line_times_the_run(self):
        def slow(name):
            self.clock.advance(1.25)
            return self.bucket

        self.build = self.make(bucket_for=slow)

        self.run_build()

        self.assertEqual(self.line()["ms"], 1250)


class WorkFolderTests(BuilderTestCase):
    def test_the_work_folder_is_gone_after_every_run(self):
        self.publish(1734)
        for setting in ({}, {"code": 1}, {"raises": RuntimeError("a bug in the pipeline")}, {"refuses": ["the bundle has no trips"]}, {"version": None}):
            with self.subTest(setting=setting):
                self.store.leases.clear()
                vars(self.pipeline).update({"code": 0, "raises": None, "refuses": [], "version": 1735} | setting)

                self.run_build()

                self.assertFalse(self.work.exists())

    def test_the_work_folder_is_gone_after_a_failed_upload(self):
        self.bucket.fail_puts = {"bundles/feed-1735-v2/torrens-1735.sqlite.xz"}

        self.run_build()

        self.assertFalse(self.work.exists())

    def test_what_a_run_that_was_cut_off_left_behind_is_cleared_first(self):
        (self.work / "torrens-abc123" / "gtfs").mkdir(parents=True)
        (self.work / "torrens-abc123" / "gtfs" / "stop_times.txt").write_bytes(b"x" * 1000)
        self.publish(1734)

        self.run_build()

        self.assertEqual(self.pipeline.calls[0]["work_before"], ["published.json"])
        self.assertFalse(self.work.exists())

    def test_the_pipelines_own_temporary_files_go_into_the_work_folder(self):
        before = tempfile.gettempdir()

        self.run_build()

        self.assertEqual(self.pipeline.calls[0]["tempdir"], str(self.work))
        self.assertEqual(tempfile.gettempdir(), before)

    def test_the_temporary_folder_is_put_back_when_the_pipeline_raises(self):
        before = tempfile.gettempdir()
        self.pipeline.raises = RuntimeError("a bug in the pipeline")

        self.run_build()

        self.assertEqual(tempfile.gettempdir(), before)

    def test_the_pipeline_is_kept_from_a_workflows_output_file(self):
        target = self.work.parent / "github-output"
        with mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(target)}):
            self.run_build()

            self.assertEqual(os.environ["GITHUB_OUTPUT"], str(target))  # put back
        self.assertIsNone(self.pipeline.calls[0]["github_output"])

    def test_by_default_the_work_folder_is_under_the_temporary_folder(self):
        self.build = self.make(work_folder=None)
        with mock.patch.object(tempfile, "tempdir", str(self.work.parent)):
            self.run_build()

        self.assertEqual(self.pipeline.calls[0]["options"]["--out"], str(self.work.parent / "torrens-build" / "out"))
        self.assertFalse((self.work.parent / "torrens-build").exists())


class LazinessTests(BuilderTestCase):
    def test_making_the_builder_loads_and_opens_nothing(self):
        self.assertEqual((self.pipeline.loads, self.named), (0, []))

    def test_the_pipeline_is_not_loaded_before_a_run_gets_that_far(self):
        self.upstream.version = OSError("timed out")

        self.run_build()

        self.assertEqual(self.pipeline.loads, 0)

    def test_one_copy_loads_the_pipeline_and_opens_the_bucket_and_the_table_once(self):
        self.pipeline.version = None
        for _ in range(3):
            self.run_build()
            self.clock.advance(hosting.BUILD_RETRY_SECONDS)

        self.assertEqual(self.pipeline.loads, 1)
        self.assertEqual(self.named, [("bucket", "the-bucket"), ("table", "the-feed-table")])
        self.assertEqual(len(self.pipeline.calls), 3)

    def test_a_pipeline_that_did_not_load_is_tried_again_on_the_next_run(self):
        loads = []

        def flaky():
            loads.append(1)
            if len(loads) == 1:
                raise ImportError("not yet")
            return self.pipeline.load()

        self.build = self.make(pipeline=flaky)

        self.assertEqual([self.run_build()["build"], self.run_build()["build"]], ["failed: pipeline", "published"])

    def run_python(self, code: str, *args, cwd=BACKEND):
        # -I: no environment variables and no current directory on the path.
        result = subprocess.run([sys.executable, "-I", "-c", code, *map(str, args)], capture_output=True, text=True, cwd=cwd, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def test_importing_index_brings_in_neither_the_builder_nor_the_pipeline_nor_boto3(self):
        code = (
            "import sys; sys.path.insert(0, sys.argv[1]); import index; "
            "print(sorted(name for name in ('boto3', 'torrens_pipeline', 'torrens_realtime.builder') if name in sys.modules), callable(index.build))"
        )

        self.assertEqual(self.run_python(code, BACKEND), "[] True")

    def test_making_the_real_builder_brings_in_neither_the_pipeline_nor_boto3(self):
        code = (
            "import sys; sys.path.insert(0, sys.argv[1]); before = list(sys.path); "
            "from torrens_realtime.builder import make_build; build = make_build({'TORRENS_BUCKET': 'b', 'TORRENS_TABLE': 't'}); "
            "print(sorted(name for name in ('boto3', 'torrens_pipeline') if name in sys.modules), sys.path == before)"
        )

        self.assertEqual(self.run_python(code, BACKEND), "[] True")


class PipelineFolderTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name).resolve()

    def tree(self, *files: str):
        for name in files:
            (self.root / name).parent.mkdir(parents=True, exist_ok=True)
            (self.root / name).write_bytes(b"")

    def test_in_the_functions_zip_the_pipeline_is_beside_index(self):
        self.tree("index.py", "torrens_realtime/builder.py", "pipeline/torrens_pipeline/__main__.py")

        self.assertEqual(pipeline_folder(self.root / "torrens_realtime" / "builder.py"), self.root / "pipeline")

    def test_in_the_repository_the_pipeline_is_beside_the_backend(self):
        self.tree("backend/torrens_realtime/builder.py", "pipeline/torrens_pipeline/__main__.py")

        self.assertEqual(pipeline_folder(self.root / "backend" / "torrens_realtime" / "builder.py"), self.root / "pipeline")

    def test_a_folder_that_only_has_the_name_is_not_the_pipeline(self):
        self.tree("backend/torrens_realtime/builder.py", "backend/pipeline/README.md", "pipeline/torrens_pipeline/__main__.py")

        self.assertEqual(pipeline_folder(self.root / "backend" / "torrens_realtime" / "builder.py"), self.root / "pipeline")

    def test_none_when_the_pipeline_is_not_there(self):
        self.tree("backend/torrens_realtime/builder.py")

        self.assertIsNone(pipeline_folder(self.root / "backend" / "torrens_realtime" / "builder.py"))

    def test_this_repository_has_it(self):
        self.assertEqual(pipeline_folder(pathlib.Path(builder.__file__).resolve()), REPO / "pipeline")

    def test_laid_out_as_in_the_zip_the_builder_finds_the_pipeline_and_its_schema(self):
        # The layout package.py gives the function: the pipeline at pipeline/
        # beside index.py, and the schema where compile.py looks for it.
        shutil.copytree(BACKEND / "torrens_realtime", self.root / "torrens_realtime", ignore=shutil.ignore_patterns("__pycache__"))
        shutil.copytree(REPO / "pipeline" / "torrens_pipeline", self.root / "pipeline" / "torrens_pipeline", ignore=shutil.ignore_patterns("__pycache__"))
        (self.root / "schema").mkdir()
        shutil.copy(REPO / "schema" / "bundle.sql", self.root / "schema" / "bundle.sql")
        code = (
            "import pathlib, sys; root = pathlib.Path(sys.argv[1]); sys.path.insert(0, str(root)); "
            "from torrens_realtime import builder; assert 'torrens_pipeline' not in sys.modules; "
            "pipeline = builder.load_pipeline(); import torrens_pipeline.compile as compile; "
            "print(pathlib.Path(compile.__file__).is_relative_to(root), compile.SCHEMA_PATH == root / 'schema' / 'bundle.sql', "
            "compile.SCHEMA_PATH.is_file(), pipeline.schema_version == compile.SCHEMA_VERSION, 'boto3' in sys.modules)"
        )
        result = subprocess.run([sys.executable, "-I", "-c", code, str(self.root)], capture_output=True, text=True, cwd=self.root, timeout=60)

        self.assertEqual((result.returncode, result.stdout.strip()), (0, "True True True True False"), result.stderr)


class ClientError(Exception):
    """Shaped like botocore's ClientError."""

    def __init__(self, code: str):
        super().__init__(f"{code} when calling an operation on the-bucket")
        self.response = {"Error": {"Code": code, "Message": "..."}}


class FakeBody:
    def __init__(self, data: bytes):
        self.data = data
        self.closed = False

    def read(self, amount: int) -> bytes:
        return self.data[:amount]

    def close(self) -> None:
        self.closed = True


class FakeS3:
    def __init__(self):
        self.calls: list[tuple[str, dict]] = []
        self.reply: object = {}

    def _reply(self, name: str, kwargs: dict):
        self.calls.append((name, kwargs))
        if isinstance(self.reply, Exception):
            raise self.reply
        return self.reply

    def get_object(self, **kwargs):
        return self._reply("get_object", kwargs)

    def put_object(self, **kwargs):
        return self._reply("put_object", kwargs)


class S3BucketTests(unittest.TestCase):
    """S3Bucket against a stand-in for the boto3 client. What it calls is all
    the builder's role has to allow: s3:GetObject and s3:PutObject, and
    s3:ListBucket so that a missing key is told apart from a refusal."""

    def setUp(self):
        self.s3 = FakeS3()
        self.bucket = S3Bucket("the-bucket", client=self.s3)

    def test_reads_an_object(self):
        body = FakeBody(b'{"feed_version": 1735}')
        self.s3.reply = {"Body": body}

        self.assertEqual(self.bucket.get("manifest.json", 1000), b'{"feed_version": 1735}')
        self.assertEqual(self.s3.calls, [("get_object", {"Bucket": "the-bucket", "Key": "manifest.json"})])
        self.assertTrue(body.closed)

    def test_a_key_that_is_not_there_is_none(self):
        self.s3.reply = ClientError("NoSuchKey")

        self.assertIsNone(self.bucket.get("manifest.json", 1000))

    def test_every_other_answer_is_a_failure_not_a_missing_key(self):
        # AccessDenied is what S3 says for a missing key when the role may not list the bucket.
        for error in (ClientError("AccessDenied"), ClientError("NoSuchBucket"), ClientError("SlowDown"), TimeoutError("timed out"), KeyError("Body")):
            with self.subTest(error=error):
                self.s3.reply = error

                with self.assertRaises(BucketError) as caught:
                    self.bucket.get("manifest.json", 1000)

                self.assertNotIn("the-bucket", str(caught.exception))

    def test_an_object_over_the_limit_is_a_failure(self):
        self.s3.reply = {"Body": FakeBody(b"x" * 1001)}

        with self.assertRaises(BucketError):
            self.bucket.get("manifest.json", 1000)

    def test_an_object_at_the_limit_is_read(self):
        self.s3.reply = {"Body": FakeBody(b"x" * 1000)}

        self.assertEqual(len(self.bucket.get("manifest.json", 1000)), 1000)

    def test_writes_an_object_with_its_type_and_cache_header(self):
        self.bucket.put("manifest.json", b"{}", "application/json", "public, max-age=60")

        self.assertEqual(
            self.s3.calls,
            [("put_object", {"Bucket": "the-bucket", "Key": "manifest.json", "Body": b"{}", "ContentType": "application/json", "CacheControl": "public, max-age=60"})],
        )

    def test_a_write_that_fails_is_a_bucket_error_without_the_buckets_name(self):
        self.s3.reply = ClientError("AccessDenied")

        with self.assertRaises(BucketError) as caught:
            self.bucket.put("manifest.json", b"{}", "application/json", "public, max-age=60")

        self.assertEqual(str(caught.exception), "writing the bucket: ClientError")

    def test_a_bucket_error_is_an_os_error_like_the_stores(self):
        self.assertTrue(issubclass(BucketError, OSError))

    def test_never_imports_boto3_when_given_a_client(self):
        self.bucket.put("manifest.json", b"{}", "application/json", "public, max-age=60")

        self.assertNotIn("boto3", sys.modules)


class OwnClientTests(unittest.TestCase):
    """What S3Bucket does when it has to make its own client, with stand-ins
    for the boto3 and botocore modules the Lambda runtime provides."""

    def setUp(self):
        self.s3 = FakeS3()
        self.made: list[tuple] = []

        def client(service, config=None):
            # botocore logs this at INFO whenever a client is made on Lambda.
            logging.getLogger("botocore.credentials").info("Found credentials in environment variables.")
            self.made.append((service, config))
            return self.s3

        boto3 = types.ModuleType("boto3")
        boto3.client = client
        botocore = types.ModuleType("botocore")
        config = types.ModuleType("botocore.config")
        config.Config = lambda **settings: settings
        botocore.config = config
        patch = mock.patch.dict(sys.modules, {"boto3": boto3, "botocore": botocore, "botocore.config": config})
        patch.start()
        self.addCleanup(patch.stop)
        for name in ("boto3", "botocore"):
            logger = logging.getLogger(name)
            self.addCleanup(logger.setLevel, logger.level)
            logger.setLevel(logging.NOTSET)

    def test_makes_one_client_on_first_use_with_time_for_an_upload(self):
        bucket = S3Bucket("the-bucket")
        self.assertEqual(self.made, [])  # nothing until the bucket is needed

        bucket.put("a", b"1", "text/plain", "no-store")
        bucket.put("b", b"2", "text/plain", "no-store")

        self.assertEqual(len(self.made), 1)
        service, config = self.made[0]
        self.assertEqual(service, "s3")
        self.assertEqual(config, {"connect_timeout": 2, "read_timeout": 20, "retries": {"total_max_attempts": 2, "mode": "standard"}})
        # Every attempt of both uploads and the read, at their slowest, still
        # leaves the build more than 100 of the function's 240 seconds.
        attempts = config["retries"]["total_max_attempts"]
        self.assertLess(attempts * 3 * (config["connect_timeout"] + config["read_timeout"]), 240 - 100)

    def test_keeps_the_aws_libraries_info_lines_out_of_the_log(self):
        with self.assertLogs(level=logging.INFO) as captured:
            logging.getLogger("torrens").info("so the log is not empty")
            S3Bucket("the-bucket").put("a", b"1", "text/plain", "no-store")

        self.assertEqual([record.name for record in captured.records], ["torrens"])


def load_real_pipeline():
    """The pipeline, found and imported the way the builder does it."""
    return builder.load_pipeline()


class DecisionTests(unittest.TestCase):
    """needs_building against the pipeline's own `check` command. The two
    agree on everything but a publisher's version that went back."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = pathlib.Path(folder.name)
        self.pipeline = load_real_pipeline()

    def check_says(self, published: dict | None, upstream: int) -> bool:
        (self.folder / "version.txt").write_text(f"{upstream}\n")
        argv = ["check", "--version-url", str(self.folder / "version.txt")]
        if published is not None:
            (self.folder / "manifest.json").write_text(json.dumps(published))
            argv += ["--manifest", str(self.folder / "manifest.json")]
        stdout = io.StringIO()
        with mock.patch.dict(os.environ), contextlib.redirect_stdout(stdout):
            os.environ.pop("GITHUB_OUTPUT", None)
            self.assertEqual(self.pipeline.main(argv), 0)
        answers = [line.split(": ")[1] for line in stdout.getvalue().splitlines() if line.startswith("changed: ")]
        return {"true": True, "false": False}[answers[0]]

    def test_decides_as_the_pipelines_check_does(self):
        schema = self.pipeline.schema_version
        cases = {
            "nothing published": (None, 1735, True),
            "in step": ({"feed_version": 1735, "schema_version": schema}, 1735, False),
            "a newer feed": ({"feed_version": 1734, "schema_version": schema}, 1735, True),
            "an older format of a newer feed": ({"feed_version": 1736, "schema_version": schema - 1}, 1735, True),
            "an older format": ({"feed_version": 1735, "schema_version": schema - 1}, 1735, True),
            "a newer format": ({"feed_version": 1735, "schema_version": schema + 1}, 1735, False),
            "no format stated": ({"feed_version": 1735}, 1735, False),
            "a format that is not a number": ({"feed_version": 1735, "schema_version": "1"}, 1735, False),
            "a format that is true": ({"feed_version": 1735, "schema_version": True}, 1735, False),
            "no feed version": ({"schema_version": schema}, 1735, True),
            "a feed version that is text": ({"feed_version": "1735", "schema_version": schema}, 1735, True),
            "an empty manifest": ({}, 1735, True),
        }
        for name, (published, upstream, expected) in cases.items():
            with self.subTest(name):
                self.assertEqual(needs_building(published, upstream, schema), expected)
                self.assertEqual(self.check_says(published, upstream), expected)

    def test_a_publishers_version_that_went_back_is_nothing_to_build(self):
        # A stale copy of the version file, or a rollback. `check` calls it
        # changed, but the pipeline's build would find the feed not newer and
        # publish nothing: the app only ever moves to a higher version.
        published = {"feed_version": 1736, "schema_version": self.pipeline.schema_version}

        self.assertFalse(needs_building(published, 1735, self.pipeline.schema_version))
        self.assertTrue(self.check_says(published, 1735))

    def test_the_builder_knows_the_pipelines_exit_code_and_file_name(self):
        import torrens_pipeline.__main__ as cli
        from torrens_pipeline import fetch, manifest

        self.assertEqual(builder.EXIT_REFUSED, cli.EXIT_REFUSED)
        self.assertEqual(builder.PIPELINE_MANIFEST, manifest.MANIFEST_NAME)
        # A manifest the builder accepts from the bucket is one the pipeline will read.
        self.assertLessEqual(builder.MAX_MANIFEST_BYTES, fetch.MAX_MANIFEST_BYTES)


class RealPipelineTests(BuilderTestCase):
    """The builder running the pipeline itself on the fixture feed, which is
    feed 9001 in format 2. The pipeline downloads the feed's zip from a local file."""

    def setUp(self):
        super().setUp()
        load_real_pipeline()
        from torrens_pipeline import fetch

        feed = self.work.parent / "google_transit.zip"
        with zipfile.ZipFile(feed, "w", zipfile.ZIP_DEFLATED) as archive:
            for source in sorted(FIXTURE.iterdir()):
                archive.write(source, source.name)
        patches = [
            mock.patch.object(fetch, "ZIP_URL", feed.as_uri()),
            mock.patch("urllib.request.urlopen", side_effect=AssertionError("network access in a test")),
            # Lambda may have no time-zone database: the builder passes the date itself.
            mock.patch("torrens_pipeline.validate.ZoneInfo", side_effect=AssertionError("looked up a time zone")),
            mock.patch.dict(os.environ),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        self.upstream.version = b"9001\n"
        self.build = self.make(pipeline=builder.load_pipeline)

    KEY = "bundles/feed-9001-v2/torrens-9001.sqlite.xz"

    def test_publishes_the_bundle_under_the_key_its_manifest_names(self):
        report = self.run_build()

        self.assertEqual(report, {"build": "published", "published": 9001, "upstream": 9001})
        self.assertEqual(self.bucket.puts, [self.KEY, "manifest.json"])
        manifest = json.loads(self.bucket.objects["manifest.json"])
        self.assertEqual(manifest["bundle"]["url"], self.KEY)
        self.assertEqual(hosting.bundle_key(manifest), self.KEY)
        self.assertEqual((manifest["feed_version"], manifest["schema_version"]), (9001, 2))
        self.assertEqual(manifest["generated_at"], "2027-01-04T03:30:00Z")
        self.assertEqual(self.bucket.headers, {self.KEY: (hosting.BUNDLE_TYPE, hosting.BUNDLE_CACHE), "manifest.json": (hosting.MANIFEST_TYPE, hosting.MANIFEST_CACHE)})

    def test_the_uploaded_bundle_is_the_one_the_manifest_describes(self):
        self.run_build()

        manifest = json.loads(self.bucket.objects["manifest.json"])
        compressed = self.bucket.objects[self.KEY]
        self.assertEqual(len(compressed), manifest["bundle"]["bytes"])
        self.assertEqual(hashlib.sha256(compressed).hexdigest(), manifest["bundle"]["sha256"])
        unpacked = lzma.decompress(compressed, format=lzma.FORMAT_XZ)
        self.assertEqual(hashlib.sha256(unpacked).hexdigest(), manifest["bundle"]["uncompressed_sha256"])
        self.assertTrue(unpacked.startswith(b"SQLite format 3\x00"))

    def test_leaves_nothing_behind_and_prints_nothing(self):
        self.run_build()  # run_build checks that nothing was printed

        self.assertFalse(self.work.exists())
        self.assertEqual(sorted(path.name for path in self.work.parent.iterdir()), ["google_transit.zip"])
        self.assertEqual(self.line(), {"level": "INFO", "ms": 0, "build": "published", "published": 9001, "upstream": 9001})

    def test_the_next_run_finds_nothing_new(self):
        self.run_build()
        self.clock.advance(300)

        self.assertEqual(self.run_build(), {"build": "nothing new", "published": 9001, "upstream": 9001})
        self.assertEqual(self.store.lease_attempts, [T, T])  # the first run's two leases, and none since
        self.assertEqual(len(self.bucket.puts), 2)

    def test_replaces_an_older_feed_whose_counts_are_close(self):
        self.publish(9000, trips=16, stops=14, routes=4)

        self.assertEqual(self.run_build(), {"build": "published", "published": 9001, "upstream": 9001})

    def test_refuses_a_feed_that_lost_too_many_trips_and_says_so(self):
        before = self.publish(9000, trips=30, stops=14, routes=4)

        report = self.run_build()

        self.assertEqual(report["build"], "refused")
        self.assertEqual(report["problems"], ["trips dropped by 50.0% since the previous release (30 to 15); the limit is 30.0%"])
        self.assertEqual((report["published"], report["upstream"]), (9000, 9001))
        self.assertEqual(self.bucket.objects, {"manifest.json": before})
        self.assertFalse(self.work.exists())

    def test_max_trip_drop_lets_that_feed_through(self):
        self.publish(9000, trips=30, stops=14, routes=4)

        self.assertEqual(self.run_build({"max_trip_drop": 0.5})["build"], "published")

    def test_refuses_a_feed_that_has_run_out(self):
        self.clock.now = float(calendar.timegm((2027, 5, 1, 3, 30, 0)))

        report = self.run_build()

        self.assertEqual(report["build"], "refused")
        self.assertIn("the feed ended on 2027-04-30, before today in Adelaide (2027-05-01)", report["problems"])
        self.assertEqual(self.bucket.puts, [])

    def test_a_version_file_that_runs_ahead_of_the_zip_publishes_nothing(self):
        before = self.publish(9001)
        self.upstream.version = b"9002\n"

        self.assertEqual(self.run_build(), {"build": "nothing new", "published": 9001, "upstream": 9002})
        self.assertEqual(self.bucket.objects, {"manifest.json": before})
        self.assertFalse(self.work.exists())

    def test_publishes_the_same_feed_again_over_a_bundle_in_an_older_format(self):
        self.publish(9001, schema=1)

        self.assertEqual(self.run_build(), {"build": "published", "published": 9001, "upstream": 9001})
        self.assertEqual(json.loads(self.bucket.objects["manifest.json"])["schema_version"], 2)

    def test_a_feed_that_cannot_be_downloaded_is_a_failure(self):
        from torrens_pipeline import fetch

        with mock.patch.object(fetch, "ZIP_URL", (self.work.parent / "missing.zip").as_uri()):
            report = self.run_build()

        self.assertEqual(report, {"build": "failed: pipeline", "published": None, "upstream": 9001})
        self.assertFalse(self.work.exists())


if __name__ == "__main__":
    unittest.main()

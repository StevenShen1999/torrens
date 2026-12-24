"""The builder: publishes the timetable when the publisher has a new static feed.

It runs every five minutes from its own schedule (index.build). A run compares
the publisher's feed version with the manifest in the bucket; when the bundle
has to be built again it runs this project's pipeline (pipeline/torrens_pipeline,
which travels in the function's zip beside schema/bundle.sql), and puts the
bundle and then the manifest into the bucket. hosting.py says what goes where.

    make_build(environ, ...) -> build

    build(event, context) -> dict
        event     {} from the schedule. A run by hand gives {"force": true},
                  or {"max_trip_drop": 0.5} to let a feed through that lost
                  more trips than the pipeline allows by default. A run by
                  hand does not wait for the schedule's half hour.
        returns   {"build": <outcome>, "published": <int or None>, "upstream": <int or None>}
                  and logs the same as one JSON line, with "level" and "ms" added.
                  <outcome> is one of hosting.BUILD_PUBLISHED, BUILD_NOTHING_NEW,
                  BUILD_WAITING, BUILD_BUSY, BUILD_REFUSED, or "failed: <one word>".
                  "published" is the feed version in the bucket after the run,
                  "upstream" the publisher's.

    make_build takes its dependencies as keyword arguments with real defaults,
    the way index.make_poller does, so tests never need AWS or the network.
    build never raises: whatever goes wrong is "failed: <one word>".

A run, step by step. The word after each step is what follows "failed: " when
that step goes wrong.

    event     the event's max_trip_drop, if given, is a fraction from 0 to 1,
              and its force, if given, is true or false
    settings  the environment names the bucket and the table
    manifest  read the published manifest; none in the bucket means build
    version   read the publisher's feed version
    pipeline  load the pipeline, on the first run of this copy of the function
              -> "nothing new" unless nothing is published, the publisher's
                 feed version is greater than the published one, or the
                 published bundle is in an older format
    lease     from the schedule only: take the retry lease in the feed table
              -> "waiting" if the schedule tried a build in the last half hour
    lease     take the build lease -> "busy" if another build holds it
    disk      make the work folder and save the published manifest into it
    pipeline  run the pipeline's `build`
              -> "refused" if its checks refuse the feed, with their reasons
                 under "problems"
              -> "nothing new" if it wrote nothing: the publisher's version
                 file can run ahead of the feed itself
    output    read what the pipeline wrote and check the bundle against its manifest
    bundle    upload the bundle
    publish   upload the manifest, last, so it never names a bundle that is not there
              -> "published"

    internal  anything else: a bug. The line then names the exception's type.

Only a run that has to build takes a lease, so the routine run costs one
read of the bucket and one of the publisher's version file. The retry lease
comes first, so a scheduled run that is waiting never holds the build lease:
a run by hand is "busy" only when a build started in the last 270 seconds.
"""

import contextlib
import datetime
import hashlib
import io
import json
import logging
import os
import pathlib
import shutil
import sys
import tempfile
import time
from typing import Callable, NamedTuple, Protocol

from . import hosting
from .adelaide import service_day_at
from .store import DynamoStore, _error_code
from .upstream import VERSION_URL, http_fetch, parse_version

# The published manifest is small. The pipeline reads no more than this either.
MAX_MANIFEST_BYTES = 1 << 20
# The work folder's name under the temporary folder (/tmp on Lambda). The name
# is fixed so that a run can clear what an earlier run left when it was cut off.
WORK_FOLDER = "torrens-build"
# Reasons a refusal carries into the log, and how long each may be.
MAX_PROBLEMS = 6
MAX_PROBLEM_LENGTH = 160

# What the pipeline's command line promises (pipeline/torrens_pipeline/__main__.py
# and manifest.py). A test holds these against the pipeline itself.
EXIT_REFUSED = 3
PIPELINE_MANIFEST = "manifest.json"


class BucketError(OSError):
    """The bucket could not be read or written."""


class Bucket(Protocol):
    def get(self, key: str, limit: int) -> bytes | None:
        """The object under `key`, or None when the bucket has no such key.
        Raises BucketError for anything else, an object over `limit` bytes included."""

    def put(self, key: str, body: bytes, content_type: str, cache_control: str) -> None:
        """Writes the object under `key`, replacing what was there. Raises BucketError."""


class S3Bucket:
    """The Bucket on S3. boto3 comes with the Lambda runtime; it is imported
    only when the first run needs the bucket, and is never packaged.

    It needs s3:GetObject and s3:PutObject on the bucket's objects, and
    s3:ListBucket on the bucket: without that one S3 answers "access denied"
    for a key that is not there, and the first build could never start."""

    def __init__(self, name: str, client=None):
        self._name = name
        self._client = client

    def get(self, key: str, limit: int) -> bytes | None:
        try:
            reply = self._s3().get_object(Bucket=self._name, Key=key)
            with contextlib.closing(reply["Body"]) as stream:
                body = stream.read(limit + 1)
        except Exception as error:
            if _error_code(error) == "NoSuchKey":
                return None
            raise BucketError(f"reading the bucket: {type(error).__name__}") from error
        if len(body) > limit:
            raise BucketError("reading the bucket: the object is larger than expected")
        return body

    def put(self, key: str, body: bytes, content_type: str, cache_control: str) -> None:
        try:
            self._s3().put_object(Bucket=self._name, Key=key, Body=body, ContentType=content_type, CacheControl=cache_control)
        except Exception as error:
            raise BucketError(f"writing the bucket: {type(error).__name__}") from error

    def _s3(self):
        if self._client is None:
            self._client = s3_client()
        return self._client


def s3_client():
    """An S3 client for the builder."""
    import boto3  # provided by the Lambda runtime
    from botocore.config import Config

    # The builder writes one JSON line per run. botocore would add its own at
    # INFO, such as "Found credentials in environment variables."
    for name in ("boto3", "botocore"):
        logging.getLogger(name).setLevel(logging.WARNING)
    # The bundle is about 2.3 MB, so a request gets far longer than one to the
    # table does. Two attempts in all for each of a run's three calls come to
    # 132 seconds at worst, which leaves the build itself over 100 of the
    # function's 240. (total_max_attempts counts the first attempt;
    # max_attempts would not.)
    config = Config(connect_timeout=2, read_timeout=20, retries={"total_max_attempts": 2, "mode": "standard"})
    return boto3.client("s3", config=config)


class Pipeline(NamedTuple):
    """What the builder uses of the pipeline."""

    schema_version: int  # the bundle format this pipeline writes
    main: Callable[..., int]  # torrens_pipeline.__main__.main(argv, today=, now=) -> exit code


def pipeline_folder(module: pathlib.Path) -> pathlib.Path | None:
    """The folder that holds the torrens_pipeline package, for this module's
    own path. In the function's zip it is pipeline/ beside index.py; in the
    repository it is pipeline/ beside backend/. None when it is in neither."""
    for root in (module.parents[1], module.parents[2]):
        folder = root / "pipeline"
        if (folder / "torrens_pipeline" / "__main__.py").is_file():
            return folder
    return None


def load_pipeline() -> Pipeline:
    """Imports the pipeline. Only a run of the builder calls this: the reader
    and the poller share the zip and never pay for the pipeline."""
    folder = pipeline_folder(pathlib.Path(__file__).resolve())
    if folder is not None and str(folder) not in sys.path:
        sys.path.append(str(folder))
    from torrens_pipeline.__main__ import main
    from torrens_pipeline.compile import SCHEMA_VERSION

    return Pipeline(SCHEMA_VERSION, main)


def needs_building(published: dict | None, upstream: int, schema_version: int) -> bool:
    """Whether the bundle has to be built again: when nothing is published,
    when the publisher's feed version is greater than the published one, or
    when the published bundle is in an older format than the pipeline writes.

    This is the rule the pipeline's `build` publishes by. The app only ever
    moves to a higher version, so a version file that goes back to an older
    number (a stale copy, or a rollback) is nothing to build. An app built for
    a new format cannot read the old one, so the same feed goes out again."""
    version = _feed_version(published)
    schema = published.get("schema_version") if published else None
    return version is None or upstream > version or (_is_int(schema) and schema < schema_version)


class _Failed(Exception):
    """A step of the run failed. `word` is what the run reports after "failed: "."""

    def __init__(self, word: str):
        super().__init__(word)
        self.word = word


@contextlib.contextmanager
def _step(word: str, *errors: type[BaseException]):
    """Turns the errors a step is known to raise into that step's failure."""
    try:
        yield
    except errors as error:
        raise _Failed(word) from error


def make_build(
    environ,
    *,
    fetch=http_fetch,
    clock=time.time,
    store_for=DynamoStore,
    bucket_for=S3Bucket,
    pipeline=load_pipeline,
    log: Callable[[str], None] = print,
    timer: Callable[[], float] = time.monotonic,
    work_folder: str | os.PathLike | None = None,
) -> Callable[[dict, object], dict]:
    """The builder for this environment.

    fetch        reads the publisher's version file: fetch(url) -> bytes, OSError on failure
    clock        Unix seconds
    store_for    the feed table by name, for the two leases (store.Store)
    bucket_for   the bucket by name (Bucket)
    pipeline     returns the Pipeline; called on the first run that gets that far
    log, timer   where the run's one line goes, and what times it
    work_folder  where a build keeps its files; by default WORK_FOLDER under
                 the temporary folder. A run removes it before and after.
    """
    bucket_name = environ.get(hosting.ENV_BUCKET)
    table_name = environ.get(hosting.ENV_TABLE)
    made: dict[str, object] = {}  # the bucket, the store and the pipeline, once this copy has made them

    def once(name: str, make: Callable[[], object]):
        if name not in made:
            made[name] = make()
        return made[name]

    def run(event, report: dict) -> str:
        """Does the run and returns its outcome. It fills `report` in as it learns things."""
        max_trip_drop = _max_trip_drop(event)
        by_hand = _forced(event) or max_trip_drop is not None
        if not bucket_name or not table_name:
            raise _Failed("settings")
        bucket: Bucket = once("bucket", lambda: bucket_for(bucket_name))

        with _step("manifest", OSError, ValueError):
            published_bytes = bucket.get(hosting.MANIFEST_KEY, MAX_MANIFEST_BYTES)
            published = None if published_bytes is None else _json_object(published_bytes)
        report["published"] = _feed_version(published)
        with _step("version", OSError, ValueError):
            upstream = parse_version(fetch(VERSION_URL))
        report["upstream"] = upstream
        with _step("pipeline", Exception):
            the_pipeline: Pipeline = once("pipeline", pipeline)
        if not needs_building(published, upstream, the_pipeline.schema_version):
            return hosting.BUILD_NOTHING_NEW

        now = clock()
        with _step("lease", OSError):
            store = once("store", lambda: store_for(table_name))
            # The retry lease first: a scheduled run that is waiting must not hold the build lease.
            if not by_hand and not store.take_lease(hosting.BUILD_RETRY_KEY, now, now + hosting.BUILD_RETRY_SECONDS):
                return hosting.BUILD_WAITING
            if not store.take_lease(hosting.BUILD_LEASE_KEY, now, now + hosting.BUILD_LEASE_SECONDS):
                return hosting.BUILD_BUSY

        work = pathlib.Path(work_folder) if work_folder is not None else pathlib.Path(tempfile.gettempdir()) / WORK_FOLDER
        # A warm copy of the function keeps its /tmp, and a run that was cut
        # off cannot tidy up after itself: clear the folder before as well as after.
        shutil.rmtree(work, ignore_errors=True)
        try:
            out = work / "out"
            argv = ["build", "--out", str(out), "--bundle-url-base", hosting.BUNDLE_URL_BASE]
            with _step("disk", OSError):
                work.mkdir(parents=True)
                if published_bytes is not None:
                    previous = work / "published.json"
                    previous.write_bytes(published_bytes)
                    argv += ["--previous-manifest", str(previous)]
            if max_trip_drop is not None:
                argv += ["--max-trip-drop", repr(max_trip_drop)]

            code, said = _run_pipeline(the_pipeline, argv, now, work)
            if code == EXIT_REFUSED:
                report["problems"] = _problems(said)
                return hosting.BUILD_REFUSED
            if code != 0:
                raise _Failed("pipeline")
            if not (out / PIPELINE_MANIFEST).exists():
                return hosting.BUILD_NOTHING_NEW

            with _step("output", OSError, ValueError):
                manifest_bytes = (out / PIPELINE_MANIFEST).read_bytes()
                manifest = _json_object(manifest_bytes)
                version = _feed_version(manifest)
                if version is None:
                    raise ValueError("the manifest names no feed version")
                key = hosting.bundle_key(manifest)
                bundle = (out / key.rsplit("/", 1)[-1]).read_bytes()
                described = manifest["bundle"]
                if len(bundle) != described.get("bytes") or hashlib.sha256(bundle).hexdigest() != described.get("sha256"):
                    raise ValueError("the bundle is not the one the manifest describes")
            with _step("bundle", OSError):
                bucket.put(key, bundle, hosting.BUNDLE_TYPE, hosting.BUNDLE_CACHE)
            with _step("publish", OSError):
                bucket.put(hosting.MANIFEST_KEY, manifest_bytes, hosting.MANIFEST_TYPE, hosting.MANIFEST_CACHE)
            report["published"] = version
            return hosting.BUILD_PUBLISHED
        finally:
            shutil.rmtree(work, ignore_errors=True)

    def build(event, context):
        started = timer()
        report: dict = {"build": "failed: internal", "published": None, "upstream": None}
        try:
            report["build"] = run(event, report)
        except _Failed as failure:
            report["build"] = f"failed: {failure.word}"
        except Exception as error:  # a bug must not print a traceback, and must not stop the schedule
            report["error"] = type(error).__name__
        level = "ERROR" if report["build"].startswith("failed") else "INFO"
        log(json.dumps({"level": level, "ms": round((timer() - started) * 1000), **report}, separators=(",", ":")))
        return report

    return build


def _run_pipeline(pipeline: Pipeline, argv: list[str], now: float, work: pathlib.Path) -> tuple[int, str]:
    """Runs the pipeline's command line. Returns its exit code and what it
    wrote to stderr; nothing it prints reaches the log.

    The pipeline is given today's date in Adelaide, worked out here without a
    time-zone database, and makes its own temporary files inside `work`, so
    that clearing `work` clears everything a build leaves."""
    today = service_day_at(now)
    out, err = io.StringIO(), io.StringIO()
    # The pipeline appends to the file this names, for the workflow that used to run it.
    github_output = os.environ.pop("GITHUB_OUTPUT", None)
    temporary_folder, tempfile.tempdir = tempfile.tempdir, str(work)
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = pipeline.main(
                argv,
                today=datetime.date(today // 10000, today // 100 % 100, today % 100),
                now=datetime.datetime.fromtimestamp(now, datetime.timezone.utc),
            )
    except (Exception, SystemExit) as error:  # SystemExit: its argument parser turned the arguments down
        raise _Failed("pipeline") from error
    finally:
        tempfile.tempdir = temporary_folder
        if github_output is not None:
            os.environ["GITHUB_OUTPUT"] = github_output
    return code, err.getvalue()


def _problems(said: str) -> list[str]:
    """The reasons the pipeline gave for refusing the feed: the lines it
    prints as "  - <reason>". They are counts, dates and fixed words. One that
    could hold an address or a path is left out, and each is cut to a fixed length."""
    problems = [line.strip()[2:] for line in said.splitlines() if line.strip().startswith("- ")]
    harmless = [problem for problem in problems if not any(mark in problem for mark in "/\\")]
    return [problem[:MAX_PROBLEM_LENGTH] for problem in harmless[:MAX_PROBLEMS]]


def _max_trip_drop(event) -> float | None:
    """The event's max_trip_drop, or None when it gives none. A value the
    pipeline would turn down fails the run before anything is read."""
    value = event.get("max_trip_drop") if isinstance(event, dict) else None
    if value is None:
        return None
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not 0 <= value <= 1:
        raise _Failed("event")
    return float(value)


def _forced(event) -> bool:
    """Whether the event's force is true. One that is neither true nor false fails the run."""
    if not isinstance(event, dict) or "force" not in event:
        return False
    if not isinstance(event["force"], bool):
        raise _Failed("event")
    return event["force"]


def _json_object(data: bytes) -> dict:
    value = json.loads(data)
    if not isinstance(value, dict):
        raise ValueError("not a JSON object")
    return value


def _feed_version(manifest: dict | None) -> int | None:
    version = manifest.get("feed_version") if manifest else None
    return version if _is_int(version) else None


def _is_int(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)

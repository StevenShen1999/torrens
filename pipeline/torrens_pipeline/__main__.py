"""Command line for the pipeline: `python3 -m torrens_pipeline <command>`.

check  Compare the upstream feed version with the published manifest.
build  Compile, validate, compress and write the two release files.
"""

from __future__ import annotations

import argparse
import os
import sqlite3
import sys
import tempfile
from datetime import date, datetime, timezone
from pathlib import Path

from . import fetch
from .compile import SCHEMA_VERSION, compile_bundle
from .manifest import MANIFEST_NAME, build_manifest, bundle_file_name, compress, dumps
from .validate import DEFAULT_MAX_TRIP_DROP, ValidationError, adelaide_today, validate

EXIT_ERROR = 1  # could not fetch or read something
EXIT_REFUSED = 3  # built, but validation refused to publish (2 is argparse's usage error)


def _fraction(text: str) -> float:
    try:
        value = float(text)
    except ValueError:
        value = -1.0
    if not 0 <= value <= 1:
        raise argparse.ArgumentTypeError(f"{text!r} is not a fraction between 0 and 1")
    return value


def _date(text: str) -> date:
    try:
        return date.fromisoformat(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"{text!r} is not a date like 2027-01-04") from None


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="python3 -m torrens_pipeline", description="Build and publish Torrens timetable bundles.")
    commands = parser.add_subparsers(dest="command", required=True)

    check = commands.add_parser("check", help="report whether upstream has a feed version that is not published yet")
    check.add_argument("--version-url", default=fetch.VERSION_URL, metavar="URL", help="where upstream states its version (default: %(default)s)")
    check.add_argument("--manifest", metavar="URL_OR_PATH", help="the published manifest.json; a missing one counts as changed")

    build = commands.add_parser("build", help="write manifest.json and torrens-<feed_version>.sqlite.xz")
    build.add_argument("--out", required=True, metavar="DIR", help="folder for the two release files")
    source = build.add_mutually_exclusive_group()
    source.add_argument("--gtfs-dir", metavar="DIR", help="compile this unzipped GTFS folder")
    source.add_argument("--zip", metavar="FILE", help="compile this GTFS zip (default: download the latest zip)")
    build.add_argument("--previous-manifest", metavar="URL_OR_PATH", help="the last published manifest.json, to compare trip counts against")
    build.add_argument(
        "--max-trip-drop",
        type=_fraction,
        default=DEFAULT_MAX_TRIP_DROP,
        metavar="FRACTION",
        help="refuse when trips, stops or routes fall by more than this since the previous manifest (default: %(default)s)",
    )
    build.add_argument(
        "--bundle-url-base",
        metavar="URL",
        help="write an absolute bundle.url under this address; {version} becomes the feed version (default: the bare file name)",
    )
    build.add_argument("--today", type=_date, metavar="YYYY-MM-DD", help="validate as if this were today in Adelaide (for trying a fixture)")
    return parser


def _github_output(**values: object) -> None:
    """Hand values to later workflow steps. Does nothing outside GitHub Actions."""
    path = os.environ.get("GITHUB_OUTPUT")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.writelines(f"{key}={value}\n" for key, value in values.items())


def _older_schema(manifest: dict | None) -> int | None:
    """The published bundle's schema version, when it is older than the one
    this pipeline writes. A manifest that does not state one counts as current."""
    schema = (manifest or {}).get("schema_version")
    return schema if isinstance(schema, int) and not isinstance(schema, bool) and schema < SCHEMA_VERSION else None


def _check(args: argparse.Namespace) -> int:
    upstream = fetch.fetch_version(args.version_url)
    manifest = fetch.load_manifest(args.manifest) if args.manifest else None
    published = manifest.get("feed_version") if manifest else None
    older_schema = _older_schema(manifest)
    # The same feed is published again when the bundle format has moved on:
    # an app built for the new format cannot read the old bundle.
    changed = published != upstream or older_schema is not None
    print(f"upstream feed_version: {upstream}")
    print(f"published feed_version: {'none' if published is None else published}")
    if older_schema is not None:
        print(f"published schema_version: {older_schema} (this pipeline writes {SCHEMA_VERSION})")
    print(f"changed: {str(changed).lower()}")
    _github_output(changed=str(changed).lower(), version=upstream)
    return 0


def _build(args: argparse.Namespace, today: date | None, now: datetime | None) -> int:
    now = now or datetime.now(timezone.utc)
    out_dir = Path(args.out)
    with tempfile.TemporaryDirectory(prefix="torrens-") as work_name:
        work = Path(work_name)
        if args.gtfs_dir:
            gtfs_dir = Path(args.gtfs_dir)
        else:
            zip_path = Path(args.zip) if args.zip else work / "google_transit.zip"
            if not args.zip:
                size = fetch.download(fetch.ZIP_URL, zip_path)
                print(f"downloaded {fetch.ZIP_URL} ({size} bytes)")
            gtfs_dir = work / "gtfs"
            fetch.extract_gtfs(zip_path, gtfs_dir)

        bundle_path = work / "bundle.sqlite"
        stats = compile_bundle(gtfs_dir, bundle_path)
        print(
            f"compiled feed {stats.feed_version}: {stats.trips} trips, {stats.stops} stops, {stats.routes} routes, "
            f"{stats.patterns} patterns, {stats.timings} timings, {stats.links} links, {stats.shapes} route lines "
            f"({stats.trips_with_line} trips have one), {stats.bundle_bytes} bytes"
        )

        previous = fetch.load_manifest(args.previous_manifest) if args.previous_manifest else None
        if args.previous_manifest and previous is None:
            print(f"no previous manifest at {args.previous_manifest}: skipping the trip count comparison")
        published = previous.get("feed_version") if previous else None
        if isinstance(published, int) and published >= stats.feed_version and _older_schema(previous) is None:
            # version.txt can run ahead of the zip, and upstream can roll back.
            # The app only ever moves to a higher version, so there is nothing to publish.
            # (A published bundle in an older format is the exception: the same
            # feed goes out again in the new one.)
            print(f"feed {stats.feed_version} is not newer than the published {published}: nothing to publish")
            _github_output(publish="false", version=stats.feed_version)
            return 0
        validate(
            stats,
            today=args.today or today or adelaide_today(now),
            previous_manifest=previous,
            max_trip_drop=args.max_trip_drop,
            bundle_path=bundle_path,
        )

        bundle = bundle_path.read_bytes()
        compressed = compress(bundle)
        manifest = build_manifest(stats, bundle, compressed, now, args.bundle_url_base)

    # Bundle first, manifest last: a manifest never names a file that is not there.
    out_dir.mkdir(parents=True, exist_ok=True)
    bundle_out, manifest_out = out_dir / bundle_file_name(stats.feed_version), out_dir / MANIFEST_NAME
    try:
        bundle_out.write_bytes(compressed)
        manifest_out.write_text(dumps(manifest), encoding="utf-8")
    except BaseException:
        bundle_out.unlink(missing_ok=True)
        manifest_out.unlink(missing_ok=True)
        raise
    print(f"wrote {bundle_out} ({len(compressed)} bytes)")
    print(f"wrote {manifest_out}")
    _github_output(publish="true", version=stats.feed_version, bundle=bundle_out.name, schema=stats.schema_version)
    return 0


def main(argv: list[str] | None = None, *, today: date | None = None, now: datetime | None = None) -> int:
    """Run the CLI and return its exit code. Tests pass today and now to pin the clock."""
    args = _parser().parse_args(argv)
    try:
        if args.command == "check":
            return _check(args)
        return _build(args, today, now)
    except ValidationError as error:
        print("refusing to publish:", file=sys.stderr)
        for problem in error.problems:
            print(f"  - {problem}", file=sys.stderr)
        return EXIT_REFUSED
    except fetch.FetchError as error:
        print(f"error: {error}", file=sys.stderr)
        return EXIT_ERROR
    except (ValueError, KeyError, IndexError, StopIteration, OSError, sqlite3.Error) as error:
        # The feed is valid as a zip but not as the GTFS the compiler expects.
        detail = f"missing column {error}" if isinstance(error, KeyError) else str(error) or type(error).__name__
        print(f"error: could not compile the feed: {detail}", file=sys.stderr)
        return EXIT_ERROR


if __name__ == "__main__":
    sys.exit(main())

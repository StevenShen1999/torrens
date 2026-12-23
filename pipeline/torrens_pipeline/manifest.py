"""Compress a bundle and describe it in manifest.json.

The manifest is what the app polls: it names the bundle file and carries the
sizes and checksums the app verifies after download. Its shape is fixed by
BundleManifest in Packages/TorrensKit/Sources/TorrensCore/Protocols.swift.
"""

from __future__ import annotations

import hashlib
import json
import lzma
from datetime import datetime, timezone

from .compile import CompileStats
from .validate import iso_date

MANIFEST_NAME = "manifest.json"


def bundle_file_name(feed_version: int) -> str:
    return f"torrens-{feed_version}.sqlite.xz"


def compress(data: bytes) -> bytes:
    """xz container with default filters: what the app's decoder is tested against."""
    return lzma.compress(data, format=lzma.FORMAT_XZ)


def bundle_url(feed_version: int, url_base: str | None = None, schema_version: int | None = None) -> str:
    """Where the app downloads the bundle from.

    Without url_base it is the bare file name, which the app resolves against
    the manifest's own URL. With one, it is url_base + "/" + file name, and
    "{version}" and "{schema}" in url_base become the feed version and the
    bundle's schema version: a release's own address keeps working after a
    newer release takes over "latest".
    """
    name = bundle_file_name(feed_version)
    if not url_base:
        return name
    base = url_base.replace("{version}", str(feed_version))
    if schema_version is not None:
        base = base.replace("{schema}", str(schema_version))
    return base.rstrip("/") + "/" + name


def build_manifest(stats: CompileStats, bundle: bytes, compressed: bytes, generated_at: datetime, url_base: str | None = None) -> dict:
    """The manifest for a bundle and its compressed form.

    generated_at must be timezone-aware. See bundle_url for url_base.
    """
    return {
        "schema_version": stats.schema_version,
        "feed_version": stats.feed_version,
        "valid_from": iso_date(stats.feed_start),
        "valid_to": iso_date(stats.feed_end),
        "generated_at": generated_at.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "bundle": {
            "url": bundle_url(stats.feed_version, url_base, stats.schema_version),
            "bytes": len(compressed),
            "sha256": hashlib.sha256(compressed).hexdigest(),
            "uncompressed_bytes": len(bundle),
            "uncompressed_sha256": hashlib.sha256(bundle).hexdigest(),
        },
        # Not read by the app. The next pipeline run compares trips against it.
        "stats": {
            "trips": stats.trips,
            "stops": stats.stops,
            "routes": stats.routes,
            "patterns": stats.patterns,
            "timings": stats.timings,
            "links": stats.links,
            "shapes": stats.shapes,
            "trips_with_line": stats.trips_with_line,
        },
    }


def dumps(manifest: dict) -> str:
    return json.dumps(manifest, indent=2) + "\n"

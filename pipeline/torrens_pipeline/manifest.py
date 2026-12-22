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


def build_manifest(stats: CompileStats, bundle: bytes, compressed: bytes, generated_at: datetime) -> dict:
    """The manifest for a bundle and its compressed form.

    generated_at must be timezone-aware. bundle.url is the bare file name: the
    app resolves it against the manifest's own URL.
    """
    return {
        "schema_version": stats.schema_version,
        "feed_version": stats.feed_version,
        "valid_from": iso_date(stats.feed_start),
        "valid_to": iso_date(stats.feed_end),
        "generated_at": generated_at.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "bundle": {
            "url": bundle_file_name(stats.feed_version),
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
        },
    }


def dumps(manifest: dict) -> str:
    return json.dumps(manifest, indent=2) + "\n"

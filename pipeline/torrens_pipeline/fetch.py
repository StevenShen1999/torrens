"""Get the upstream feed: version check, download, and a safe unpack of the zip.

Everything that arrives over the network is untrusted. Reads are capped in
size, and the zip is never extracted wholesale: only the members the compiler
needs are read, by exact name, into file names chosen here.

A "source" is an http(s) URL, a file:// URL or a plain path.
"""

from __future__ import annotations

import http.client
import json
import re
import urllib.error
import urllib.parse
import urllib.request
import zipfile
import zlib
from collections.abc import Iterator
from pathlib import Path

VERSION_URL = "https://gtfs.adelaidemetro.com.au/v1/static/latest/version.txt"
ZIP_URL = "https://gtfs.adelaidemetro.com.au/v1/static/latest/google_transit.zip"
USER_AGENT = "torrens-pipeline"
TIMEOUT_SECONDS = 60

# The members compile.py reads. Everything else in the zip is ignored.
GTFS_FILES = (
    "feed_info.txt",
    "routes.txt",
    "calendar.txt",
    "calendar_dates.txt",
    "stop_times.txt",
    "trips.txt",
    "stops.txt",
)
# Read when present. Without shapes.txt the bundle has no route lines.
OPTIONAL_GTFS_FILES = ("shapes.txt",)

MAX_VERSION_BYTES = 64
MAX_MANIFEST_BYTES = 1 << 20
MAX_ZIP_BYTES = 256 << 20  # the real zip is about 23 MB
MAX_UNCOMPRESSED_BYTES = 512 << 20  # the real stop_times.txt is about 95 MB, shapes.txt about 39 MB
_CHUNK = 1 << 20


class FetchError(Exception):
    """The feed or a manifest could not be fetched, or is not usable."""


class NotFound(FetchError):
    """The source does not exist: HTTP 404 or no such file."""


def _local_path(source: str) -> Path | None:
    """The file a path or file:// URL points at, or None for an http(s) URL."""
    parts = urllib.parse.urlsplit(source)
    if parts.scheme in ("http", "https"):
        return None
    if parts.scheme == "file":
        if parts.netloc not in ("", "localhost"):
            raise FetchError(f"{source}: a file URL must point at this machine")
        return Path(urllib.request.url2pathname(parts.path))
    if "://" in source:
        raise FetchError(f"{source}: only http, https and file URLs are supported")
    return Path(source)


def _chunks(source: str, max_bytes: int) -> Iterator[bytes]:
    """Yield the content of source, failing once it exceeds max_bytes."""
    path = _local_path(source)
    try:
        if path is not None:
            handle = open(path, "rb")
        else:
            request = urllib.request.Request(source, headers={"User-Agent": USER_AGENT})
            handle = urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS)
        with handle:
            total = 0
            while chunk := handle.read(_CHUNK):
                total += len(chunk)
                if total > max_bytes:
                    raise FetchError(f"{source}: larger than the limit of {max_bytes} bytes")
                yield chunk
    except FileNotFoundError as error:
        raise NotFound(f"{source}: no such file") from error
    except urllib.error.HTTPError as error:
        error.close()
        if error.code == 404:
            raise NotFound(f"{source}: HTTP 404") from error
        raise FetchError(f"{source}: HTTP {error.code}") from error
    except (OSError, http.client.HTTPException) as error:
        raise FetchError(f"{source}: {error}") from error


def read_bytes(source: str, max_bytes: int) -> bytes:
    return b"".join(_chunks(source, max_bytes))


def fetch_version(source: str = VERSION_URL) -> int:
    """The upstream feed version: the body of version.txt, such as b'1733'."""
    text = read_bytes(source, MAX_VERSION_BYTES).decode("ascii", "replace").strip()
    if not re.fullmatch(r"[0-9]+", text):
        raise FetchError(f"{source}: expected a version number, got {text!r}")
    return int(text)


def load_manifest(source: str) -> dict | None:
    """Read a published manifest. None when it does not exist yet."""
    try:
        data = read_bytes(source, MAX_MANIFEST_BYTES)
    except NotFound:
        return None
    try:
        manifest = json.loads(data)
    except ValueError as error:
        raise FetchError(f"{source}: not valid JSON ({error})") from error
    if not isinstance(manifest, dict):
        raise FetchError(f"{source}: expected a JSON object")
    return manifest


def download(source: str, dest: Path | str, max_bytes: int = MAX_ZIP_BYTES) -> int:
    """Save source to dest and return its size. A failed download leaves no file."""
    dest = Path(dest)
    size = 0
    try:
        with open(dest, "wb") as out:
            for chunk in _chunks(source, max_bytes):
                out.write(chunk)
                size += len(chunk)
    except BaseException:
        dest.unlink(missing_ok=True)
        raise
    return size


def _is_unsafe(name: str) -> bool:
    """True for a member path that is absolute or climbs out of the archive."""
    name = name.replace("\\", "/")
    return name.startswith("/") or re.match(r"[A-Za-z]:", name) is not None or ".." in name.split("/")


def _wanted_members(archive: zipfile.ZipFile, label: str, max_bytes: int) -> dict[str, zipfile.ZipInfo]:
    wanted: dict[str, zipfile.ZipInfo] = {}
    for info in archive.infolist():
        for name in (info.orig_filename, info.filename):
            if _is_unsafe(name):
                raise FetchError(f"{label}: refusing a zip with the unsafe member path {name!r}")
        if info.filename in GTFS_FILES or info.filename in OPTIONAL_GTFS_FILES:
            if info.filename in wanted:
                raise FetchError(f"{label}: {info.filename} appears more than once")
            wanted[info.filename] = info
    missing = [name for name in GTFS_FILES if name not in wanted]
    if missing:
        raise FetchError(f"{label}: missing required file(s): {', '.join(missing)}")
    if sum(info.file_size for info in wanted.values()) > max_bytes:
        raise FetchError(f"{label}: the GTFS files unpack to more than the limit of {max_bytes} bytes")
    return wanted


def extract_gtfs(zip_path: Path | str, dest_dir: Path | str, max_bytes: int = MAX_UNCOMPRESSED_BYTES) -> None:
    """Unpack the GTFS files the compiler reads from zip_path into dest_dir.

    Member paths are never used as file paths: a member is matched by its exact
    name and written to dest_dir under that known name. A zip that holds an
    absolute or '..' member path is refused outright, as is one that lacks a
    required file or unpacks to more than max_bytes. On failure nothing is left
    in dest_dir.
    """
    zip_path, dest_dir = Path(zip_path), Path(dest_dir)
    written: list[Path] = []
    try:
        with zipfile.ZipFile(zip_path) as archive:
            members = _wanted_members(archive, str(zip_path), max_bytes)
            dest_dir.mkdir(parents=True, exist_ok=True)
            budget = max_bytes  # enforced while reading: declared sizes can lie
            for name, info in members.items():
                target = dest_dir / name
                written.append(target)
                with archive.open(info) as member, open(target, "wb") as out:
                    while chunk := member.read(_CHUNK):
                        budget -= len(chunk)
                        if budget < 0:
                            raise FetchError(f"{zip_path}: the GTFS files unpack to more than the limit of {max_bytes} bytes")
                        out.write(chunk)
    except BaseException as error:
        for target in written:
            target.unlink(missing_ok=True)
        # RuntimeError: encrypted member. NotImplementedError: unknown compression.
        if isinstance(error, (zipfile.BadZipFile, zipfile.LargeZipFile, zlib.error, EOFError, OSError, RuntimeError, NotImplementedError)):
            raise FetchError(f"{zip_path}: cannot read the zip ({error})") from error
        raise

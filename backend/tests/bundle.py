"""Builds a tiny timetable bundle, its xz copy and its manifest, for tests.

Only the tables the backend reads are made, in the columns schema/bundle.sql
gives them. Times are arranged around T, the tests' "now":

    T = 1,800,000,000 = 18:30 on Friday 15 January 2027 in Adelaide (daylight time)
"""

import hashlib
import json
import lzma
import sqlite3

# Where the tests' timetable is "published". The backend takes the address
# from its environment (index.make_poller); nothing in it names a host.
MANIFEST_URL = "https://timetable.example/published/manifest.json"

T = 1_800_000_000
DAY = 20270115  # the service day T falls in
ZERO = T - 66_600  # its zero: local midnight, 18.5 hours before T
NOW = 66_600  # T as seconds after that zero

# pattern id -> stop ids in order (the position is the bundle's seq)
PATTERNS = {
    10: [100, 101, 102, 103, 104],
    20: [200, 201, 202, 200, 203],  # a loop: calls at stop 200 twice
    30: [300 + n for n in range(40)],  # a long trip
}
# timing id -> (pattern id, arrival offsets from the trip's start)
TIMINGS = {
    1: (10, [0, 120, 300, 480, 600]),
    2: (20, [0, 100, 200, 300, 400]),
    3: (30, [n * 90 for n in range(40)]),
}
ROUTES = {1: "GAW", 2: "GLNELG", 3: "100B"}
# trip id -> (route, timing, start in seconds after the service day's zero)
TRIPS = {
    5001: (1, 1, NOW),  # due at its first stop exactly at T
    5002: (2, 2, NOW),  # the loop
    5003: (3, 3, NOW - 1800),  # the long trip, half an hour in
    5004: (1, 1, 86_400 + 600),  # 00:10 after midnight, still part of the service day before
    5005: (1, 1, 85_800),  # 23:50, runs across midnight
    5006: (1, 1, 600),  # 00:10, the first trip of its own service day
    5007: (1, 1, 43_200),  # noon
}


def build_sqlite(path: str, feed_version: int = 1734, schema_version: int = 2, trips: dict | None = None) -> None:
    db = sqlite3.connect(path)
    db.executescript(
        """
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE route (id INTEGER PRIMARY KEY, gtfs_id TEXT NOT NULL UNIQUE, short TEXT NOT NULL, long TEXT NOT NULL,
                            type INTEGER NOT NULL, color TEXT, text_color TEXT, agency INTEGER NOT NULL);
        CREATE TABLE pattern_stop (stop_id INTEGER NOT NULL, pattern_id INTEGER NOT NULL, seq INTEGER NOT NULL,
                                   flags INTEGER NOT NULL, PRIMARY KEY (stop_id, pattern_id, seq)) WITHOUT ROWID;
        CREATE INDEX pattern_stop_seq ON pattern_stop (pattern_id, seq);
        CREATE TABLE timing_offset (timing_id INTEGER NOT NULL, seq INTEGER NOT NULL, arr INTEGER NOT NULL,
                                    dep INTEGER NOT NULL, PRIMARY KEY (timing_id, seq)) WITHOUT ROWID;
        CREATE TABLE trip (id INTEGER PRIMARY KEY, route INTEGER NOT NULL, service INTEGER NOT NULL, pattern INTEGER NOT NULL,
                           timing INTEGER NOT NULL, start INTEGER NOT NULL, headsign INTEGER NOT NULL, direction INTEGER NOT NULL);
        """
    )
    if schema_version >= 2:  # schema 2 adds tables the backend does not read
        db.execute("CREATE TABLE shape (id INTEGER PRIMARY KEY, points BLOB NOT NULL)")
    db.executemany("INSERT INTO meta VALUES (?, ?)", [("schema_version", str(schema_version)), ("feed_version", str(feed_version))])
    db.executemany("INSERT INTO route VALUES (?, ?, ?, '', 3, NULL, NULL, 4)", [(i, g, g) for i, g in ROUTES.items()])
    for pattern, stops in PATTERNS.items():
        db.executemany("INSERT INTO pattern_stop VALUES (?, ?, ?, 0)", [(stop, pattern, seq) for seq, stop in enumerate(stops)])
    for timing, (_, offsets) in TIMINGS.items():
        db.executemany("INSERT INTO timing_offset VALUES (?, ?, ?, ?)", [(timing, seq, arr, arr) for seq, arr in enumerate(offsets)])
    for trip_id, (route, timing, start) in (TRIPS if trips is None else trips).items():
        db.execute("INSERT INTO trip VALUES (?, ?, 1, ?, ?, ?, 1, 0)", (trip_id, route, TIMINGS[timing][0], timing, start))
    db.commit()
    db.close()


def published(directory: str, feed_version: int = 1734, schema_version: int = 2, url: str | None = None, **changes) -> dict[str, bytes]:
    """What the release serves for a bundle: {url: body} for the manifest and
    the xz file. `changes` overrides fields of the manifest's "bundle"."""
    path = f"{directory}/source-{feed_version}-{schema_version}.sqlite"
    build_sqlite(path, feed_version, schema_version)
    raw = open(path, "rb").read()
    packed = lzma.compress(raw, format=lzma.FORMAT_XZ)
    name = url or f"torrens-{feed_version}.sqlite.xz"
    bundle = {
        "url": name,
        "bytes": len(packed),
        "sha256": hashlib.sha256(packed).hexdigest(),
        "uncompressed_bytes": len(raw),
        "uncompressed_sha256": hashlib.sha256(raw).hexdigest(),
    } | changes
    manifest = {"schema_version": schema_version, "feed_version": feed_version, "bundle": bundle}
    address = name if "://" in name else MANIFEST_URL.rsplit("/", 1)[0] + "/" + name
    return {MANIFEST_URL: json.dumps(manifest).encode(), address: packed}

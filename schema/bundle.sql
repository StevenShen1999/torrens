-- Torrens timetable bundle, schema version 2.
--
-- The single source of truth for the on-device timetable database. The pipeline
-- (pipeline/torrens_pipeline/compile.py) executes this file to create a bundle;
-- the app (TorrensTimetable) reads it. Changing a table or the meaning of a
-- column means bumping schema_version: the app refuses versions it does not know.
--
-- Model: trips repeat heavily, so a trip is one row that points at a shared stop
-- *pattern* (the ordered stops) and a shared *timing* (offsets from the trip's
-- first departure). All integer ids are the GTFS ids unless stated otherwise.

PRAGMA page_size = 4096;

-- Keys: schema_version, feed_version, feed_start (YYYYMMDD), feed_end (YYYYMMDD).
CREATE TABLE meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
) WITHOUT ROWID;

-- Every GTFS stop, including parent stations.
--   id         GTFS stop_id. Stable across feed versions; saved trips store it.
--   code       GTFS stop_code, the number printed on the stop. NULL for stations.
--              Display only: it is not guaranteed unique.
--   descr      GTFS stop_desc (street address), or NULL.
--   parent     stop.id of the parent station, or NULL.
--   is_station 1 for a parent station (GTFS location_type 1). Stations never
--              appear in pattern_stop; their children do.
--   modes      Bit set of the route types serving this stop (a station carries
--              the union of its children): 1 tram, 2 train, 4 bus, 8 ferry,
--              16 coach (route_type 7xx except 712), 32 school bus (712).
--              Other extended types map to the nearest of these: see mode_bit
--              in pipeline/torrens_pipeline/compile.py.
--              0 means no trip calls here.
-- A "place" in the app is a stop with parent IS NULL (a station or a lone stop).
CREATE TABLE stop (
  id         INTEGER PRIMARY KEY,
  code       INTEGER,
  name       TEXT NOT NULL,
  descr      TEXT,
  lat        REAL NOT NULL,
  lon        REAL NOT NULL,
  parent     INTEGER,
  is_station INTEGER NOT NULL,
  modes      INTEGER NOT NULL
);
CREATE INDEX stop_parent ON stop (parent);

--   id      Bundle-local number, NOT stable across feed versions.
--   gtfs_id GTFS route_id (e.g. 'GLNELG', '100B'). Stable; saved trips store it.
--   type    GTFS route_type: 0 tram, 2 train, 3 bus, 4 ferry, 701 coach,
--           712 school bus.
--   color / text_color  Six hex digits without '#', or NULL.
CREATE TABLE route (
  id         INTEGER PRIMARY KEY,
  gtfs_id    TEXT NOT NULL UNIQUE,
  short      TEXT NOT NULL,
  long       TEXT NOT NULL,
  type       INTEGER NOT NULL,
  color      TEXT,
  text_color TEXT,
  agency     INTEGER NOT NULL
);

-- Bundle-local ids.
CREATE TABLE headsign (
  id   INTEGER PRIMARY KEY,
  text TEXT NOT NULL
);

--   days   Bit set of weekdays the service runs: bit 0 Monday ... bit 6 Sunday.
--   start / end  Inclusive, YYYYMMDD as an integer.
CREATE TABLE service (
  id    INTEGER PRIMARY KEY,
  days  INTEGER NOT NULL,
  start INTEGER NOT NULL,
  "end" INTEGER NOT NULL
);

--   date  YYYYMMDD as an integer.
--   type  1 = the service also runs on this date, 2 = it does not run.
CREATE TABLE service_exception (
  service_id INTEGER NOT NULL,
  date       INTEGER NOT NULL,
  type       INTEGER NOT NULL,
  PRIMARY KEY (date, service_id)
) WITHOUT ROWID;

-- One row per stop of each pattern, keyed for "which patterns call at stop X".
--   pattern_id Bundle-local id.
--   seq        0-based position in the pattern. A stop can occur more than once
--              in a pattern (loops).
--   flags      GTFS pickup_type in bits 0-1, drop_off_type in bits 2-3
--              (flags = pickup | drop_off << 2). Type 1 means "not available":
--              you cannot board when (flags & 3) = 1, and cannot alight when
--              (flags >> 2) = 1.
CREATE TABLE pattern_stop (
  stop_id    INTEGER NOT NULL,
  pattern_id INTEGER NOT NULL,
  seq        INTEGER NOT NULL,
  flags      INTEGER NOT NULL,
  PRIMARY KEY (stop_id, pattern_id, seq)
) WITHOUT ROWID;
CREATE INDEX pattern_stop_seq ON pattern_stop (pattern_id, seq);

-- One row per stop of each timing. A timing belongs to exactly one pattern and
-- has the same number of rows as it.
--   arr / dep  Seconds after the trip's first departure (trip.start).
CREATE TABLE timing_offset (
  timing_id INTEGER NOT NULL,
  seq       INTEGER NOT NULL,
  arr       INTEGER NOT NULL,
  dep       INTEGER NOT NULL,
  PRIMARY KEY (timing_id, seq)
) WITHOUT ROWID;

--   id        GTFS trip_id. Only meaningful together with meta.feed_version.
--   route     route.id        service  service.id
--   pattern   pattern_stop.pattern_id  timing  timing_offset.timing_id
--   start     Departure from the first stop, in seconds after "midnight" of the
--             service day. Can exceed 86400 for trips that start after midnight
--             but belong to the previous service day.
--   headsign  headsign.id     direction  GTFS direction_id (0 or 1).
-- Time at stop n of a trip = start + timing_offset(timing, n).arr / .dep.
CREATE TABLE trip (
  id        INTEGER PRIMARY KEY,
  route     INTEGER NOT NULL,
  service   INTEGER NOT NULL,
  pattern   INTEGER NOT NULL,
  timing    INTEGER NOT NULL,
  start     INTEGER NOT NULL,
  headsign  INTEGER NOT NULL,
  direction INTEGER NOT NULL
);
CREATE INDEX trip_pattern ON trip (pattern, service);

-- Walking links, both directions, between served stops within 400 m and
-- between the platforms of a station.
--   A served stop is one that appears in pattern_stop, so never a station.
--   metres  Straight-line distance, rounded down. Platforms of one station are
--           linked whatever their distance.
CREATE TABLE link (from_stop INTEGER, to_stop INTEGER, metres INTEGER,
                   PRIMARY KEY (from_stop, to_stop)) WITHOUT ROWID;

-- The line a vehicle follows, for drawing a ride on the map. One row per
-- distinct line; id is bundle-local.
-- points: zigzag varints, (lat, lon) deltas in 1e-5 degrees, first pair from (0, 0).
-- stops:  unsigned varints, one per pattern_stop row in seq order: the index
--         into points of seq 0, then the increase to each next seq.
-- So the line between seq i and seq j is points[stops[i] ... stops[j]], both
-- ends included. A line can start before its first stop and run on past its
-- last, and two stops can share an index.
CREATE TABLE shape (id INTEGER PRIMARY KEY, points BLOB NOT NULL, stops BLOB NOT NULL);
-- The line most trips of a pattern follow. A pattern with no row has no line:
-- the app joins its stops with straight lines.
CREATE TABLE pattern_shape (pattern_id INTEGER PRIMARY KEY, shape_id INTEGER NOT NULL);
-- Only trips whose line is not their pattern's default.
-- The line of a trip is COALESCE(trip_shape.shape_id, pattern_shape.shape_id).
CREATE TABLE trip_shape (trip_id INTEGER PRIMARY KEY, shape_id INTEGER NOT NULL);

INSERT INTO meta VALUES ('schema_version', '2');

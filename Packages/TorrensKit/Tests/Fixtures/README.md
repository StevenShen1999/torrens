# Test fixtures

`Resources/` holds a bundle compiled from `pipeline/fixtures/gtfs-mini`, the
same bundle xz-compressed, and a manifest describing it. Access them through
`Fixtures` in `Fixtures.swift`.

## Rebuilding

Only needed when `schema/bundle.sql`, the compiler or the mini feed changes.
Run both from the repository root.

```bash
(cd pipeline && python3 -m torrens_pipeline.compile fixtures/gtfs-mini ../Packages/TorrensKit/Tests/Fixtures/Resources/mini.sqlite)
```

```bash
python3 - <<'PY'
import hashlib, json, lzma
from pathlib import Path
folder = Path("Packages/TorrensKit/Tests/Fixtures/Resources")
bundle = (folder / "mini.sqlite").read_bytes()
download = lzma.compress(bundle, format=lzma.FORMAT_XZ)
(folder / "torrens-9001.sqlite.xz").write_bytes(download)
manifest = json.loads((folder / "manifest.json").read_text())
manifest["bundle"].update(
    bytes=len(download), sha256=hashlib.sha256(download).hexdigest(),
    uncompressed_bytes=len(bundle), uncompressed_sha256=hashlib.sha256(bundle).hexdigest())
(folder / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
PY
```

The second command recreates `torrens-9001.sqlite.xz` and the sizes and SHA-256
values in `manifest.json`. Set `schema_version` in `manifest.json` by hand when
the schema changes. Then update the tests that state the two sizes
(`BundleUpdaterTests.swift`) and the values in this file.

Now: schema version 2, `mini.sqlite` 73,728 bytes, the download 2,892 bytes.

## What the mini feed contains

Feed version 9001, valid 2027-01-04 (a Monday) to 2027-04-30.

**Places**

| stop_id | Name | Notes |
|---|---|---|
| 100 | City Station | Lone stop, code 10100. Train and coach. |
| 500 | Midway Station | Station. Children 201 (code 10201, outbound) and 202 (10202, inbound). |
| 501 | Hilltop Station | Station. Children 203 (10203, outbound) and 204 (10204, inbound). |
| 301–304 | Stop 1 King St … Stop 4 Queen St | Bus stops, codes 10301–10304. Stop 301 is 404 m from City Station. |
| 305 | Zone A Hilltop Interchange | Bus stop, code 10305. 129 m from stop 204, 158 m from stop 203. |
| 306 | Stop 9 Nowhere Rd - West side | No service calls here (`modes` = 0). |
| 401 | Farville - Main St (General Store) | Coach stop, code 80401, no address. |

**Services**

| service | Runs |
|---|---|
| 1 | Monday to Friday, but not on Tuesday 2027-01-26 (public holiday) |
| 2 | Saturday and Sunday |
| 3 | Friday only |
| 4 | Only on 2027-01-26 |

**Trips** (times are local Adelaide time)

| Route | Stops | Service | Trips: departure from first stop |
|---|---|---|---|
| HILL (train) to Hilltop | 100 → 201 → 203 | 1 | 1001 07:00, 1002 07:30, 1003 08:00, 1004 17:00 |
| | | 2 | 1101 09:00 |
| | | 3 | 1201 24:10 (00:10 on Saturday) |
| | | 4 | 1301 10:00 |
| HILL (train) to City | 204 → 202 → 100 | 1 | 2001 07:05, 2002 07:35 (slow) |
| | | 2 | 2101 09:30 |
| B1 (bus) | 301 → 302 → 303 → 304 → 305 | 1 | 3001 07:10, 3002 07:40 |
| | | 2 | 3101 10:00 |
| B1X (bus, express) | 301 → 304 → 305 | 1 | 4001 07:20 |
| C9 (coach, type 701) | 100 → 401 | 3 | 5001 15:00 |

**Timings** (minutes after the trip's first departure)

- Outbound train: Midway arrive +10, depart +11 (a one-minute dwell); Hilltop +20.
- Inbound train: Midway +10, City +20. The slow trip 2002: Midway +12, City +25.
- B1: +2:30, +7, +11, +15. B1X: stop 304 at +7, stop 305 at +10.
- C9: Farville at +3:30 hours.

**Boarding rules**

- The first stop of each train trip is pick-up only; the last is set-down only.
- On B1X, stop 304 is set-down only. So 304 → 305 offers only B1, while
  301 → 304 offers both.

**Worked examples**

- City Station → Hilltop Station on Monday 2027-01-04 from 07:15: 1002
  (07:30 → 07:50), 1003 (08:00 → 08:20), 1004 (17:00 → 17:20), then Tuesday's
  1001.
- Midway Station → Hilltop Station boards at stop 201 at 07:11 for trip 1001.
- City Station → Hilltop Station on Saturday 2027-01-09 from 00:05: 1201
  (00:10 → 00:30, service day Friday 2027-01-08), then 1101 at 09:00.
- On Tuesday 2027-01-26 the only train to Hilltop is 1301 at 10:00.
- Stop 301 → stop 305 on a weekday morning: B1 07:10 → 07:25, B1X
  07:20 → 07:30, B1 07:40 → 07:55.
- Destinations from City Station: Farville, Hilltop Station, Midway Station.

## Stop positions

| stop_id | lat | lon | | stop_id | lat | lon |
|---|---|---|---|---|---|---|
| 100 | -34.9211 | 138.5959 | | 303 | -34.9450 | 138.6030 |
| 201 | -34.9501 | 138.6001 | | 304 | -34.9600 | 138.6060 |
| 202 | -34.9499 | 138.5999 | | 305 | -34.9790 | 138.6090 |
| 203 | -34.9801 | 138.6101 | | 306 | -34.9900 | 138.6200 |
| 204 | -34.9799 | 138.6099 | | 401 | -33.5000 | 138.0000 |
| 301 | -34.9241 | 138.5984 | | 500 | -34.9500 | 138.6000 |
| 302 | -34.9300 | 138.6010 | | 501 | -34.9800 | 138.6100 |

## Walking links

The whole `link` table: four pairs of stops, each in both directions.

| from_stop | to_stop | metres | Why |
|---|---|---|---|
| 201 | 202 | 28 | Platforms of Midway Station |
| 202 | 201 | 28 | |
| 203 | 204 | 28 | Platforms of Hilltop Station |
| 204 | 203 | 28 | |
| 203 | 305 | 158 | Hilltop outbound platform and the bus interchange |
| 305 | 203 | 158 | |
| 204 | 305 | 129 | Hilltop inbound platform and the bus interchange |
| 305 | 204 | 129 | |

Not linked:

- **100 and 301** are 404 m apart, just over the 400 m limit. So nobody walks
  between City Station and stop 301.
- **303 and Midway Station** are 614 m (202) and 626 m (201) apart.
- **500 and 501** are stations. Only their platforms have links.
- **306** has no service, so it has no links.

`metres` is the distance rounded down: 305 to 204 is 129.38 m. Walking takes
1 s per metre, so 129 s. A change there takes 120 + 129 = 249 s.

The reference planner (`tools/journey-reference`) works out its own links and
rounds the walking time up: 130 s for the same walk. Every time below uses the
bundle's 129 m. The rides are the same either way.

## Journeys with a change

Checked against the reference planner:

```bash
python3 -I tools/journey-reference/journeys.py Packages/TorrensKit/Tests/Fixtures/Resources/mini.sqlite 301 500 "2027-01-04 07:00" 4
```

Sequences are 0-based, as `StopCall.sequence`. All times are on Monday
2027-01-04 unless stated.

### Stop 301 to Midway Station (500), from 07:00

No direct service. One journey that day, with one change:

| Leg | Trip | From | To |
|---|---|---|---|
| Bus B1X | 4001 | stop 301, seq 0, 07:20:00 | stop 305, seq 2, 07:30:00 |
| Walk, 129 m | | stop 305 | stop 204 |
| Train HILL | 2002 | stop 204, seq 0, 07:35:00 | stop 202, seq 1, 07:47:00 |

- Departs 07:20:00, arrives 07:47:00.
- The earliest you can board at 204 is 07:30:00 + 249 s = 07:34:09. The train
  leaves at 07:35:00.
- B1 trip 3001 (301 at 07:10:00, 305 at 07:25:00) reaches the same train. It
  sets off earlier and arrives no sooner, so it is left out.
- Train 2001 leaves 204 at 07:05:00, before any bus arrives.
- B1 trip 3002 reaches 305 at 07:55:00. No train leaves Hilltop after 07:35:00
  on a weekday.
- The next journey is the same one on Tuesday 2027-01-05. A search from 07:21
  on Monday gives Tuesday's first.

### Stop 302 to City Station (100), from 07:00

B1X does not call at stop 302. One journey that day:

| Leg | Trip | From | To |
|---|---|---|---|
| Bus B1 | 3001 | stop 302, seq 1, 07:12:30 | stop 305, seq 4, 07:25:00 |
| Walk, 129 m | | stop 305 | stop 204 |
| Train HILL | 2002 | stop 204, seq 0, 07:35:00 | stop 100, seq 2, 08:00:00 |

- Departs 07:12:30, arrives 08:00:00.
- Stop 301 to City Station takes the same train after B1X trip 4001
  (07:20:00 to 07:30:00): the 404 m between 301 and 100 rule out walking.

### Midway Station (500) to Farville (401), Friday 2027-01-08, from 07:00

A change at one stop, so two rides in a row and no walk:

| Leg | Trip | From | To |
|---|---|---|---|
| Train HILL | 2002 | stop 202, seq 1, 07:47:00 | stop 100, seq 2, 08:00:00 |
| Coach C9 | 5001 | stop 100, seq 0, 15:00:00 | stop 401, seq 1, 18:30:00 |

- Departs 07:47:00, arrives 18:30:00. C9 runs on Fridays only.
- Train 2001 (202 at 07:15:00, 100 at 07:25:00) reaches the same coach. It sets
  off earlier, so it is left out.

### Journeys that end or begin with a walk

No change of vehicle in these.

- **Stop 301 to Hilltop Station (501), from 07:00.** Each bus to stop 305, then
  129 m on foot to stop 204: B1 3001 arrives 07:27:09, B1X 4001 arrives
  07:32:09, B1 3002 arrives 07:57:09.
- **Stop 305 to City Station (100), from 07:00.** 129 m on foot to stop 204,
  then train 2001 (07:05:00 to 07:25:00) or 2002 (07:35:00 to 08:00:00).

### A weekend with no sensible journey

On Saturday 2027-01-09 the only bus (3101) reaches stop 305 at 10:15:00. The
only train (2101) left stop 204 at 09:30:00. Waiting for Sunday's train (bus
at 10:00:00 on Saturday, arrive Midway at 09:40:00 on Sunday) takes nearly a
day where Monday's journey takes 27 minutes, so the planner leaves it out as
drawn out. The reference planner's board for Saturday is empty, and the app's
list goes on to Monday.

## Route lines

The feed has six shapes. The bundle stores five lines, because `HILL-OUT-B`
has the same points as `HILL-OUT`.

**Which line each trip follows**

| Trips | `shape_id` in the feed | Bundle line | Through |
|---|---|---|---|
| 1001, 1002, 1003, 1004, 1201 | `HILL-OUT` | shape 1 | `pattern_shape` (pattern 1) |
| 1101 | `HILL-OUT-B` | shape 1 | `pattern_shape`: a copy is the same line |
| 1301 | none | shape 1 | `pattern_shape`: a trip without a shape follows its pattern |
| 2001, 2002, 2101 | `HILL-IN` | shape 2 | `pattern_shape` (pattern 2) |
| 3001, 3002 | `B1-MAIN` | shape 3 | `pattern_shape` (pattern 3) |
| 3101 | `B1-DETOUR` | shape 4 | `trip_shape`, its only row: `(3101, 4)` |
| 4001 | `B1X` | shape 5 | `pattern_shape` (pattern 4) |
| 5001 | none | **no line** | Pattern 5 has no row |

The line of a trip is
`COALESCE(trip_shape.shape_id, pattern_shape.shape_id)`. Trip 5001 has neither,
so the app joins its stops with straight lines: stop 100, then stop 401.

**The five `shape` rows**

`stops` holds one index into `points` for each stop of the pattern, in order.

| id | Pattern stops | `stops` decoded | Points |
|---|---|---|---|
| 1 | 100, 201, 203 | 0, 3, 5 | 6 |
| 2 | 204, 202, 100 | 0, 2, 5 | 6 |
| 3 | 301, 302, 303, 304, 305 | 0, 2, 4, 6, 8 | 9 |
| 4 | 301, 302, 303, 304, 305 | 0, 2, 4, 6, 8 | 9 |
| 5 | 301, 304, 305 | 1, 3, 5 | 7 |

Shape 1, the outbound train:

| Index | lat | lon | |
|---|---|---|---|
| 0 | -34.92110 | 138.59590 | Stop 100 |
| 1 | -34.93000 | 138.59650 | |
| 2 | -34.94000 | 138.59800 | |
| 3 | -34.95007 | 138.60022 | Stop 201 |
| 4 | -34.96500 | 138.60500 | |
| 5 | -34.98010 | 138.61010 | Stop 203 |

- As blobs: `points` = `9ba4aa038cec9b0df30d78cf0fac02dd0fbc03a917bc07cb17fc07`,
  `stops` = `000302`.
- The first two numbers of `points` are the first point itself, in 1e-5
  degrees: -3492110 and 13859590. Each later pair is the step from the point
  before: (-890, 60), (-1000, 150), (-1007, 222), (-1493, 478), (-1510, 510).
- The feed's shape has seven points. Its fourth lay on the straight line
  between its neighbours and was dropped.
- Index 3 is where the line passes stop 201, 11 m from the stop itself
  (-34.9501, 138.6001). A leg starts and ends on the line, not at the stop's
  own position.

Shape 2, the inbound train. `points` =
`8b80ab03fc819c0da417fb07cc17d307bc0fa303d00fab02f40d4f`, `stops` = `000203`.

| Index | lat | lon | |
|---|---|---|---|
| 0 | -34.97990 | 138.60990 | Stop 204 |
| 1 | -34.96500 | 138.60480 | |
| 2 | -34.94990 | 138.59990 | Stop 202 |
| 3 | -34.94000 | 138.59780 | |
| 4 | -34.93000 | 138.59630 | |
| 5 | -34.92110 | 138.59590 | Stop 100 |

Shape 3, bus B1. `points` =
`f3a8aa0380f09b0dc304a403d70464bf0c64f50ac002c10cfc02f70ac801cf0f9003870ec801`,
`stops` = `0002020202`.

| Index | lat | lon | |
|---|---|---|---|
| 0 | -34.92410 | 138.59840 | Stop 301 |
| 1 | -34.92700 | 138.60050 | |
| 2 | -34.93000 | 138.60100 | Stop 302 |
| 3 | -34.93800 | 138.60150 | |
| 4 | -34.94499 | 138.60310 | Stop 303, 9 m from the stop itself |
| 5 | -34.95300 | 138.60500 | |
| 6 | -34.96000 | 138.60600 | Stop 304 |
| 7 | -34.97000 | 138.60800 | |
| 8 | -34.97900 | 138.60900 | Stop 305 |

Shape 4, the detour of trip 3101: shape 3 with index 5 at
(-34.95300, 138.60900). `points` =
`f3a8aa0380f09b0dc304a403d70464bf0c64f50ac002c10c9c09f70ad704cf0f9003870ec801`,
`stops` = `0002020202`.

Shape 5, bus B1X. It starts before its first stop and runs on past its last.
`points` = `fba7aa0388ef9b0d7778eb18b80d9f1fc701cf0f9003870ec801c70163`,
`stops` = `010202`.

| Index | lat | lon | |
|---|---|---|---|
| 0 | -34.92350 | 138.59780 | Before the first stop |
| 1 | -34.92410 | 138.59840 | Stop 301 |
| 2 | -34.94000 | 138.60700 | |
| 3 | -34.96000 | 138.60600 | Stop 304 |
| 4 | -34.97000 | 138.60800 | |
| 5 | -34.97900 | 138.60900 | Stop 305 |
| 6 | -34.98000 | 138.60850 | After the last stop |

**Legs**

The line from stop sequence i to j is `points[stops[i] ... stops[j]]`, both
ends included.

| Trip | From seq | To seq | Points | Line |
|---|---|---|---|---|
| 3001 | 1 (stop 302) | 3 (stop 304) | shape 3, indexes 2 to 6 | (-34.93000, 138.60100), (-34.93800, 138.60150), (-34.94499, 138.60310), (-34.95300, 138.60500), (-34.96000, 138.60600) |
| 3101 | 1 (stop 302) | 3 (stop 304) | shape 4, indexes 2 to 6 | As above, with (-34.95300, 138.60900) fourth |
| 1002 | 0 (stop 100) | 1 (stop 201) | shape 1, indexes 0 to 3 | The first four points of shape 1 |
| 1002 | 1 (stop 201) | 2 (stop 203) | shape 1, indexes 3 to 5 | The last three points of shape 1 |
| 4001 | 0 (stop 301) | 2 (stop 305) | shape 5, indexes 1 to 5 | Shape 5 without its first and last point |
| 2002 | 0 (stop 204) | 1 (stop 202) | shape 2, indexes 0 to 2 | The first three points of shape 2 |
| 5001 | 0 (stop 100) | 1 (stop 401) | no line | (-34.9211, 138.5959), (-33.5000, 138.0000): the stops |

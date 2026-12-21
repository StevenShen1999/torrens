# Test fixtures

`Resources/` holds a bundle compiled from `pipeline/fixtures/gtfs-mini`, the
same bundle xz-compressed, and a manifest describing it. Access them through
`Fixtures` in `Fixtures.swift`.

## Rebuilding

Only needed when `schema/bundle.sql`, the compiler or the mini feed changes.

```bash
(cd pipeline && python3 -m torrens_pipeline.compile fixtures/gtfs-mini ../Packages/TorrensKit/Tests/Fixtures/Resources/mini.sqlite)
```

Then recreate `torrens-9001.sqlite.xz` (xz container, as written by Python's
`lzma.compress(data, format=lzma.FORMAT_XZ)`) and update the sizes and SHA-256
values in `manifest.json`.

## What the mini feed contains

Feed version 9001, valid 2027-01-04 (a Monday) to 2027-04-30.

**Places**

| stop_id | Name | Notes |
|---|---|---|
| 100 | City Station | Lone stop, code 10100. Train and coach. |
| 500 | Midway Station | Station. Children 201 (code 10201, outbound) and 202 (10202, inbound). |
| 501 | Hilltop Station | Station. Children 203 (10203, outbound) and 204 (10204, inbound). |
| 301–304 | Stop 1 King St … Stop 4 Queen St | Bus stops, codes 10301–10304. |
| 305 | Zone A Hilltop Interchange | Bus stop, code 10305. |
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

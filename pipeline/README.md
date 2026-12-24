# Torrens pipeline

Turns Adelaide Metro's GTFS feed into the two files the app downloads:
`manifest.json` and `torrens-<feed_version>.sqlite.xz`.

Python 3.12 or newer, standard library only. Run every command from `pipeline/`.

On AWS the builder runs this pipeline and publishes the two files: see
[How the timetable is published](#how-the-timetable-is-published). The commands
below are for a developer's machine.

```bash
python3 -m torrens_pipeline check --manifest URL_OR_PATH   # is there a new feed version?
python3 -m torrens_pipeline build --out DIR                # download, compile, validate, write
python3 -m unittest discover -s tests -t .                 # tests, no network needed
```

## What each module does

| Module | Job |
|---|---|
| `fetch.py` | Reads the upstream version, downloads the zip, unpacks the GTFS files the compiler reads |
| `compile.py` | Compiles a GTFS folder into a SQLite bundle (`schema/bundle.sql`) |
| `links.py` | Works out which stops are within walking distance of each other |
| `shapes.py` | Turns `shapes.txt` into the line each trip follows on the map |
| `validate.py` | Refuses a bundle that looks wrong |
| `manifest.py` | Compresses the bundle and writes the manifest that describes it |
| `__main__.py` | The command line |

## `check`

Prints the upstream feed version and whether it differs from the published one.

```bash
python3 -m torrens_pipeline check \
  --manifest https://<distribution-domain>/manifest.json
```

```
upstream feed_version: 1733
published feed_version: 1730
changed: true
```

| Flag | Meaning |
|---|---|
| `--version-url URL` | Where upstream states its version. Defaults to Adelaide Metro's `version.txt`. |
| `--manifest URL_OR_PATH` | The published manifest. An `http(s)` URL, a `file://` URL or a path. |

`changed` is `true` when the two versions differ. It is also `true` when the
manifest does not exist (HTTP 404 or no such file) or `--manifest` is absent.
Any other failure to read the version or the manifest is an error, not "changed".

When `$GITHUB_OUTPUT` is set, `check` appends `changed=true|false` and
`version=<n>` to that file. That is how a GitHub Actions step reads a result;
nothing in this repository uses it any more.

## `build`

Compiles a feed, validates the bundle, then writes the two files into `--out`.

```bash
# The latest feed from Adelaide Metro (downloads about 23 MB)
python3 -m torrens_pipeline build --out dist

# A zip you already have
python3 -m torrens_pipeline build --zip google_transit.zip --out dist

# An unzipped GTFS folder
python3 -m torrens_pipeline build --gtfs-dir fixtures/gtfs-mini --out dist

# Compare trip counts with the published manifest, and name the bundle by its path in the bucket
python3 -m torrens_pipeline build --out dist \
  --previous-manifest https://<distribution-domain>/manifest.json \
  --bundle-url-base 'bundles/feed-{version}-v{schema}'
```

| Flag | Meaning |
|---|---|
| `--out DIR` | Folder for the two files. Created if missing. Required. |
| `--gtfs-dir DIR` | Compile this unzipped GTFS folder. |
| `--zip FILE` | Compile this GTFS zip. With neither flag, `build` downloads the latest zip. |
| `--previous-manifest URL_OR_PATH` | The last published manifest, for the trip count comparison. |
| `--max-trip-drop FRACTION` | Largest allowed fall in trips, stops or routes since the previous manifest. Default `0.3`. |
| `--bundle-url-base URL` | Write `bundle.url` as this address plus the file name; `{version}` becomes the feed version and `{schema}` the bundle's schema version. It may be a relative path: the published manifest uses `bundles/feed-{version}-v{schema}`. Without it, `bundle.url` is the bare file name. |
| `--today YYYY-MM-DD` | Validate as if this were today in Adelaide. For trying the mini feed, which only covers early 2027. |

`build` writes nothing into `--out` until validation passes. It writes the
bundle first and the manifest last. It leaves other files in `--out` alone.

When the feed version is not higher than the one in `--previous-manifest`,
`build` writes nothing and exits 0: `version.txt` can run ahead of the zip, and
the app never moves to a lower version.

One exception: when the published bundle is in an older format (a lower
`schema_version`), the same feed is built and published again, because an app
built for the new format cannot read the old bundle. `check` reports `changed`
for the same reason.

When `$GITHUB_OUTPUT` is set, `build` appends `publish=true`,
`version=<feed_version>`, `bundle=<file name>` and `schema=<schema_version>`, or `publish=false` and the
version when there was nothing new. Nothing in this repository uses it any more.

### Validation

`build` refuses to publish, with exit code 3, when:

- the bundle has no trips, or no stops;
- the feed's end date is before today's date in Adelaide, or its start date is after;
- no trip has a service that ever runs;
- a stop call names a stop, or a trip names a route, that is not in the bundle;
- no trip runs in the 7 days from today;
- the bundle has no walking links;
- fewer than 90% of trips have a route line (a feed without `shapes.txt` compiles, and stops here);
- a route line does not decode, or does not have one stop index for each stop of a pattern that uses it;
- trips, stops or routes fell by more than `--max-trip-drop` since `--previous-manifest`.

The comparison needs `stats` in the previous manifest. `build` skips it when the
previous manifest does not exist or has no `stats`.

If a real timetable change removes more than 30% of trips, stops or routes,
run the builder by hand with a higher `max_trip_drop`: see "Run the builder by hand" in
[`backend/README.md`](../backend/README.md).

### The zip is untrusted

`build` never extracts the whole zip. It reads eight members by exact name:
`feed_info.txt`, `routes.txt`, `calendar.txt`, `calendar_dates.txt`,
`stop_times.txt`, `trips.txt`, `stops.txt`, and `shapes.txt` when the zip has
it. It writes each under that same known name and ignores every other member.

`build` rejects the zip when:

- any member path is absolute or contains `..`;
- one of the first seven files is missing, or any of the eight appears twice;
- the files unpack to more than 512 MB;
- the download is larger than 256 MB.

## Walking links

The journey planner in the app lets a passenger walk between stops that are
close together. `links.py` writes those pairs into the bundle's `link` table.

- A **served stop** is a stop some trip calls at. Stations and stops without
  service have no links.
- Two served stops are linked when they are at most 400 m apart in a straight
  line.
- The platforms of one station are linked whatever their distance.
- Every pair is stored in both directions. `metres` is the distance rounded down.

`tools/journey-reference/router.py` (`Network.build_links`) uses the same
definition. On feed 1734 both give 28,358 pairs, so 56,716 rows.

## Route lines

The app draws each ride on the map along the line its vehicle follows.
`shapes.py` builds those lines from `shapes.txt`. For each pattern and each
shape its trips use:

`place each stop on the shape -> add a point there -> simplify -> round -> store`

| Step | Rule |
|---|---|
| Place | A stop starts where its `shape_dist_traveled` puts it on the shape. |
| Move | It moves to the nearest point of the line within 300 m of there, measured along the line. It never moves back past the stop before it. |
| Add | The line gets a point at every stop. |
| Simplify | Douglas-Peucker at 2 m. The points at stops always stay. |
| Round | To 1e-5 degrees, about 1 m. A point equal to the one before is dropped. |
| Store | Lines with the same points and stop indexes share one `shape` row. |

Each pattern's most used line goes into `pattern_shape`. Trips of that pattern
on another line go into `trip_shape`. The line between two stops of a trip is
then a slice of the stored points: `schema/bundle.sql` has the layout.

Stops are placed by distance first because some routes are loops: they pass the
same stop twice, and the nearest point of the whole line is often the wrong pass.

A trip has no line when:

- the feed has no `shapes.txt`, or the trip has no `shape_id`, and no other trip
  of its pattern has a line;
- its shape has fewer than two points, a point without a position or
  `shape_dist_traveled`, or distances that go backwards;
- one of its stops has no `shape_dist_traveled` or no position.

A trip without a shape of its own follows its pattern's line when the pattern
has one. The app joins the stops of a trip with no line with straight lines.

On feed 1734 (45,412 trips, 1,895 shapes): 1,780 `shape` rows, 1,787
`pattern_shape` rows, 115 `trip_shape` rows. Every trip has a line.

| Feed 1734 | Bundle | Download (xz) | Compile |
|---|---|---|---|
| Schema 1 | 9.69 MB | 1.65 MB | 2.7 s |
| Schema 2 | 11.72 MB | 2.31 MB | 5.3 s |
| of which lines | 1.27 MB | 0.41 MB | |
| of which links | 0.76 MB | 0.21 MB | |

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Done. For `check`, this covers both changed and unchanged. |
| 1 | Could not fetch or read the feed, the zip or a manifest, or could not compile the feed. |
| 2 | Wrong command line arguments. |
| 3 | Validation refused to publish. |

## The manifest

```json
{
  "schema_version": 2,
  "feed_version": 9001,
  "valid_from": "2027-01-04",
  "valid_to": "2027-04-30",
  "generated_at": "2027-01-04T03:30:00Z",
  "bundle": {
    "url": "torrens-9001.sqlite.xz",
    "bytes": 2892,
    "sha256": "…",
    "uncompressed_bytes": 73728,
    "uncompressed_sha256": "…"
  },
  "stats": {
    "trips": 15, "stops": 14, "routes": 4, "patterns": 5, "timings": 6,
    "links": 8, "shapes": 5, "trips_with_line": 14
  }
}
```

Here `bundle.url` is the bare file name, as a build without `--bundle-url-base`
writes it: the two files must then sit side by side. In the published manifest
it is a relative path, `bundles/feed-<version>-v<schema>/torrens-<version>.sqlite.xz`.
The app resolves either against the manifest's own URL. The app ignores `stats`; the
next `build` reads `trips`, `stops` and `routes` from it. `links` counts rows of
the `link` table, `shapes` counts distinct route lines, and `trips_with_line`
counts trips the app can draw along a line.

The bundle is compressed with `lzma.compress(data, format=lzma.FORMAT_XZ)`.

## A local manifest for testing the app

Build into any folder, then point the app at the manifest with a `file://` URL.

```bash
python3 -m torrens_pipeline build --gtfs-dir fixtures/gtfs-mini --out /tmp/torrens-dist
```

Launch the app with this environment variable (see "Launch environment
variables" in the root `README.md`):

```
TORRENS_MANIFEST_URL=file:///tmp/torrens-dist/manifest.json
```

This works in the iOS Simulator, which can read the Mac's files. It does not
work on a real iPhone.

The mini feed ends on 2027-04-30. After that date validation refuses it; build
from a real feed instead (`build --out /tmp/torrens-dist`).

To test an update, build a second feed version into the same folder. The
manifest then names the new bundle.

## How the timetable is published

The builder, a Lambda function in `backend/`, runs this pipeline on AWS. It
looks every five minutes for a new feed version:

`compare versions -> build (if one is due) -> bundle, then manifest -> S3 bucket -> CloudFront -> app`

A build is due when nothing is published, when the feed's version is greater
than the published one, or when the published bundle is in an older format.
The builder calls `build` with `--out`, `--bundle-url-base`, `--previous-manifest`
when something is published, and `--max-trip-drop` when a run by hand gives one.

How it runs, what it logs and what is in the bucket are in
[`backend/README.md`](../backend/README.md), under "How a new timetable gets
published". What matters here:

- **The pipeline travels in the function's zip.** `backend/package.py` packs
  `pipeline/torrens_pipeline/*.py` and `schema/bundle.sql`. A change to either
  reaches the published timetable only when `backend/deploy.sh` runs again.
- **Nothing runs the unit tests before a publish.** The GitHub workflow that
  built the timetable until 24 December 2026 did. Run them before a deploy.
- After a refused or failed build the published manifest stays as it was. The
  builder's log carries the reasons for a refusal, and the schedule waits half
  an hour before it builds again.
- The manifest names the bundle by a path that carries the feed version and
  the schema version, so a download that began before a newer bundle was
  published still finishes.
- The app reads the manifest at `TORRENS_MANIFEST_URL`. The address is not in
  this repository: see "Local settings" in the root `README.md`.

# Torrens pipeline

Turns Adelaide Metro's GTFS feed into the two files the app downloads:
`manifest.json` and `torrens-<feed_version>.sqlite.xz`.

Python 3.12 or newer, standard library only. Run every command from `pipeline/`.

```bash
python3 -m torrens_pipeline check --manifest URL_OR_PATH   # is there a new feed version?
python3 -m torrens_pipeline build --out DIR                # download, compile, validate, write
python3 -m unittest discover -s tests -t .                 # tests, no network needed
```

## What each module does

| Module | Job |
|---|---|
| `fetch.py` | Reads the upstream version, downloads the zip, unpacks the seven GTFS files the compiler needs |
| `compile.py` | Compiles a GTFS folder into a SQLite bundle (`schema/bundle.sql`) |
| `validate.py` | Refuses a bundle that looks wrong |
| `manifest.py` | Compresses the bundle and writes the manifest that describes it |
| `__main__.py` | The command line |

## `check`

Prints the upstream feed version and whether it differs from the published one.

```bash
python3 -m torrens_pipeline check \
  --manifest https://github.com/OWNER/REPO/releases/latest/download/manifest.json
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
`version=<n>` to that file, so a workflow step can branch on it.

## `build`

Compiles a feed, validates the bundle, then writes the two files into `--out`.

```bash
# The latest feed from Adelaide Metro (downloads about 23 MB)
python3 -m torrens_pipeline build --out dist

# A zip you already have
python3 -m torrens_pipeline build --zip google_transit.zip --out dist

# An unzipped GTFS folder
python3 -m torrens_pipeline build --gtfs-dir fixtures/gtfs-mini --out dist

# As the workflow runs it: compare trip counts with the last release
python3 -m torrens_pipeline build --out dist \
  --previous-manifest https://github.com/OWNER/REPO/releases/latest/download/manifest.json
```

| Flag | Meaning |
|---|---|
| `--out DIR` | Folder for the two files. Created if missing. Required. |
| `--gtfs-dir DIR` | Compile this unzipped GTFS folder. |
| `--zip FILE` | Compile this GTFS zip. With neither flag, `build` downloads the latest zip. |
| `--previous-manifest URL_OR_PATH` | The last published manifest, for the trip count comparison. |
| `--max-trip-drop FRACTION` | Largest allowed fall in trips, stops or routes since the previous manifest. Default `0.3`. |
| `--bundle-url-base URL` | Write `bundle.url` as this address plus the file name; `{version}` becomes the feed version. Without it, `bundle.url` is the bare file name. |
| `--today YYYY-MM-DD` | Validate as if this were today in Adelaide. For trying the mini feed, which only covers early 2027. |

`build` writes nothing into `--out` until validation passes. It writes the
bundle first and the manifest last. It leaves other files in `--out` alone.

When the feed version is not higher than the one in `--previous-manifest`,
`build` writes nothing and exits 0: `version.txt` can run ahead of the zip, and
the app never moves to a lower version.

When `$GITHUB_OUTPUT` is set, `build` appends `publish=true`,
`version=<feed_version>` and `bundle=<file name>`, or `publish=false` and the
version when there was nothing new.

### Validation

`build` refuses to publish, with exit code 3, when:

- the bundle has no trips, or no stops;
- the feed's end date is before today's date in Adelaide, or its start date is after;
- no trip has a service that ever runs;
- a stop call names a stop, or a trip names a route, that is not in the bundle;
- no trip runs in the 7 days from today;
- trips, stops or routes fell by more than `--max-trip-drop` since `--previous-manifest`.

The comparison needs `stats` in the previous manifest. `build` skips it when the
previous manifest does not exist or has no `stats`.

If a real timetable change removes more than 30% of trips, run the workflow by
hand (Actions, Timetable, Run workflow) with a higher `max_trip_drop`.

### The zip is untrusted

`build` never extracts the whole zip. It reads seven members by exact name:
`feed_info.txt`, `routes.txt`, `calendar.txt`, `calendar_dates.txt`,
`stop_times.txt`, `trips.txt`, `stops.txt`. It writes each under that same known
name and ignores every other member.

`build` rejects the zip when:

- any member path is absolute or contains `..`;
- one of the seven files is missing or appears twice;
- the seven files unpack to more than 512 MB;
- the download is larger than 256 MB.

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
  "schema_version": 1,
  "feed_version": 9001,
  "valid_from": "2027-01-04",
  "valid_to": "2027-04-30",
  "generated_at": "2027-01-04T03:30:00Z",
  "bundle": {
    "url": "torrens-9001.sqlite.xz",
    "bytes": 2480,
    "sha256": "…",
    "uncompressed_bytes": 57344,
    "uncompressed_sha256": "…"
  },
  "stats": { "trips": 15, "stops": 14, "routes": 4, "patterns": 5, "timings": 6 }
}
```

`bundle.url` is the bare file name. The app resolves it against the manifest's
own URL, so the two files must sit side by side. The app ignores `stats`; the
next `build` reads it.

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

## The release workflow

`.github/workflows/timetable.yml` runs every 6 hours and on manual dispatch:

`unit tests -> check -> build (if changed) -> gh release create feed-<version> --latest`

The app reads `https://github.com/happyBirthdayLiza/torrens/releases/latest/download/manifest.json`
(`TORRENS_MANIFEST_URL` in `project.yml`).

- The repository must be public. On a private one that URL returns 404, and
  every run would see "changed".
- GitHub pauses scheduled workflows after 60 days without repository activity.
- Create any other release in the repository with `--latest=false`. If another
  release becomes "latest", the manifest URL returns 404 for every user.
- The manifest names the bundle by its own release address
  (`…/releases/download/feed-<version>/…`), so a download that began before a
  newer release still finishes.
- A refused or failed build publishes nothing. The previous release stays latest.
- Scheduled runs start once the workflow file is on the default branch. Until
  the first release exists, the app's first-run download fails with a
  "not found" error.

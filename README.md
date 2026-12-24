# Torrens

An offline timetable app for Adelaide public transport on iOS. Save a trip from
A to B, open it, and see the next departures. Timetable only for now; real-time
is planned and the data model keeps the ids it will need.

Timetable data: Adelaide Metro – Department for Infrastructure and Transport,
South Australia, used under a Creative Commons Attribution licence. This project
is not affiliated with Adelaide Metro.

## How it fits together

`publisher's GTFS feed -> builder (runs the pipeline) -> S3 bucket -> CloudFront -> app`

1. **Pipeline** (`pipeline/`, Python, standard library only) downloads the
   official GTFS feed, compiles it into a compact SQLite *bundle*, and writes
   the bundle with a `manifest.json` that describes it.
2. **Builder** (`backend/`, an AWS Lambda function) looks every five minutes
   for a new feed version. When there is one it runs the pipeline and puts the
   two files in a private S3 bucket. It runs whether live data is on or off. A CloudFront distribution serves them.
3. **App** (`App/`, `Packages/`) downloads the bundle from that distribution,
   stores it on the device, and answers every query from it offline.

The bundle format is the contract between pipeline and app: `schema/bundle.sql`.
How the builder publishes is in [`backend/README.md`](backend/README.md).

## Layout

| Path | What it is |
|---|---|
| `schema/bundle.sql` | Bundle tables and what every column means |
| `pipeline/torrens_pipeline/` | Feed download, compile, validate, write the bundle and its manifest |
| `pipeline/fixtures/gtfs-mini/` | A tiny hand-made GTFS feed for tests |
| `backend/` | The AWS backend: live data, and the builder that publishes the timetable |
| `Packages/TorrensKit/` | Swift code with no UI: builds on macOS and iOS |
| `…/Sources/TorrensCore/` | Models, protocols, Adelaide calendar, saved trips |
| `…/Sources/TorrensTimetable/` | `SQLiteTimetable`: queries over a bundle |
| `…/Sources/TorrensUpdate/` | `BundleUpdater`: check, download, verify, install |
| `…/Sources/TorrensLive/` | `LiveClient`: live times, vehicles and alerts from the backend |
| `…/Tests/Fixtures/` | The mini bundle, its `.xz` and manifest (see its README) |
| `Packages/TorrensUI/` | SwiftUI screens and view models (iOS only) |
| `App/` | The app target: wires the real services together |
| `UITests/` | One UI smoke test of the whole app on the mini bundle |
| `tools/journey-reference/` | Python reference journey planner, to check the Swift one against |
| `tools/check-backend.sh` | Checks that a deployed live-data backend answers correctly |
| `tools/testflight.sh` | Archives the app and uploads it to App Store Connect (see "TestFlight") |
| `tools/make-icon.swift` | Draws the placeholder app icon |
| `project.yml` | XcodeGen spec; `Torrens.xcodeproj` is generated, not committed |

## Commands

Run from the repository root. Needs Xcode 27, XcodeGen and Python 3.12+.

```bash
# Pipeline tests
(cd pipeline && python3 -m unittest discover -s tests -t .)

# Core, timetable and update tests (runs on the Mac, no simulator)
swift test --package-path Packages/TorrensKit

# UI package tests (needs a simulator)
(cd Packages/TorrensUI && xcodebuild test -scheme TorrensUI -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.5')

# Format and lint Swift
swift format format --in-place --recursive App Packages
swift format lint --strict --recursive App Packages

# Generate the Xcode project and build the app
xcodegen generate
xcodebuild -project Torrens.xcodeproj -scheme Torrens -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO

# UI smoke test of the whole app (needs a simulator and the generated project)
xcodebuild test -project Torrens.xcodeproj -scheme Torrens -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.5'
```

## Conventions

- Commits follow Conventional Commits (`feat(ui): …`, `fix(pipeline): …`).
- Swift 6 language mode, no third-party dependencies.
- All timetable arithmetic uses `AdelaideCalendar` (Australia/Adelaide), never
  the device time zone.
- Saved data refers to stops by GTFS `stop_id` and routes by GTFS `route_id`,
  which are stable across feed versions. Trip ids are not.

## Local settings

Two addresses are not in this repository: where the timetable is downloaded
from, and the live-data backend. Create `Local.xcconfig` in the repository root
(it is git-ignored) and run `xcodegen generate` again:

```
// "//" starts a comment in an xcconfig file, so an address is written like this.
TORRENS_MANIFEST_URL = https:/$()/your-distribution.cloudfront.net/manifest.json
TORRENS_LIVE_URL = https:/$()/your-function-url.lambda-url.ap-southeast-2.on.aws
```

| Setting | Value | Without it |
|---|---|---|
| `TORRENS_MANIFEST_URL` | The address of the published `manifest.json`. `backend/deploy.sh` prints it on its last line, after `timetable:`; it is also the stack output `ManifestUrl` (see `backend/README.md`). | The app builds, but cannot download a timetable. A first run stops at the download with an error. An installed timetable is never replaced. |
| `TORRENS_LIVE_URL` | The function URL of the live-data backend, without a path | The app is timetable only. |

Copies of the app built before 24 December 2026 read the timetable from this
repository's GitHub Releases. Making the repository private stops those copies
from updating: they keep the timetable they have, and lose live times at the
next feed version. Build the app again with `TORRENS_MANIFEST_URL` set.

To check that the backend is answering, run `tools/check-backend.sh`. It reads
the live-data address from `Local.xcconfig`, or takes it as an argument.

## TestFlight

`tools/testflight.sh` archives the Release build and uploads it to App Store
Connect, where it becomes a TestFlight build:

```bash
tools/testflight.sh
```

| Option | What it does |
|---|---|
| `--archive-only` | Makes the archive and uploads nothing. Works with any team, so it is the way to try a change to the script. |
| `--build NUMBER` | Sets the build number. It must be higher than every build uploaded before. The default is the time now in UTC, as `YYYYMMDDHHMM`. |
| `--key-path`, `--key-id`, `--key-issuer` | Use an App Store Connect API key instead of the account signed in to Xcode |
| `--dry-run` | Prints the commands and runs none |

What it needs:

- **A team in the Apple Developer Program**, as `DEVELOPMENT_TEAM` in
  `Local.xcconfig`. A free personal team can archive but cannot upload.
- **That team's account in Xcode** (Settings, Accounts), or an API key.
- **An Apple Distribution certificate on this Mac**, if the team's name has a
  character outside ASCII, such as an accent. Make one in Xcode: Settings,
  Accounts, the team, Manage Certificates, "+", Apple Distribution. Without
  one Xcode signs through Apple's cloud signing, which writes such a name into
  the signature in a different Unicode form from the certificate's. The
  signature then fails its own requirement and App Store Connect answers
  "Invalid Signature" (error 90035). Seen on 24 December 2026 with Xcode 27.3.
- **An app record in App Store Connect** with the bundle id
  `app.torrens.Torrens`.
- **Both addresses in `Local.xcconfig`.** They are built into the app, so the
  script stops if either is missing. Anyone with the build can read them out
  of it.

The upload step puts the system's tools first on `PATH`: Xcode packages the app
with `/usr/bin/rsync`, and another `rsync` found before it (Homebrew's, say)
makes the export stop with "Copy failed".

The script also stops if the archive has no app icon, which App Store Connect
refuses. The version shown to testers is `MARKETING_VERSION` in `project.yml`.

The icon in `App/Assets.xcassets` is a placeholder, drawn by
`tools/make-icon.swift`. To change it, replace `icon-1024.png` with a square
image of 1024 by 1024 without transparency.

A build shows under TestFlight in App Store Connect once Apple has processed
it. Internal testers (people on the team) can install it straight away; other
testers need Apple's one-off beta review first.

## Launch environment variables

For tests and local runs of the app:

- `TORRENS_STATE_DIR`: folder for saved trips and the installed timetable.
- `TORRENS_MANIFEST_URL`: overrides the manifest URL; `file://` works.
- `TORRENS_BUNDLE_PATH`: opens this bundle file directly at launch.
- `TORRENS_PREVIEW=1`: runs on in-memory preview data, no bundle needed.
- `TORRENS_LIVE_URL`: overrides the live-data backend address; empty turns
  live data off.
- `TORRENS_OPEN`: `journey`, `map` or `alerts` starts the app on that screen
  with a sample journey. Use with `TORRENS_PREVIEW=1`.
- `TORRENS_NOW`: an ISO 8601 time such as `2027-01-03T20:45:00Z`. The app's
  clock starts there at launch and ticks on. For tests on the mini bundle,
  whose dates are fixed.

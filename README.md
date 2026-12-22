# Torrens

An offline timetable app for Adelaide public transport on iOS. Save a trip from
A to B, open it, and see the next departures. Timetable only for now; real-time
is planned and the data model keeps the ids it will need.

Timetable data: Adelaide Metro – Department for Infrastructure and Transport,
South Australia, used under a Creative Commons Attribution licence. This project
is not affiliated with Adelaide Metro.

## How it fits together

1. **Pipeline** (`pipeline/`, Python, standard library only) downloads the
   official GTFS feed, compiles it into a compact SQLite *bundle*, and publishes
   the bundle with a `manifest.json`.
2. **App** (`App/`, `Packages/`) downloads the bundle, stores it on the device,
   and answers every query from it offline.

The bundle format is the contract between the two: `schema/bundle.sql`.

## Layout

| Path | What it is |
|---|---|
| `schema/bundle.sql` | Bundle tables and what every column means |
| `pipeline/torrens_pipeline/` | Feed download, compile, validate, publish |
| `pipeline/fixtures/gtfs-mini/` | A tiny hand-made GTFS feed for tests |
| `Packages/TorrensKit/` | Swift code with no UI: builds on macOS and iOS |
| `…/Sources/TorrensCore/` | Models, protocols, Adelaide calendar, saved trips |
| `…/Sources/TorrensTimetable/` | `SQLiteTimetable`: queries over a bundle |
| `…/Sources/TorrensUpdate/` | `BundleUpdater`: check, download, verify, install |
| `…/Tests/Fixtures/` | The mini bundle, its `.xz` and manifest (see its README) |
| `Packages/TorrensUI/` | SwiftUI screens and view models (iOS only) |
| `App/` | The app target: wires the real services together |
| `UITests/` | One UI smoke test of the whole app on the mini bundle |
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

## Launch environment variables

For tests and local runs of the app:

- `TORRENS_STATE_DIR`: folder for saved trips and the installed timetable.
- `TORRENS_MANIFEST_URL`: overrides the manifest URL; `file://` works.
- `TORRENS_BUNDLE_PATH`: opens this bundle file directly at launch.
- `TORRENS_PREVIEW=1`: runs on in-memory preview data, no bundle needed.
- `TORRENS_NOW`: an ISO 8601 time such as `2027-01-03T20:45:00Z`. The app's
  clock starts there at launch and ticks on. For tests on the mini bundle,
  whose dates are fixed.

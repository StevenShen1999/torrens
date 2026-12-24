#!/usr/bin/env bash
# Archives the app and uploads it to App Store Connect, where it becomes a
# TestFlight build.
#
#   tools/testflight.sh [options]
#
# Needs, on this Mac:
#   - Local.xcconfig with DEVELOPMENT_TEAM set to a team in the Apple Developer
#     Program (a free personal team cannot upload), and with TORRENS_LIVE_URL
#     and TORRENS_MANIFEST_URL, which are built into the app.
#   - That team's account signed in to Xcode (Settings, Accounts), or an App
#     Store Connect API key given with the three --key options.
#   - An app record in App Store Connect whose bundle id is the project's.
# See README.md, "TestFlight".
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
usage: tools/testflight.sh [options]

  --build NUMBER        The build number. It must be higher than every build
                        uploaded before. Default: the time now in UTC, as
                        YYYYMMDDHHMM.
  --archive-only        Make the archive and stop: nothing is uploaded.
  --key-path FILE       An App Store Connect API key (.p8), instead of the
  --key-id ID           account signed in to Xcode. All three go together.
  --key-issuer ID
  --dry-run             Print the commands; run none of them.
USAGE
  exit 2
}

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
OUT=$ROOT/build/testflight
BUILD=$(date -u +%Y%m%d%H%M)
ARCHIVE_ONLY=0
DRY_RUN=0
KEY_PATH=
KEY_ID=
KEY_ISSUER=

while [ $# -gt 0 ]; do
  case "$1" in
    --build) [ $# -ge 2 ] || usage; BUILD=$2; shift 2 ;;
    --archive-only) ARCHIVE_ONLY=1; shift ;;
    --key-path) [ $# -ge 2 ] || usage; KEY_PATH=$2; shift 2 ;;
    --key-id) [ $# -ge 2 ] || usage; KEY_ID=$2; shift 2 ;;
    --key-issuer) [ $# -ge 2 ] || usage; KEY_ISSUER=$2; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) usage ;;
  esac
done

[[ "$BUILD" =~ ^[0-9]{1,18}$ ]] || { echo "testflight.sh: --build must be a whole number" >&2; exit 2; }
if [ -n "$KEY_PATH$KEY_ID$KEY_ISSUER" ] && { [ -z "$KEY_PATH" ] || [ -z "$KEY_ID" ] || [ -z "$KEY_ISSUER" ]; }; then
  echo "testflight.sh: --key-path, --key-id and --key-issuer go together" >&2
  exit 2
fi

ARCHIVE=$OUT/Torrens.xcarchive
OPTIONS=$OUT/export-options.plist
KEY_ARGS=()
if [ -n "$KEY_PATH" ]; then
  KEY_ARGS=(-authenticationKeyPath "$KEY_PATH" -authenticationKeyID "$KEY_ID" -authenticationKeyIssuerID "$KEY_ISSUER")
fi

archive=(xcodebuild archive -project "$ROOT/Torrens.xcodeproj" -scheme Torrens -configuration Release
  -destination generic/platform=iOS -archivePath "$ARCHIVE" -allowProvisioningUpdates
  "CURRENT_PROJECT_VERSION=$BUILD" ${KEY_ARGS[@]+"${KEY_ARGS[@]}"})
upload=(xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$OPTIONS" -exportPath "$OUT/export"
  -allowProvisioningUpdates ${KEY_ARGS[@]+"${KEY_ARGS[@]}"})

echo "build number: $BUILD"

if [ "$DRY_RUN" = 1 ]; then
  echo "dry run: nothing was built or uploaded. A real run does this:"
  echo "  (cd $ROOT && xcodegen generate)"
  # The key's ids are not secret, but there is no need to print them either.
  echo "  ${archive[*]}" | sed -E 's/(-authenticationKey(ID|IssuerID)) [^ ]+/\1 <given>/g'
  [ "$ARCHIVE_ONLY" = 1 ] || echo "  ${upload[*]}" | sed -E 's/(-authenticationKey(ID|IssuerID)) [^ ]+/\1 <given>/g'
  exit 0
fi

command -v xcodegen >/dev/null || { echo "testflight.sh: xcodegen is not installed" >&2; exit 1; }
[ -f "$ROOT/Local.xcconfig" ] || { echo "testflight.sh: there is no Local.xcconfig. See README.md, \"Local settings\"." >&2; exit 1; }

# 1. The project is generated, never committed.
(cd "$ROOT" && xcodegen generate)

# 2. Archive the Release build, signed by the team in Local.xcconfig.
rm -rf "$OUT"
mkdir -p "$OUT"
"${archive[@]}"

# 3. Stop before uploading a build that could never work or be accepted. The
#    two addresses are built in, so one that is missing stays missing for
#    every tester.
plist=$ARCHIVE/Products/Applications/Torrens.app/Info.plist
value() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }
problems=0
for key in TorrensManifestURL TorrensLiveURL; do
  if [ -z "$(value "$key")" ]; then
    echo "testflight.sh: the build has no $key. Set it in Local.xcconfig (README.md, \"Local settings\")." >&2
    problems=1
  fi
done
if [ -z "$(value CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName)" ]; then
  echo "testflight.sh: the build has no app icon. App Store Connect refuses a build without one." >&2
  problems=1
fi
[ "$problems" = 0 ] || exit 1
echo "archived: version $(value CFBundleShortVersionString), build $(value CFBundleVersion), bundle id $(value CFBundleIdentifier)"

if [ "$ARCHIVE_ONLY" = 1 ]; then
  echo "archive only: nothing was uploaded. The archive is at $ARCHIVE"
  exit 0
fi

# 4. Sign for distribution and upload. Xcode makes the distribution
#    certificate and profile if the team has none yet.
#
#    Xcode packages the app with /usr/bin/rsync, which starts its other half
#    by the name "rsync" from PATH. Another rsync found first there (Homebrew's,
#    say) does not know Apple's options, and the export stops with "Copy
#    failed". So this step sees the system's tools first.
cat > "$OPTIONS" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>app-store-connect</string>
  <key>destination</key>
  <string>upload</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key>
  <false/>
  <key>uploadSymbols</key>
  <true/>
</dict>
</plist>
PLIST
PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH" "${upload[@]}"

echo "uploaded build $BUILD. It shows in App Store Connect, under TestFlight, once Apple has processed it."

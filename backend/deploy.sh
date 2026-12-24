#!/usr/bin/env bash
# Deploys the backend with the AWS CLI alone: no SAM, no Docker, no bucket to
# upload through. (The one bucket the stack makes holds the timetable.)
#
#   ./deploy.sh <aws-profile> [options]
#
# The profile is required, so nothing can go to a default profile by accident.
# See README.md for what each step does and how to switch the function off.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
usage: deploy.sh <aws-profile> [options]

  <aws-profile>               Name of the AWS CLI profile to deploy with. Required.

  --account ID                Stop unless the profile belongs to this 12-digit account.
  --mode MODE                 Where the reader gets its feeds: poller (default),
                              on-demand, or off (every request gets 503).
  --reserved-concurrency N    Flood guard: most copies running at once (default 1).
                              0 switches the function off. -1 sets no limit.
  --system-log-level LEVEL    WARN (default), INFO or DEBUG.
  --stack-name NAME           CloudFormation stack (default torrens-realtime).
  --build-dir DIR             Where to write the zip (default backend/build).
  --dry-run                   Print the aws commands; run none of them.
USAGE
  exit 2
}

REGION=ap-southeast-2
STACK=torrens-realtime
MODE=poller
RESERVED=1
SYSTEM_LOG_LEVEL=WARN
ACCOUNT=
DRY_RUN=0
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUILD_DIR=$HERE/build

[ $# -ge 1 ] || usage
PROFILE=$1
shift
case "$PROFILE" in "" | -*) usage ;; esac

while [ $# -gt 0 ]; do
  case "$1" in
    --account) [ $# -ge 2 ] || usage; ACCOUNT=$2; shift 2 ;;
    --mode) [ $# -ge 2 ] || usage; MODE=$2; shift 2 ;;
    --reserved-concurrency) [ $# -ge 2 ] || usage; RESERVED=$2; shift 2 ;;
    --system-log-level) [ $# -ge 2 ] || usage; SYSTEM_LOG_LEVEL=$2; shift 2 ;;
    --stack-name) [ $# -ge 2 ] || usage; STACK=$2; shift 2 ;;
    --build-dir) [ $# -ge 2 ] || usage; BUILD_DIR=$2; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) usage ;;
  esac
done

[[ "$RESERVED" =~ ^(-1|[0-9]{1,3})$ ]] || { echo "deploy.sh: --reserved-concurrency must be -1 or a whole number" >&2; exit 2; }
[[ "$MODE" =~ ^(poller|on-demand|off)$ ]] || { echo "deploy.sh: --mode must be poller, on-demand or off" >&2; exit 2; }
[[ "$SYSTEM_LOG_LEVEL" =~ ^(WARN|INFO|DEBUG)$ ]] || { echo "deploy.sh: --system-log-level must be WARN, INFO or DEBUG" >&2; exit 2; }
[[ -z "$ACCOUNT" || "$ACCOUNT" =~ ^[0-9]{12}$ ]] || { echo "deploy.sh: --account must be 12 digits" >&2; exit 2; }

# Only the named profile may supply credentials or a region.
unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
unset AWS_REGION AWS_DEFAULT_REGION

ZIP=$BUILD_DIR/function.zip
aws_() { aws --profile "$PROFILE" --region "$REGION" "$@"; }

FIRST_BUILD=$BUILD_DIR/first-build.json
FIRST_POLL=$BUILD_DIR/first-poll.json
# A build may take most of the builder's 240 s, and the CLI stops waiting for
# an answer after 60 s unless told otherwise. AWS says to wait longer than the
# function's timeout, or the function may be started more than once.
BUILD_READ_TIMEOUT=300
PARAMETERS="Mode=$MODE ReservedConcurrency=$RESERVED SystemLogLevel=$SYSTEM_LOG_LEVEL"

echo "profile: $PROFILE   region: $REGION   stack: $STACK   mode: $MODE   reserved concurrency: $RESERVED"

if [ "$DRY_RUN" = 1 ]; then
  cat <<PLAN
dry run: nothing was sent to AWS. A real run does this:
  aws --profile $PROFILE --region $REGION sts get-caller-identity --query Account --output text
  python3 $HERE/package.py $ZIP
  aws --profile $PROFILE --region $REGION cloudformation deploy --stack-name $STACK --template-file $HERE/template.json --capabilities CAPABILITY_IAM --no-fail-on-empty-changeset --parameter-overrides $PARAMETERS
  aws --profile $PROFILE --region $REGION lambda update-function-code --function-name <BuilderFunctionName output of the stack> --zip-file fileb://$ZIP
  aws --profile $PROFILE --region $REGION lambda wait function-updated --function-name <BuilderFunctionName output of the stack>
  aws --profile $PROFILE --region $REGION lambda invoke --function-name <BuilderFunctionName output of the stack> --payload {"force": true} --cli-binary-format raw-in-base64-out --cli-read-timeout $BUILD_READ_TIMEOUT --query FunctionError --output text $FIRST_BUILD
  aws --profile $PROFILE --region $REGION lambda update-function-code --function-name <PollerFunctionName output of the stack> --zip-file fileb://$ZIP
  aws --profile $PROFILE --region $REGION lambda wait function-updated --function-name <PollerFunctionName output of the stack>
  aws --profile $PROFILE --region $REGION lambda invoke --function-name <PollerFunctionName output of the stack> --payload {} --cli-binary-format raw-in-base64-out --query FunctionError --output text $FIRST_POLL    (mode poller only)
  aws --profile $PROFILE --region $REGION lambda update-function-code --function-name <FunctionName output of the stack> --zip-file fileb://$ZIP
  aws --profile $PROFILE --region $REGION lambda wait function-updated --function-name <FunctionName output of the stack>
PLAN
  exit 0
fi

# 1. Which account is this?
found=$(aws_ sts get-caller-identity --query Account --output text)
echo "account: $found"
if [ -n "$ACCOUNT" ] && [ "$found" != "$ACCOUNT" ]; then
  echo "deploy.sh: profile $PROFILE belongs to account $found, not $ACCOUNT. Nothing was deployed." >&2
  exit 1
fi

# 2. Check the one thing known to fail: Lambda keeps 100 units of concurrency
#    unreserved, and a new account's quota can be lower than that. A first
#    deploy that fails leaves a stack that must be deleted by hand; an update
#    that fails is rolled back, with nothing gained.
if ! status=$(aws_ cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].StackStatus' --output text 2>/dev/null); then
  status=NONE
fi
if [ "$status" = ROLLBACK_COMPLETE ]; then
  echo "deploy.sh: stack $STACK is left over from a failed first deploy. Delete it, then run this again:" >&2
  echo "  aws --profile $PROFILE --region $REGION cloudformation delete-stack --stack-name $STACK" >&2
  exit 1
fi
if [ "$RESERVED" -gt 0 ]; then
  unreserved=$(aws_ lambda get-account-settings --query AccountLimit.UnreservedConcurrentExecutions --output text)
  if [ $((unreserved - RESERVED)) -lt 100 ]; then
    echo "deploy.sh: this account has $unreserved units of unreserved Lambda concurrency." >&2
    echo "Lambda refuses a reservation that leaves fewer than 100. Nothing was deployed." >&2
    echo "Run again with --reserved-concurrency -1 (the account's own quota is then the limit)," >&2
    echo "or ask for a higher 'Concurrent executions' quota first. See README.md." >&2
    exit 1
  fi
fi

# 3. Build the zip.
python3 "$HERE/package.py" "$ZIP"

# 4. Create or update the stack in place. A new function holds placeholder
#    code. An existing reader keeps its code, its name and its URL, and goes on
#    answering as before until step 9.
# shellcheck disable=SC2086  # PARAMETERS is a list of words on purpose
aws_ cloudformation deploy \
  --stack-name "$STACK" \
  --template-file "$HERE/template.json" \
  --capabilities CAPABILITY_IAM \
  --no-fail-on-empty-changeset \
  --parameter-overrides $PARAMETERS

output() {
  aws_ cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue | [0]" --output text
}
upload() {
  aws_ lambda update-function-code --function-name "$1" --zip-file "fileb://$ZIP" \
    --query CodeSha256 --output text
  aws_ lambda wait function-updated --function-name "$1"
}

# 5. Upload the code to the builder.
builder_name=$(output BuilderFunctionName)
upload "$builder_name"

# 6. Publish the timetable now, so a first deploy does not leave the bucket
#    empty until the schedule comes round. This is a run by hand ("force"),
#    so it does not wait out the half hour the schedule leaves between two
#    builds: a deploy that mends the builder builds at once. Go on when the
#    bucket holds a timetable: this run published one, or there is nothing
#    new, or one is published and this run could not replace it ("busy": the
#    schedule's own run is building; "refused": the new feed failed its
#    checks). Stop before the code of the poller and the reader changes when
#    the builder is broken, or when the bucket would be left empty. The stack
#    itself has been updated by then: only the code is held back.
error=$(aws_ lambda invoke --function-name "$builder_name" --payload '{"force": true}' \
  --cli-binary-format raw-in-base64-out --cli-read-timeout "$BUILD_READ_TIMEOUT" \
  --query FunctionError --output text "$FIRST_BUILD")
echo "first build: $(cat "$FIRST_BUILD")"
if [ "$error" != None ] || ! python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
from torrens_realtime import hosting
report = json.load(open(sys.argv[2]))
if not isinstance(report, dict):
    sys.exit(1)
outcome, published = report.get("build"), report.get("published")
if outcome in (hosting.BUILD_PUBLISHED, hosting.BUILD_NOTHING_NEW):
    sys.exit(0)
# These three publish nothing themselves, so they are fine only when a
# timetable is already there. (A run by hand never waits; it is here in case.)
has_timetable = isinstance(published, int) and not isinstance(published, bool)
if outcome in (hosting.BUILD_BUSY, hosting.BUILD_WAITING, hosting.BUILD_REFUSED) and has_timetable:
    if outcome == hosting.BUILD_REFUSED:
        print(f"the new feed was refused: the timetable of feed {published} stays published")
    sys.exit(0)
sys.exit(1)
' "$HERE" "$FIRST_BUILD"; then
  echo "deploy.sh: no timetable is published. The code of the poller and the reader was left as it was." >&2
  echo "Look at the builder's log, then run this again. After \"busy\", wait five minutes first: a build is running." >&2
  exit 1
fi

# 7. Upload the code to the poller.
poller_name=$(output PollerFunctionName)
upload "$poller_name"

# 8. Fill the table now, so the reader never finds it empty. Stop before the
#    reader changes if any feed could not be stored.
if [ "$MODE" = poller ]; then
  error=$(aws_ lambda invoke --function-name "$poller_name" --payload '{}' \
    --cli-binary-format raw-in-base64-out --query FunctionError --output text "$FIRST_POLL")
  echo "first poll: $(cat "$FIRST_POLL")"
  if [ "$error" != None ] || ! python3 -c '
import json, sys
report = json.load(open(sys.argv[1]))
sys.exit(0 if all(report.get(feed) == "stored" for feed in ("trip_updates", "service_alerts", "version")) else 1)
' "$FIRST_POLL"; then
    echo "deploy.sh: the first poll did not store every feed. The reader was left as it was." >&2
    echo "Look at the poller's log, then run this again." >&2
    exit 1
  fi
fi

# 9. Upload the code to the reader. From here it answers in the chosen mode.
function_name=$(output FunctionName)
upload "$function_name"

url=$(output FunctionUrl)
echo "deployed in mode $MODE: ${url}v1/predictions?feed=<feed_version>&trips=<trip_id>,<trip_id>"
manifest_url=$(output ManifestUrl)
echo "timetable: $manifest_url"

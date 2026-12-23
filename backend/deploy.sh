#!/usr/bin/env bash
# Deploys the real-time backend with the AWS CLI alone: no SAM, no Docker, no S3 bucket.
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
    --reserved-concurrency) [ $# -ge 2 ] || usage; RESERVED=$2; shift 2 ;;
    --system-log-level) [ $# -ge 2 ] || usage; SYSTEM_LOG_LEVEL=$2; shift 2 ;;
    --stack-name) [ $# -ge 2 ] || usage; STACK=$2; shift 2 ;;
    --build-dir) [ $# -ge 2 ] || usage; BUILD_DIR=$2; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) usage ;;
  esac
done

[[ "$RESERVED" =~ ^(-1|[0-9]{1,3})$ ]] || { echo "deploy.sh: --reserved-concurrency must be -1 or a whole number" >&2; exit 2; }
[[ "$SYSTEM_LOG_LEVEL" =~ ^(WARN|INFO|DEBUG)$ ]] || { echo "deploy.sh: --system-log-level must be WARN, INFO or DEBUG" >&2; exit 2; }
[[ -z "$ACCOUNT" || "$ACCOUNT" =~ ^[0-9]{12}$ ]] || { echo "deploy.sh: --account must be 12 digits" >&2; exit 2; }

# Only the named profile may supply credentials or a region.
unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
unset AWS_REGION AWS_DEFAULT_REGION

ZIP=$BUILD_DIR/function.zip
aws_() { aws --profile "$PROFILE" --region "$REGION" "$@"; }

echo "profile: $PROFILE   region: $REGION   stack: $STACK   reserved concurrency: $RESERVED"

if [ "$DRY_RUN" = 1 ]; then
  cat <<PLAN
dry run: nothing was sent to AWS. A real run does this:
  aws --profile $PROFILE --region $REGION sts get-caller-identity --query Account --output text
  python3 $HERE/package.py $ZIP
  aws --profile $PROFILE --region $REGION cloudformation deploy --stack-name $STACK --template-file $HERE/template.json --capabilities CAPABILITY_IAM --no-fail-on-empty-changeset --parameter-overrides ReservedConcurrency=$RESERVED SystemLogLevel=$SYSTEM_LOG_LEVEL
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

# 2. A first deploy that fails leaves a stack that must be deleted by hand, so
#    check the one thing known to fail: Lambda keeps 100 units of concurrency
#    unreserved, and a new account's quota can be lower than that.
if ! status=$(aws_ cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].StackStatus' --output text 2>/dev/null); then
  status=NONE
fi
if [ "$status" = ROLLBACK_COMPLETE ]; then
  echo "deploy.sh: stack $STACK is left over from a failed first deploy. Delete it, then run this again:" >&2
  echo "  aws --profile $PROFILE --region $REGION cloudformation delete-stack --stack-name $STACK" >&2
  exit 1
fi
if [ "$status" = NONE ] && [ "$RESERVED" -gt 0 ]; then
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

# 4. Create or update the stack. On creation the function holds placeholder code.
aws_ cloudformation deploy \
  --stack-name "$STACK" \
  --template-file "$HERE/template.json" \
  --capabilities CAPABILITY_IAM \
  --no-fail-on-empty-changeset \
  --parameter-overrides "ReservedConcurrency=$RESERVED" "SystemLogLevel=$SYSTEM_LOG_LEVEL"

# 5. Upload the real code straight to Lambda.
output() {
  aws_ cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue | [0]" --output text
}
function_name=$(output FunctionName)
aws_ lambda update-function-code --function-name "$function_name" --zip-file "fileb://$ZIP" \
  --query CodeSha256 --output text
aws_ lambda wait function-updated --function-name "$function_name"

url=$(output FunctionUrl)
echo "deployed: ${url}v1/predictions?feed=<feed_version>&trips=<trip_id>,<trip_id>"

#!/usr/bin/env bash
# Checks that a deployed Torrens live-data backend is answering correctly.
#
#   tools/check-backend.sh [backend address]
#
# The address is the function URL without a path, for example
# https://abc123.lambda-url.ap-southeast-2.on.aws. Without an argument it is
# taken from $TORRENS_LIVE_URL, then from Local.xcconfig in the repository root.
# Needs curl and python3. Sends about ten small requests, one at a time.
#
# Exit code 0 when every check passes, 1 when one fails, 2 when no address is found.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BASE=${1:-${TORRENS_LIVE_URL:-}}
if [ -z "$BASE" ] && [ -f "$ROOT/Local.xcconfig" ]; then
  # The xcconfig writes the address as https:/$()/host to keep "//" from starting a comment.
  BASE=$(sed -n 's/^[[:space:]]*TORRENS_LIVE_URL[[:space:]]*=[[:space:]]*//p' "$ROOT/Local.xcconfig" | tail -1 | sed 's|/\$()/|//|')
fi
BASE=${BASE%/}
if [ -z "$BASE" ]; then
  echo "No backend address. Pass it as an argument, set TORRENS_LIVE_URL, or create Local.xcconfig (see README.md)." >&2
  exit 2
fi

# Routes to ask about: the tram, four train lines and some busy bus routes.
RAIL_ROUTES=GLNELG,BEL,GAWC,SEAFRD,OUTHA
ALERT_ROUTES=$RAIL_ROUTES,202,203,245,248,300,719,720,721,H30,T500

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAILED=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; FAILED=1; }
note() { printf '  note  %s\n' "$1"; }

# call NAME PATH [curl options...]: saves the body and headers, sets STATUS and SECONDS_TAKEN.
call() {
  local name=$1 path=$2
  shift 2
  local out
  out=$(curl -sS --compressed --max-time 20 -o "$WORK/$name.body" -D "$WORK/$name.headers" \
    -w '%{http_code} %{time_total}' "$@" "$BASE$path" 2>"$WORK/$name.error") || {
    STATUS=000
    SECONDS_TAKEN=0
    return 1
  }
  STATUS=${out%% *}
  SECONDS_TAKEN=${out##* }
}

# json NAME EXPRESSION: prints a Python expression evaluated on the saved body as `d`.
json() {
  python3 -c "import json,sys,time; d=json.load(open(sys.argv[1])); print($2)" "$WORK/$1.body" 2>/dev/null
}

expect_status() {
  local name=$1 want=$2 what=$3
  if [ "$STATUS" = "$want" ]; then
    pass "$what: HTTP $STATUS in ${SECONDS_TAKEN}s"
  elif [ "$STATUS" = 000 ]; then
    fail "$what: no answer ($(head -1 "$WORK/$name.error"))"
  else
    fail "$what: expected HTTP $want, got $STATUS: $(head -c 200 "$WORK/$name.body")"
  fi
}

echo "Checking the live-data backend (address not shown)"

echo "1. Timetable version"
call version "/v1/predictions?feed=1&trips=1"
expect_status version 409 "an out-of-date timetable is refused"
FEED=$(json version "d['feed']")
if [ -n "$FEED" ]; then
  pass "the backend is on timetable version $FEED"
else
  fail "the answer does not name the current timetable version"
  FEED=1
fi

echo "2. Vehicle positions"
call vehicles "/v1/vehicles?feed=$FEED&routes=$RAIL_ROUTES"
expect_status vehicles 200 "vehicles on the tram and four train lines"
if [ "$STATUS" = 200 ]; then
  COUNT=$(json vehicles "len(d['vehicles'])")
  if [ "${COUNT:-0}" -gt 0 ]; then
    pass "$COUNT vehicles, the newest report $(json vehicles "int(time.time()-max(v['at'] or 0 for v in d['vehicles']))") s old"
  else
    note "no vehicles on those routes right now (normal overnight)"
  fi
fi
TRIPS=$(json vehicles "','.join([v['trip'] for v in d['vehicles'] if v.get('trip')][:5])")

echo "3. Live times"
if [ -n "${TRIPS:-}" ]; then
  call predictions "/v1/predictions?feed=$FEED&trips=$TRIPS"
  expect_status predictions 200 "live times for $(echo "$TRIPS" | tr ',' '\n' | wc -l | tr -d ' ') running trips"
  if [ "$STATUS" = 200 ]; then
    AGE=$(json predictions "int(time.time()-d['as_of'])")
    WITH_TIMES=$(json predictions "sum(1 for s in d['trips'].values() if s)")
    if [ "${AGE:-999}" -le 180 ]; then pass "the feed is ${AGE}s old"; else fail "the feed is ${AGE}s old (expected under 180s)"; fi
    if [ "${WITH_TIMES:-0}" -gt 0 ]; then pass "$WITH_TIMES trips have live stop times"; else note "none of those trips has live stop times right now"; fi
  fi
  call cached "/v1/predictions?feed=$FEED&trips=$TRIPS"
  expect_status cached 200 "the same request again, from the cache"
else
  note "skipped: no running trip to ask about"
fi

echo "4. Service alerts"
call alerts "/v1/alerts?routes=$ALERT_ROUTES"
expect_status alerts 200 "alerts for $(echo "$ALERT_ROUTES" | tr ',' '\n' | wc -l | tr -d ' ') routes"
if [ "$STATUS" = 200 ]; then
  ALERTS=$(json alerts "len(d['alerts'])")
  note "$ALERTS alerts"
  MARKUP=$(json alerts "sum(1 for a in d['alerts'] if '<' in (a['description'] or '') or '&nbsp;' in (a['description'] or ''))")
  if [ "${MARKUP:-0}" = 0 ]; then pass "alert text is plain text"; else fail "$MARKUP alerts still contain markup"; fi
  if grep -qi '^content-encoding: *gzip' "$WORK/alerts.headers"; then
    pass "the answer was compressed"
  elif [ "$(wc -c <"$WORK/alerts.body")" -gt 1024 ]; then
    fail "an answer over 1 KB was not compressed"
  else
    note "the answer was under 1 KB, so not compressed"
  fi
fi

echo "5. Bad requests are refused"
call missing "/v1/predictions?feed=$FEED"
expect_status missing 400 "a request with no trips"
call toomany "/v1/predictions?feed=$FEED&trips=$(seq -s, 1 21)"
expect_status toomany 400 "a request for 21 trips"
call nowhere "/v1/nothing"
expect_status nowhere 404 "an unknown path"
call post "/v1/alerts?routes=GLNELG" -X POST
expect_status post 405 "a POST"

echo
if [ "$FAILED" = 0 ]; then
  printf '\033[32mThe backend is working.\033[0m\n'
else
  printf '\033[31mAt least one check failed.\033[0m\n'
fi
exit "$FAILED"

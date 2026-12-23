# Torrens real-time backend

One Python function that answers three questions with a few kilobytes of JSON:
what does the real-time feed predict for these trips, where are the vehicles on
these routes, and which service alerts touch these routes and stops. It runs on
AWS Lambda behind a function URL. It fetches a feed from the publisher only when
a phone asks, and keeps each feed in memory until it is due for a refresh.

Python 3.12 or newer, standard library only. Nothing here is deployed
automatically. The design and its costs are in
[`docs/realtime-backend-aws.md`](../docs/realtime-backend-aws.md).

**Deployed by hand on 23 December 2026**, from commit `838b80c`, to
`ap-southeast-2`. It runs **without a flood guard**, because the account
refuses one for now: see [The flood guard](#the-flood-guard). Its address is
kept out of this repository. What was measured is under
[Measured on AWS](#measured-on-aws).

Real-time data: Adelaide Metro – Department for Infrastructure and Transport,
South Australia, used under a Creative Commons Attribution licence. This project
is not affiliated with Adelaide Metro. The three files in `tests/fixtures/` are
three trips, three vehicles and two alerts cut from those feeds on 23 December 2026.

## Contract

| Route | Answers |
|---|---|
| `GET /v1/predictions?feed=<feed_version>&trips=<trip_id>,...` | Predicted times at every remaining stop of each trip |
| `GET /v1/vehicles?feed=<feed_version>&trips=<trip_id>,...&routes=<route_id>,...` | Where the vehicles on those trips and routes are |
| `GET /v1/alerts?routes=<route_id>,...&stops=<stop_id>,...&trips=<trip_id>,...` | Service alerts that name any of them |

Rules shared by all three:

- Every response is JSON in UTF-8 with `Cache-Control: no-store`.
- An id list is separated by commas and holds 1 to 50 ids; `trips` on `/v1/predictions` holds 1 to 20. Repeats are dropped. A parameter may be given once.
- Trip ids are up to 20 ASCII digits. Stop ids are up to 18 ASCII digits. Route ids are up to 32 letters, digits, `_` or `-`, and are case-sensitive.
- `feed` is the bundle's `meta.feed_version`: up to 9 digits.
- `as_of` is the timestamp in that feed's header, in Unix seconds.
- A `200` body over 1,024 bytes is sent gzip-compressed, with `Content-Encoding: gzip` and `Vary: Accept-Encoding`, when the request's `Accept-Encoding` lists `gzip`. Smaller bodies and every error are sent as they are. The iOS client asks for gzip and unpacks it on its own.

What the app must know about the publisher's feeds today (seen on 23 December 2026):

- **An alert's `id` changes at every refresh of the feed.** It cannot be used to remember an alert, for example one the user dismissed.
- **Alerts name routes only.** `stops` and `trips` are always empty and `network` is never `true`.
- **An alert's `cause` and `effect` are always `null`.** The publisher only ever sends "unknown".
- **Vehicles carry no `seq`, `stop` or `status`.** All three are always `null`.
- **The `as_of` of `/v1/alerts` is unreliable.** It reads about 10.5 hours ahead of real time. The other two are correct.
- **Predictions carry an arrival and no departure**, and `seq` is not the bundle's stop number.

| Status | When | Body |
|---|---|---|
| `200` | The request is valid and the feed is available | See each route |
| `400` | A parameter is missing, repeated or malformed, or holds too many ids | `{"error": "..."}` |
| `404` | Any other path, including one with a trailing slash | `{"error": "not found"}` |
| `405` | Any method but `GET`, including `HEAD`. Carries `Allow: GET`. | `{"error": "method not allowed"}` |
| `409` | `feed` is not upstream's current static version. Not sent by `/v1/alerts`. | `{"feed": <current version>}` |
| `502` | Upstream cannot be read and no earlier copy is in memory | `{"error": "..."}` |

The shape lives in one module, `torrens_realtime/api.py`.

### `/v1/predictions`

`feed` and `trips` are both required. `trips` holds at most 20 ids, because whole trips are the largest answers. The app splits a longer list and sends one request after another.

```json
{
  "feed": 1734,
  "as_of": 1797992827,
  "trips": {
    "1200740": [
      {"seq": 1, "stop": 3467, "arrival": 1798000380, "departure": null},
      {"seq": 2, "stop": 3455, "arrival": 1798000512, "departure": null}
    ]
  }
}
```

- A requested trip the feed does not mention is absent from `trips`. Trips come back in the order asked.
- **`as_of`** is trustworthy here. The app judges staleness from it.
- **`arrival` and `departure`** are Unix seconds, or `null` when the feed gives no time.
- **`stop`** is the GTFS `stop_id` as an integer, or `null` if the feed gives none or it is not a number.
- **`seq`** is the feed's own `stop_sequence`, or `null` if the feed gives none.

**`seq` is not the bundle's stop number.**

Measured on 23 December 2026 against static version 1734 (643 trips in the feed):

- The feed's `stop_sequence` starts at 1. The bundle renumbers stops from 0.
- The last stop of a trip is numbered 999, in both the static timetable and the feed.
- For 615 trips, every `seq` and `stop` pair equals the static timetable's.
- For 28 trips (4%), the feed leaves out one stop of the static trip and numbers the rest one lower from there on.
- 22 trips call at the same stop twice.

So the app should match on `stop`, walking the trip's stops in order. `seq - 1` is wrong for the last stop and for those 28 trips.

**What the feed has that this version drops.**

- **Cancellations and skipped stops.** The decoder reads `schedule_relationship` for trips and stops, but the response has no field for it. A cancelled trip comes back with the stop updates the feed gives it, usually an empty list. None appeared in the samples.
- **Delays.** A prediction that carries only a delay, with no absolute time, comes back as `null`. None appeared in the samples.
- **The service date.** A trip id runs every service day, and the response does not say which day a prediction is for. The feed looked up to four hours ahead in the samples, so the app should use a prediction only when it is close to the departure it is showing.
- **Everything else.** Vehicle, route, direction, uncertainty and the per-trip timestamp.

In the samples every prediction carried an arrival and no departure.

### `/v1/vehicles`

`feed` is required, and so is at least one of `trips` and `routes`. A vehicle is listed when its trip id is in `trips` or its route id is in `routes`. Vehicles come back in feed order, each once.

```json
{
  "feed": 1734,
  "as_of": 1797993472,
  "vehicles": [
    {"trip": "1209844", "route": "GLNELG", "lat": -34.980125, "lon": 138.51826,
     "bearing": 0.0, "speed": 0.0, "seq": null, "stop": null, "status": null,
     "at": 1797993464, "label": "105"}
  ]
}
```

| Field | Meaning | In the publisher's feed on 23 December 2026 |
|---|---|---|
| `trip`, `route` | The trip and route the vehicle is running, or `null` | Always present |
| `lat`, `lon` | Position in degrees. A vehicle without both is left out. | Always present |
| `bearing` | Degrees clockwise from north, or `null` | Always present |
| `speed` | Metres per second, or `null` | Always present; 0 to 28.2 |
| `seq`, `stop`, `status` | Current stop sequence, stop id, and `"incoming"`, `"stopped"` or `"in_transit"` | **Never present: always `null`** |
| `at` | When the vehicle measured its position, Unix seconds, or `null` | Always present; 2 to 76 s older than `as_of` |
| `label` | The vehicle's label, or its id if it has no label, or `null` | Always present; label and id were the same |

- The feed holds positions as 32-bit floats. Each number is written with the fewest digits that still give the same 32-bit float, so `6.4` is not sent as `6.400000095367432`.
- `status` is `null` when the feed gives none. GTFS-Realtime says a missing status means in transit; this function does not fill that in.
- `as_of` is trustworthy here: it matched real time in the samples.

### `/v1/alerts`

At least one of `routes`, `stops` and `trips` is required. There is no `feed` parameter and no `409`; a `feed` parameter is ignored.

An alert is listed when it names a requested route, stop or trip, or when it is network-wide. Every matching alert is listed, whatever its periods: the app decides what is current. Alerts come back in feed order, each once.

```json
{
  "as_of": 1798030840,
  "alerts": [
    {
      "id": "A1798030856",
      "header": "Stop closure - Stop 4 OConnell St - West side - North Adelaide - From Monday 17 August 2026",
      "description": "Update: Works have been extended until first bus service, Monday 1 March 2027\n\nFrom first bus service on Monday 17 August 2026 until further notice, Stop 4 O'Connell St - West side, North Adelaide will be closed due to footpath and kerbing works.\n\nDuring this time, passengers are advised to go to Stop 5 O'Connell St - West side.",
      "url": "https://www.adelaidemetro.com.au/service-disruptions/...",
      "cause": null,
      "effect": null,
      "periods": [{"start": 1786901400, "end": 1803832200}],
      "routes": ["209F", "222", "229", "477", "G10", "N224"],
      "stops": [],
      "trips": [],
      "network": false
    }
  ]
}
```

| Field | Meaning | In the publisher's feed on 23 December 2026 (51 to 53 alerts) |
|---|---|---|
| `id` | The feed's id for the alert | **Changes at every refresh of the feed.** The same alert had a different id 15 minutes later. |
| `header` | Plain text, or `null` | Always present, English only, no markup |
| `description` | Plain text of at most 4,000 characters, or `null` | Always present, English only, and **always HTML** in the feed: up to 7,477 characters of markup, 1,603 of text |
| `url` | Text as the feed gives it, or `null` | Always present |
| `cause`, `effect` | GTFS-Realtime's name in lower case, or `null` | Always "unknown", which is served as `null` |
| `periods` | When the alert applies, Unix seconds; either end may be `null` | **A start and an end come as two periods** in the feed, which are joined here. 37 of 51 alerts had a start only. |
| `routes` | Route ids the alert names | Up to 89 per alert |
| `stops` | Stop ids the alert names, as integers | Never present |
| `trips` | Trip ids the alert names | Never present |
| `network` | `true` when the alert names no route, stop or trip | Never `true` |

- **Do not trust `as_of` for staleness.** In every sample the header timestamp read about 10.5 hours ahead of real time, as if Adelaide local time had been written as UTC. It is passed through as the feed gives it. The times in `periods` were correct.
- For translated text the function takes the English translation (`en`, `en-AU`, any case) if there is one, else the first.
- `cause` or `effect` is `null` when the feed gives none, gives `UNKNOWN_CAUSE` or `UNKNOWN_EFFECT`, or gives a number this version does not know.
- The lists flatten the feed's selectors. An alert for "route 286 at stop 6702" lists the route and the stop, not the pair.
- A stop id that is not a number is left out of `stops`. Requested stop ids are compared as numbers.

**Alert text is plain text.** The publisher writes descriptions in HTML. `header` and `description` are converted (`torrens_realtime/plaintext.py`):

| In the feed | In the answer |
|---|---|
| `<p>`, headings, `<ul>`, `<ol>`, `<table>`, `<blockquote>` | Start and end with one blank line |
| `<div>`, `<li>`, `<tr>`, `<br>` | Start a new line. Two or more `<br>` in a row give one blank line. |
| `<li>` | Starts with `- `. A paragraph inside a list item does not add a blank line. |
| Table cells | Separated by a space |
| Every other tag | Dropped; its text is kept |
| `<script>`, `<style>` | Dropped with their content |
| Entities | Unescaped; `&nbsp;` becomes a normal space |
| Runs of spaces and line breaks in the source | One space |

- The result is trimmed and never holds more than one blank line in a row. An empty result is `null`.
- Text with no tag and no entity passes through unchanged, apart from the trim.
- A `description` longer than 4,000 characters is cut at a word boundary and ends with `…`. `header` is never cut, and `url` is not converted.
- Markup the parser cannot read never fails a request: the tags are stripped crudely instead.

**Split periods are joined.** The publisher writes "from S until E" as two periods: `{"start": S}` followed by `{"end": E}`. Read by the letter, those mean "from S on" or "until E", which is always, so the app would show every such alert as active forever. When a period with only a start is directly followed by a period with only an end, and the start is not after the end, the answer holds one period `{"start": S, "end": E}`. Every other combination is left as the feed gives it: an end before its start, two starts or two ends in a row, a whole period next to a half one, and halves that are not neighbours.

### Timing rules

| Rule | Value | Constant in `upstream.py` |
|---|---|---|
| Trip updates are fetched again once their header timestamp is this old | 60 s | `REFRESH_SECONDS` |
| Vehicle positions are kept for | 15 s | `VEHICLES_TTL_SECONDS` |
| Alerts are kept for | 120 s | `ALERTS_TTL_SECONDS` |
| `version.txt` is trusted for | 5 minutes | `VERSION_TTL_SECONDS` |
| Shortest gap between two fetches of the same resource, also after a failure | 10 s | `RETRY_SECONDS` |
| One upstream request may take | 4 s | `FETCH_TIMEOUT_SECONDS` |

- Each of the four resources has its own copy and its own clock. A failure of one does not affect the others.
- For up to 5 minutes after the publisher releases a new static version, the old `feed` still gets `200`.
- When a fetch fails, the function serves the copy in memory, however old. With no copy it answers `502`. Either way it waits 10 s before asking upstream again.
- The memory belongs to one running copy of the function. Lambda discards it after some minutes without requests; the next request fetches again.

### Statuses outside the contract

- `500 {"error": "internal error"}`: a bug in the function.
- `429`: sent by Lambda itself when the flood guard is reached or the function is switched off. The body is Lambda's. With the default guard of 1, two requests at the same moment are enough: the app sends one at a time and retries on `429`.
- `503 {"error": "the function code has not been uploaded yet"}`: the stack exists but `deploy.sh` did not finish.

## Layout

| Path | Job |
|---|---|
| `index.py` | Lambda entry point: reads the event, writes one log line, returns the response |
| `torrens_realtime/api.py` | The contract: checks the request and shapes every response |
| `torrens_realtime/upstream.py` | Fetches the three feeds and `version.txt`, and decides when to fetch again |
| `torrens_realtime/gtfsrt.py` | Hand-written GTFS-Realtime decoder for trip updates, vehicle positions and alerts |
| `torrens_realtime/plaintext.py` | Turns the HTML in alert text into plain text |
| `torrens_realtime/local.py` | Serves the function on this machine, compression included; not uploaded |
| `template.json` | CloudFormation template |
| `package.py` | Builds the zip Lambda runs |
| `deploy.sh` | Deploys with the AWS CLI |
| `tests/` | Unit tests; `tests/pb.py` builds protobuf bytes for them |

## Test

Run from `backend/`. No network and no installs.

```bash
python3 -m unittest discover -s tests -t .
```

To try it by hand against the real feed:

```bash
python3 -m torrens_realtime.local
```

```bash
curl 'http://127.0.0.1:8787/v1/predictions?feed=1734&trips=1200740,1201041'
```

```bash
curl 'http://127.0.0.1:8787/v1/vehicles?feed=1734&routes=GLNELG,200'
```

```bash
curl 'http://127.0.0.1:8787/v1/alerts?routes=286,GLNELG&stops=6702'
```

Upstream's current version is at `https://gtfs.adelaidemetro.com.au/v1/static/latest/version.txt`.

## Deploy

Needs bash, Python 3.12 or newer and the AWS CLI version 2. No SAM, Docker, Node or S3 bucket. The profile must be allowed to create an IAM role.

```bash
./deploy.sh <aws-profile> --account <12-digit account id>
```

The profile name is required. `--account` is optional and recommended: the script stops if the profile belongs to another account. `./deploy.sh <aws-profile> --dry-run` prints the commands and runs none.

What the script does, always in `ap-southeast-2`:

1. Clears any AWS credentials and region in the environment, so only the named profile is used.
2. Prints the account id, and stops if it is not the one given.
3. On a first deploy, checks that the account allows the flood guard (see below).
4. Builds `build/function.zip` from `index.py` and `torrens_realtime/`.
5. Creates or updates the stack `torrens-realtime` from `template.json`. A new function starts with placeholder code that answers `503`.
6. Uploads the zip straight to Lambda and waits until it is live.
7. Prints the URL.

The stack holds six resources: the function, its URL, two permissions that make the URL public, a role that can only write to the function's log, and the log group.

| Setting | Value |
|---|---|
| Runtime | `python3.14` on arm64, 512 MB, 15 s timeout, no VPC |
| Log | `/aws/lambda/torrens-realtime`, kept 14 days |
| Log content | One JSON line per request: status, timing, bytes sent, counts. Never the feed, the query or an address. |
| Lambda's own START and REPORT lines | Off. `--system-log-level INFO` turns them on, to see billed time and cold starts. |

### The flood guard

`ReservedConcurrency` in the template, `--reserved-concurrency` in the script. It is the most copies of the function that may run at once. A function URL allows ten requests a second per copy, and Lambda answers `429` beyond that. The default is 1, which suits one person's phone: a second request that arrives while the first is still running gets `429`.

Lambda refuses a reservation that leaves the account fewer than 100 unreserved units, and a new account's quota can be lower than that. The script checks this before a first deploy and stops with instructions. Then either:

- run `./deploy.sh <aws-profile> --reserved-concurrency -1`: no reservation, and the account's own low quota is the limit; or
- ask AWS for a higher "Concurrent executions" quota in Service Quotas, then deploy with the default.

**As deployed, there is no guard.** The account's "Concurrent executions" quota is 10, so the check stopped the default deploy as designed, and the function was deployed with `--reserved-concurrency -1`. What that means:

- The quota of 10 is the only cap. Up to ten copies can run at once, which lets through 100 requests a second.
- The worst case of a flood is about ten times the guard-1 figure: about US$58 a day. See [What a sustained flood costs](#what-a-sustained-flood-costs).
- Two requests at the same moment do not get `429` for now. The app should still send one at a time and retry on `429`, because the guard of 1 is where this is going.

To set the guard:

1. Ask for a "Concurrent executions" quota of at least 101 in Service Quotas, for `ap-southeast-2`. A reservation of 1 must leave 100 unreserved.
2. As soon as it is granted, run `./deploy.sh <aws-profile>`, which sets the guard to 1.

Do both in one sitting. A raised quota without the guard raises the cap: at the usual quota of 1,000 the worst case would be a hundred times larger than it is today.

## Switch it off

At once:

```bash
aws --profile <aws-profile> --region ap-southeast-2 lambda put-function-concurrency --function-name torrens-realtime --reserved-concurrent-executions 0
```

Or through the stack, which takes about a minute:

```bash
./deploy.sh <aws-profile> --reserved-concurrency 0
```

Every request then gets `429` and nothing runs. `./deploy.sh <aws-profile>` switches it back on.

On the deployed account, whose quota is below 100, Lambda may refuse a reservation of 0 as well; this has not been tried. Deleting the stack always works.

To remove everything, logs included:

```bash
aws --profile <aws-profile> --region ap-southeast-2 cloudformation delete-stack --stack-name torrens-realtime
```

## Cost

US$0 a month at one to ten phones, inside Lambda's always-free allowance of 1,000,000 requests and 400,000 GB-seconds a month. Prices and sources are in the design document.

### A map left open

The app's polling rate sets the cost, not the feed. The function fetches positions from upstream at most four times a minute per running copy (42 KB each, inbound is free), however often phones ask.

Assuming the app asks for vehicles every 15 s while the map is open, and every request takes 0.3 s at 512 MB (an estimate; nothing has run on Lambda):

| Use | Requests a month | Share of the free requests | GB-seconds | Share of the free compute |
|---|---|---|---|---|
| One hour of map | 240 | 0.02% | 36 | 0.01% |
| Ten phones, one hour a day each | 72,000 | 7% | 10,800 | 3% |
| One phone, map open all month | 178,560 | 18% | 26,784 | 7% |
| Six phones, map open all month | 1,071,360 | **107%**: about US$0.01 over | 160,704 | 40% |

- A vehicle is about 160 bytes of JSON. The vehicles on three routes were 2.8 KB, and 0.6 KB compressed. Ten phones at one hour a day send about 43 MB a month, against 100 GB free.
- Five alerts were 6.7 KB as plain text, and 2.1 KB compressed. Alerts are kept for two minutes, so asking more often gains nothing.
- Asking for vehicles more often than every 15 s gains nothing either: the answer comes from memory.
- With the default flood guard of 1, the app must send its requests one after another. Two at the same moment, from one phone or two, and the second gets `429`.

### What could make it cost more

| Cause | Cost | Limit |
|---|---|---|
| Someone floods the URL | **About US$6 a day** at the default guard of 1; see below | The flood guard: 0 switches the function off |
| A higher flood guard | The flood cost times the guard | Keep it at 1 until more people use the app |
| No flood guard (`-1`), **as deployed today** | **About US$58 a day**: ten times the figure above, because the account quota of 10 is the only cap | Raise the quota, then set the guard at once |
| More memory than 512 MB | Uses the free GB-seconds faster | Leave it |
| Logs | US$0.67 per GB beyond 5 GB a month; a line is about 170 bytes | 14-day retention; one line per request |
| Data out | US$0.114 per GB beyond 100 GB a month | The limits of 20 trips and 50 ids; compression for clients that ask |

### What a sustained flood costs

The guard of 1 lets through ten requests a second: 864,000 a day. Measured on the samples of 23 December 2026:

| Largest answer each route can give | Plain | Compressed |
|---|---|---|
| Predictions for the 20 longest trips (828 stops) | 51 KB | 7 KB |
| Vehicles on the 50 busiest routes plus 50 trips elsewhere (314 vehicles) | 51 KB | 8 KB |
| Alerts on 50 routes chosen to match all 51 alerts | 49 KB | 9 KB |
| For comparison, a normal answer: predictions for 5 trips | 2.3 KB | 0.4 KB |

| A day of flood, every request asking for the largest answer | Does not ask for gzip | Asks for gzip |
|---|---|---|
| Data out at US$0.114 per GB | 44 GB: US$5.02 | 8 GB: US$0.90 |
| Compute: one copy running all day, 43,200 GB-seconds | US$0.58 | US$0.58 |
| Requests at US$0.20 per million | US$0.17 | US$0.17 |
| **Total** | **US$5.77** | **US$1.65** |

- Compression does not protect against a flood. The sender chooses whether to ask for it, so the first column is the real worst case: about US$6 a day, US$173 in a month.
- The limit of 20 trips is what halved this. With 50 trips the largest answer was 117 KB and the worst day cost US$12.29.
- These figures are before the free allowances. Each month those absorb the first 100 GB of data out (two days of the worst flood), the first million requests (just over a day) and 400,000 GB-seconds (nine days).
- What compression does save is the app's own data: about five times less on every normal answer.
- To see a flood: the log has one line per request with the bytes sent, and AWS emails at 85% of each free allowance.

**As deployed, multiply by ten.** With no guard and an account quota of 10, a flood can keep ten copies busy: 100 requests a second, 8.64 million a day.

| A day of flood as deployed today | Does not ask for gzip | Asks for gzip |
|---|---|---|
| Data out | 441 GB: US$50.24 | 78 GB: US$8.95 |
| Compute: ten copies, 432,000 GB-seconds | US$5.76 | US$5.76 |
| Requests | US$1.73 | US$1.73 |
| **Total** | **US$57.73** | **US$16.44** |

- That is about US$58 a day and US$1,730 in a month, until the quota is raised and the guard is set to 1.
- The free allowances last hours, not days, at this rate: 100 GB of data out is gone in under six hours.

On the Free plan AWS cannot charge. On the Paid plan nothing stops a charge but the guard, a budget alert and, for accounts from the new sign-up flow, a spend limit.

## Measured on AWS

On 23 December 2026, in `ap-southeast-2`, right after the deploy of commit `838b80c`. Times were taken from a Mac in Adelaide and include the network.

**The deploy**

- `python3.14` on arm64 deployed without complaint.
- The two-step deploy worked as written: the stack first, then the code upload.
- The reservation check stopped the default deploy, as designed: the account's quota is 10. It was deployed with `--reserved-concurrency -1`.

**Speed**

| Request | Time |
|---|---|
| The first request after the deploy: a cold start that fetched `version.txt` and answered `409` | 0.57 s |
| Predictions for eight trips, fetching the feed | 0.41 s |
| Predictions for eight trips, from memory | 0.10 s |
| Vehicles for five routes | 0.14 s |
| Alerts for 50 routes | 0.10 to 0.21 s |

**Answers**

- Compressed answers arrive correctly through the function URL: 23 vehicles in 761 bytes and 37 alerts in 7,023 bytes. `curl --compressed` decodes them, and so does `URLSession`.
- All eight live trip ids taken from `/v1/vehicles` exist in the static bundle for feed 1734.
- Alerts came back as plain text with no markup left; the longest description was 1,603 characters.
- Every alert's `cause` and `effect` were `null`.
- The `as_of` of `/v1/alerts` was 10.3 hours ahead of the clock.

## Not yet seen on AWS

- A `429`, from the flood guard or from switching the function off.
- The stale copy served when upstream fails.
- A `502`.
- Whether Lambda accepts a reservation of 0 on an account whose quota is below 100.
- Billed duration and memory used. The times above are what a phone sees, not what Lambda bills.
- That the log shows exactly one line per request. AWS documents that the JSON log format with system level `WARN` drops START and REPORT.
- How vehicles and alerts look at other times of day. The field notes in the contract come from samples taken within two hours on one day.

The unit tests cover the first three with a fake network and clock. The template also passes `cfn-lint` 1.64.0.

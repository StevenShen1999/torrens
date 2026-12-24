# Torrens real-time backend

A small service that answers four questions in JSON: what does the real-time
feed predict for these trips, where are the vehicles on these routes, which
service alerts touch these routes and stops, and how late did these trips run
on the days before.

A poller fetches the publisher's feeds once a minute and stores the latest copy
in a table. A reader, behind a Lambda function URL, answers phones from that
table. The publisher sees one poller, however many people use the app. The
poller also records how late each trip ran at each stop, and keeps that for a
year.

Python 3.12 or newer, standard library only. Nothing here is deployed
automatically. The research behind the design is in
[`docs/realtime-backend-aws.md`](../docs/realtime-backend-aws.md).

**What is deployed.** All of it, in mode `poller`, in `ap-southeast-2`: the
reader was deployed by hand on 23 December 2026, and the poller and the table
were added the same day from commit `59612dd`, as an update in place. What was
measured is under [Measured on AWS](#measured-on-aws). The delay history was
deployed the same day from commit `e7a2947`, and has recorded since. **The two
history routes as described here, a summary and a detail, replace the one
route of that deployment and are not deployed yet.** The reader runs **without a
flood guard**, because the account refuses one for now: see
[The flood guard](#the-flood-guard). Its address is kept out of this
repository.

Real-time data: Adelaide Metro – Department for Infrastructure and Transport,
South Australia, used under a Creative Commons Attribution licence. This project
is not affiliated with Adelaide Metro. The three files in `tests/fixtures/` are
three trips, three vehicles and two alerts cut from those feeds on 23 December 2026.

## How it works

```
phone -> function URL -> reader -> table
                         schedule -> poller -> publisher's feeds -> table
```

| Part | Job |
|---|---|
| Poller | "Fetch the publisher's feeds and store the latest copy, ready to serve." Runs once a minute. |
| Table | "Hold the latest copy of each feed." One DynamoDB table, 36 small items. No history. |
| Reader | "Answer a phone from the table." The same function and address as before. |

**The poller**

- Every run fetches `trip_updates`. Every fifth run also fetches `service_alerts` and `version.txt`.
- The first run of a new copy of the poller fetches all three, so a first deploy does not wait five minutes for alerts.
- It stores what the reader serves: feeds decoded, alert HTML already turned into text, split periods already joined. The reader does no protobuf work for these.
- A fetch that fails, or a feed that does not decode, leaves the copy already in the table in place. One feed failing never stops the others.

**The reader**

- It never calls the publisher for predictions, alerts or the version. It answers from the table whatever its age, and the app judges staleness from `as_of`.
- With nothing stored yet it answers `502`.
- Each running copy keeps what it read in memory for a while (see [Timing rules](#timing-rules)), so it reads the table far less often than it is asked.

**Vehicle positions are different.** The publisher refreshes them every 15 s and a schedule cannot fire that often. So nobody polls them: the reader fetches them when someone has a map open.

1. A request needs positions. The reader looks at the stored copy.
2. If it was fetched less than 15 s ago, the reader serves it.
3. If not, the reader tries to take a lease: a conditional write that only one copy can win.
4. The winner fetches from the publisher and writes the positions back. The others answer from the stored copy and look again 2 s later.
5. If the winner's fetch fails, the lease stands for 10 s, so nobody tries again before then.

Result: at most one fetch of positions every 15 s across all reader copies, and none when nobody is looking.

**Three modes.** One setting, `TORRENS_MODE`, which `deploy.sh --mode` sets:

| Mode | The reader gets its feeds | The schedule |
|---|---|---|
| `poller` (default) | From the table | Runs every minute |
| `on-demand` | From the publisher, when a request needs them, as before the poller existed | Disabled |
| `off` | Not at all: every request is answered `503` | Disabled |

Both `poller` and `on-demand` sit behind one interface (`torrens_realtime/feeds.py`) and give the same answer for the same feed. The local server uses `on-demand`.

### The table

One item per key. The key attribute is `feed`.

| Key | Holds | Written by | Size on 23 December 2026 |
|---|---|---|---|
| `trip_updates.32.00` to `trip_updates.32.31` | Predictions, in 32 shards by trip id | Poller, every minute | 2.5 KB each; 3.9 KB the largest |
| `service_alerts` | Every alert, as served | Poller, every fifth minute | 9.1 KB |
| `version` | The static feed version, as digits | Poller, every fifth minute | 4 bytes |
| `vehicle_positions` | Every vehicle with a position, as served | Reader, on demand | 10.8 KB |
| `vehicle_positions.lease` | Until when one reader copy may fetch positions | Reader | A few bytes |

- A body is gzip-compressed JSON. Each item also carries `fetched_at`.
- A trip goes in shard `crc32(trip_id) % 32`. Every poll rewrites all 32 shards, empty ones included, so a trip that left the feed leaves the table.
- A trip is stored as a flat list of numbers, four a stop, with times relative to the feed's timestamp. The reader turns it back into the served shape.
- The shard count is part of the key, so a reader and a poller that disagree about it never read each other's shards.
- A poll writes the shards one after another. If a request catches two polls, the answer carries the older `as_of`.

**Why shards and not one item per feed.** Measured on the saved feeds of 23 December 2026 (640 trips, 11,518 stops). A read unit is 4 KB read with eventual consistency at half price; a write unit is 1 KB written.

| | One compressed item | 32 shards (built) |
|---|---|---|
| Write units for one poll of trip updates | 67 | 99 |
| Read units for one request, 5 trips | 8.5 | 2.5 |
| Read units for one request, 8 trips | 8.5 | 4.0 |
| Read units for one request, 20 trips | 8.5 | 7.5 |
| Read units a minute for a busy copy that ends up needing everything | 8.5 | 16 |
| A request can see two polls at once | No | Yes; it carries the older `as_of` |

A request for a few trips loads only the shards those trips fall in, never the whole network. One item would be cheaper to write, and cheaper to read only for a copy busy enough to need every shard each minute. Both fit the free allowance many times over, so the shards win on what a normal request reads.

**Capacity.** The table is provisioned at 10 read and 10 write units a second. The always-free allowance is 25 of each across the account's tables.

| Use | Units | Per second |
|---|---|---|
| Writes: one poll of trip updates | 99 a minute | 1.7 |
| Writes: alerts and version | 11 every five minutes | 0.04 |
| Writes: positions while a map is open | 12 a refresh (11 for the item, 1 for the lease), four a minute | 0.8 |
| **Writes in all** | | **2.5 of 10** |
| Reads: one request for 8 trips, nothing in memory | 4.0, plus 0.5 for the version | |
| Reads: one busy copy, every shard, alerts, version and positions | 25 a minute | 0.4 |
| **Reads with ten busy copies** (the account's concurrency quota) | | **4.2 of 10** |

- Writes do not grow with the number of people. Reads grow only with the number of running copies, which the account's quota caps at ten.
- The poll's 99 units arrive in one burst a minute. DynamoDB lets a table spend up to five minutes of unused capacity in a burst, so 10 a second is enough.
- `TableReadUnits` and `TableWriteUnits` in the template change both. 5 and 5 would also do if the account needs the allowance elsewhere.

## How delays are recorded

**What is recorded is a last prediction, not a measured arrival.** The feed never says a vehicle arrived. A stop simply leaves a trip's list once the vehicle has passed it. So the poller compares each poll with the one before:

| A stop was listed in the last poll, and now | Result |
|---|---|
| it is still listed | Nothing yet. Its newest prediction replaces the older one. |
| it is gone, and its last predicted arrival was at most 120 s after that poll's time | **Recorded.** Delay = that last predicted arrival minus the timetabled arrival, in seconds. Negative is early. |
| it is gone, and its last prediction was further ahead than 120 s | Dropped. This is a trip that vanished mid-route, not a stop that was passed. |
| the delay is beyond three hours either way | Dropped |
| it comes back in a later poll | Its recorded delay is withdrawn; it had not passed after all |

- "That poll's time" is the timestamp in the feed's header.
- A stop with no predicted arrival is not recorded. The publisher sends arrivals only.
- Stops that passed before the poller first saw a trip are unknown and stay unrecorded.

**The timetable** is this project's own published bundle (`schema/bundle.sql`). The poller reads the manifest at `https://github.com/StevenShen1999/torrens/releases/latest/download/manifest.json`, downloads the xz-compressed SQLite file it names, checks both SHA-256 values in the manifest, and keeps the file in `/tmp`.

- It accepts bundle schema 1 or 2 and reads `meta`, `trip`, `route`, `pattern_stop` and `timing_offset`.
- It looks for a new manifest every five minutes.
- **It queries the file; it does not load it.** The bundle is 11.7 MB with 45,412 trips. A trip's stops and times are read when the trip first appears (0.1 ms), and kept in memory while it runs.
- **Recording runs only while the bundle's feed version is upstream's current version.** With no manifest, a bundle that does not verify, or another version, the poller records nothing, says why in its log line, and polls as before.

**Matching.** The bundle numbers a trip's stops from 0; the feed numbers them from 1, calls the last one 999, and is one off on some trips. So a live stop is matched to the timetable by stop id, in order. Where a trip calls at the same stop twice, the feed's number decides which call is meant.

**The service day** is today or yesterday in Adelaide: whichever puts the trip's first listed stop nearest its timetabled time. It is fixed when the trip is first seen. A service day's zero is noon minus twelve hours in Adelaide; the rule for daylight time is written out in `adelaide.py` so it does not depend on the machine's time zone data.

**When a trip is written.** Once, when it leaves the feed: its last stop has passed, or it has vanished.

- A trip that reappears is merged into its record. A stop recorded twice keeps the later delay.
- A write that fails is tried again on the next poll.

**Trips still running survive a new copy of the poller.** Their recorded delays ride along in one item, `history.state`, written with every poll. The last poll's predictions are not in it: they are in the feed table already, and a new copy reads both before its first poll overwrites them.

| | |
|---|---|
| What `history.state` holds | For each running trip: its id, its service day and the delays recorded so far, packed and compressed. Finished trips waiting to be written, too. |
| Its size at a busy time | About 14 KB: 683 trips with 10,900 passed stops (an estimate built from a real poll) |
| What it adds to a poll | 14 write units, on top of 99 for the trip updates |
| What a new copy reads, once | 33 items: 17 read units |
| Writes for each stop | None |

**When the timetable version changes.** Upstream's `version.txt` moves to a new version before this project's next bundle is released. From the poll that sees the new version:

1. Recording stops. The log line says `off: timetable 1734, upstream 1735`.
2. The delays held for trips still running are written as they stand, under the old version.
3. When the new bundle is released, recording starts again from nothing. The first poll only notes what is listed.
4. A trip recorded under both versions on one day keeps the newer record: the two number stops differently.

The poller starts the timetable workflow when it sees the new version (next section), so each new static version costs a few minutes of history. Without the token for that, the workflow's own hourly schedule publishes the bundle, and the cost is an hour or two.

## How a new timetable gets published

The app reads the timetable bundle that `.github/workflows/timetable.yml` builds. The reader answers `409` for any other feed version, so from the moment upstream changes its static feed until the app has the new bundle, the app has no live data.

The poller reads upstream's version every five minutes. When it differs from the version of the published bundle, the poller starts the workflow through GitHub's API (`publisher.py`):

| Log field `publish` | Meaning |
|---|---|
| absent | The published bundle is built from upstream's feed, or one of the two versions is not known |
| `started` | GitHub accepted the request. The fields `published` and `upstream` give the two versions. |
| `waiting` | An attempt was made lately: nothing is sent |
| `no token` | The parameter is missing or empty. The workflow's hourly schedule still runs. |
| `failed: 401` and other numbers | GitHub refused; the number is its status. `401`: the token is wrong or has run out. `403` or `404`: it may not start workflows in this repository. |
| `failed: no answer` | GitHub did not answer in 8 seconds |
| `failed: the token cannot be read` | Systems Manager refused or failed |

After a start it waits 30 minutes before starting another for the same version; after anything else, 5 minutes. A started run is noted in the feed table (`publish.attempt`), so a new copy of the poller does not start a second one. A `failed` outcome makes the poll's log line an `ERROR`.

### The token

A fine-grained personal access token for the repository, with the repository permission **Actions: Read and write** and nothing else. It lives in one Systems Manager parameter, a `SecureString` under the account's default key:

```bash
read -rs TOKEN && aws --profile <aws-profile> --region ap-southeast-2 ssm put-parameter --name /torrens-realtime/github-workflow-token --type SecureString --overwrite --value "$TOKEN"; unset TOKEN
```

The command waits without a prompt: paste the token and press Return. Read that way, the token is not shown and does not go into the shell's history.

The poller's role may read that one parameter and no other. The token is read when a run is started, never kept, and never logged: an outcome is one of the fixed words above. GitHub tokens of this kind last a year at most. When it runs out the log says `failed: 401` and the hourly schedule takes over until a new one is stored with the same command.

### The history table

One item for each trip on each service day.

| Attribute | Holds |
|---|---|
| `trip` (partition key) | The trip id |
| `day` (sort key, a number) | The service day, `yyyymmdd` |
| `feed` | The static feed version the trip id belongs to |
| `route` | The GTFS `route_id` |
| `stops` | The delays, packed: for each stop its 0-based bundle sequence, its stop id and its delay |
| `expires` | When DynamoDB may delete the item: 366 days after the service day |

"One trip, the last N days" is one query on that key, newest day first. Longer ranges than the 28 days served today are in the table already.

| Measured on the timetable for feed 1734 | |
|---|---|
| A stop, packed | 4.9 bytes on average |
| A typical trip (36 stops) | 242 bytes |
| A long trip (94 stops, the 99th percentile) | 502 bytes |
| The longest trip (178 stops) | 922 bytes |
| Write units for a finished trip | 1, always: no item reaches 1 KB |
| Write units for a trip that reappears | 2, and 1 read unit: a refused write, a read, a write |
| Trips finishing a minute | 4 to 17 in the real polls; 6 on average over a year; about 14 in the busiest hour (an estimate) |
| Read units for one trip's 28 days | 1 for a typical trip, 2 for a long one, 3.5 for the longest |
| Read units for one `/v1/history` request | 5 for five typical trips; 16 for sixteen; none for a trip summarised in the last hour |
| Read units for one `/v1/history/detail` request | 1 for a typical trip; 3.5 for the longest |

**A year of storage**, from the timetable's own counts: a weekday runs about 10,400 trips and 400,000 stop calls, a Saturday 5,300 and 200,000, a Sunday 4,600 and 172,000.

| | |
|---|---|
| Trips a year | 3,229,200 |
| Stop calls a year | 123,744,000 |
| Bytes a year | 0.79 GB; 1.11 GB as DynamoDB bills it, with 100 bytes an item |
| Always-free storage | 25 GB |
| Cost beyond the allowance | None is reached. Past 25 GB it would be US$0.285 a GB-month. |

The table is provisioned at 10 read and 5 write units a second. With the feed table that makes 20 and 15 of the free 25 and 25.

## Contract

| Route | Answers |
|---|---|
| `GET /v1/predictions?feed=<feed_version>&trips=<trip_id>,...` | Predicted times at every remaining stop of each trip |
| `GET /v1/vehicles?feed=<feed_version>&trips=<trip_id>,...&routes=<route_id>,...` | Where the vehicles on those trips and routes are |
| `GET /v1/alerts?routes=<route_id>,...&stops=<stop_id>,...&trips=<trip_id>,...` | Service alerts that name any of them |
| `GET /v1/history?trips=<trip_id>,...&days=<1 to 28>` | How late each trip usually runs at each stop |
| `GET /v1/history/detail?trip=<trip_id>&days=<1 to 28>` | One trip's recorded delays, day by day |

Rules shared by all three:

- Every response is JSON in UTF-8 with `Cache-Control: no-store`.
- An id list is separated by commas and holds 1 to 50 ids; `trips` holds 1 to 20 on `/v1/predictions` and 1 to 16 on `/v1/history`. Repeats are dropped. A parameter may be given once.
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
| `502` | The feed cannot be had: nothing is stored yet, or it cannot be read and no earlier copy is in memory | `{"error": "..."}` |

The contract is the same in every mode. The routes, limits and status codes are in `torrens_realtime/api.py`; the shape of a stop, a vehicle and an alert is in `torrens_realtime/shapes.py`.

### `/v1/predictions`

`feed` and `trips` are both required. `trips` holds at most 20 ids, because whole trips make large answers. The app splits a longer list and sends one request after another.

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

### `/v1/history`

A summary: how late each trip usually runs at each of its stops. `trips` is required and holds at most 16 ids; the app splits a longer list. `days` is optional: a whole number from 1 to 28, default 28. There is no `feed` parameter and no `409`.

```json
{
  "days": 28,
  "trips": {
    "1086155": {
      "n": 19,
      "stops": [[14, 6702, 19, 131, 118, 5], [15, 6683, 18, 140, 126, 6]]
    }
  }
}
```

A stop is six numbers, in this order:

| Position | Name | Meaning |
|---|---|---|
| 0 | `seq` | The bundle's 0-based stop sequence, not the feed's number |
| 1 | `stop` | The stop id |
| 2 | `n` | The days this stop has a recorded delay |
| 3 | `mean` | The mean delay in whole seconds; negative is early |
| 4 | `median` | The median delay in whole seconds |
| 5 | `late` | The days it was 180 s or more late |

- **`days`** echoes the range asked for. It counts service days back from today's date in Adelaide, today included.
- **`n`** beside `stops` is the number of days in that range on which the trip has any record.
- A trip with nothing recorded in the range is absent from `trips`. Trips come back in the order asked.
- Stops come in `seq` order. Only stops with a record are listed, and each counts its own days.
- A mean or median that falls on a half second is rounded away from zero.
- **Days recorded under different static versions count together.** Trip ids carry over: between versions 1733 and 1734 all 45,412 trip ids kept their route, and 2,993 of a sample of 3,000 kept every stop and time. Where a version changed the stop at some position, both stops are listed for that `seq`.
- A reader copy keeps a summary in memory for up to an hour; a trip gains at most one record a day.
- `502` when the history table cannot be read and the summary is not in memory, or when no history table is set up.

### `/v1/history/detail`

One trip, day by day. `trip` is required and is exactly one id. `days` is as above.

```json
{
  "trip": "1086155",
  "days": [
    {"day": 20261223, "feed": 1734, "route": "GAW", "stops": [[14, 6702, 125], [15, 6683, 140]]}
  ]
}
```

- A stop is three numbers: `seq`, `stop`, `delay`. The delay is in seconds; negative is early.
- Days come newest first. A trip with nothing recorded in the range gets `"days": []`.
- **`feed`** is the static version the trip id and `seq` belonged to on that day.
- Only stops that were recorded are listed. A day can hold part of a trip.
- The table is read on every request; nothing is kept in memory.

For both routes a delay is the last prediction before the stop left the feed, not a confirmed arrival. Both work in modes `poller` and `on-demand`, and answer `503` in mode `off` like every other route.

### Timing rules

**Mode `poller`.** What the poller does is in [How it works](#how-it-works). A reader copy keeps what it read from the table in memory:

| Feed | Kept in memory for at most | The poller replaces it every |
|---|---|---|
| Predictions (each shard) | 60 s | 60 s |
| Alerts | 120 s | 5 minutes |
| Version | 5 minutes | 5 minutes |
| Positions | Until the stored copy is 15 s old | On demand, at most every 15 s |

- A copy reads the table again 10 s after the next poll is due, if that comes sooner than the window ends. So it picks a new copy up soon after it lands, not a whole window later.
- When the poller is late or down, a copy reads once a window and serves what is there.
- Predictions are as old as the publisher's copy was when polled, plus up to about 70 s in the table and the reader's memory.
- How old the publisher's copy is when polled depends on the second the schedule fires. Deployed, it fires 20 s past each minute. The publisher stamped its copies 8 s past the minute in the samples, so the poller most likely picks one up about 12 s old, and a prediction is then at most about 80 s old. One request after the deploy saw a feed 71 s old.
- The schedule chooses that second, not this code. If the schedule is ever created again it may fire at another, and at the worst one a prediction would be up to about two minutes old.
- For up to about 6 minutes after the publisher releases a new static version, the old `feed` still gets `200`.
- When the table cannot be read, a copy serves what it has in memory and waits 10 s before trying the table again. With nothing in memory it answers `502`.

**Mode `on-demand`.**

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
- `503 {"error": "the service is switched off"}`: mode `off`.

## Layout

| Path | Job |
|---|---|
| `index.py` | Lambda entry points: `handler` for the reader, `poll` for the poller. Chooses the mode. |
| `torrens_realtime/api.py` | The contract: routes, limits and status codes |
| `torrens_realtime/shapes.py` | The shape of a stop, a vehicle and an alert in an answer |
| `torrens_realtime/feeds.py` | The one interface the reader gets its feeds through, and the on-demand implementation |
| `torrens_realtime/stored.py` | The other implementation: reads the table; holds the positions lease logic and the table layout |
| `torrens_realtime/poller.py` | Fetches the feeds and stores them; then hands each poll to the recorder |
| `torrens_realtime/recorder.py` | Decides which predictions become recorded delays, and when a trip is written |
| `torrens_realtime/publisher.py` | Starts the timetable workflow on GitHub when upstream has a new static feed |
| `torrens_realtime/timetable.py` | Downloads, checks and reads the timetable bundle |
| `torrens_realtime/history.py` | The history record, its packing, the history table and the reader's side of it |
| `torrens_realtime/adelaide.py` | Service days in Adelaide |
| `torrens_realtime/store.py` | The table: an interface, and DynamoDB behind it |
| `torrens_realtime/upstream.py` | Fetches from the publisher, and decides when to fetch again on demand |
| `torrens_realtime/gtfsrt.py` | Hand-written GTFS-Realtime decoder for trip updates, vehicle positions and alerts |
| `torrens_realtime/plaintext.py` | Turns the HTML in alert text into plain text |
| `torrens_realtime/local.py` | Serves the function on this machine, compression included; not uploaded |
| `template.json` | CloudFormation template |
| `package.py` | Builds the zip Lambda runs |
| `deploy.sh` | Deploys with the AWS CLI |
| `tests/` | Unit tests; `tests/pb.py` builds protobuf bytes, `tests/bundle.py` builds a tiny timetable bundle and `tests/fakes.py` holds the in-memory tables |

`boto3` is the only thing used that is not in the standard library. The Lambda runtime provides it; `store.py` imports it when a function first needs the table, and `publisher.py` when it first reads the token. It is never packaged and no test needs it.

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

On the account as it is today, whose concurrency quota is 10, the command is:

```bash
./deploy.sh <aws-profile> --account <12-digit account id> --reserved-concurrency -1
```

| Option | Meaning |
|---|---|
| `--account ID` | Stop unless the profile belongs to this account |
| `--mode poller`, `on-demand` or `off` | Where the reader gets its feeds. Default `poller`. |
| `--reserved-concurrency N` | The flood guard. Default 1; `-1` for none; `0` for off. |
| `--system-log-level WARN`, `INFO` or `DEBUG` | Default `WARN` |
| `--dry-run` | Print the commands; run none |

What the script does, always in `ap-southeast-2`:

1. Clears any AWS credentials and region in the environment, so only the named profile is used.
2. Prints the account id, and stops if it is not the one given.
3. Checks that the account allows the flood guard (see below), and stops if not.
4. Builds `build/function.zip` from `index.py` and `torrens_realtime/`.
5. Creates or updates the stack `torrens-realtime` from `template.json`, in place. A new function starts with placeholder code.
6. Uploads the zip to the poller.
7. In mode `poller`, runs the poller once, so the table is full before the reader looks at it. If that poll does not store every feed, the script stops here and the reader is left as it was.
8. Uploads the zip to the reader. From this moment it answers in the chosen mode.
9. Prints the URL.

**The address does not change.** The reader, its URL and its two permissions keep their logical ids and names in the template, so CloudFormation updates them in place. A test pins this.

**No request finds an empty table.** Until step 8 the reader runs the code it already had and answers as before. The first deploy of the poller is an update of a reader that fetches on demand: it goes on doing that through steps 5 to 7, about two minutes, and switches to the table only once the table is full.

**What to expect in the first two minutes of that deploy:**

| When | What you see |
|---|---|
| Step 5, a minute or two | CloudFormation creates the table, the poller, its roles and the schedule. The schedule starts; until step 6 it runs placeholder code that stores nothing. |
| Step 7 | The line `first poll: {"trip_updates": "stored", "service_alerts": "stored", "version": "stored"}` |
| Step 8, a few seconds | `deployed in mode poller:` and the address, the same one as before |
| The next request | A cold start, slower than usual because the reader now loads `boto3`: 1.37 s when deployed. Then `200`, with the same body shape as before. |
| Every minute after | The `as_of` of `/v1/predictions` moves forward by 60. The poller's log gains one line a minute, ending `"trip_updates":"stored"`. Deployed, the runs come 20 s past the minute. |
| The first map request | The reader's log line says `"upstream":"fetched"`; for the next 15 s it says `"stored"` or `"cached"` |

**What to expect from the history in the first ten minutes.** The deploy command does not change. The first run of the new poller reads 33 items from the feed table once, to pick up what the last copy left.

| | Before a timetable release exists (today) | Once a release exists and its feed version is upstream's |
|---|---|---|
| The poller's log line, every minute | Gains `"history":"off: no timetable: the manifest cannot be fetched"`, at level INFO | Gains `"history":"recording"` with `"passed"`, `"written"` and `"open"` |
| The first recording poll | | `"passed":0,"written":0,"open":0`: it only notes what is listed. The run that downloads the bundle takes a few seconds longer. |
| The polls after it | | `"passed"` about 350 to 390 (stops that left the feed in that minute), `"written"` 4 to 17 (trips that ended), `"open"` climbing into the hundreds |
| `history.state` in the feed table | Not written | Written with every poll |
| The history table | Empty | About 60 to 90 items after ten minutes |
| `GET /v1/history?trips=<a running trip>` | `200 {"days": 28, "trips": {}}` | The same until that trip ends, then the trip with `"n": 1` and the stops that passed since recording began. A summary is kept an hour, so a trip asked about before it ended shows up an hour later. |
| `GET /v1/history/detail?trip=<that trip>` | `200` with `"days": []` | `"days": []` until the trip ends, then one day |
| The three live routes | Unchanged | Unchanged |

- With a release whose version is not upstream's, the log says `"history":"off: timetable 1734, upstream 1735"`, with the two numbers.
- A release that appears later is picked up within five minutes, without a deploy.
- A trip that was mid-route when recording began is recorded from that point only.

The stack holds thirteen resources:

| Resource | What it is |
|---|---|
| `Function`, `Url`, `UrlPermission`, `UrlInvokePermission`, `LogGroup` | The reader, its public URL and its log, as before |
| `Role` | The reader's role: read the feed table, write the two positions items, query the history table, write its own log |
| `Table` | The feed table, provisioned |
| `PollerFunction`, `PollerLogGroup` | The poller and its log |
| `PollerRole` | The poller's role: write the feed table and read back what the last copy left, write the history table and read one record back to merge, write its own log |
| `Schedule` | Runs the poller once a minute; disabled unless the mode is `poller` |
| `SchedulerRole` | Lets the schedule start the poller, and nothing else |
| `HistoryTable` | The delay history, provisioned, with a time-to-live on `expires`. The poller may write it and read one record back; the reader may only query it. It is kept if the stack is deleted. |

| Setting | Value |
|---|---|
| Runtime, both functions | `python3.14` on arm64, 512 MB, no VPC |
| Timeout | Reader 15 s; poller 50 s |
| Logs | `/aws/lambda/torrens-realtime` and `/aws/lambda/torrens-realtime-poller`, kept 14 days |
| Reader's log | One JSON line per request: status, timing, bytes sent, counts. Never the feed, the query or an address. |
| Poller's log | One JSON line per run: what happened to each feed, and timing. Never the feed. |
| Lambda's own START and REPORT lines | Off. `--system-log-level INFO` turns them on, to see billed time and cold starts. |

### The flood guard

`ReservedConcurrency` in the template, `--reserved-concurrency` in the script. It is the most copies of the function that may run at once. A function URL allows ten requests a second per copy, and Lambda answers `429` beyond that. The default is 1, which suits one person's phone: a second request that arrives while the first is still running gets `429`.

Lambda refuses a reservation that leaves the account fewer than 100 unreserved units, and a new account's quota can be lower than that. The script checks this before a first deploy and stops with instructions. Then either:

- run `./deploy.sh <aws-profile> --reserved-concurrency -1`: no reservation, and the account's own low quota is the limit; or
- ask AWS for a higher "Concurrent executions" quota in Service Quotas, then deploy with the default.

**As deployed, there is no guard.** The account's "Concurrent executions" quota is 10, so the check stopped the default deploy as designed, and the function was deployed with `--reserved-concurrency -1`. What that means:

- The quota of 10 is the only cap. Up to ten copies can run at once, which lets through 100 requests a second.
- The worst case of a flood is about ten times the guard-1 figure: about US$77 a day once the history has filled. See [What a sustained flood costs](#what-a-sustained-flood-costs).
- Two requests at the same moment do not get `429` for now. The app should still send one at a time and retry on `429`, because the guard of 1 is where this is going.

To set the guard:

1. Ask for a "Concurrent executions" quota of at least 101 in Service Quotas, for `ap-southeast-2`. A reservation of 1 must leave 100 unreserved.
2. As soon as it is granted, run `./deploy.sh <aws-profile>`, which sets the guard to 1.

Do both in one sitting. A raised quota without the guard raises the cap: at the usual quota of 1,000 the worst case would be a hundred times larger than it is today.

**The poller shares the quota.** The reader and the poller draw on the same ten copies. A flood that keeps all ten busy can keep the poller from starting, and then that minute's poll is skipped and the table grows stale until the flood ends. A guard on the reader, once the quota allows one, also protects the poller.

## Switch back to on demand

```bash
./deploy.sh <aws-profile> --account <12-digit account id> --mode on-demand --reserved-concurrency -1
```

The reader fetches from the publisher again, as it did before the poller, and the schedule is disabled. The table and the poller stay, unused and free. The address does not change. `--mode poller` switches back; the script fills the table again before it finishes.

## Switch everything off

```bash
./deploy.sh <aws-profile> --account <12-digit account id> --mode off --reserved-concurrency -1
```

- Every request is answered `503 {"error": "the service is switched off"}`.
- The schedule is disabled, so the poller stops. Nothing is fetched from the publisher and nothing is read or written in the table.
- The address does not change. `--mode poller` switches everything back on.
- Requests still reach the function, so a flood still costs requests: at most US$1.73 a day on today's account, with next to no compute or data out.

To stop requests reaching the function at all, set the flood guard to 0. Every request then gets `429` from Lambda and nothing runs:

```bash
aws --profile <aws-profile> --region ap-southeast-2 lambda put-function-concurrency --function-name torrens-realtime --reserved-concurrent-executions 0
```

On the deployed account, whose quota is below 100, Lambda may refuse a reservation of 0; this has not been tried.

**Do not delete the stack to switch off.** Deleting it deletes the function URL, and a new stack gets a new address, which the app would then have to be given. Delete it only to remove everything for good, logs and table included:

```bash
aws --profile <aws-profile> --region ap-southeast-2 cloudformation delete-stack --stack-name torrens-realtime
```

## Cost

US$0 a month at one to ten phones. Prices and sources are in the design document.

### Allowances used

A 31-day month, ten phones, each open 30 minutes a day and asking every 30 s. Everything marked "estimate" has not been measured on Lambda. The poller's time is from its own log; what Lambda bills is a little more.

| Allowance, always free | A month allows | Poller | Ten phones | Used |
|---|---|---|---|---|
| Lambda requests | 1,000,000 | 44,640 | 18,600 | 6% |
| Lambda compute, GB-seconds | 400,000 | 15,000 (0.6 to 0.7 s a run at 512 MB with the recorder, as logged) | 465 (estimate: 50 ms a request) | 4% |
| Scheduler invocations | 14,000,000 | 44,640 | | 0.3% |
| DynamoDB write units a second, both tables | 25 | 2.0 while recording; 2.9 with a map open too | | 12% |
| DynamoDB read units a second, both tables | 25 | | Under 0.1 | Under 1% |
| DynamoDB storage, both tables | 25 GB | 1.1 GB after a year of history | | 4% |
| Data out | 100 GB | | 11 MB | 0% |
| Logs | 5 GB | 7 MB | 3 MB | 0.2% |

The poller is now the larger part, and it costs the same whether one person uses the app or ten thousand.

### 1,000 and 10,000 people a day

**An estimate, not a measurement.** It assumes each person opens the app twice a day for five minutes, the app asks for predictions every 30 s, for alerts once a session and for the history summary of five trips once a session, and one session in five has the map open for two minutes, asking every 15 s. That is about 27 requests a person a day.

| | 1,000 people a day | 10,000 people a day |
|---|---|---|
| Requests a month | 816,000 | 8,160,000 |
| Lambda requests beyond the free million, at US$0.20 a million | US$0 | US$1.43 |
| Lambda compute, at 50 ms a request plus the poller | 35,000 GB-seconds: free | 219,000 GB-seconds: free |
| DynamoDB, 10 read and 10 write units | Free | Free |
| Data out: about 1 KB a live answer, 1.4 KB a history summary | 0.9 GB: free | 8.5 GB: free |
| Logs at 170 bytes a request | 0.1 GB: free | 1.3 GB: free |
| **A month** | **US$0** | **about US$1.45** |

- The table does not grow with people: writes are the poller's, and reads are capped by the ten copies the account allows.
- Ten requests a second at the busiest hour, at 50 ms each, keep less than one copy busy on average. The quota of ten copies allows about a hundred requests a second before Lambda answers `429`.
- Logs pass the free 5 GB at about 40,000 people a day, and then cost US$0.67 a GB.
- At this size the missing flood guard matters more than any figure above: see [What a sustained flood costs](#what-a-sustained-flood-costs).

### What the publisher sees

| Feed | In mode `poller` | In mode `on-demand` |
|---|---|---|
| `trip_updates` | One request a minute: 44,640 a month, 12 to 15 GB | At most one a minute for each running copy of the reader, and only while people ask |
| `service_alerts`, `version.txt` | One request each every five minutes | At most one every two and five minutes for each running copy |
| `vehicle_positions` | At most one every 15 s, and only while someone has a map open | At most one every 15 s for each running copy |

In mode `poller` the load on the publisher does not depend on how many people use the app.

### A map left open

The app's polling rate sets the cost, not the feed. In mode `poller` the reader fetches positions from the publisher at most four times a minute in all (42 KB each, inbound is free), however many phones ask and however often.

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
| Someone floods the URL | **About US$8 a day** at the default guard of 1, once the history has filled; see below | The flood guard: 0 switches the function off |
| A higher flood guard | The flood cost times the guard | Keep it at 1 until more people use the app |
| No flood guard (`-1`), **as deployed today** | **About US$77 a day**: ten times the figure above, because the account quota of 10 is the only cap | Raise the quota, then set the guard at once |
| More memory than 512 MB | Uses the free GB-seconds faster | Leave it |
| Logs | US$0.67 per GB beyond 5 GB a month; a line is about 170 bytes | 14-day retention; one line per request |
| Data out | US$0.114 per GB beyond 100 GB a month | The limits of 20 trips and 50 ids; compression for clients that ask |

### What a sustained flood costs

The guard of 1 lets through ten requests a second: 864,000 a day. The live routes are measured on the samples of 23 December 2026. The history routes are measured with 28 full days of delays drawn from the real polls, on the timetable's own trips.

| Largest answer each route can give | Plain | Compressed |
|---|---|---|
| History detail for the longest trip (178 stops) | **75 KB** | 21 KB |
| History summary for the 16 longest trips (178 stops each) | 70 KB | 20 KB |
| Predictions for the 20 longest trips (828 stops) | 51 KB | 7 KB |
| Vehicles on the 50 busiest routes plus 50 trips elsewhere (314 vehicles) | 51 KB | 8 KB |
| Alerts on 50 routes chosen to match all 51 alerts | 49 KB | 9 KB |

| Normal answers, for comparison | Plain | Compressed |
|---|---|---|
| History summary for five typical trips (36 stops each) | 4.4 KB | 1.4 KB |
| History summary for sixteen typical trips | 14 KB | 3.9 KB |
| History detail for a typical trip | 15 KB | 3.8 KB |
| Predictions for 5 trips | 2.3 KB | 0.4 KB |

| A day of flood, every request asking for the largest summary | Does not ask for gzip | Asks for gzip |
|---|---|---|
| Data out at US$0.114 per GB | 61 GB: US$6.91 | 17 GB: US$1.96 |
| Compute: one copy running all day, 43,200 GB-seconds | US$0.58 | US$0.58 |
| Requests at US$0.20 per million | US$0.17 | US$0.17 |
| **Total** | **US$7.66** | **US$2.71** |

- Compression does not protect against a flood. The sender chooses whether to ask for it, so the first column is the real worst case: about US$8 a day, US$230 in a month.
- **The history answers are the largest.** With the live routes alone the worst day was US$5.77.
- The summary takes 16 trips because of this: with 20 its worst case was 88 KB. Sixteen leaves room for longer trips in a future timetable.
- The detail is a little larger than the summary but cannot be flooded as fast. It reads the table on every request, and the table's ten read units a second run out first: about three of the longest trips a second, US$2.07 of data out a day. Refused reads answer `502` and cost nothing more; real requests for the detail would be refused with them. If the table kept up, the day would cost US$7.98.
- The history figures grow with the history. On the first day of recording a detail holds one day, and the summary's size does not change with the days: it is one entry a stop.
- Before the history was split into a summary and a detail, one answer could reach 3.6 MB and a day of flood US$352.
- These figures are before the free allowances. Each month those absorb the first 100 GB of data out (a day and two thirds of the worst flood), the first million requests (just over a day) and 400,000 GB-seconds (nine days).
- What compression does save is the app's own data: three to seven times less on every normal answer.
- To see a flood: the log has one line per request with the bytes sent, and AWS emails at 85% of each free allowance.

**As deployed, multiply by ten.** With no guard and an account quota of 10, a flood can keep ten copies busy: 100 requests a second, 8.64 million a day.

| A day of flood as deployed today | Does not ask for gzip | Asks for gzip |
|---|---|---|
| Data out | 606 GB: US$69.13 | 172 GB: US$19.61 |
| Compute: ten copies, 432,000 GB-seconds | US$5.76 | US$5.76 |
| Requests | US$1.73 | US$1.73 |
| **Total** | **US$76.62** | **US$27.10** |

- That is about US$77 a day and US$2,300 in a month, until the quota is raised and the guard is set to 1.
- The free allowances last hours, not days, at this rate: 100 GB of data out is gone in four hours.

On the Free plan AWS cannot charge. On the Paid plan nothing stops a charge but the guard, a budget alert and, for accounts from the new sign-up flow, a spend limit.

## Measured on AWS

All on 23 December 2026, in `ap-southeast-2`. Times were taken from a Mac in Adelaide and include the network.

### The delay history

Right after the deploy of commit `e7a2947`, which still served the day-by-day answer on `/v1/history`.

**The deploy**

- The stack updated in place, the address is unchanged, and the 16 checks of the repository's backend check script still pass.
- A timetable release existed (`feed-1734`, bundle schema 1, published by the repository's workflow an hour earlier), and the poller found it.

**The poller's log**

| Run | Time in the log | `passed` | `written` | `open` |
|---|---|---|---|---|
| The first, on a cold start, with the bundle download | 4,440 ms | 0 | 0 | 0 |
| The second | 635 ms | 409 | 9 | 295 |
| The third | 685 ms | 419 | 13 | 399 |

- The first line read `"history":"recording"`: the runtime has `sqlite3` and `lzma`, the poller can reach the release, and the bundle verified.
- That cold run took about 2.7 s longer than the 1,775 ms cold run measured before the recorder existed. The bundle's download, check and unpacking are in that difference.
- An ordinary run took about 0.1 s longer than before the recorder: 635 and 685 ms against 485 and 577 ms, two runs each.

**The table and the route**

- Five items read back from the history table had the day 20261223, the feed 1734, a route id, and an `expires` of 23 December 2027.
- `GET /v1/history` for those five trips answered `200` in 0.18 s with 718 bytes on the wire.
- Each of those trips had one to six recorded stops, because they ended minutes after recording began. Their delays ran from -82 s to +136 s.

### The poller, the table and the reader in mode `poller`

Right after the deploy of commit `59612dd` with `./deploy.sh <aws-profile> --account <id> --reserved-concurrency -1`.

**The deploy**

- The stack updated in place, and the function's address is the same as before.
- The script printed `first poll: {"trip_updates": "stored", "service_alerts": "stored", "version": "stored"}` and then `deployed in mode poller`.
- The schedule is `ENABLED`, and the table is provisioned at 10 read and 10 write units.

**Speed**

| Request | Time |
|---|---|
| The first request after the deploy: a cold start that loaded `boto3`, read the version from the table and answered `409` | 1.37 s |
| Vehicles for five routes, with a fetch of positions through the lease | 0.25 s |
| Predictions for five trips, from the table (twice) | 0.10 s |
| Alerts for 15 routes | 0.12 s |

**The poller's log**

| Run | Time in the log |
|---|---|
| The first, on a cold start | 1,775 ms |
| The next two | 485 ms and 577 ms |

- Runs came 20 s past the minute (04:09:20 and 04:10:20 UTC), not at the start of it.
- The run whose poll number divides by five stored the alerts and the version; the run before it skipped them. The poll number comes from the time the schedule passes, so that works too.
- The log also held one line from `botocore` on each cold start, "Found credentials in environment variables." The code now keeps that out; the change has not been deployed.

**Answers**

- The predictions feed was 71 s old when asked.
- All 16 checks of the repository's backend check script pass in mode `poller`: the three routes, plain-text and compressed alerts, and the four refusals.
- Positions were fetched through the lease. The lease is a write under the reader's restricted permission, so that permission works. Whether the positions item itself was written back was not checked; it falls under the same permission.

### The reader alone, fetching on demand

Right after the deploy of commit `838b80c`, before the poller existed.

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
- A stale copy served because the table or the publisher failed.
- A `502`.
- The positions lease with several reader copies asking at once.
- The modes `on-demand` and `off` since the poller was deployed, and so a `503` from `off`.
- Whether Lambda accepts a reservation of 0 on an account whose quota is below 100.
- Billed duration and memory used. The times above are what a phone and the poller's own log see, not what Lambda bills.
- The table under a longer run. Only the first few polls were watched; none was throttled.
- A log with exactly one line per run and per request. The deployment showed an extra line from `botocore`; the fix is in the code and not yet deployed.
- How the feeds look at other times of day. The field notes in the contract come from samples taken within two hours on one day.

The unit tests cover the first five with a fake network, clock and table.

**Of the delay history, not yet seen on AWS:**

- The two routes as they are now. The summary on `/v1/history` and `/v1/history/detail` are covered by unit tests only; the deployment served the earlier day-by-day answer.
- A new copy of the poller picking up the trips in progress from the state item and the feed table.
- A trip that reappears being merged into its record.
- Recording stopping and starting around a new static version.
- DynamoDB's time-to-live deletion. AWS deletes expired items within a few days of `expires`, not at that second.
- The state item's real size over a day. The 14 KB is built from one real poll.
- The size of a real summary or detail answer once 28 days are recorded. The sizes in the cost section use delays drawn from the real polls.

### The replay

Nine real polls, saved on 23 December 2026, were put through the recorder: three a minute apart in the morning and six in the afternoon. A separate script worked out the same delays another way: the `protobuf` library to decode, the system's time zone data for the service day, plain SQL on the bundle for feed 1734, and its own matching, written from the rules above and sharing no code with the backend.

| | Morning, 3 polls | Afternoon, 6 polls |
|---|---|---|
| Delays from the recorder | 704 | 1,889 |
| Delays from the separate script | 704 | 1,889 |
| The same trip, day, stop sequence, stop id and delay | 704 | 1,889 |
| Different, or found by only one of the two | 0 | 0 |
| Trips written | 17 | 43 |
| Median delay | +200 s | +86 s |
| 10th to 90th percentile | 0 to +686 s | -108 to +612 s |

- Every trip in every poll was in the timetable.
- Between 340 and 389 stops left the feed each minute, and 4 to 17 trips ended.
- No trip vanished and came back in these polls, so the merge was exercised only by the unit tests.
- Seven recorded delays, one in the morning and six in the afternoon, were withdrawn or replaced because their stop was listed again in a later poll.

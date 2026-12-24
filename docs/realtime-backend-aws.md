# Run the real-time backend as a poller, a table and a reader on Lambda

**Decision.** Design (b): a poller fetches the publisher's feeds once a minute and stores the latest copy in a DynamoDB table; a reader behind a Lambda function URL answers phones from that table. Expected cost: **US$0 a month at one to ten phones, and about US$1.30 a month at 10,000 people a day** (an estimate).

**What changed.** This document first recommended design (d), the on-demand function with no poller, and that was built and deployed on 23 December 2026. The user then chose design (b), with a public App Store release in mind: the publisher should see one steady poller however many people use the app. Design (b) is now built on top of (d), which stays selectable.

**Added since.** The poller also records how late each trip ran at each stop, in a second table kept for a year. Recording was deployed on 23 December 2026 and works. The reader serves it as a summary at `/v1/history` and day by day at `/v1/history/detail`; those two routes are built and not yet deployed. See [Delay history](#delay-history).

**Added on 24 December 2026.** The backend also builds and hosts the app's timetable bundle, which a GitHub workflow and GitHub Releases did before: the repository is going private. A third function, the builder, looks every five minutes for a new static feed, in every mode, and publishes the bundle to a private S3 bucket behind a CloudFront distribution. It is written and not yet deployed. See `backend/README.md`, "How a new timetable gets published".

**What is still open.** Design (b) was deployed on 23 December 2026 and works. The account's concurrency quota is 10, so Lambda refuses any flood guard until the quota is raised [41]; until then a flood could cost about US$77 a day.

**Status.** The research below was written before anything was built, and every source was read on 23 December 2026. Numbers in square brackets refer to [Sources](#sources). `[unverified]` marks what I could not confirm; the full list is at the end. The built design, its table layout, its measured numbers and how to deploy it are in [`backend/README.md`](../backend/README.md).

## Built design

```
phone -> function URL -> reader -> table
                         schedule -> poller -> publisher's feeds -> table
```

| Part | Job |
|---|---|
| Poller | "Fetch the publisher's feeds and store the latest copy, ready to serve." Runs once a minute. |
| Table | "Hold the latest copy of each feed." One DynamoDB table in provisioned mode, 10 read and 10 write units a second. |
| Reader | "Answer a phone from the table." The function and address that design (d) deployed. |

- **Trip updates** are polled every minute and stored in 32 shards by trip id, so a request for a few trips reads a few small items.
- **Alerts and the static feed version** are polled every fifth minute.
- **Vehicle positions** are not polled, because a schedule cannot fire every 15 s. The reader fetches them when someone has a map open; a lease in the table lets only one reader copy fetch at a time.
- **The reader never calls the publisher** for predictions, alerts or the version. It answers from the table whatever its age, and the app judges staleness from `as_of`.
- **One setting chooses the mode:** `poller`, `on-demand` (design (d), unchanged) or `off`.

| What the build measured, on the feeds of 23 December 2026 | |
|---|---|
| Write units for one poll of trip updates | 99, which is 1.7 a second of the free 25 |
| Read units for one request for 8 trips | 4.0 |
| Read units a second with ten busy reader copies | 4.2 of the free 25 |
| Requests to the publisher | One a minute, plus alerts and the version every five minutes, plus positions only while someone watches |
| Age of a prediction | The publisher's own 0 to 60 s, plus up to about 70 s in the table and the reader's memory. Deployed, one request saw a feed 71 s old. |

The HTTP contract is the one design (d) served: `/v1/predictions`, `/v1/vehicles` and `/v1/alerts`, described in `backend/README.md`. The sketch that stood here, with a `stop` parameter, was replaced before the first deployment.

## Delay history

**Decision.** The poller records, for every trip and every stop it sees pass, the last predicted arrival minus the timetabled arrival, and keeps it for 365 days. It is a last prediction, not a confirmed arrival: the feed never says a vehicle arrived.

`poll k, poll k+1 -> stops that left a trip's list -> delay against the timetable -> one item per trip per day`

| Part | Job |
|---|---|
| Recorder | "Decide which predictions were arrivals." A stop that left the list counts if its last prediction was at most 120 s after the poll that listed it. |
| Timetable | "Say when each trip is due at each stop." This project's own published bundle, which the builder puts in an S3 bucket behind CloudFront. The poller downloads it and checks it against its manifest. |
| History table | "Keep one item per trip per service day for a year." Key: trip id, then service day. |
| `/v1/history` | "Say how late up to 16 trips usually run at each stop." For each stop: days observed, mean, median, days 180 s or more late. |
| `/v1/history/detail` | "Give one trip's last 1 to 28 days, day by day." One query. |

| Measured | |
|---|---|
| Agreement with an independent script on nine real polls | 2,593 of 2,593 delays identical |
| A typical trip's item (36 stops) | 242 bytes; the longest (178 stops) 922 bytes |
| Write units | 1 a finished trip; 14 a poll for the state carried between polls |
| A year of storage | 1.11 GB as billed, of the free 25 GB |
| Both tables, provisioned | 20 read and 15 write units of the free 25 and 25 |
| Cost | US$0 |

**Tradeoffs.**

- Recording needs this project's timetable bundle to be upstream's current version. Each new static version costs history until the builder has published the next bundle and the poller has found it: about eleven minutes at most, plus the build itself, by the timings in `backend/README.md`, and up to about half an hour more when the builder's schedule has just tried a build. Not yet seen on AWS.
- Stops that passed before the poller first saw a trip are not recorded.
- The history was first served day by day for up to 20 trips, and one answer could reach 3.6 MB. It is now a summary of at most 16 trips (70 KB at most) and a one-trip detail (75 KB at most). These are still the largest answers the backend gives, so the worst day of a flood at a guard of 1 is about US$8, against US$6 for the live routes alone. The details and the other numbers are in `backend/README.md`.

## Design comparison

"After" means on the Paid plan once credits are gone. Costs are for one to ten phones. This is the comparison as first written; design (b) as built differs in two ways: it shards by trip, and it does not poll vehicle positions.

| | (a) Poller, S3, CloudFront | (b) Poller, DynamoDB, reader function | (c) One always-on instance | (d) On-demand function |
|---|---|---|---|---|
| Cost a month, Free plan | US$0 (US$0.29 of credits) | US$0 | US$0 (US$5 of credits) | US$0 |
| Cost a month, after | US$0.30 at 60 s; US$0.55 at 30 s | US$0 | US$5 Lightsail; US$8.43 EC2 `t4g.nano` | US$0 |
| Data age added to upstream's own 0 to 60 s | 0 to 60 s, plus CDN cache time | 0 to 60 s | A few seconds | None |
| How the app asks | Downloads one whole-network file (38 KB gzipped) and filters it. Per-trip files cost too much. | One request for the trips wanted; the reader fetches the matching items | One request for the trips wanted | One request for the trips wanted |
| Upstream is down | Last file stays; app checks `as_of` | Last items stay; app checks `as_of` | Last copy stays in memory | Error, or the last copy if the function is still warm |
| To operate | Function, schedule, bucket, distribution | Two functions, schedule, table | OS patches, process restarts, TLS certificate, an IP address | One function |
| What upstream sees | One poller: 44,640 requests a month | One poller: 44,640 requests a month | One poller | At most one request per refresh per warm function copy; none when nobody is looking |

- **Instance costs.** Lightsail's smallest plan with IPv4 is US$5 a month [25]. A `t4g.nano` is US$3.94, plus US$3.72 for its public IPv4 address, plus US$0.77 for 8 GB of disk [10][26]. A `t4g.small` trial gives 750 free hours a month until 31 December 2027 [24]; the address and disk still cost US$4.49.
- **CloudFront's flat-rate Free plan** never bills for overage, but an account that is "using AWS Free Tier" cannot have one [17].

## The free tier today

| | Account opened on or after 15 July 2025 | Account opened before |
|---|---|---|
| Credits | US$100 at sign-up, up to US$100 more for five US$20 activities [1][2] | None |
| 12-month allowances (EC2 750 hours, S3 5 GB, API Gateway 1M calls) | None; these services are paid from credits [1][5][23] | Yes, for 12 months from opening; the last ended in July 2026 [5] |
| Always-free allowances | Yes, on both plans, with no end date [3][6] | Yes |

- **Free plan.** AWS cannot charge you. It ends after six months or when credits run out, whichever is first [1]. The account then closes. AWS keeps the data for 90 days, and upgrading within that window keeps the account [2].
- **Paid plan.** Credits pay the bills first. After that AWS charges standard prices. The upgrade cannot be reversed [3].
- **Credit expiry.** AWS's pages disagree: 12 months after opening in the terms [4], six months in two FAQ answers [3].
- **Eligibility.** Anyone who has held an AWS account before gets neither the Free plan nor credits [3].
- **New sign-up flow (since September 2026).** It fixes the Region by country: Australia gets Sydney, `ap-southeast-2` [7]. On the Paid plan it offers a spend limit that pauses the project [8].

## Allowances that matter

Prices are for Sydney, in US dollars, from the AWS price list [10].

| Service | Allowance for a new account | Expires | Price beyond it | Source |
|---|---|---|---|---|
| Lambda | 1,000,000 requests and 400,000 GB-seconds a month | Never | US$0.20 per million requests; US$0.0000133334 per GB-second on Arm | [9][10] |
| Lambda function URL | No charge of its own; calls count as Lambda requests | Never | As Lambda | [12] |
| EventBridge Scheduler | 14,000,000 invocations a month; at most one a minute per schedule | Never | US$1.20 per million | [13][14] |
| DynamoDB | 25 GB, 25 write units and 25 read units a second, provisioned mode only | Never | On-demand: US$0.71 per million writes, US$0.1425 per million reads | [18][10] |
| CloudFront, pay as you go | 1 TB out and 10,000,000 requests a month | Never | US$0.0125 per 10,000 HTTPS requests; US$0.114 per GB | [16][10] |
| SQS | 1,000,000 requests a month | Never | US$0.40 per million | [20] |
| CloudWatch | 5 GB of logs, 10 metrics, 10 alarms a month | Never | US$0.67 per GB ingested; US$0.033 per GB-month stored | [21][10] |
| Data transfer out | 100 GB a month across services; inbound is free | Never | US$0.114 per GB | [22][10] |
| S3 | None; paid from credits | | US$0.0055 per 1,000 PUTs; US$0.00044 per 1,000 GETs; US$0.025 per GB-month | [15][10] |
| API Gateway | None; paid from credits | | US$1.29 per million HTTP API requests | [19][10] |
| EC2 | None; paid from credits | | `t4g.nano` US$0.0053 an hour; public IPv4 US$0.005 an hour | [23][10][26] |
| Lightsail | 90-day trial, Paid plan only | 90 days | US$5 a month with IPv4; US$3.50 IPv6-only | [25] |

## Workload sizing

### Measured on 23 December 2026, 12:14 pm Adelaide time

Three fetches of each feed, no more.

| Feed | Size | Gzipped | Refresh seen | Content |
|---|---|---|---|---|
| `trip_updates` | 257 KB | 86 KB | Every 60 s | 640 trips, 11,518 predictions, 5,860 stops, 161 routes |
| `vehicle_positions` | 42 KB | 15 KB | Every 15 s | 430 vehicles |
| `service_alerts` | 72 KB | 13 KB | Changed once in 6 minutes | 51 to 53 alerts |

- Every prediction carried an arrival time only. No delays, departures or cancellations appeared.
- Upstream does not compress its responses and sends no `ETag`.
- One fetch took 0.14 to 0.29 s from the machine this research ran on.
- Decoding `trip_updates` took 22 ms in Python 3.14 on an Apple M4 Max, with a hand-written standard-library decoder.
- On Lambda the same decode should take about 0.25 s at 512 MB and 0.5 s at 256 MB `[unverified]`. Lambda gives one vCPU at 1,769 MB and less in proportion [11]. I assumed a Lambda core is three times slower than the Mac's.

### A 31-day month against the allowances

The poller budget is 2 s at 256 MB per poll, which is 0.5 GB-seconds `[unverified]`. `service_alerts` is polled every 5 minutes in both columns.

| Item | 60 s polling | 30 s polling | Allowance | Share used |
|---|---|---|---|---|
| Function invocations | 53,568 | 98,208 | 1,000,000 | 5%; 10% |
| Compute | 26,784 GB-s | 49,104 GB-s | 400,000 GB-s | 7%; 12% |
| Scheduler invocations | 53,568 | 53,568 | 14,000,000 | 0.4% |
| Bytes in | 12 to 15 GB | 24 to 29 GB | Inbound is free | |
| DynamoDB writes (snapshot as 32 gzipped items, about 80 units per poll) | 1.3 a second | 2.7 a second | 25 a second | 5%; 11% |
| S3 writes (one snapshot object per poll) | 53,568 PUTs, US$0.29 | 98,208 PUTs, US$0.54 | None | |
| Storage | Under 1 MB | Under 1 MB | 25 GB (DynamoDB) | 0% |
| Requests from ten phones | 18,600 | 18,600 | 1,000,000 | 2% |
| Bytes out at 5 KB an answer (five trips) | 93 MB | 93 MB | 100 GB | 0.1% |
| Logs at 0.3 KB an invocation `[unverified]` | 16 MB | 30 MB | 5 GB | 1% |

- A phone is assumed open 30 minutes a day, refreshing every 30 s: 1,860 requests a month.
- Design (d) has no poller rows. Ten phones cost at most 18,600 fetches and about 4,650 GB-seconds a month, 1% of the allowance.
- Polling every 30 s gains little: upstream refreshes every 60 s.
- The 30 s column assumes a second invocation, not a sleep. One invocation that sleeps 30 s costs 357,120 GB-seconds, 89% of the allowance.

### Fan-out is what costs money

One poll touches 5,860 stops and 161 routes.

| Output per poll | Monthly cost at 60 s |
|---|---|
| One S3 object per stop | 262 million PUTs, US$1,439 |
| One S3 object per route | 7.2 million PUTs, US$39.53 |
| One DynamoDB item per stop | 98 writes a second, four times the free 25 |
| One DynamoDB item per trip | 11 writes a second; near the limit at 30 s |
| One whole-network snapshot | US$0.29 on S3; free on DynamoDB |

### Vehicle positions every 15 seconds

A plain schedule cannot do it: EventBridge Scheduler fires at most once a minute [14].

| Way | Cost | Verdict |
|---|---|---|
| One invocation a minute that loops and sleeps, 128 MB | 334,800 GB-seconds, 84% of the allowance | Fits alone; leaves little for anything else |
| Four SQS messages a minute with delays | About 45,000 GB-seconds; Lambda's own queue polling may use most of SQS's 1,000,000 requests `[unverified]` | Fits, with more parts |
| Design (c) | US$5 a month | Works natively |
| Design (d) | None when nobody looks | Works: fetch on request, cache for 15 s |

## Python specifics

- **Runtime.** Lambda supports `python3.11` to `python3.15`, on x86_64 and arm64. `python3.11` is deprecated on 30 June 2027 [28]. Use `python3.14` on arm64.
- **Decoder.** Use the hand-written one: about 70 lines and no dependencies, like the pipeline. Keep `gtfs-realtime-bindings` as a test-only dependency and compare the two in a unit test.

| Decoder | Decode 257 KB | Import | Package |
|---|---|---|---|
| Hand-written, standard library | 22 ms | None | A few KB of source |
| `protobuf` 7.37.1 (compiled) with `gtfs-realtime-bindings` 3.0.0 | 5 ms | 13 ms warm; 341 ms on first run | 360 KB wheel per architecture; 3.0 MB unpacked [29] |
| `protobuf` 7.37.1, pure-Python mode | 68 ms | 19 ms | 181 KB wheel [29] |

- **Packaging.** A zip. It needs no layer and no container. The zip limit is 50 MB, 250 MB unpacked [30].
- **Cold start.** Lambda bills start-up time [39], and SnapStart for Python costs extra [40]. Leave SnapStart off.
- **Infrastructure as code.** Use AWS SAM: one YAML file, `sam build`, `sam deploy --guided`. It has `FunctionUrlConfig` for the URL and `ScheduleV2` for a later poller [31]. Version 1.175.0 came out on 10 December 2026.

| Tool | Why not |
|---|---|
| CDK | Needs Node.js 22 and a bootstrap stack: a bucket, a container registry and five roles |
| Terraform | Needs a state file kept somewhere; Business Source License |
| Plain CloudFormation | Works, but does not install dependencies or build the zip |

- **Local testing.** Keep the handler thin. Test `decode(bytes)` and `answer(feed, stop, trips)` with `unittest` on saved feed samples, as the pipeline tests do. `sam local invoke` is optional and needs Docker.

## Ways this stops being free

| Cause | Cost | How to avoid it |
|---|---|---|
| The Free plan ends at six months | The account closes | Upgrade to the Paid plan before then [2] |
| A function attached to a VPC needs a NAT gateway | US$0.059 an hour (US$44 a month) plus US$0.059 per GB [10][27] | Never attach the function to a VPC |
| A public IPv4 address on an instance | US$3.72 a month [26] | Lambda has none |
| Logs kept forever by default | US$0.67 per GB beyond 5 GB [21] | Set retention to 14 days; never log the feed |
| DynamoDB in on-demand mode | US$2.54 a month for the poller's writes | Provisioned mode, 25 units or fewer [18] |
| Per-stop or per-route files | US$39 to US$1,439 a month | One snapshot, or shards by trip |
| API Gateway | US$1.29 per million; no always-free allowance [19] | Function URL |
| Someone floods the public URL | About US$8 a day at the built default of ten requests a second, mostly data out at US$0.114 per GB: the largest answers are 70 to 75 KB. About US$77 a day as deployed, with no guard. | Reserved concurrency caps a function URL at ten requests a second per unit; zero switches it off [12] |
| Provisioned concurrency or SnapStart | Billed, and provisioned concurrency loses the free tier [9][40] | Leave both off |
| Small extras | Route 53 zone US$0.50, Secrets Manager secret US$0.40, KMS key US$1 a month | Use none; the feed needs no key |
| Credit-earning activities | Most spend credits [2] | Do only the ones the design needs |

Guards, strongest first:

1. **Free plan.** It cannot be charged [2].
2. **Spend limit.** New sign-up flow, Paid plan only. The minimum is US$20 a month, and AWS pauses the project at the limit [8].
3. **Zero-spend budget.** A template that emails you once spending passes the free tier. It only notifies, and its data is 8 to 12 hours behind [32]. Budget actions cannot stop a Lambda function.
4. **Free tier alerts.** On by default; an email at 85% of each allowance [6].

## Feed terms

- **Licence.** Creative Commons Attribution. The publisher's developer page covers GTFS and GTFS Realtime in one statement and links to version 4.0 [33]. The Data.SA record for the real-time feeds also says 4.0 [36]. The publisher's copyright page says 3.0 Australia [37].
- **Attribution requested.** "Adelaide Metro – Department for Infrastructure and Transport, South Australia" [33]. `README.md` already carries it. The licence also needs a link to the licence, a note that the data was changed, and no implied endorsement [35]. Logos and emblems are excluded.
- **Rate limits.** None published for GTFS Realtime. A 2018 document limits the older SIRI service to four requests a second per IP address [38].
- **Caching and redistribution.** The publisher says nothing. The licence allows redistribution with credit [35].
- **Access.** No key and no registration. The API description calls the feed a "BETA release" and gives no uptime promise [34].

## Decisions to make

1. Start with design (d), or build the poller (b) now? I recommended (d). **Decided:** (d) was built first, then (b).
2. Have you held an AWS account before? If so you get no Free plan and no credits; the design still costs US$0.
3. Use the new sign-up flow? I recommend it: it gives Sydney and the spend limit.
4. Hand-written decoder, or the `protobuf` package? I recommend hand-written.
5. Should the first release include `service_alerts` and `vehicle_positions`? I recommend alerts now and positions later.
6. Tell the publisher about the backend? Its terms are silent on re-serving, so a short note is a courtesy.
7. After a new static release the app's bundle is behind until the builder has published the new one, and the backend answers `409` until the app has it. The app fetches it by itself on a `409`. Is that gap acceptable? Under the hourly GitHub workflow it was up to an hour or two. The builder runs every five minutes, so it is now about six minutes at most, plus the build itself, and up to about half an hour more when the schedule has just tried a build (not yet seen on AWS).

## Not verified

- Billed run times and log sizes on Lambda. The deployed function answered a cold first request in 0.57 s and a predictions request that had to fetch the feed in 0.41 s, measured from Adelaide with the network included. Billed durations were not read.
- Feed sizes come from one midday in a holiday week. An earlier sample was 320 KB.
- That usage inside an always-free allowance leaves credits untouched: my reading of [1] and [3].
- That new accounts lack the 12-month allowances: a 2025 AWS blog says so [5], but some pricing pages still show the old wording.
- That the Lambda allowance covers Arm and function URL calls: the price list shows one allowance and no exclusion.
- Whether a spend limit can be overshot before the pause takes effect.
- How often `service_alerts` refreshes. The documentation says every 5 minutes [34]. My first sample was 13.5 minutes old.
- The `service_alerts` header timestamp. In all three samples it read 10.5 hours ahead, as if Adelaide local time were labelled UTC.
- The publisher's view on re-serving its data.
- Whether AWS's documented `pip` command installs the compiled `protobuf` wheel; its platform tag suggests not.

## Sources

All read on 23 December 2026.

1. https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/free-tier.html
2. https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/free-tier-plans.html
3. https://aws.amazon.com/free/free-tier-faqs/
4. https://aws.amazon.com/free/terms/
5. https://aws.amazon.com/blogs/aws/aws-free-tier-update-new-customers-can-get-started-and-explore-aws-with-up-to-200-in-credits/
6. https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/tracking-free-tier-usage.html
7. https://docs.aws.amazon.com/accounts/latest/reference/project-regions.html
8. https://docs.aws.amazon.com/accounts/latest/reference/create-spend-limit.html
9. https://aws.amazon.com/lambda/pricing/
10. AWS price list, published 7 to 22 December 2026: `https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/<service>/current/ap-southeast-2/index.json` for `AWSLambda`, `AWSEvents`, `AmazonS3`, `AmazonDynamoDB`, `AmazonApiGateway`, `AWSQueueService`, `AmazonCloudWatch`, `AWSDataTransfer`, `AmazonEC2`, `AmazonVPC` and `AmazonLightsail`; and https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonCloudFront/current/index.json
11. https://docs.aws.amazon.com/lambda/latest/dg/configuration-memory.html
12. https://docs.aws.amazon.com/lambda/latest/dg/urls-configuration.html and https://docs.aws.amazon.com/lambda/latest/dg/furls-http-invoke-decision.html
13. https://aws.amazon.com/eventbridge/pricing/
14. https://docs.aws.amazon.com/scheduler/latest/UserGuide/schedule-types.html
15. https://aws.amazon.com/s3/pricing/
16. https://aws.amazon.com/cloudfront/pricing/pay-as-you-go/
17. https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/flat-rate-pricing-plan.html
18. https://aws.amazon.com/dynamodb/pricing/provisioned/
19. https://aws.amazon.com/api-gateway/pricing/
20. https://aws.amazon.com/sqs/pricing/
21. https://aws.amazon.com/cloudwatch/pricing/
22. https://aws.amazon.com/ec2/pricing/on-demand/
23. https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-free-tier-usage.html
24. https://aws.amazon.com/ec2/faqs/
25. https://aws.amazon.com/lightsail/pricing/ and https://aws.amazon.com/free/
26. https://aws.amazon.com/vpc/pricing/
27. https://docs.aws.amazon.com/lambda/latest/dg/configuration-vpc.html
28. https://docs.aws.amazon.com/lambda/latest/dg/lambda-runtimes.html
29. https://pypi.org/pypi/protobuf/json and https://pypi.org/pypi/gtfs-realtime-bindings/json
30. https://docs.aws.amazon.com/lambda/latest/dg/gettingstarted-limits.html
31. https://docs.aws.amazon.com/serverless-application-model/latest/developerguide/sam-property-function-functionurlconfig.html, https://docs.aws.amazon.com/serverless-application-model/latest/developerguide/sam-property-function-schedulev2.html and https://github.com/aws/aws-sam-cli/releases
32. https://docs.aws.amazon.com/cost-management/latest/userguide/budget-templates.html and https://docs.aws.amazon.com/cost-management/latest/userguide/budgets-managing-costs.html
33. https://www.adelaidemetro.com.au/developer-info
34. https://gtfs.adelaidemetro.com.au/gtfsr-feed-v1-swagger-apigateway.yaml
35. https://creativecommons.org/licenses/by/4.0/
36. https://data.sa.gov.au/data/dataset/adelaide-metro-real-time-passenger-information
37. https://www.adelaidemetro.com.au/copyright-and-privacy
38. https://data.sa.gov.au/data/dataset/e794a379-fbf5-457f-b195-7a0be974cc69/resource/0baea3d4-ed8f-47c6-97b7-ba4edb2ba503/download/adelaide-metro-realtime-developer-information.pdf
39. https://docs.aws.amazon.com/lambda/latest/dg/lambda-runtime-environment.html
40. https://docs.aws.amazon.com/lambda/latest/dg/snapstart.html
41. https://docs.aws.amazon.com/lambda/latest/dg/configuration-concurrency.html

# Lab 13 Notes

## Support path

Floci **1.7.0**. Step 4's probe reported logs, `list-metrics`, `describe-alarms` and Lambda as SUPPORTED, and metric filters, Insights, dashboards and X-Ray as UNSUPPORTED. A probe tries one call per service, so I then tried **every call the lab makes** (`outputs/lab-13-probe-detail.txt`, using throwaway names that were removed afterwards):

| Area | Works on this build | Does not |
|---|---|---|
| CloudWatch Logs | groups, streams, `put-log-events`, `filter-log-events`, `put-retention-policy`, `tag-resource` | `put-metric-filter`, `describe-metric-filters`, **`test-metric-filter`** (`UnsupportedOperation`) |
| Logs Insights | `start-query` / `get-query-results` answer, `Complete` | only the `fields` projection is applied: **`filter`, `parse`, `stats`, `sort` are ignored** (9 of 9 events returned, including the non-matching ones) |
| CloudWatch metrics | `put-metric-data`, `list-metrics`, `get-metric-statistics` (exact statistics) | nothing missing for custom metrics; no AWS-published namespaces |
| Alarms | `put-metric-alarm`, `describe-alarms`, `set-alarm-state` | **`describe-alarm-history`**, **`put-composite-alarm`**; and `put-metric-alarm` **silently drops `TreatMissingData`, `DatapointsToAlarm` and `Unit`** (accepted, not stored) |
| Dashboards | — | `put-dashboard`, `get-dashboard`, `list-dashboards` |
| X-Ray | — | every call (`UnknownOperationException`) |
| Lambda tracing | `TracingConfig` stored per version | no daemon: `_X_AMZN_TRACE_ID` absent, so `trace_id` falls back to the request id |

This is close to the course's Known Issues list for Lab 13, and I followed its substitutes, each labelled where it runs:

| Missing feature | Substitute | What it does **not** prove |
|---|---|---|
| metric filters | `templates/lab-13-metric-filters.json` (the exact `put-metric-filter` requests) plus `scripts/utilities/usms-metric-filter-shim.sh`: reads each group's new events, matches them with the same pattern, and publishes per one-minute bucket, with `defaultValue` for empty minutes | that a filter fires **at ingestion**; the shim fires when it is run |
| `test-metric-filter` | `scripts/utilities/usms-filter-pattern.py`, an offline evaluator of the text dialect (terms, `?`, `-`, quotes) and, from Exercise 1, the space-delimited `[a, b=lit, c]` dialect | that it matches CloudWatch's matcher in every corner; it is an approximation, documented as one |
| alarm history | timestamped `describe-alarms` snapshots in `outputs/lab-13-alarm-snapshots.jsonl`, rendered as `outputs/lab-13-alarm-history.json` | provider history; these are local snapshots |
| composite alarm | `templates/lab-13-composite-alarm.json` plus `scripts/utilities/usms-composite-eval.sh`, which evaluates the rule over the **live** child states with the rule language's own operators | CloudWatch evaluation and actions |
| dashboard | `templates/lab-13-dashboard.json`, now generated (Exercise 2), plus `scripts/utilities/usms-dashboard-summary.sh` for layout checks and a terminal render with live values | rendered CloudWatch widgets or per-widget validation |
| X-Ray | the documents, sent once to record the error, and the lab's own ten-check structural validation | indexing, merging by trace id, the service graph, sampling |
| Insights aggregation | path B: `filter-log-events` plus local aggregation | a server-side query engine |

## What is genuine, not substituted

- **Retention on every USMS log group:** 4 more than the lab listed. Two are CodeBuild's (from Lab 11) and two are ECS's (`/ecs/usms-enrolment`, `/ecs/usms-legacy`). `/aws/ecr/registry` is Floci's own registry log, not ours, and is left alone.
- **Structured events with millisecond timestamps.**
- **Custom metrics with exact statistics.** `SampleCount 2, Sum 2.33, Average 1.165, Maximum 1.91` matches the lab to the digit, and asking without the dimension returns 0 points.
- **The instrumented notifier publishing from inside Lambda.** `boto3` in the container reached CloudWatch, giving `Faculty=evidence`, with no `USMS_METRIC_ERROR`.
- **The alias moved 1 → 3 → 1 → 3 → 4**, with tracing `Active` on version 4 only.
- **Two metric alarms and a forced `ALARM` → `OK` transition**, read back with `describe-alarms`.
- **Configuration and time-series data surviving a restart**, both checked.

## Floci findings worth knowing

1. **`put-metric-alarm` silently drops `TreatMissingData`, `DatapointsToAlarm` and `Unit`** (`outputs/lab-13-step19-dropped.txt`). The absence alarm's defining setting, `breaching`, exists **only in the request I sent**, so on this build `usms-notify-silence` is a plain threshold alarm. This is the lab's own lesson ("a call that succeeds is not evidence"), and it is why `templates/lab-13-alarms.json` records the intended configuration. `verify-lab-13.sh`'s two missing-data checks fail for this reason.
2. **Alarms are never evaluated.** The observed `TranscriptLagSeconds` maximum is 3.10 against a threshold of 2, yet the alarm reads `OK`.
3. **A timestamp in seconds is accepted.** `rejectedLogEventsInfo` is `null`, and the event is stored in **January 1970**. Real AWS rejects it as too old. A wrong-unit bug would be silent here and visible there.
4. **`storedBytes` is always 0**, and Insights reports `bytesScanned 0`.
5. **The machine was rebooted during the lab.** Floci came back with every Lab 13 object intact, but `usms-web-01` was stopped (as after every restart) and was started again.

## Lab defects found and fixed

- **Step 7's `put-log-events` shorthand does not parse** in the AWS CLI: `--log-events timestamp=…,message=USMS_EVENT {"event":…}` gives `Error parsing parameter '--log-events': Expected: ',', received: '"'`. A message containing JSON needs the JSON form, so I used `--log-events file://…`.
- **`usms-emit-telemetry.sh` had the same bug.** Its first three runs published metrics and wrote ids but **no log line**, which broke the trace-id join. It now builds the event list as JSON with `python3`.
- **`verify-lab-13.sh`, three defects:**
  - **`metric_dims` operator precedence.** `Metrics[].join(…) || 'NONE'` applies `||` to the whole projection, so a dimensionless metric printed `""` and never `NONE`. It is now done per element in Python.
  - **`ROLE_LAMBDA`/`ROLE_EC2` are ARNs** from `lab-01.env`, and `--role-name` needs names.
  - **`.gitkeep`:** the same check defect as Labs 08–12.

  After the fixes it reads **`PASS=38 FAIL=11`**, and all 11 failures are APIs this build lacks:
  - 3 metric-filter checks;
  - 2 composite checks;
  - 4 dashboard checks;
  - 2 `TreatMissingData` checks.
- **Notifier versions.** Lab 10's "Your turn" had already published version 2, so the instrumented code is **version 3** and the traced one **version 4**, not 2 and 3. `configs/lab-13.env` derives both from the version descriptions, so it does not depend on shell variables from a closed terminal.
- **`USMS_INSIGHTS_SUPPORTED=no`** is the lab's own probe (`describe-queries`). In fact `start-query` answers but only projects fields, as recorded above.

## Your turns

**Step 7.** A fifth line, `healthcheck: /healthz.html 200 in 3ms`, contains neither marker. `rejectedLogEventsInfo` was `null`, and none of the filters counts it.

**Step 8.**
- **`USMS_NOTIFY`** matches exactly message 1 of the four real shapes, and `usms_notify` matches nothing (case-sensitive).
- **`ERROR`** matches only the failure line among the four Step 7 messages.
- **Against the false-positive line** `USMS_EVENT {…"reason":"no ERROR here"}`, it **also matches**: a term matches wherever it appears.

Tightening to `ERROR "transcript.failed"` brings that back to one match. Filter patterns cannot anchor to the start of a line, so that pattern only also requires the event name. In production I would accept the tighter pattern, and better still make the level a field (`"level":"ERROR"`) and match it in the JSON dialect, so free text can never trigger it.

**Step 10.** `NotifyCount` over 15 minutes ending **before** the upload gave `[0, 0, 0, 0]`; including the upload, `[0, 0, 0, 2]`; three hours earlier, **`[]`**. **A list of zeroes means a filter was watching and saw nothing** (`defaultValue 0`). **An empty list means nothing was watching at all**, and an absence alarm with `breaching` treats only the second as silence. My build produced both: zeroes from the shim's first look-back, empty before it.

**Step 13.**
- **What happened:** `live` was pointed at 1, invoked, and pointed back at 3. Both invocations returned `trace_id`, because Floci runs `$LATEST` for every qualifier (Lab 10's finding).
- **The proof instead:** `list-versions-by-function` shows version 1 is Lab 10's code (`5wlbCM2r…`) and version 3 the instrumented code (`qtIEmJ00…`). On AWS, `live → 1` would run the old handler at once.
- **How long a real rollback takes:** one `update-alias` call, effective within seconds. A Lambda@Edge rollback (Lab 10 Step 11) is also one call, but it then waits for CloudFront to replicate the old version to every edge location, which takes minutes.

## Review questions

**1. "We have logs, so we do not need metrics."**

**Cost per question.** A metric is a pre-aggregated number: asking "how many transcripts per minute this week" reads a few hundred stored data points, instantly and almost for free. Answering it from logs means scanning every event of the week, every time it is asked. Logs Insights bills per GB scanned, and on this build it had to be done client-side, pulling every event over the network.

**Alarming.** CloudWatch alarms evaluate **metrics**. A log line cannot page anyone until something turns it into a number. That is what a metric filter is, and it is a metric.

**They are right** for questions that are rare, unplanned or about individual events. "What happened to stu-01044's transcript on Tuesday?" is a log question; a metric cannot answer it, and keeping a metric per possible question would cost more than an occasional query.

**2. Metric filter versus direct `put-metric-data`.**

| | Metric filter (Step 9) | Direct publish (Step 11) |
|---|---|---|
| Retroactive | no: from creation on (my `ERROR` line from four days earlier was never counted) | no: only what code publishes from now on |
| Cost | the log ingestion you already pay, plus one metric | an API call per publish, plus the metric |
| Adding a measurement | change a filter: no deploy, no code | change code and deploy |
| Code you do not own | works: it only reads the log (a vendor binary, a managed service's logs) | impossible without its source |

- **"How many transcript downloads happened"** → a **filter**. Every download already writes a log line, and a count is exactly what filters do, with no code change.
- **"How long the render took"** → **published directly** (or through the embedded metric format). The value is known precisely inside the code, its unit matters, and extracting it from free text is fragile, as Exercise 1 showed.

The answers differ because one measurement is the **existence** of an event, which the log already records, and the other is a **value** the code computes.

**3. `notBreaching` on lag, `breaching` on silence.**

- **`breaching` on the lag alarm** would fire every night at 3 am, when no transcripts are processed and so no latency is published. An empty minute is not a slow one.
- **`notBreaching` on the silence alarm** makes it blind to exactly what it exists for. When the pipeline stops, `NotifyCount` stops being published, and "no data" would be treated as fine.

**An incident only the second catches:** the S3 bucket notification is removed by a replace-only `put-bucket-notification-configuration` (Lab 10 warned about this). Uploads succeed, nothing invokes the notifier, nothing logs, and no latency is published. The lag alarm sees no data, which counts as `notBreaching`, so it stays `OK`. Only the silence alarm, with missing data as **breaching**, turns red after 15 minutes.

**The dashboard during it would look healthy.** The latency graph would be **empty** (not high), the `NotifyCount` single value would read 0 or nothing, and nothing would be red, because an empty graph looks like a quiet night. That is the registrar's "six hours unnoticed" complaint.

On this build, note that the `breaching` setting was dropped (finding 1). So the protection exists only in the document, which is precisely the kind of gap that causes that outage.

**4. Metric dimension versus X-Ray annotation.**

- **A dimension** is **part of a metric's identity**. Each distinct value set is a separate billed time series. It is indexed for **aggregation over time** (sums, percentiles, alarms), and cost grows linearly with the number of distinct values. You can ask "what was the p99 for science last week" cheaply.
- **An annotation** is an **indexed field on one trace**. It costs nothing per distinct value and is made for **finding individual requests** (`annotation.student = "stu-00417"`). It is not for aggregation over long periods, because traces are sampled and expire after 30 days.

Placing the four values:
- **Faculty → dimension.** About eight values, and a per-faculty rate is a question you graph and alarm on. It is also an annotation, so slow traces can be found per faculty.
- **Student id → annotation**, never a dimension. Thirty thousand values would be thirty thousand metrics. Finding one student's trace is exactly the annotation use case.
- **Origin HTTP status → the trace's `http.response.status`**, which X-Ray uses to classify faults. For alarming, a count of 5xx is a metric with **status class** (`5xx`) as a dimension: a handful of values, never the full code.
- **Renderer name → annotation**, or metadata if no one searches by it. As a dimension it would be justified only if renderers are few **and** you would alarm per renderer.

**5. Why version 4 for a configuration-only change.**

A published version freezes **code and configuration together**: memory, environment, role, and `TracingConfig` too (Lab 10 Step 11; Lab 10 Exercise 2 showed a version keeping its old role). `update-function-configuration --tracing-config Mode=Active` changes only **`$LATEST`**. Version 3, which `live` pointed at, still had `PassThrough`, and `list-versions-by-function` shows exactly that: versions 1–3 `PassThrough`, version 4 `Active`.

Leaving the alias on version 3 would mean `$LATEST` is traced but **the thing S3 invokes is not**. The console would say "Active" and no transcript upload would ever produce a trace, with nothing visibly wrong. The alias is the deployment, so the configuration has to ship as a version like code does.

**6. What forcing an alarm proves.**

**`set-alarm-state ALARM` proves** that:
- the alarm exists and is addressable by name;
- it can change state;
- the state and reason read back;
- (on AWS) its actions and history fire.

**It does not prove** that the metric, dimensions, unit, statistic and threshold are right, or that it would ever reach `ALARM` on its own. CloudWatch re-evaluates on the next period and puts it back.

**On real AWS** the same test proves the **downstream**:
- the SNS topic delivers;
- the on-call phone rings;
- the runbook link works;
- the composite aggregates;
- the alarm history records it.

Here none of that runs: there are no actions, no history, no composite, and alarms are not evaluated. Floci even accepted and then dropped `TreatMissingData`, so a successful `put-metric-alarm` did not mean the alarm was configured as written.

**Why test after-the-fact paths even when confident in the threshold:** an alarm is only as good as its last hop. Many real outages ran for hours with a correctly firing alarm whose topic had no subscribers or whose action was disabled. The rule from the course applies twice:
- a command appearing to succeed (`put-metric-alarm` returned 0) is not evidence of the configuration;
- an alarm appearing configured is not evidence that anyone will be told.

# AWS Practical Laboratory Report

**Student Name:** Kinley Palden

**Student ID:** 02230287

**Course:** DSO303

**Lab Number / Title:** Lab 13: Centralized Logging and Monitoring with CloudWatch and X-Ray

**Date:** 2026-12-01

---

## 1. Aim / Objective

To give the USMS transcript pipeline the three telemetry signals, logs, metrics and traces, and to make each one answer a question an operator actually has. The work covers:

- inventorying the logs and alarms earlier labs created by accident, setting deliberate retention on every USMS log group, and adding a central log group;
- writing structured log events, testing and deploying metric filters, and publishing custom metrics with dimensions;
- granting telemetry permissions, instrumenting and tracing `usms-transcript-notifier`, and building X-Ray segments, subsegments, annotations and a sampling rule by hand;
- creating a threshold alarm, an absence alarm and a composite alarm, proving one fires, and building the `usms-overview` dashboard;
- proving everything survives a restart, recording what was observed against what was only recorded, and saving `configs/lab-13.env`.

---

## 2. Introduction

**Amazon CloudWatch** is AWS's monitoring service, and it holds two of the three signals:
- **CloudWatch Logs:** log groups of timestamped events, with retention, metric filters that turn matching lines into numbers, and Logs Insights for ad-hoc queries;
- **CloudWatch Metrics:** numeric time series identified by namespace, name and dimensions, with **alarms** (`OK`, `ALARM`, `INSUFFICIENT_DATA`, and a missing-data policy), composite alarms and dashboards.

**AWS X-Ray** holds the third. It records **traces** of individual requests as segments and subsegments, with indexed annotations, a derived service graph, and sampling rules that bound its cost.

Each signal is cheap for some questions and useless for others:
- a metric says *eleven transcripts were slow*;
- a trace says *this one was slow, in render-pdf*;
- a log says *exactly what happened to stu-01044*.

Observability is what turns an outage from "the dashboard was green for six hours" into a page within fifteen minutes. On AWS it is also one of the largest avoidable costs.

This lab ran on **Floci 1.7.0**, which supports logs, custom metrics and metric alarms, and almost nothing else:
- metric filters, composite alarms, alarm history, dashboards and all of X-Ray are unsupported;
- Logs Insights only projects fields;
- `put-metric-alarm` silently drops the missing-data policy.

I followed the course's Known Issues substitutes, each labelled where it runs.

---

## 3. Use Case

Every production service needs these three layers:
- an online shop alarms on checkout latency and on orders going **silent**;
- a payments API traces each transaction across services to find the slow hop;
- a regulated organisation keeps an access log for years to answer "who read this record".

Teams also learn early that retention and metric cardinality are what the monitoring bill is made of.

For USMS, transcripts flow from an S3 upload through `usms-transcript-notifier` to a student. This lab:
- counts notifications and errors;
- measures latency per faculty;
- alarms when delivery is slow **or stops altogether**;
- folds both alarms into one page;
- defines a trace that would show which hop failed.

It also leaves a draft of the alarm actions for the future alerting lab, which will give these alarms somewhere to notify.

---

## 4. System Architecture / Design

```mermaid
flowchart TB
    subgraph SRC["sources"]
        S3U["S3 upload transcripts/*.json"] --> NOT["usms-transcript-notifier\nlive -> v4 (instrumented + TracingConfig Active)\nUSMSLambdaBasic + USMSObservabilityWrite"]
        EMIT["usms-emit-telemetry.sh\none log line + metrics + a trace id"]
    end
    subgraph LOGS["LOG LAYER"]
        LN["/aws/lambda/usms-transcript-notifier  14 d"]
        LC["/usms/central/application  30 d\nUSMS_EVENT {...} [seconds]"]
        LO["/usms/ecs/enrolment, /ecs/*  30 d · /aws/codebuild/*  14 d"]
    end
    subgraph MET["METRIC LAYER  USMS/Application"]
        FIL["metric filters (documents)\nusms-notify-count · usms-central-errors · usms-transcript-seconds\napplied by usms-metric-filter-shim.sh"]
        M["NotifyCount · CentralErrorCount · TranscriptSecondsFromLogs\nTranscriptsProcessed {Faculty,Stage} + total · TranscriptLagSeconds {Stage} · EdgeDenyCount"]
    end
    subgraph AL["ALARMS"]
        A1["usms-transcript-lag-high\nMax > 2, notBreaching (sent; dropped by Floci)"]
        A2["usms-notify-silence\nSum < 1 over 15 min, breaching (sent; dropped by Floci)"]
        C["usms-transcript-pipeline-down\nALARM(a) OR ALARM(b)\ndocument + usms-composite-eval.sh"]
    end
    D["usms-overview (6 widgets, generated)\nusms-dashboard-summary.sh"]
    X["X-Ray documents: 2 segments, 3 subsegments, annotations,\nsampling rule - validated structurally (X-Ray absent)"]
    NOT -- "print() USMS_NOTIFY" --> LN
    NOT -- "put_metric_data (boto3, real)" --> M
    EMIT --> LC
    EMIT --> M
    LN --> FIL
    LC --> FIL
    FIL --> M
    M --> A1
    M --> A2
    A1 --> C
    A2 --> C
    M --> D
    C --> D
    NOT -. "trace id" .- X
```

*Image Source: Mermaid diagram authored for this report from the lab's Section 5 architecture, showing which parts run on CloudWatch and which run as the documented substitutes.*

---

## 5. Implementation Procedure

All commands were run with AWS CLI v2 against Floci from `aws-floci-course/`, continuing from Labs 01 to 12, and every lab command under `bash`. The machine was rebooted between Steps 7 and 8. Floci came back intact, and `usms-web-01` was restarted.

<br>

#### Step 1: Start the environment

Floci was up, with five storage-check sections `[ok]`, and `verify-lab-10.sh` read `PASS=51 FAIL=0` before any change.

![Step 1 screenshot](../../screenshots/lab13/s1.png)

<br>

#### Step 2: Source every env file

All twelve env files (Labs 01–12) were sourced. The bucket, notifier, notifier log group, Lambda role and account all resolved.

![Step 2 screenshot](../../screenshots/lab13/s2.png)

<br>

#### Step 3: Directories

`labs/lab-13-cloudwatch-xray/transcript-notifier-v2/` and `project/checkpoint-01/` were created; `source tree ready` printed.

![Step 3 screenshot](../../screenshots/lab13/s3.png)

<br>

#### Step 4: Probe the build

The lab's probe showed logs, metrics, alarms and Lambda SUPPORTED, and metric filters, Insights, dashboards and X-Ray UNSUPPORTED. A **detail probe of every call the lab makes**, with throwaway names removed afterwards, refined that:
- **`start-query` answers** after all;
- `test-metric-filter`, `describe-alarm-history`, `put-composite-alarm` and `put-dashboard` are unsupported;
- X-Ray answers `UnknownOperationException` everywhere.

![Step 4 screenshot](../../screenshots/lab13/s4.png)

<br>

#### Step 5: Inventory (Checkpoint 1)

The inventory found nine log groups, every one but Lab 04's on **never-expire**, including CodeBuild's and ECS's groups the lab does not list. It also found five alarms (Lab 06's queue alarm and four target-tracking alarms), the namespaces `USMS/Enrolment` and `USMS/Probe`, and no dashboards (`list-dashboards` is unsupported).

![Step 5 screenshot](../../screenshots/lab13/s5.png)

<br>

#### Step 6: Central log group and retention (Checkpoint 2)

`/usms/central/application` was created with 30 days and tagged (`tag-resource` works). Retention was set on every USMS group:
- 30 days for application and ECS groups;
- 14 days for Lambda and CodeBuild groups.

No `/usms/` or `/aws/lambda/usms-` group is left on never-expire.

![Step 6 screenshot](../../screenshots/lab13/s6.png)

<br>

#### Step 7: Log events with millisecond timestamps (Checkpoint 3)

**The lab's shorthand `--log-events timestamp=…,message=USMS_EVENT {"event":…}` does not parse** in the AWS CLI. A JSON message needs the JSON form, so the four events went in with `file://` and `rejectedLogEventsInfo` was `null`. For the "Your turn", a health-check line was added as the negative case. A deliberate test showed Floci **accepts a timestamp in seconds** and stores it in **January 1970**, where real AWS rejects it.

![Step 7 screenshot](../../screenshots/lab13/s7.png)

<br>

#### Step 8: Test a filter pattern

`test-metric-filter` is unsupported, so I tested with `usms-filter-pattern.py`, a documented local evaluator of the text dialect:
- **`USMS_NOTIFY`:** exactly message 1 of the four real line shapes, and the lower-case pattern matches nothing.
- **`ERROR`:** only the failure line.
- **The false-positive line** (`"no ERROR here"`): **also matches**. `ERROR "transcript.failed"` brings it back to one.

![Step 8 screenshot](../../screenshots/lab13/s8.png)

<br>

#### Step 9: Two metric filters (Checkpoint 4)

Both `put-metric-filter` calls are `UnsupportedOperation`. The two filters are kept as the exact requests (`templates/lab-13-metric-filters.json`), each on the correct log group, and applied by `usms-metric-filter-shim.sh`. The shim reads new events, matches them with the same pattern, and publishes per one-minute bucket, using `defaultValue` for empty minutes.

![Step 9 screenshot](../../screenshots/lab13/s9.png)

<br>

#### Step 10: Prove the filter end to end (Checkpoint 5)

1. The probe upload triggered the notifier **through S3**, and the direct invoke ran it too: two `USMS_NOTIFY` lines.
2. The shim counted them.
3. `get-metric-statistics` read **`Sum 2.0`** in that minute.

For the "Your turn", 15 minutes before the upload read **`[0,0,0,0]`**, including it **`[0,0,0,2]`**, and three hours earlier **`[]`**. Zeroes mean a filter was watching; empty means nothing was watching at all. Later, one fresh `ERROR` line became `CentralErrorCount = 1` the same way.

![Step 10 screenshot](../../screenshots/lab13/s10.png)

<br>

#### Step 11: Custom metrics and dimensions (Checkpoint 6)

`TranscriptsProcessed` was published with `{Faculty, Stage}` **and** with no dimensions (the total). `TranscriptLagSeconds {Stage=notify}` read **`SampleCount 2, Sum 2.33, Average 1.165, Maximum 1.91`**, exactly as the lab expects. Asking without the dimension returned **0** points, because it is a different metric.

![Step 11 screenshot](../../screenshots/lab13/s11.png)

<br>

#### Step 12: Telemetry permissions (Checkpoint 7)

`USMSObservabilityWrite` (three statements) is attached to `usms-lambda-exec-role` and `usms-ec2-app-role`, alongside their existing policies. The simulator gives:
- `PutMetricData` into `USMS/Application`: **allowed**;
- into `AWS/Lambda`: **implicitDeny**.

It also shows log writes to `/aws/lambda/other-team` as **allowed**, because Lab 01's `USMSLambdaBasic` already grants logs on `*`. The new policy's log scoping is moot on this role.

![Step 12 screenshot](../../screenshots/lab13/s12.png)

<br>

#### Step 13: Instrument the notifier

The instrumented handler was deployed, published as **version 3** (Lab 10's "Your turn" had used version 2), and `live` was repointed to it. Its invocation returned `trace_id` (the request id, because there is no X-Ray here) and `seconds`. **It published `TranscriptsProcessed` from inside Lambda**: `Faculty=evidence` appeared, derived from the key path. That is the cardinality trap its own comment warns about.

For the "Your turn", `live → 1 → 3`. Floci runs `$LATEST` for every qualifier, so the per-version `CodeSha256` is the proof: version 1 is Lab 10's code and version 3 the instrumented code.

![Step 13 screenshot](../../screenshots/lab13/s13.png)

<br>

#### Step 14: Active tracing (Checkpoint 8)

`TracingConfig Active` was set and published as **version 4**, and `live` moved to it. The per-version record shows versions 1–3 `PassThrough` and version 4 `Active`, which is why a configuration change needs its own version. Invocations carry no `_X_AMZN_TRACE_ID`, because there is no X-Ray daemon.

![Step 14 screenshot](../../screenshots/lab13/s14.png)

<br>

#### Step 15: The first segment

The parent segment `usms-transcript-notifier` was built: 120 ms, four annotations, metadata, and the trace id `1-6b0de983-…` recorded. `put-trace-segments` returned `UnknownOperationException`: X-Ray is not implemented on this build.

![Step 15 screenshot](../../screenshots/lab13/s15.png)

<br>

#### Step 16: Subsegments and a downstream service (Checkpoint 9)

The trace was given three subsegments (`s3-head-object` aws 18 ms, `render-pdf` remote 74 ms, `cloudwatch-put-metric-data` aws 11 ms) and the downstream `usms-student-data` segment, with `parent_id` set and HTTP 200. Nothing is readable back, so the lab's own **structural validation** ran instead: **10 ok, 0 errors**.

![Step 16 screenshot](../../screenshots/lab13/s16.png)

<br>

#### Step 17: Search, the service graph, and the emitter (Checkpoint 10)

Filter expressions and the service graph are unknown operations here. Evaluated over the documents, `annotation.faculty = science` gives 1 trace and `engineering` gives 0.

The emitter's `put-log-events` had **the same shorthand bug as Step 7**: its first three runs wrote metrics and ids but no log line. Fixed to JSON and rerun, each run writes a log line, two metrics and a `trace SKIPPED` line. **The same trace id appears in the ids file and in its log line**, which is the join.

![Step 17 screenshot](../../screenshots/lab13/s17.png)

<br>

#### Step 18: Sampling rule

X-Ray is absent, so the document is the deliverable. Every required field is present, priority 1000 beats `Default` (10000), and it traces 2 requests a second, then 10 % of the rest.

![Step 18 screenshot](../../screenshots/lab13/s18.png)

<br>

#### Step 19: Two alarms, one watching for an absence

`usms-transcript-lag-high` (Maximum > 2, 2 of 3 × 60 s, `notBreaching`) and `usms-notify-silence` (Sum < 1, 3 of 3 × 300 s, **`breaching`**) were created. **Read back, Floci had silently dropped `TreatMissingData`, `DatapointsToAlarm` and `Unit`**: the call succeeded and the absence alarm's defining setting was never stored. The intended configuration is kept in `templates/lab-13-alarms.json`.

![Step 19 screenshot](../../screenshots/lab13/s19.png)

<br>

#### Step 20: Make one fire (Checkpoint 11)

`set-alarm-state ALARM`, with a reason and `"synthetic": true`, read back as `ALARM`. `describe-alarm-history` is unsupported, so timestamped snapshots record the history (`INSUFFICIENT_DATA → ALARM → OK`). The alarm was restored to `OK`.

![Step 20 screenshot](../../screenshots/lab13/s20.png)

<br>

#### Step 21: The composite alarm

`put-composite-alarm` is unsupported. The rule `ALARM("usms-transcript-lag-high") OR ALARM("usms-notify-silence")` is kept as a document and evaluated by `usms-composite-eval.sh` over the **live** child states:
- `OK` to start;
- driving `usms-notify-silence` to `ALARM` made the composite **`ALARM`**;
- restoring it gave `OK`.

![Step 21 screenshot](../../screenshots/lab13/s21.png)

<br>

#### Step 22: The dashboard (Checkpoint 12)

`put-dashboard` is unsupported, so the document is the dashboard: 5 widgets, types alarm, metric and text, grid width 24, **no overlaps**. `usms-dashboard-summary.sh` renders it in the terminal with live values. It showed the latency maximum at **3.10**, above the threshold of 2, while the alarm read **`OK`**: Floci never evaluates alarms.

![Step 22 screenshot](../../screenshots/lab13/s22.png)

<br>

#### Step 23: Query the logs

Insights `start-query` completed, but returned **all 9 events**, including the non-matching ones, with only `@timestamp`/`@message`. `filter`, `parse` and `stats` were ignored. Path B (`filter-log-events` plus local aggregation) answered the question: **science 5, engineering 3**.

![Step 23 screenshot](../../screenshots/lab13/s23.png)

<br>

#### Step 24: Restart and read back (Checkpoint 13)

The inventory covers:
- log groups and retention;
- the filter documents;
- the 5 metrics;
- the alarms and their states;
- the composite and dashboard documents;
- the notifier on `4 Active`;
- the policies.

It was identical after the restart: **`CONFIGURATION IDENTICAL`**. Metric **data** was checked separately (`TranscriptsProcessed=1 NotifyCount=13 TranscriptLagSeconds=2`, plus 10 central events): **`DATA IDENTICAL`**.

![Step 24 screenshot](../../screenshots/lab13/s24.png)

<br>

#### Step 25: `configs/lab-13.env`

**28 exports**, `all values populated`, `sources cleanly`: instrumented version 3, traced version 4, alias 4, `Active`, X-Ray `no`, last trace id `1-6b0de9ac-…`. The two version numbers are derived from the version descriptions, not from shell variables.

![Step 25 screenshot](../../screenshots/lab13/s25.png)

<br>

#### Step 26: Commit (Checkpoint 14)

There was no `outputs/` path, no `.zip` and no `__pycache__` (the `py_compile` cache was removed; `.gitignore` covers it since Lab 10). `git check-ignore` names the rule for the notifier zip and the trace ids, and `project/` stays out, as the lab says.

![Step 26 screenshot](../../screenshots/lab13/s26.png)
![Step 26 git log](../../screenshots/lab13/s26b.png)

<br>

#### Section 8.1: `verify-lab-13.sh`

**`PASS=38 FAIL=11`.** Three script defects were fixed with comments:
- **`metric_dims`** applied `|| NONE` to the whole projection, so a dimensionless metric printed `""`;
- **the role checks** got role ARNs;
- **`.gitkeep`**, as in Labs 08–12.

The 11 remaining failures all read APIs this build lacks:
- 3 metric-filter checks;
- 2 composite checks;
- 4 dashboard checks;
- 2 `TreatMissingData` checks.

![Section 8.1 screenshot](../../screenshots/lab13/s27.png)

<br>

#### Section 8.2 and Section 16: cleanup, archive, regression

`lab-13-cleanup.sh` passes `bash -n` and was **not run**. It needs `DELETE USMS OBSERVABILITY` and deletes the composite before its children. The Section 16 checks:
- Lab 10 is at `51/0`;
- 28 exports;
- `AlarmActions` `[]`;
- `live` on 4.

The data was archived to `~/floci-data-lab-13.tar.gz` (48 MB). After that restart, Labs 02–13 read **36/0, 36/0, 39/0, 47/2, 39/3, 48/2, 51/0, 43/3, 44/1, 38/11**: every earlier lab at its baseline.

![Section 8.2 screenshot](../../screenshots/lab13/s28.png)

<br>

#### Independent exercises

All five are documented in `labs/lab-13-cloudwatch-xray/exercises.md`:

1. **`TranscriptSecondsFromLogs`.** The JSON dialect cannot apply to `USMS_EVENT {…}`, so the emitter appends the seconds as a final token. A space-delimited filter `[marker=USMS_EVENT, payload, seconds]` with `metricValue $seconds` was tested first, then applied. Three runs gave **3 samples, min 0.73, max 2.05, sum 4.04**, exactly the inputs, with `usms-central-errors` untouched. I would keep the direct `TranscriptLagSeconds`.
2. **The dashboard is generated** from `USMS_ACCOUNT_ID` and `AWS_REGION_COURSE`, with **0** literal account ids. A sixth widget shows `CentralErrorCount` over 3 hours, with a line labelled as a *proposed* level, since no alarm exists. It has 6 widgets and no overlaps, and the verify count was changed to 6 with a comment.
3. **`usms-threshold-report.sh`** found that Lab 06's queue alarm has had **no data at all** in 24 hours (a never-tested threshold), and that the silence alarm *would* breach all night on `defaultValue` zeros. The composite is reported with nulls, and dropped fields as null.
4. **`notes/lab-13-observability-plan.md`** gives:
   - layer by complaint (traces for "upload, function or bucket");
   - a 7-year audit group with separate read access;
   - three SLIs, one deliberately un-alarmed;
   - `usms-notify-silence` as the alarm that catches the six-hour outage, plus a canary so silence is never legitimate;
   - the cost levers and dimension cardinality.
5. **The alarm-actions draft:**
   - the composite pages, and the children are tickets with actions off;
   - ARNs are built from config and validated (**PASS**);
   - it is **not applied** (`AlarmActions []`).

   A latency baseline of **20 real samples, max 3.1 s** and a reproducible, git-ignored readiness file complete it.

![Exercise 1](../../screenshots/lab13/ex1.png)
![Exercise 2](../../screenshots/lab13/ex2.png)
![Exercise 3](../../screenshots/lab13/ex3.png)
![Exercise 4](../../screenshots/lab13/ex4.png)
![Exercise 5](../../screenshots/lab13/ex5.png)

---

## 6. Results and Evidence

### 6.1 CLI Output

**Screenshot 1: a log line turned into a metric, and empty against zero (Checkpoint 5, Step 10)**

![Checkpoint 5](../../screenshots/lab13/s10.png)

*Image Source: `aws-floci-course/screenshots/lab13/s10.png`*

<br>

**Screenshot 2: the alarm settings Floci accepted and did not store (Step 19)**

![Step 19](../../screenshots/lab13/s19.png)

*Image Source: `aws-floci-course/screenshots/lab13/s19.png`*

<br>

**Screenshot 3: the composite following its child (Step 21)**

![Step 21](../../screenshots/lab13/s21.png)

*Image Source: `aws-floci-course/screenshots/lab13/s21.png`*

<br>

**Screenshot 4: configuration and data both surviving a restart (Checkpoint 13, Step 24)**

![Checkpoint 13](../../screenshots/lab13/s24.png)

*Image Source: `aws-floci-course/screenshots/lab13/s24.png`*

<br>

**Screenshot 5: `verify-lab-13.sh` at `PASS=38 FAIL=11` (Section 8.1)**

![verify-lab-13](../../screenshots/lab13/s27.png)

*Image Source: `aws-floci-course/screenshots/lab13/s27.png`*

<br>

All screenshots referenced in Section 5 are stored in `aws-floci-course/screenshots/lab13/`.

### 6.2 AWS Console Verification

Not applicable. Floci is a CLI-only emulator with no web console.

---

## 7. Analysis and Discussion

The pipeline now has all three signals in a form someone can use:
- every USMS log group has a retention policy;
- events are structured, with a marker a filter can rely on;
- `USMS/Application` holds six metrics, two per filter route and three published directly, one of them by the function itself;
- the alarms separate "slow" from "stopped", and a single composite rule folds them into one page;
- a generated dashboard document and a trace design show where a slow transcript spent its time;
- configuration and data both survived a restart, and every earlier lab is at its baseline.

**Observed, substituted, recorded.**
- **Observed on CloudWatch itself:**
  - log groups and retention;
  - millisecond events;
  - custom metrics with exact statistics, including one published from inside Lambda;
  - the alias moving through four versions;
  - metric alarms and a forced transition;
  - persistence.
- **Done by labelled substitutes:**
  - metric filters (shim);
  - pattern tests (local evaluator);
  - alarm history (snapshots);
  - the composite (local evaluation);
  - the dashboard (document plus terminal render);
  - X-Ray (structural validation);
  - Insights aggregation (path B).
- **Recorded only:**
  - filters firing at ingestion;
  - alarm evaluation and actions;
  - the missing-data policies (dropped by this build);
  - sampling;
  - active tracing producing segments.

**The central finding is the lab's own thesis, observed rather than read.** `put-metric-alarm` returned success and did not store `TreatMissingData`, so the absence alarm, the one that would catch a six-hour outage, existed only in the command I typed. Without the read-back comparison it would have looked perfect. The same pattern appeared four more times:
- an event with a seconds timestamp accepted into 1970;
- an Insights query that "completed" without filtering;
- an alarm reading `OK` with its threshold exceeded;
- a filter pattern matching "no ERROR here".

Each was caught by reading the result through a second path, not by trusting the first.

Issues encountered and how each was resolved:

- **Step 7's and the emitter's shorthand `--log-events`:** switched to the JSON form, and the emitter fixed.
- **Metric filters, pattern tests, alarm history, composite, dashboard, X-Ray unsupported:** the Known Issues substitutes, scripted and labelled.
- **`TreatMissingData` and friends dropped:** detected by a sent-against-stored comparison, with the intent kept in a committed document and the verify failures left visible.
- **Insights only projecting fields:** detected (9 of 9 rows returned) and answered by path B.
- **Notifier versions offset by Lab 10's version 2:** recorded, and `lab-13.env` derives the numbers.
- **Floci running `$LATEST` for every qualifier:** the rollback proved by `CodeSha256`.
- **Three `verify-lab-13.sh` defects:** fixed with comments.
- **The reboot mid-lab and each Floci restart stopping `usms-web-01`:** state verified and the instance restarted.

---

## 8. Reflection

**1. What did you learn about this AWS service?**

That the three signals answer different questions and fail differently:
- **Metrics are cheap to keep and to alarm on,** but only describe what someone decided to count.
- **Logs record everything** and cost money to search.
- **Traces explain one request,** and only if it was sampled.

I learned that the most valuable alarm watches for **nothing happening**, which is why `--treat-missing-data` matters more than the threshold. Retention and dimension cardinality are the monitoring bill, decided before the first `put-metric-data`, because metrics cannot be deleted. And an alias deploys configuration as well as code: tracing needed its own version.

**2. What challenges did you encounter?**

An emulator that implements the easy half of observability and silently drops the hard half. The difficulty was not working around missing APIs, which the course anticipated. It was noticing the **silent** ones:
- an alarm setting accepted and not stored;
- a query that ignored its own filter;
- a timestamp accepted in the wrong unit.

The other challenge was keeping every substitute honest about what it is: a shim that publishes "when you run it" is not a filter at ingestion, and the write-up says so each time.

**3. How would you apply this service in a real-world cloud environment?**

I would:
- set retention on every log group from day one, with a separate, encrypted, long-retention audit group;
- emit structured JSON logs and prefer the embedded metric format over parsing text;
- keep dimensions to small, allow-listed sets;
- alarm on SLIs, with an absence alarm or a synthetic canary for every pipeline;
- page only through composites, with child actions off;
- keep dashboards as generated code;
- enable X-Ray with a sampling rule that guarantees a reservoir;
- test the after-the-alarm path (SNS, the phone, the runbook) with forced transitions;
- read back every alarm's configuration after creating it, because "created" is not "configured".

**4. What additional concepts or features would you like to explore?**

The CloudWatch embedded metric format, metric math and anomaly-detection alarms, CloudWatch Synthetics canaries, Container Insights and Lambda Insights, Logs subscription filters to Firehose for long-term archive, cross-account observability, AWS Distro for OpenTelemetry instead of the X-Ray SDK, and SLO tooling such as CloudWatch Application Signals.

---

## 9. Conclusion

The objectives were achieved on this Floci build, with the unsupported half of CloudWatch and all of X-Ray delivered as documented, validated substitutes:

- every USMS log group has deliberate retention, and `/usms/central/application` holds structured, millisecond-stamped events;
- three metric filters are defined and applied, six metrics are in `USMS/Application` (one published from inside Lambda), and `TranscriptsProcessed` is published with dimensions and as a total;
- `USMSObservabilityWrite` is on both roles; the notifier is instrumented (version 3) and traced (version 4) behind `live`;
- a threshold alarm and an absence alarm exist, one was forced through `ALARM` and back, and the composite rule follows its children;
- a generated six-widget dashboard document and a two-segment trace design are validated;
- everything survived a restart, `configs/lab-13.env` has 28 exports, `verify-lab-13.sh` is at 38/11 with every failure an unsupported API, and Labs 02–12 are unchanged.

Key concepts learned:
- logs against metrics against traces;
- retention and cardinality as cost;
- metric filters and the two pattern dialects;
- dimensions as identity;
- missing-data treatment and absence alarms;
- composite alarms for one incident, one page;
- dashboards as code;
- segments, subsegments, annotations against metadata, and sampling;
- versions freezing configuration.

Skills developed include instrumenting code without letting telemetry fail the request, proving a metric from the log line that produced it, and comparing what was sent with what was stored.

---

## 10. Appendix

| Item | Path |
|---|---|
| Instrumented handler | `aws-floci-course/labs/lab-13-cloudwatch-xray/transcript-notifier-v2/notifier.py` |
| Policy | `aws-floci-course/policies/usms-observability-write-policy.json` |
| Documents | `aws-floci-course/templates/lab-13-metric-data.json`, `-metric-filters.json`, `-metric-filter-seconds.json`, `-alarms.json`, `-composite-alarm.json`, `-dashboard.json` (generated), `-segment-parent/-subsegments/-downstream.json`, `-sampling-rule.json` |
| Generated names and values | `aws-floci-course/configs/lab-13.env` (28 exports) |
| Scripts | `aws-floci-course/scripts/utilities/usms-emit-telemetry.sh`, `verify-lab-13.sh`; substitutes `usms-filter-pattern.py`, `usms-metric-filter-shim.sh`, `usms-composite-eval.sh`, `usms-dashboard-summary.sh`; exercises `usms-dashboard-generate.sh`, `usms-threshold-report.sh`, `usms-alerting-readiness.sh` |
| Cleanup script (not run) | `aws-floci-course/scripts/cleanup/lab-13-cleanup.sh` |
| Exercises write-up | `aws-floci-course/labs/lab-13-cloudwatch-xray/exercises.md` |
| Observability plan (Exercise 4) | `aws-floci-course/notes/lab-13-observability-plan.md` |
| Notes, substitutes, review questions | `aws-floci-course/notes/lab-13-notes.md` |
| Evidence files (git-ignored) | `aws-floci-course/outputs/lab-13-*` (alarm snapshots, history, threshold report, latency baseline, readiness, actions draft) |
| Floci data archive | `~/floci-data-lab-13.tar.gz` (outside the repository) |
| All screenshots | `aws-floci-course/screenshots/lab13/` |

---

## Submission Checklist

- [x] Student information completed
- [x] Objectives stated
- [x] Introduction provided
- [x] Real-world use case described
- [x] Tools listed
- [x] System design included
- [x] Implementation documented
- [x] CLI outputs included
- [ ] Console screenshots attached *(not applicable: Floci is CLI-only, no web console)*
- [x] Analysis completed
- [x] Reflection completed
- [x] Conclusion written
- [x] Appendix attached

# Lab 13 - Independent Exercises

Floci 1.7.0. Metric filters, composite alarms, alarm history, dashboards and X-Ray are unsupported, and `put-metric-alarm` drops `TreatMissingData`. The substitutes used are listed in `notes/lab-13-notes.md`. Evidence is in `outputs/lab-13-ex*.txt` (git-ignored); the screenshots are `screenshots/lab13/ex1.png` to `ex5.png`.

The Step 7, 8, 10 and 13 "Your turn" answers are in `notes/lab-13-notes.md`. The Step 8 false-positive note is repeated here, as the step asks:

> `ERROR` also matches `USMS_EVENT {"event":"transcript.processed","reason":"no ERROR here"}`, because a term matches wherever it appears. `ERROR "transcript.failed"` brings it back to the one real failure. I would accept the tighter pattern in production only as a stop-gap; the real fix is a `level` field matched in the JSON dialect, so free text can never trigger an error count.

---

## Exercise 1 - Basic: extract a value instead of counting events

**The dialect problem.** `USMS_EVENT {…}` is not JSON as a whole message, so the JSON dialect (`{ $.seconds > 0 }`, `metricValue $.seconds`) cannot apply. In the text dialect, a value can only be extracted with a **space-delimited** pattern (`[a, b, c]` with `metricValue $c`), and the compact JSON payload has no number in a token of its own.

**What I changed, and what it cost.** `usms-emit-telemetry.sh` now writes the seconds **again, as a final token**:

```text
USMS_EVENT {"event":"transcript.processed","faculty":"arts","seconds":2.05,"trace_id":"1-…"} 2.05
```

The JSON stays compact (no spaces), so it remains exactly one token, and `USMS_EVENT {json}` still parses for every existing consumer. Step 23's path B still counts by faculty, and Insights' `parse` is unaffected.

**The cost** is that the value is written twice, and the trailing token is now an **interface**. Anyone who adds a space inside the payload, or another trailing field, silently breaks the filter, exactly as Step 7 warns about the marker. The alternative, making the whole line JSON (`{"marker":"USMS_EVENT",…}`) and using the JSON dialect, is cleaner but changes the format every consumer reads. On a shared system I would do that once, deliberately, rather than now.

**The filter**, kept as a document (`templates/lab-13-metric-filter-seconds.json`, also appended to `templates/lab-13-metric-filters.json`):

```text
filter name   usms-transcript-seconds        on /usms/central/application
pattern       [marker=USMS_EVENT, payload, seconds]
metric        USMS/Application TranscriptSecondsFromLogs, metricValue $seconds
```

`put-metric-filter` is `UnsupportedOperation` here. **Tested first**, with the local substitute for `test-metric-filter`, which now handles the space-delimited dialect:

```text
pattern: '[marker=USMS_EVENT, payload, seconds]'   messages: 4   matches: 1
  1  USMS_EVENT {...,"seconds":0.51,...} 0.51
extracted $seconds -> 0.51
```

The old two-token line, the `ERROR` line and the health-check line do not match, because their field counts differ.

**The existing `usms-central-errors` filter was not modified.** It still reads `ERROR → CentralErrorCount`, and over the fresh runs it correctly matched 0 of 3 lines.

**Proof.** After three fresh runs (`science 0.73`, `engineering 1.26`, `arts 2.05`), `usms-metric-filter-shim.sh` read 3 events, matched 3, and published 3 data points:

```text
TranscriptSecondsFromLogs   SampleCount 3   Minimum 0.73   Maximum 2.05   Sum 4.04
```

These are exactly the seconds passed on the command line.

**Same measurement, two routes.** `TranscriptLagSeconds` (Step 11) is published **directly** by the code that measured it. `TranscriptSecondsFromLogs` is **extracted** from the log line that code wrote. Both describe the same seconds.

**I would keep the direct `TranscriptLagSeconds`.** It carries a unit (`Seconds`; the extracted one came back `None`) and a dimension, and it does not depend on a log format, ingestion or a filter staying in sync.

The extracted metric is the right tool only for code I cannot change: a vendor service that logs its timings but cannot call `PutMetricData`.

---

## Exercise 2 - Intermediate: make the dashboard portable and add a widget

**`scripts/utilities/usms-dashboard-generate.sh`** writes `templates/lab-13-dashboard.json` with an **unquoted** heredoc. The account id comes from `USMS_ACCOUNT_ID` (`configs/lab-01.env`) and the region from `AWS_REGION_COURSE` (`configs/course.env`). `grep -c 000000000000` on the generator prints **0**, and the alarm ARNs and every `region` are built from the two variables. It is re-runnable and validates its own output.

**Widget 6:** *Central application errors - last 3 hours*. `CentralErrorCount`, Sum, 300 s, `"start": "-PT3H"`, at `x 0, y 12, 24 × 6`, below the existing widgets, which end at y = 12.

**The threshold line.** There is **no alarm on `CentralErrorCount`**, so there is no threshold to annotate. I drew a line at 3 labelled *"proposed paging level (no alarm on this metric yet)"*, rather than present it as an alarm threshold.

**Validation:**
- 6 widgets, grid width 24, **no overlaps** (the generator's own check, and Step 22's verify logic);
- `put-dashboard` is `UnsupportedOperation` here, so there are no `DashboardValidationMessages` to read;
- `usms-dashboard-summary.sh` renders the sixth widget with live data: *errors per 5 min, latest 0.00, over 15 points, max 1.00*.

**`verify-lab-13.sh` updated 5 → 6**, with a comment. A hard-coded count is **useful** because a widget lost in a bad edit of a JSON document produces no error anywhere else, and the count is the only check that notices. It is **annoying** because every deliberate addition needs a second, manual edit in a different file, so the check fails first on intended change. A better check would compare against the generator's own output.

Its dashboard checks still fail on this build, because they read `get-dashboard`. Getting `verify-lab-13.sh` back to `FAIL=0` is therefore not possible here, and that is recorded rather than worked around.

---

## Exercise 3 - Problem solving: are these thresholds defensible?

**`scripts/utilities/usms-threshold-report.sh`** emits one JSON array on stdout, with the diagnostic on stderr. It reads alarms with `--alarm-name-prefix usms-` (no hard-coded list), takes each alarm's own namespace, metric and **exact dimensions**, and asks `get-metric-statistics` for min, average, max and sample count over 24 hours. `threshold_ever_breached` compares the **alarm's own statistic** in each period with its threshold, using its own operator.

```text
usms-enrolment-queue-high      EnrolmentQueueDepth  Average  >= 100   observed: NONE in 24 h              ever_breached: null
usms-notify-silence            NotifyCount          Sum      <  1     min 0.0 avg 0.07 max 3.0 (n 71)     ever_breached: true
usms-transcript-lag-high       TranscriptLagSeconds Maximum  >  2     min 0.023 avg 1.359 max 3.1 (n 14)  ever_breached: true
usms-transcript-pipeline-down  composite (document)  nulls                                                ever_breached: null
```

**Edge cases tested:**
- valid JSON with stderr discarded;
- the same 4 objects when run from `/`;
- `usms-notify-silence` has no dimensions and is handled;
- a 0-hour window (no data anywhere) gives `observed: null` without crashing;
- the composite, which this build can only hold as a document, is reported with nulls and `"source": "document:…"`;
- `missing_data` and `datapoints_to_alarm` come back `null` for every alarm, which is Floci dropping them, and the report says so rather than inventing values.

**The findings:**
- **`usms-enrolment-queue-high` (Lab 06) has had no data in 24 hours.** Its threshold of 100 has never been approached, and it has never been tested against anything. A threshold nobody has seen a real value for is a guess.
- **`usms-notify-silence` would have breached:** 71 five-minute periods, mostly a `defaultValue` zero. With `breaching`, it would page all night. The threshold is right for business hours and wrong at 3 am (Exercise 4, section 4).
- **`usms-transcript-lag-high` breached once,** on the emitter's 3.1 s. That was a deliberate test value, not production, so the 2-second threshold is still unargued.

---

## Exercise 4 - Challenge: design the USMS observability plan

The plan is in **`notes/lab-13-observability-plan.md`**:
- each complaint mapped to its layer (traces for "upload, function or bucket");
- a log taxonomy with a 7-year, separately readable **audit** group;
- three SLIs, two alarmed and one only graphed, with the reason;
- every alarm with its missing-data policy, with `usms-notify-silence` as the one that catches the six-hour outage;
- the bill by line item and the cardinality of every dimension (96 series at most per metric);
- one thing not to build (a live cross-group Insights dashboard) and what would change my mind;
- three things to measure first.

Every number says where it came from, and the 7-year retention is marked as one to confirm with the records office.

---

## Exercise 5 - Integration: leave an alarm the next alerting lab can attach to

**`scripts/utilities/usms-alerting-readiness.sh`** is re-runnable and writes all three outputs.

1. **`outputs/lab-13-alarm-actions-draft.json`** has three entries: the alarm, its meaning, its urgency, and SNS ARNs built from `USMS_ACCOUNT_ID` and `AWS_REGION_COURSE` (no literal account id; `grep` counts 0 in the script). **The composite pages; the two children are tickets with actions off**, so one incident is one page.
2. **Validated:** every alarm exists (two metric alarms, plus the composite as its committed document on this build), and every ARN matches the six-field SNS pattern. Result **PASS**, with mismatches reported rather than fixed.
3. **Not applied:** `describe-alarms … AlarmActions` returns **`[]`** for both.
4. **Six more emitter runs** with mixed faculties and latencies (science 0.38, engineering 1.74, arts 0.92, science 2.61, law 0.55, engineering 1.12), then `get-metric-statistics` on `TranscriptLagSeconds {Stage=notify}` over the session went to **`outputs/lab-13-latency-baseline.json`**: **20 samples, observed maximum 3.1 s**, all real observations.
5. **`outputs/lab-13-alerting-readiness.txt`** records:
   - both alarms, with the missing-data policy **as sent**, marked as not stored by this build;
   - the composite rule;
   - the six metric names;
   - `live → 4`, tracing Active;
   - X-Ray no, and Insights as projection-only;
   - the validation result and that nothing is applied;
   - the baseline maximum.

   A second run from `~` is identical apart from the timestamp line. `git check-ignore -v` names `.gitignore:8:outputs/*` for all three files.

`verify-lab-13.sh` is unchanged by this exercise at `PASS=38 FAIL=11`. The 11 are the unsupported APIs, not regressions.

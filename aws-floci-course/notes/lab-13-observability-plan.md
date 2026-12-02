# USMS observability plan

Lab 13, Exercise 4. Written for the registrar's four complaints. The design is for real AWS; nothing here was run. Where I am unsure that a feature behaves as described, I say what I would check.

## 1. Each complaint, and the layer that answers it

| Complaint | Layer | Why not the other two |
|---|---|---|
| **"Nobody noticed for six hours; the dashboard was green because the graphs were empty."** | **Metrics**, with an **absence** alarm | Logs record what happened, and nothing happened, so there is nothing to read. Traces are sampled per request, and no requests means no traces. Only a metric alarm that treats **missing data as breaching** turns silence into a signal |
| **"We could not tell whether it was the upload, the function or the bucket."** | **Traces** | A metric says *that* latency or errors rose, aggregated across everything. Logs from three services can be joined by time, and badly. One X-Ray trace shows the upload's segment, the function's segment, and its subsegment for the S3 call, with timing and fault status per hop. The service graph's `service("usms-student-data") { fault }` answers it in one query. This is the complaint with only one right answer |
| **"Who downloaded a particular transcript in March? The logs were gone."** | **Logs**, in a dedicated, long-retention **audit** group | Metrics aggregate away the *who*. Traces are sampled (most downloads are never traced) and kept 30 days. Only a log of every access, kept for the audit period, answers it |
| **"The monitoring bill is larger than the bill for the thing being monitored."** | **Metrics and logs**, by design | The cost comes from dimension cardinality, log volume and retention, and query scanning (section 5). Traces are already sampled, which is the cost control |

## 2. Log group taxonomy

A log group is a unit of **retention and access**, so groups are cut along those lines, not per component.

| Group | Holds | Retention | Who may read |
|---|---|---|---|
| `/usms/audit/transcript-access` | one line per transcript read or download: student, actor, time, source IP, request id. **Nothing else** | **7 years (2557 days)** | the audit office and security only, through a separate IAM policy. Not the platform team. KMS-encrypted with its own key |
| `/usms/central/application` | application events from every compute tier (`USMS_EVENT …`) | 30 days | platform and application teams |
| `/usms/ecs/enrolment` and `/ecs/*` | container stdout and stderr | 30 days | platform and application teams |
| `/aws/lambda/usms-*` | function runtime output | 14 days | platform team |
| `/aws/codebuild/*` | build logs | 14 days | developers |

- **Longest, 7 years.** The audit question ("who read this transcript in March") is legal and regulatory. Seven years is a common records-retention period for student data, but **the number is not mine to set**: I would confirm it with the university's records office and its data-protection obligations before creating the group. The table must be updated if they say otherwise. Retention values are restricted to a fixed list; 2557 is the 7-year value.
- **Shortest, 14 days, for function and build logs.** This is debugging data. If nobody looked within two weeks, nobody will, and Lab 13 Step 6 made the same argument. The risk is that an incident discovered late loses its evidence, which is why anything evidentiary goes to the audit or central groups, not to a function's own group.

The audit group gets its own `PutLogEvents` permission on a role used only by the access path. `USMSObservabilityWrite` deliberately does **not** cover it, so application code cannot write fake audit lines.

## 3. Service level indicators

| SLI | Target | Alarm or graph | Source of the number |
|---|---|---|---|
| **Freshness:** time from a transcript's upload to the student-facing notification | 99 % within 60 s, over 28 days | **alarm** (on the p99 over 5 minutes, and on silence) | The pipeline today runs in under 4 s at the maximum (Lab 13's baseline: 20 samples, max 3.1 s), so 60 s leaves room for retries. That is a judgement, recorded as one |
| **Availability:** share of transcript download requests answered 2xx/3xx (excluding 403s the edge refuses deliberately) | 99.9 % monthly | **alarm** on burn rate (a fast and a slow window) | "Three nines" is a starting convention, not a measurement. It is revisited after one term of data |
| **Correctness:** share of delivered transcripts whose content hash matches the registry's | 100 %, checked daily | **graph** (and a daily report) | Any mismatch is a data incident, handled by a ticket, not a page |

**Why an un-alarmed SLI is not wasted.** Correctness is graphed, not paged. A mismatch is never fixed faster by waking someone at 3 am. The graph still matters: it is the evidence in a dispute, it shows trends, and it tells you when the alarm-worthy SLIs are lying (if freshness is green and correctness is falling, the pipeline is delivering wrong things on time).

## 4. Every alarm, and the one that would have caught the outage

| Alarm | Metric and rule | Missing data | Pages? |
|---|---|---|---|
| `usms-transcript-lag-high` | `TranscriptLagSeconds` Maximum > 2 s, 2 of 3 × 1 min | **notBreaching**: no transcripts at night is normal | no (composite child) |
| **`usms-notify-silence`** | `NotifyCount` Sum < 1, 3 of 3 × 5 min, **business hours only** (see below) | **breaching**: silence is the problem | no (composite child) |
| `usms-download-availability-burn` | availability SLI error budget burning 14× over 1 h **and** 6× over 6 h | notBreaching | no (composite child) |
| `usms-transcript-pipeline-down` | composite: `ALARM(lag) OR ALARM(silence) OR ALARM(burn)` | — | **yes**: the only one that pages |
| `usms-audit-log-silence` | `AuditEventCount` Sum < 1 over 1 h | **breaching** | ticket: an audit trail that stopped is a compliance problem, not an outage |

**The six-hour outage is caught by `usms-notify-silence`.** When the pipeline stopped, `NotifyCount` stopped being published, so there was no data. A threshold alarm on a value (latency > 2 s) evaluates data points, and there were **none**. With the default `missing` or with `notBreaching`, it stays `OK` forever, which is exactly a green dashboard of empty graphs. Only an alarm that treats the **absence** of data as breaching can fire on nothing.

**The catch I would measure first:** transcripts are genuinely quiet at night, so a 15-minute silence alarm at 3 am is noise. Lab 13's threshold report showed it: most 5-minute buckets were a `defaultValue` zero, and the alarm "would have breached" all along. Two fixes, of which I would choose by measuring hourly volume over a term:
- (a) restrict the alarm to business hours by suppressing the composite with an `ALARM("usms-outside-business-hours")` actions suppressor;
- (b) feed it a **synthetic canary** (CloudWatch Synthetics uploading a test transcript every 10 minutes), so silence is never legitimate.

**Option (b) is better**, because it also tests the whole path end to end.

## 5. Where the bill goes, and the two largest levers

These are orders of magnitude, from AWS's published price structure: per GB ingested, per GB stored, per custom metric per month, per alarm, and per GB scanned by Insights. Before quoting real figures I would check the current pricing page for the region.

| Item | Driver | Order of magnitude |
|---|---|---|
| **Log ingestion** | every `print()` from every task and function, every request | **largest**: tens of GB a month if debug logging is left on in ECS |
| **Custom metrics** | one per **distinct dimension combination** | small if cardinality is controlled; **unbounded** if not |
| Log storage | GB × retention | small, except the 7-year audit group (archive it) |
| Insights queries | GB scanned per run | can rival ingestion if dashboards run Insights widgets on long windows |
| Alarms, dashboards, traces | per alarm, per dashboard beyond the free tier, per trace | small at this scale |

**Dimension cardinality,** for every proposed dimension:
- `Faculty`: about 8;
- `Stage`: 4 (`viewer-request`, `origin`, `notify`, `render`);
- `StatusClass`: 3 (`2xx`, `4xx`, `5xx`).

The worst combination is 8 × 4 × 3 = 96 series per metric. **Student id is never a dimension** (thirty thousand series). It is an annotation and a log field.

**The two largest levers:**
1. **Log volume at the source.** Structured, sampled debug logs; `INFO` by default; no per-request access log in application code when the load balancer already writes one. Ingestion is the biggest line, so this matters most.
2. **Cardinality discipline.** Lab 13's notifier derived a "faculty" from the S3 key path and produced `Faculty=evidence`. That is how an accidental high-cardinality dimension starts, and it bills forever, because metrics cannot be deleted. Guard every dimension value against an allow-list.

A smaller third: move the audit group's older events to S3 (an export or a subscription to Firehose) with Glacier lifecycle, because seven years of CloudWatch storage is the expensive way to keep evidence nobody reads.

## 6. What I would not build yet

**A cross-service Logs Insights dashboard over all groups**, the "single pane of glass". Each widget re-scans every group on every refresh, it duplicates what metrics already show cheaply, and it is the usual cause of complaint four.

**What would change my mind:** if, over a term, the on-call team repeatedly needs ad-hoc joins across groups during incidents, and traces do not answer them because the question involves unsampled requests. Then I would build a few **saved** Insights queries, run on demand, not a live dashboard.

## What I would measure before committing

1. **Hourly transcript volume over a full term**, to decide between business-hours suppression and a canary for the silence alarm, and to see whether 15 minutes is the right window.
2. **The real distribution of freshness** (p50, p99, max) with production traffic. Lab 13's 20 samples, max 3.1 s, are from an emulator, not evidence.
3. **Ingested GB per log group per day**, to confirm which line actually dominates the bill before optimising the wrong one.

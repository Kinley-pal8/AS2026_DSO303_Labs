# USMS - the 8-minute demonstration

One transcript, from upload to the dashboard, then what is not built. Every command is from `aws-floci-course/` against Floci, and is read-only except the one upload in step 4. The recorded run is `evidence/end-to-end.txt`; the screenshots are in `screenshots/checkpoint-01/`.

**Before starting (not timed):**
```bash
./scripts/setup/floci-up.sh                 # Floci up, storage hybrid
./scripts/utilities/verify-lab-03.sh | grep PASS=   # 36/0; if usms-web-01 is stopped after a restart,
                                                    # aws ec2 start-instances --instance-ids "$USMS_WEB_INSTANCE"
```

## 0:00 - 1:00 · The claim, and the inventory

> "USMS is one system: thirteen practicals, one account, resources that name each other. This is what exists."

```bash
./scripts/utilities/usms-project-inventory.sh | sed -n '1,3p;/== repository/,$p'
```

Point at: 13 lab documents, 13 env files, 13 verifiers, **0 tracked secrets**, and the verification block, where every lab has a `PASS=` line. Lab 01's verifier was empty until this checkpoint; it now reads 37/0.

![inventory - repository and verification](../../screenshots/checkpoint-01/cp1-inventory.png)

## 1:00 - 2:30 · Identity, storage, trigger, compute (end-to-end stages 1-4)

> "Who am I, what may the function do, where do transcripts live, and what happens when one arrives."

- **Stage 1:** the Floci root identity; `usms-lambda-exec-role` has exactly `USMSLambdaBasic` + `USMSObservabilityWrite`.
- **Stage 2:** `usms-student-data` exists.
- **Stage 3:** its notification sends `transcripts/*.json` to `usms-transcript-notifier:live`, the alias and never `$LATEST`.
- **Stage 4:** `live` → **version 4**, tracing Active. Say plainly that Floci prints `$LATEST` for every qualifier, which is why the alias is read with `get-alias`.

![end-to-end stages 1 to 5b](../../screenshots/checkpoint-01/cp1-e2e-1.png)

## 2:30 - 4:00 · The event itself (stages 5 and 5b)

> "Now a transcript arrives."

```bash
KEY="transcripts/checkpoint-01/demo-$(date -u +%Y%m%dT%H%M%SZ).json"
printf '{"student":"stu-demo","faculty":"science","note":"synthetic"}' > /tmp/demo.json
aws s3api put-object --bucket usms-student-data --key "$KEY" --body /tmp/demo.json
sleep 5
aws logs filter-log-events --log-group-name /aws/lambda/usms-transcript-notifier \
  --filter-pattern USMS_NOTIFY --query 'events[-1].message' --output text
```

Point at: the log line names **the key just uploaded** and `"metric_published": true`. S3 invoked Lambda and Lambda published a metric, with no manual step between. Then `usms-emit-telemetry.sh science 0.63` shows the structured `USMS_EVENT` line, with the trace id that joins logs to a trace.

## 4:00 - 5:30 · Logs, metrics, alarms, dashboard (stages 6-9)

> "What the system knows about that event, and who would be told."

- **Stage 7:** six metrics in `USMS/Application`. The filter shim turns the notifier's line into `NotifyCount`.
- **Stage 8:** `usms-transcript-lag-high` (slow) and `usms-notify-silence` (stopped) both read `OK`. The composite `usms-transcript-pipeline-down` folds them into one page.
- **Stage 9:** the six-widget dashboard document, rendered with the values from the event just sent.

Say what is substituted: composite and dashboard are unsupported on Floci, and `TreatMissingData` is silently dropped. Each is a committed document with a labelled substitute, not a claim.

![end-to-end stages 6 to 9](../../screenshots/checkpoint-01/cp1-e2e-2.png)

## 5:30 - 7:00 · What is not built (`gaps.md`)

> "Twenty-three verifier failures, every one explained. Here are the three that matter."

1. **No bucket policy or versioning on the transcript bucket.** It is the highest risk; the draft exists and is next.
2. **Alarms notify nobody yet.** The actions draft is validated and waits for SNS.
3. **ECS containers do not log.** Floci drops `logConfiguration` from every task definition, so `/usms/ecs/enrolment` is empty; the committed JSON is correct.

Then one sentence on the emulator: the rest are APIs Floci does not implement, each with evidence the configuration is correct.

## 7:00 - 8:00 · What comes next, and questions

> "Already done for this checkpoint: the missing Lab 01 verifier. Next, in order: the bucket policy, alarm actions, self-healing for web-01, then EKS into the pipeline. Ordered by risk to students first."

![self-check before submission](../../screenshots/checkpoint-01/cp1-selfcheck.png)

**If something fails live:** the recorded run is `evidence/end-to-end.txt`, and every number in this script comes from it.

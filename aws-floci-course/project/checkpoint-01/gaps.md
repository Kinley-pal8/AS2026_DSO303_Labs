# USMS - gaps at Project Checkpoint 1, and what I would do next

Every verifier was run on 2026-12-04 (`inventory.txt`, "verification"). The result is **23 failures across 7 of the 13 verifiers, none of them unexplained**; the other 6, including the Lab 01 verifier written for this checkpoint, read `FAIL=0`. Section 1 accounts for each one. Section 2 lists what is not built at all, and Section 3 says what I would do next, in order.

## 1. Every verifier failure, with its cause and the evidence the configuration is right

| Lab | Result | Failing check | Cause | Evidence it is configured correctly |
|---|---|---|---|---|
| 01 | **37/0** (fixed at this checkpoint) | - | `scripts/utilities/verify-lab-01.sh` had been committed as an **empty file** since August, so Lab 01 was the only practical with no check | **written at this checkpoint**: 37 checks covering groups, users, memberships, the four policies (USMSDeveloperBase at v2), role trust and permissions, the instance profile, the Step 32 simulator, and Git hygiene. It checks that Lab 01's pieces are *present* rather than *exact*, because later labs add to them |
| 05 | 47/2 | `healthCheckGracePeriodSeconds is set` | Floci never stores the field, on `create-service` or `update-service` | the service was created with `--health-check-grace-period-seconds 60`; `notes/lab-05-notes.md` records the read-back as `None` |
| 05 | | `configs/lab-05.env has no empty values` | the same cause: the env file records the value Floci returns, `None` | as above |
| 06 | 39/3 | morning and evening scheduled actions exist; the floor ordering check | `put-scheduled-action` is `UnsupportedOperation` (with and without `--timezone`) | the exact commands are in `notes/lab-06-notes.md` Step 11 |
| 08 | 33/1 | `node group maxSize was raised to 6` | `update-nodegroup-config` fails inside Floci (an S3 error), and `list-updates` is empty | min 2 / max 4 / desired 2 read before and after; `notes/lab-08-notes.md` |
| 09 | 48/2 | `usms-deploy-role HAS a permissions boundary` | `put-role-permissions-boundary` exits 0 but `get-role` never shows the key | `simulate-principal-policy` against the boundary returns **explicitDeny** for the actions it should block (`notes/lab-09-notes.md`) |
| 09 | | `usms-web-01 requires IMDSv2` | `modify-instance-metadata-options` is `UnsupportedOperation` | recorded as the course Known Issue; the real-AWS command and its effect are in the notes |
| 11 | 43/3 | project source type is `CODEPIPELINE` | a `CODEPIPELINE`-source build never receives its input artifact here, so the project reads the same S3 key directly | the pipeline still starts it, and the artifact's `build-metadata.json` names the source version (`labs/lab-11-cicd/lab-11-cicd.md`, Step 19) |
| 11 | | project image is `standard:7.0` | `aws/codebuild/standard:7.0` cannot be pulled (pull access denied); the Known Issues workaround `python:3.12-slim` is used | builds succeed on the workaround image |
| 11 | | pipeline has 2 stages | **my change, not a defect**: Lab 12 added the Deploy stage, so it has 3 | `configs/lab-12.env` `USMS_PIPELINE_STAGES=3` |
| 12 | 44/1 | source type is still `CODEPIPELINE` | the same Lab 11 workaround, carried forward | as Lab 11 |
| 13 | 38/11 | 3 metric-filter checks | `put-metric-filter` / `describe-metric-filters` are unsupported | the filters are committed in `templates/lab-13-metric-filters.json` and applied by `usms-metric-filter-shim.sh`. `evidence/end-to-end.txt` stage 5b shows an upload becoming `NotifyCount` |
| 13 | | 2 `TreatMissingData` checks | `put-metric-alarm` accepts and **silently drops** `TreatMissingData` | the intended values are committed in `templates/lab-13-alarms.json`; the drop was found by comparing sent with stored |
| 13 | | 2 composite-alarm checks | `put-composite-alarm` is unsupported | `templates/lab-13-composite-alarm.json`, evaluated live by `usms-composite-eval.sh` (end-to-end stage 8) |
| 13 | | 4 dashboard checks | `put-dashboard` / `get-dashboard` are unsupported | the generated `templates/lab-13-dashboard.json`: 6 widgets, no overlaps, rendered live (end-to-end stage 9) |

Not a failure but restored before capture: **`usms-web-01` comes back stopped after every Floci restart**, so `verify-lab-03` read 35/1. I started it again (`36/0`). On real AWS a stopped instance stays stopped too. The real fix is an Auto Scaling group, not a manual start (Section 3).

## 2. What is not built, or is built but not observed

| Gap | Why it matters | Where it stands |
|---|---|---|
| **No bucket policy on `usms-student-data`, and no versioning** | access depends on identity policies alone; an overwritten or deleted transcript cannot be recovered | Lab 09 produced a 13-statement draft (`usms-bucket-policy-draft.sh`), deliberately not applied |
| **ECS containers do not log** | `/usms/ecs/enrolment` exists with retention, but no stream ever arrived | Floci drops `logConfiguration` from every task definition revision (Lab 04); the committed JSON is correct |
| **ECS cannot pull from ECR by its registry name** | the pipeline builds and pushes, but Floci starts tasks from the host's Docker cache | the ECR host name resolves to `::1`, so Docker insists on HTTPS. One `/etc/hosts` line would fix it; not applied, as it changes the host |
| **Alarms notify nobody** | an alarm with no action is a light nobody looks at | `outputs/lab-13-alarm-actions-draft.json` (Lab 13 Exercise 5) is validated and waiting for the SNS lab |
| **No tracing data** | the trace design (segments, subsegments, sampling rule) is validated as documents only | X-Ray is absent from this Floci build |
| **Blue/green is on paper** | Lab 12's CodeDeploy deployment group and appspec are validated with real ARNs, not executed | the CodePipeline ECS deploy provider is unavailable; deploys go through `floci-ecs-deploy.sh` |
| **The edge is simulated** | the two Lambda@Edge functions are tested with recorded events, not real viewer traffic | Lab 10, `usms-edge-simulate.sh` |
| **EKS is separate from the rest** | the EKS services do not share the ALB, the pipeline or the CloudWatch layer | Labs 07-08 ran on k3s behind Floci's EKS API |

## 3. What I would do next, in order

0. ~~Write `verify-lab-01.sh`.~~ **Done at this checkpoint** (37/0, above). It was the only practical with no automated check, and the most depended on.
1. **Apply the bucket policy and enable versioning on `usms-student-data`.** This is the highest-risk gap, because it is the students' data. The draft exists and its principals are derived, not typed. I would apply it, then re-run Lab 09's reachability matrix to prove nothing legitimate broke.
2. **Give the alarms somewhere to go** (the SNS lab): apply the actions draft, with only the composite paging.
3. **Replace manual restarts with self-healing:** an Auto Scaling group with a minimum of 1 behind `usms-web-01`, so a restart is not a human task.
4. **Bring EKS into the delivery and observability layers:** a second build project for the gateway image and Container Insights-style log shipping. Only then would I decide whether ECS and EKS should be consolidated, using the cost and operations data rather than taste.

The order is by risk to students first, then by how much each step reduces manual work.

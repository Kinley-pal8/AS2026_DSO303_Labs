# USMS - architecture at Project Checkpoint 1

**Student:** Kinley Palden (02230287) · **Course:** DSO303 · **Date:** 2026-12-02
**Environment:** Floci 1.7.0 (AWS emulator, account `000000000000`, `us-east-1`). Every resource named here exists in that account now; `inventory.txt` is the generated proof, and `evidence/end-to-end.txt` walks one request through it.

## 1. The system in one paragraph

USMS (the University Student Management System) is a set of student-facing services: enrolment, results, timetable, and transcript delivery. They run on three compute models chosen per workload: EC2 for the original web/database tier, ECS on Fargate for the enrolment API behind a load balancer, and EKS for the service mesh of enrolment, results and timetable behind a gateway. Transcripts are files in one S3 bucket. An upload invokes a Lambda function that records and announces the transcript, and a CloudFront distribution with two edge functions serves them to students. Code reaches the ECS service through a CodePipeline → CodeBuild → ECR pipeline. Everything writes into one observability layer of log groups with retention, custom metrics, and alarms that distinguish "slow" from "stopped". One IAM model with roles per service, a permissions boundary and audited security groups ties it together.

## 2. Diagram

```mermaid
flowchart LR
    subgraph IAM["identity (Lab 01, hardened Lab 09)"]
        R["14 usms-* roles · 16 USMS* policies\nUSMSPermissionsBoundary · break-glass role"]
    end
    subgraph NET["usms-vpc 10.0.0.0/16 (Lab 02)"]
        subgraph PUB["public-a / public-b"]
            ALB["usms-enrolment-alb :80\n(Lab 05)"]
            WEB["usms-web-01 / -02\n(Lab 03)"]
        end
        subgraph PRIV["private-a / private-b"]
            DB["usms-db-01 / -02\n(Lab 03)"]
            ECS["usms-ecs-cluster / usms-enrolment-svc\nFargate, target tracking + queue alarm\n(Labs 04-06)"]
        end
    end
    EKS["usms-eks-cluster, namespace usms\ngateway → enrolment / results / timetable\nHPA · PDB · ingress (Labs 07-08)"]
    S3["s3://usms-student-data\ntranscripts/*.json (Labs 01, 09, 10)"]
    NOT["usms-transcript-notifier\nalias live → v4 (Labs 10, 13)"]
    CF["CloudFront + usms-edge-viewer-request /\n-origin-response (Lab 10)"]
    PIPE["usms-enrolment-pipeline\nSource S3 → CodeBuild → ECR usms-enrolment\n(Labs 11-12)"]
    OBS["CloudWatch: 10 log groups with retention ·\nUSMS/Application metrics · alarms\n(Lab 13)"]
    ALB --> ECS
    WEB --> DB
    S3 -- "ObjectCreated, transcripts/ *.json" --> NOT
    CF --> S3
    PIPE -- "task definition revision" --> ECS
    NOT --> OBS
    ECS --> OBS
    PIPE --> OBS
    CF --> OBS
    R -. "assumed by every service" .- NOT
    R -.- ECS
    R -.- EKS
    R -.- PIPE
```

## 3. Components, and what each one references

The test of "one system" is that the parts name each other. Every arrow below is a configured reference, not a drawing.

| Layer | Resource (lab) | References / referenced by |
|---|---|---|
| Identity | 14 `usms-*` roles, 16 `USMS*` managed policies (01, 09) | `usms-lambda-exec-role` carries `USMSLambdaBasic` + `USMSObservabilityWrite`; `usms-deploy-role` is meant to sit under `USMSPermissionsBoundary`; `usms-breakglass-role` is the audited exception |
| Network | `usms-vpc` 10.0.0.0/16, 2 public + 2 private subnets in two AZs (02) | every EC2 instance, the ALB and the ECS tasks are placed in these subnets; security groups reference each other, not CIDRs: `usms-enrolment-sg` admits :80 only from the ALB's SG, `usms-db-sg` admits :5432 only from the app SG (audited and tightened in 09) |
| Compute - EC2 | `usms-web-01/02`, `usms-db-01/02` with `usms-ec2-app-profile` (03) | the instance profile is the `usms-ec2-app-role` from Lab 01 |
| Compute - ECS | `usms-ecs-cluster`, service `usms-enrolment-svc`, task definition `usms-enrolment` (04-06) | registered in target group `usms-enrolment-tg` behind `usms-enrolment-alb`; scaled by target tracking and the `usms-enrolment-queue-high` alarm; its committed task definition sends logs to `/usms/ecs/enrolment`, but Floci drops `logConfiguration` on register (Lab 04), so no container logs arrive here; revisions are produced by the pipeline (12) |
| Compute - EKS | `usms-eks-cluster`, 2 worker nodes, namespace `usms`: gateway, enrolment, results, timetable (07-08) | node and cluster roles from IAM; HPAs on enrolment and results, PDBs on enrolment and gateway; the gateway is a LoadBalancer Service |
| Storage | `usms-student-data` (transcripts) and `usms-pipeline-artifacts` (versioned) (01, 10, 11) | access is controlled by identity policies only - Lab 09's bucket policy is a reviewed draft, not applied (`gaps.md`); read by the notifier, the edge origin and `usms-transcripts-reader-role` (`USMSStudentDataReadOnly`); the bucket notification names `usms-transcript-notifier:live` |
| Functions | `usms-transcript-notifier` (Python 3.12, `live` → v4, tracing Active), two Node.js 20 edge functions (10, 13) | invoked by S3; writes `USMS_NOTIFY` lines to its log group and publishes `TranscriptsProcessed` |
| Delivery | `usms-enrolment-pipeline` (3 stages), `usms-enrolment-build`, `usms-results-build`, ECR `usms-enrolment` (11-12) | source is a zip in `usms-pipeline-artifacts`; the build pushes an image to ECR; a new `usms-enrolment` task definition revision points the ECS service at it |
| Observability | 10 log groups with 14/30-day retention, `USMS/Application` (6 metrics), 7 metric alarms, the composite rule and dashboard as committed documents (13) | fed by every compute layer above; the alarms watch the notifier's latency and its *absence* |

## 4. The end-to-end path this checkpoint demonstrates

One transcript, through six practicals (`evidence/end-to-end.txt`, stages 1-9 and 5b):

1. **Identity.** The CLI is the Floci root of account `000000000000`. The function's role carries exactly `USMSLambdaBasic` and `USMSObservabilityWrite`.
2. **Storage.** `head-bucket usms-student-data` succeeds.
3. **Trigger.** The bucket's notification sends `ObjectCreated` events for `transcripts/` + `.json` to `usms-transcript-notifier:live`.
4. **Compute.** `live` → version 4, Python 3.12, tracing Active, described as "instrumented + active tracing".
5. **Event.** A real `put-object` of a synthetic transcript causes S3 to invoke the function. Its log line names that exact key, with `"metric_published": true`. The emitter writes the structured `USMS_EVENT` line with a trace id.
6. **Logs → metrics → alarms → dashboard.** The log line is counted (`NotifyCount`) and its latency recorded (`TranscriptLagSeconds`). Both alarms and the composite read `OK`. The dashboard document renders all six widgets with the new values.

## 5. Decisions that make it one system, and their trade-offs

- **One bucket, one trigger, one alias.** S3 invokes `:live`, never `$LATEST`. A release moves the alias, and a rollback moves it back, without touching S3. The cost: Floci ignores qualifiers at invoke time (it always runs `$LATEST`), so on this build the alias is a recorded intent, proved per version by `CodeSha256`.
- **Three compute models, kept on purpose.** EC2 holds the stateful legacy tier, ECS the single enrolment API (one service, simple scaling), and EKS the multi-service mesh that needs HPA, PDB and ingress. I would not consolidate yet: the migration cost is real and each model was demonstrated working. Section 3 of `gaps.md` says when I would.
- **Least privilege with a ceiling.** Every service has its own role. A permissions boundary caps what a deploy role can grant itself, and a break-glass role exists for the one case it must be exceeded.
- **Observability designed around absence.** The alarm that matters most (`usms-notify-silence`) fires on *no* data. Retention is set on every group, because unbounded log storage is the bill.
- **Everything reproducible from the repository.** Request bodies are in `templates/`, policies in `policies/`, generated names in `configs/lab-NN.env`, and each lab has a verifier and a cleanup script.

## 6. What the emulator changes

Floci implements most of what USMS uses, and silently drops some of it. Where an API is missing (metric filters, composite alarms, dashboards, X-Ray, scheduled scaling, the CodePipeline ECS deploy action, IMDSv2), each lab used the course's documented substitute and labelled it. Every resulting verifier failure is listed with its cause in `gaps.md`. Nothing in this document claims a behaviour that was only configured and not observed.

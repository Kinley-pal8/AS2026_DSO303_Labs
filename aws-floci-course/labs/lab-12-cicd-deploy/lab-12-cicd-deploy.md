# AWS Practical Laboratory Report

**Student Name:** Kinley Palden

**Student ID:** 02230287

**Course:** DSO303

**Lab Number / Title:** Lab 12: Deploying to Amazon ECS from the Pipeline

**Date:** 2026-11-28

---

## 1. Aim / Objective

To finish the USMS delivery pipeline: turn Lab 11's build artifact into a container image in a private registry, and deliver it to the running ECS service. The work covers:

- creating a private ECR repository, authenticating Docker with a token on standard input, pushing an image, and reading its digest back;
- deriving a new task definition revision from the running one (describe, strip, register), changing only the image;
- versioning both pipeline IAM policies (create **and** set as default) and adding an ECS Deploy stage with get-modify-put, driven by `imagedefinitions.json`;
- deploying a release through the pipeline, proving the service moved, and rolling a bad release back by hand;
- specifying a blue/green deployment with CodeDeploy, and stating honestly that it was not performed.

---

## 2. Introduction

**Amazon Elastic Container Registry (ECR)** is AWS's private, IAM-authorised OCI image registry. A repository holds every build of one image. A **tag** (`r7`) is a movable name; a **digest** (`sha256:…`) is the content's hash and cannot move. Tags can be made immutable, images can be scanned on push, and lifecycle rules expire old images.

**Amazon ECS** runs those images as tasks described by an immutable, numbered **task definition**. A service keeps a desired number of tasks running, and changing the service's task definition starts a **rolling deployment**, guarded by a circuit breaker that rolls back when new tasks cannot start.

**CodePipeline's ECS deploy action** connects the two. It reads `imagedefinitions.json` from the build artifact, copies the service's current task definition with the new image, registers it, and updates the service.

This matters because it is the last step between a reviewed change and production. Every link (source version, build, image digest, revision) is evidence of what is running, and every weak link (a mutable tag, an unscoped permission) is a way for something unreviewed to run.

This lab ran on **Floci 1.7.0**, deploy **path A**. ECR, ECS and Docker all work, and ECS tasks are real containers. Several emulator gaps forced workarounds:
- a plain-HTTP registry that Docker refuses under its ECR host name;
- a registry path the ECR API reads differently;
- `update-service` changing the record without replacing tasks;
- **no CodePipeline ECS deploy provider** (the course's Known Issue).

Each is documented with what it proves and does not prove.

---

## 3. Use Case

Every containerised service delivered continuously works like this:
- web and mobile backends on ECS or EKS;
- internal APIs;
- batch workers.

A merge produces an image, the image is pushed under a release tag, and the pipeline deploys it to staging and then production, with an automatic or one-call rollback. Regulated organisations add the audit half: proving which commit is running, which is why digests and versioned sources matter.

For USMS, the enrolment service has run Lab 04's placeholder nginx image since it was created. After this lab it runs **its own image**, built from Lab 11's source tree with its release (`r7`) inside it, delivered by revision. A bad release (`r8`, never pushed) can be rolled back by pointing the service at the previous revision.

---

## 4. System Architecture / Design

```mermaid
flowchart TB
    SRC["labs/lab-11-cicd/app/\nsrc, config, tests, buildspec.yml\nDockerfile + .dockerignore (Step 7)"]
    subgraph S3["s3://usms-pipeline-artifacts (versioned)"]
        ZIP["source/usms-enrolment-src.zip\nr7 = version 11eb5330..."]
        ART["usms-enrolment-build-3.zip\nimagedefinitions.json -> ...usms-enrolment:r7"]
    end
    subgraph CP["usms-enrolment-pipeline (role usms-codepipeline-role, USMSCodePipelineBase v3)"]
        S1["Source (S3)"] --> S2["Build (CodeBuild)\nUSMSCodeBuildBase v2"] --> S3D["Deploy (ECS)\nFloci: provider unavailable"]
    end
    subgraph ECR["ECR usms-enrolment  (registry:2 sibling container, :5100)"]
        IMG["r6 sha256:eae7dc82...\nr7 sha256:1b0e248a...\nr7-alt (Ex 1), r7-local-... (Ex 2)"]
    end
    DEP["floci-ecs-deploy.sh <execution>\n1 read imagedefinitions.json\n2-3 describe, strip, swap image, register\n4 update-service\nE1 seed daemon from registry by digest\nE2 replace tasks"]
    subgraph ECS["usms-ecs-cluster / usms-enrolment-svc"]
        TD["usms-enrolment :3 r6 (by hand) | :4 r7 | :5 r8 INACTIVE | :6 r7 (current)"]
        T["2 tasks: GET / -> release: r7, healthz ok"]
    end
    subgraph BG["Blue/green scaffolding (Ex 3, not executed)"]
        TG["usms-enrolment-tg (80) / usms-enrolment-tg-green (test listener 8080)"]
    end
    SRC -- "pack + put-object" --> ZIP --> S1
    S2 --> ART
    SRC -- "docker build (by hand: no Docker in CodeBuild)" --> IMG
    ART --> DEP
    S3D -. "Known Issue" .-> DEP
    DEP --> TD --> T
    IMG -- "by digest" --> T
    T --- TG
```

*Image Source: Mermaid diagram authored for this report from the lab's Section 5 architecture, with the emulator workarounds drawn as the paths they actually took.*

---

## 5. Implementation Procedure

All commands were run with AWS CLI v2 against Floci from `aws-floci-course/`, continuing from Lab 11, and every lab command under `bash`. Heredoc files were reproduced from the lab text exactly by an extractor.

<br>

#### Step 1: Start Floci and read what Lab 11 left

Floci was up, with five storage-check sections `[ok]`, and `whoami` reported account `000000000000`. Lab 11's readiness file was read:
- the two-stage pipeline, the last execution, and the artifact key;
- `imagedefinitions.json` (container `enrolment-api`, placeholder image);
- the service on `usms-enrolment:2`;
- the policy gap for the results log group.

![Step 1 screenshot](../../screenshots/lab12/s1.png)

<br>

#### Step 2: Source every earlier lab's environment

All eleven env files were `sourced`, and nothing read `MISSING`. The container is `enrolment-api` and the pipeline `usms-enrolment-pipeline`.

![Step 2 screenshot](../../screenshots/lab12/s2.png)

<br>

#### Step 3: Probe the deployment surface (Checkpoint 1)

Docker, ECR (create, read back, delete) and ECS all answered, and so did **CodeDeploy**: **PATH A**. The probe's `repositoryUri` is `000000000000.dkr.ecr.us-east-1.localhost:5100/…`. That registry host is always derived from the API in this lab and never typed.

![Step 3 screenshot](../../screenshots/lab12/s3.png)

<br>

#### Step 4: Publish the ECR port range

After the backup and the uncommenting sed, `floci-up.sh` recreated the container and it **failed to start**: `Bind for 0.0.0.0:5100 failed: port is already allocated`. The probe had already started Floci's registry as a **sibling container** (`floci-floci-course-ecr-registry`, `registry:2`), which publishes 5100 itself. So the step is unnecessary and harmful on this build. `docker-compose.yml` was restored from the backup and has no change to commit. A read-back confirmed the recreate lost nothing (the service is `ACTIVE`, the pipeline has 2 stages, 3 buckets), and `usms-web-01` was started again.

![Step 4 screenshot](../../screenshots/lab12/s4.png)

<br>

#### Step 5: Create the ECR repository

`usms-enrolment` was created with `MUTABLE` tags, `scanOnPush true` and `AES256`. `${ECR_URI%%/*}` gives the registry host `000000000000.dkr.ecr.us-east-1.localhost:5100`.

![Step 5 screenshot](../../screenshots/lab12/s5.png)

<br>

#### Step 6: Authenticate Docker (Checkpoint 2)

`aws ecr get-login-password | docker login --username AWS --password-stdin` printed **`Login Succeeded`**, with the token passed only through the pipe. Docker's warning about the unencrypted `~/.docker/config.json` is the truth about where the reference is kept.

![Step 6 screenshot](../../screenshots/lab12/s6.png)

<br>

#### Step 7: The Dockerfile

`FROM nginx:1.27-alpine`, `COPY dist/`, `EXPOSE 80`. The `.dockerignore` excludes the source, config, tests and buildspec. The image ships what the build produced, not what the build consumed.

![Step 7 screenshot](../../screenshots/lab12/s7.png)

<br>

#### Step 8: Build and push by hand

`VERSION` went to `r6` and the local build passed its smoke tests (`release r6`), then `docker build` and `tag`. **The push failed: `http: server gave HTTP response to HTTPS client`.** The registry speaks plain HTTP, and Docker allows that only for `localhost` and `127.0.0.0/8`. This host name resolves to **`::1`**.

The lab's fix (`insecure-registries` plus a Docker restart) needs `sudo` and would restart every container on the machine, so instead I pushed to **the same registry** as `localhost:5100`. A push under the bare repository name was invisible to `describe-images`: Floci's registry log showed its ECR API reading `/v2/000000000000/us-east-1/usms-enrolment/`. `scripts/utilities/floci-ecr-push.sh` derives that path and pushes there. The manifest digest was **`sha256:eae7dc82…`**.

![Step 8 screenshot](../../screenshots/lab12/s8.png)

<br>

#### Step 9: Prove the image is in the registry (Checkpoint 3)

`describe-images` shows `r6` with the push's own digest (Floci reports its size as 0), recorded in `outputs/lab-12-image-digest.txt`. Every local name was then deleted (`no local copy remains`), and the image was **pulled back by digest**: `…/usms-enrolment@sha256:eae7dc82…`, from the same registry under its `localhost` name.

![Step 9 screenshot](../../screenshots/lab12/s9.png)

<br>

#### Step 10: Derive revision 3

`describe-task-definition` of revision 2 was saved. Its four read-only fields present (`taskDefinitionArn`, `revision`, `status`, `compatibilities`) were stripped, and the image of the container **named** `enrolment-api` was replaced. The template had 0 unexpanded `$`. **`usms-enrolment:3`** reads cpu 256, memory 1024, both roles, and the ECR image `:r6`. There is no health check, because revisions 1 and 2 have none in this account either.

![Step 10 screenshot](../../screenshots/lab12/s10.png)

<br>

#### Step 11: Deploy revision 3 by hand (Checkpoint 4)

`usms-ecs-watch.sh` reported **settled, 2/2 running, COMPLETED on `:3`** within one poll. But the two task containers were still the **revision-2 placeholder** ("Welcome to nginx!"), created by Floci's restart before the update: `update-service` and `--force-new-deployment` change the record and replace nothing. Stopping one task made Floci relaunch it on `:3`, and the pull of `…/usms-enrolment:r6` **failed the same HTTPS way**. That is a `CannotPullContainerError`, observed, with the service at 1/2 and no event.

![Step 11 screenshot](../../screenshots/lab12/s11.png)

<br>

#### Step 12: Version 2 of `USMSCodeBuildBase` (Checkpoint 5)

v2 adds `ecr:GetAuthorizationToken` on `*` (registry-wide, nothing to scope) and the eight push/pull actions on **one repository ARN**. It also adds the **results build's log group**, closing the gap Lab 11 Exercise 1 found. It was created **and set as default** (`v2 True`, `v1 False`). The simulator gives:
- push to `usms-enrolment`: **allowed**;
- push to `usms-results`: **implicitDeny**;
- the results log group: **allowed**;
- student data: **explicitDeny**.

For the "Your turn", my v2 pipeline draft has five statements and scopes the ECS calls to the family (the notes compare it with Step 15).

![Step 12 screenshot](../../screenshots/lab12/s12.png)

<br>

#### Step 13: Let the build run Docker

`privilegedMode true` and `IMAGE_REPO_URI` (the repository URI) were set, keeping all four environment variables. The committed template names `standard:7.0`, while the live update uses Lab 11's `python:3.12-slim`. The role is unchanged, and the source is `S3` (Lab 11's Floci workaround).

![Step 13 screenshot](../../screenshots/lab12/s13.png)

<br>

#### Step 14: Extend the buildspec (Checkpoint 6)

The lab rewrites the file from scratch, which would discard Lab 11's exercises, so I **merged** its additions instead (24 lines, with the old file kept as `buildspec.yml.lab08a`):
- the `IMAGE_REPO_URI` default;
- the guarded registry login;
- the guarded `docker build`/`push`;
- `imageUri` in the metadata;
- `imagedefinitions.json` naming `${IMAGE_REPO_URI}:<release>`.

The eighth smoke assertion already existed (Lab 11 Exercise 5), and the lab's patch script said so. Run locally with the ECR URI, the guard built the image, the push hit the HTTPS refusal, and the guard continued: **8 smoke tests ok**, `imagedefinitions.json` → `…/usms-enrolment:r6`. The source was uploaded and the pipeline was not started.

![Step 14 screenshot](../../screenshots/lab12/s14.png)

<br>

#### Step 15: Version 2 of `USMSCodePipelineBase`

There are six statements, three unchanged: `UpdateService` on **one service ARN**, task definitions on `*`, and `PassRole` of the two ECS roles to **`ecs-tasks.amazonaws.com`** only. The simulator gives:
- the task role to `ecs-tasks`: **allowed**;
- the task role to `ecs`: **implicitDeny**;
- the EC2 role to `ecs-tasks`: **implicitDeny**;
- updating another service: **implicitDeny**.

![Step 15 screenshot](../../screenshots/lab12/s15.png)

<br>

#### Step 16: Add the Deploy stage (Checkpoint 7)

After reading the danger admonition: `get-pipeline --query pipeline`, so `metadata` was dropped, showed `['Source', 'Build']`. The paranoid surgery script appended Deploy, and `update-pipeline` returned **3 stages, version 2**. The `Input` column reads `None → SourceOutput → BuildOutput`, which is the data flow. For the "Your turn", Deploy reading `SourceOutput` would look for `imagedefinitions.json` in the source zip and fail **in Deploy**, although the mistake is in the wiring.

![Step 16 screenshot](../../screenshots/lab12/s16.png)

<br>

#### Step 17: Run it end to end (Checkpoint 8)

The build container has no Docker, so as the lab instructs `r7` was built and pushed by hand first (`sha256:1b0e248a…`). The source went to `r7` and execution `b895c8ca…` ran: **Source and Build succeeded, and Deploy failed with `Provider ECS is not available in Floci CodePipeline`**, the Known Issue.

The Known Issues page's manual route, scripted as `floci-ecs-deploy.sh <execution>`, then did the action's four steps from **that execution's** artifact:
1. read `imagedefinitions.json` from it (→ `:r7`);
2. derive a revision from `:3`, changing only the image;
3. register **`usms-enrolment:4`**;
4. `update-service` to it.

Two emulator steps followed: seed the shared daemon **from the registry by digest**, and replace the old tasks. The three proofs:
- the revision went from **`:3` to `:4`**;
- the image is **`:r7`**;
- cpu, memory and roles are unchanged.

Inside both running containers, `GET /` returned **`release: r7`** and `healthz` returned **`ok`**.

![Step 17 screenshot](../../screenshots/lab12/s17.png)

<br>

#### Step 18: The rollback drill (Checkpoint 9)

`r8` was never pushed. The pipeline's build produced an artifact naming `:r8`, and the same deploy registered **`:5`**, with nothing seeded because `r8` is not in the registry.

My first attempt stopped a task that `list-tasks` returned first, but it was **long stopped**, so the record read **`:5` COMPLETED 2/2** while both containers served `r7`. The redo stopped **one running** task, to mimic a rolling deployment: its replacement **failed to pull `…:r8`**, while the other kept serving `r7`. ECS showed **no event and no failed rollout state**. Rollback was `update-service` to `:4`, after which both containers served `r7`. For the "Your turn", **revision 5 was deregistered**: it is `INACTIVE` and still describable.

![Step 18 screenshot](../../screenshots/lab12/s18.png)

<br>

#### Step 19: Blue/green with CodeDeploy, on paper (Checkpoint 10)

`lab-12-appspec.yaml` parses (container `enrolment-api`, port 80, five hooks). The deployment group document is valid JSON, naming two target groups and two listeners (placeholders until Exercise 3). The `imageDetail.json` object form was shown alongside. The service's deployment controller is untouched (`null` = ECS). Nothing was executed.

![Step 19 screenshot](../../screenshots/lab12/s19.png)

<br>

#### Step 20: `configs/lab-12.env`

**26 exports, all populated**: tag `r7`, digest `sha256:1b0e248a…`, 3 stages, both policies past v1, path A. Floci returns INACTIVE revisions from `describe-task-definition <family>` and ignores `--sort DESC`, so the re-runnable writer takes the **numeric maximum of the ACTIVE list** for the pipeline's revision (now `:6`, after Exercise 4).

![Step 20 screenshot](../../screenshots/lab12/s20.png)

<br>

#### Step 21: Commit

`docker-compose.yml.bak-*` is now git-ignored. `docker-compose.yml` is **unchanged** (Step 4 was reverted), so it is not staged. Nothing under `outputs/`, no `.zip` and no `dist/` appears in `git status`, and the two live-state snapshots are deliberately not staged.

![Step 21 screenshot](../../screenshots/lab12/s21.png)
![Step 21 git log](../../screenshots/lab12/s21b.png)

<br>

#### Section 8.1: `verify-lab-12.sh`

**`PASS=44 FAIL=1`.** I made two edits, each commented:
- the `.gitkeep` exclusion (the same defect as Labs 08 to 11);
- "pipeline policy default is v2" now accepts v2 or later, because Exercise 4's v3 is the scoped successor.

The remaining failure, "source type is still CODEPIPELINE", is Lab 11's Floci workaround, left visible.

![Section 8.1 screenshot](../../screenshots/lab12/s22.png)

<br>

#### Section 8.2 and Section 16: cleanup script, restart, archive

`lab-12-cleanup.sh` passes `bash -n` and was **not run**. It needs `DELETE USMS DEPLOY STAGE`. It returns the service to `:2`, removes the Deploy stage with get-modify-put, deregisters revisions 3 to 5, deletes the repository, and reverts both policies.

With Floci stopped, the data was archived (`~/floci-data-lab-12.tar.gz`, 47 MB with the registry). After the restart and `usms-web-01` restarting, Labs 02 to 12 read **36/0, 36/0, 39/0, 47/2, 39/3, 48/2, 51/0, 43/3, 44/1**. Lab 11's third failure is "pipeline has 2 stages", which this lab changed on purpose. The service came back on `:6` with both containers serving `r7`.

![Section 8.2 screenshot](../../screenshots/lab12/s23.png)

<br>

#### Independent exercises

All five are documented in `labs/lab-12-cicd-deploy/exercises.md`:

1. **`r7-alt`** on Lab 04's base. `describe-images` reports 0 for every image, so sizes came from the registry's manifests:
   - **compressed in the registry:** 21.0 MB against 26.1 MB, 9 layers each;
   - **uncompressed in the local daemon:** 73.6 MB against 92.8 MB.

   The difference is compression (registry against daemon) and the base itself: nginx 1.27.5 on Alpine 3.21 against nginx 1.30.5 on Alpine 3.24.
2. **`IMMUTABLE` was set, and a push of different bytes still moved the tag**, so Floci does not enforce it (`ecr put-image` is unsupported). The buildspec gained **`IMAGE_TAG_MODE=unique`**: `<release>-<build number>-<UTC timestamp>`, because Floci reused build number 1. Its tag was pushed and is deployable. The repository was set back to `MUTABLE`, with the reason recorded.
3. **Blue/green scaffolding:**
   - `usms-enrolment-tg-green`, with settings read from blue and matching row for row;
   - a **test listener on 8080**, with the security group deliberately not opened to the internet;
   - the deployment group document with **0 placeholders**.

   It would still be blocked by a missing `usms-codedeploy-role` and the service's `ECS` controller, which was not changed.
4. **Pipeline policy v3** draws on AWS's Service Authorization Reference: `RegisterTaskDefinition` **can** be scoped (`task-definition*`), with `ecs:privileged`, `ecs:task-cpu` and `ecs:task-memory`, and `UpdateService` takes `ecs:task-definition`. v3 denies other families, privileged mode, oversized tasks and repointing the service elsewhere (simulated, v2 against v3). An execution ran under it and the deploy succeeded (`:6`). **The core hole (any image, run as a task role that can read student data) cannot be closed with IAM**, because no key sees the image. That control belongs to image provenance and the task role's own scope.
5. **`outputs/lab-12-release-evidence.md`** traces r7 from command output alone: source version `11eb5330…` (`VERSION r7`) → execution `55c44d64…` → build `:3` → artifact → revision `:6` → digest → containers serving `r7`. **Retagging `r7` to the `r6` bytes** broke exactly one link, *which bytes revision 6 runs*, while every record still said `r7`. Only the push-time digest ledger revealed it. `r7` was then restored.

![Exercise 1](../../screenshots/lab12/ex1.png)
![Exercise 2](../../screenshots/lab12/ex2.png)
![Exercise 3](../../screenshots/lab12/ex3.png)
![Exercise 4](../../screenshots/lab12/ex4.png)
![Exercise 5](../../screenshots/lab12/ex5.png)

---

## 6. Results and Evidence

### 6.1 CLI Output

**Screenshot 1: pushed, deleted locally, pulled back by digest (Checkpoint 3, Step 9)**

![Checkpoint 3](../../screenshots/lab12/s9.png)

*Image Source: `aws-floci-course/screenshots/lab12/s9.png`*

<br>

**Screenshot 2: the settled record and what the containers really served (Step 11)**

![Step 11](../../screenshots/lab12/s11.png)

*Image Source: `aws-floci-course/screenshots/lab12/s11.png`*

<br>

**Screenshot 3: the pipeline's build deployed, revision 3 → 4, containers serving r7 (Checkpoint 8, Step 17)**

![Checkpoint 8](../../screenshots/lab12/s17.png)

*Image Source: `aws-floci-course/screenshots/lab12/s17.png`*

<br>

**Screenshot 4: an unpullable release, and the rollback (Checkpoint 9, Step 18)**

![Checkpoint 9](../../screenshots/lab12/s18.png)

*Image Source: `aws-floci-course/screenshots/lab12/s18.png`*

<br>

**Screenshot 5: `verify-lab-12.sh` at `PASS=44 FAIL=1` (Section 8.1)**

![verify-lab-12](../../screenshots/lab12/s22.png)

*Image Source: `aws-floci-course/screenshots/lab12/s22.png`*

<br>

All screenshots referenced in Section 5 are stored in `aws-floci-course/screenshots/lab12/`.

### 6.2 AWS Console Verification

Not applicable. Floci is a CLI-only emulator with no web console.

---

## 7. Analysis and Discussion

The service now runs USMS's own image, built from the source tree with its release inside it. Every link from the S3 source version to the running container can be shown from command output, and a bad release was rolled back by naming the previous revision. Labs 02 to 10 are unchanged, and everything survived a restart.

**Observed, recorded, conceptual.**
- **Observed:**
  - the registry round trip by digest;
  - revisions derived with one field changed;
  - containers serving `r7`, read from inside them;
  - Source and Build stages running;
  - a failed pull with no signal from ECS;
  - the rollback;
  - the blue/green target group and listener;
  - v2 and v3 evaluated by the simulator.
- **Recorded:**
  - the managed Deploy stage, which on Floci is the scripted equivalent;
  - the circuit breaker, service events and `rolloutState`;
  - IAM enforcement;
  - tag immutability and scan-on-push.
- **Conceptual:** CodeDeploy blue/green, which was specified, not performed.

**The central finding is again about the record against reality.** Floci reported *settled, 2/2 running, COMPLETED* three times while the containers were running something else:
- after the first `update-service`;
- after `--force-new-deployment`;
- after the drill's no-op stop.

The only trustworthy read-back was the container's own `GET /`, which is the Known Issues page's own advice: "a revision number alone does not prove the release is serving".

The lab's lessons about digests and tags became concrete. A retag moved no record and changed what the next task would run. And the local build's re-tagging of a cached image showed that "which bytes run" is only as trustworthy as the place an image is fetched from.

Issues encountered and how each was resolved:

- **The Step 4 port collision:** the compose change was reverted from its backup and the recreate verified.
- **HTTPS refusal for the ECR host name:** pushed to the same registry via `localhost`. I did not reconfigure the host daemon, which would need `sudo` and a Docker restart.
- **ECR API reading a namespaced path:** `floci-ecr-push.sh`.
- **ECS tasks unable to pull and never replaced:** seed by digest and replace tasks, in `floci-ecs-deploy.sh`.
- **No ECS deploy provider:** the Known Issues manual deploy, scripted from the execution's own artifact.
- **The Step 14 rewrite would lose Lab 11's work:** merged instead.
- **`list-tasks` returning stopped tasks:** `--desired-status RUNNING`.
- **INACTIVE revisions and the ignored sort:** the numeric maximum of the ACTIVE list.
- **Immutability not enforced:** tested, recorded, and the repository reverted with a reason.
- **The `.gitkeep` verifier defect, and the v2 check against Exercise 4's v3:** both edited with comments.
- **`floci snapshot` HTTP 400 and restarts stopping `usms-web-01`:** archived, then the instance restarted.

---

## 8. Reflection

**1. What did you learn about this AWS service?**

That deployment is a chain of immutable records joined by a few mutable pointers, and the pointers are where things go wrong:
- **the records:** S3 versions, execution records, build records, task definition revisions and image digests;
- **the pointers:** the service's current revision, the tag, and the policy's default version.

The ECS deploy action changes one field of a copy of the running revision. That makes deploys safe and also limited: environment variables, memory and the deployment controller cannot travel through it. I also learned to read IAM's authorisation reference before trusting a lab's claim about what can be scoped. `RegisterTaskDefinition` can be scoped, and the lab said it could not.

**2. What challenges did you encounter?**

The emulator answered "success" in ways that were false:
- a settled service whose containers were stale;
- a rollout `COMPLETED` on a revision whose tasks could not start;
- an IMMUTABLE tag that moved;
- an ECR API blind to pushed images until the path matched.

Each needed a second read-back path: the container itself, the registry's own API, Floci's log. The other challenge was keeping the workarounds honest: each emulator-only step is labelled where it runs, and the verifier still shows the failure the workaround causes.

**3. How would you apply this service in a real-world cloud environment?**

I would:
- deploy by **digest**, written into `imagedefinitions.json` by the build;
- keep repositories IMMUTABLE with unique per-build tags;
- scope the deploy role's `RegisterTaskDefinition` to the family and forbid privileged mode;
- keep task roles minimal, because the deploy role can always run code as them;
- sign images and verify them before deploying;
- put a blue/green or canary stage with alarm-based rollback in front of production, because the circuit breaker only catches tasks that fail to start;
- record the commit hash in every artifact.

**4. What additional concepts or features would you like to explore?**

ECR image signing with AWS Signer and ECS signature verification, ECR lifecycle and replication rules, enhanced scanning with Inspector, CodeDeploy ECS blue/green with canary configurations and CloudWatch alarm rollback, ECS deployment alarms, task definition management through CloudFormation or CDK (the next lab), and SBOM generation in the build.

---

## 9. Conclusion

The objectives were achieved on deploy path A, with the managed Deploy stage replaced by its documented manual equivalent on this build:

- `usms-enrolment` holds `r6` and `r7`, pushed, read back and pulled **by digest**, with the registry host always derived from the API;
- revisions 3, 4 and 6 were derived from the running one with only the image changed, and the service runs `:6`, whose containers serve **release r7**;
- `USMSCodeBuildBase` and `USMSCodePipelineBase` were versioned and set as default (the pipeline policy is now at v3, scoped further than the lab's v2);
- the pipeline has three stages, and its build output was deployed and proven; a release with an unpullable image was rolled back by hand;
- a blue/green deployment was specified, scaffolded and validated, and explicitly not performed;
- `configs/lab-12.env` has 26 exports, `verify-lab-12.sh` is at 44/1 with its failure explained, and Labs 02 to 10 are unchanged.

Key concepts learned:
- tags against digests, and mutable against immutable;
- the build context and `.dockerignore`;
- describe, strip, register;
- the deploy action's four steps and their limits;
- rolling deployments, the circuit breaker and what it misses;
- policy versions and defaults;
- the second `iam:PassRole`, and what IAM can and cannot express about a task definition;
- replace-only APIs;
- blue/green's two target groups and two listeners.

Skills developed include proving a deployment from inside the running container, building an evidence chain an auditor can follow, and separating what an emulator recorded from what it did.

---

## 10. Appendix

| Item | Path |
|---|---|
| Image definition | `aws-floci-course/labs/lab-11-cicd/app/Dockerfile`, `.dockerignore` |
| Buildspec (merged) and its previous version | `aws-floci-course/labs/lab-11-cicd/app/buildspec.yml`, `buildspec.yml.lab08a` |
| Policy documents | `aws-floci-course/policies/usms-codebuild-policy-v2.json`, `usms-codepipeline-policy-v2.json`, `usms-codepipeline-policy-v3.json` (Exercise 4) |
| My pre-Step-15 policy draft | `aws-floci-course/notes/lab-12-my-pipeline-policy.json` |
| Request bodies | `aws-floci-course/templates/lab-12-taskdef-v3.json`, `lab-12-codebuild-update.json`, `lab-12-pipeline.json`, `lab-12-appspec.yaml`, `lab-12-codedeploy-deployment-group.json` |
| Generated names and values | `aws-floci-course/configs/lab-12.env` (26 exports) |
| Scripts | `aws-floci-course/scripts/utilities/deploy-support-probe.sh`, `usms-ecs-watch.sh`, `verify-lab-12.sh`; Floci workarounds `floci-ecr-push.sh`, `floci-ecs-deploy.sh` |
| Cleanup script (not run) | `aws-floci-course/scripts/cleanup/lab-12-cleanup.sh` |
| Exercises write-up | `aws-floci-course/labs/lab-12-cicd-deploy/exercises.md` |
| Notes, workarounds, review questions | `aws-floci-course/notes/lab-12-notes.md` |
| Evidence files (git-ignored) | `aws-floci-course/outputs/lab-12-*`, including `lab-12-image-digest.txt`, `lab-12-deploy-evidence.txt`, `lab-12-release-evidence.md` |
| Floci data archive | `~/floci-data-lab-12.tar.gz` (outside the repository) |
| All screenshots | `aws-floci-course/screenshots/lab12/` |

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

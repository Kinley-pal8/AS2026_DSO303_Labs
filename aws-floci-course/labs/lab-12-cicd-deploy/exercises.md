# Lab 12 - Independent Exercises

Floci 1.7.0, deploy path A, with the workarounds in `notes/lab-12-notes.md`:
- images are pushed with `floci-ecr-push.sh`;
- deploys go through `floci-ecs-deploy.sh` (the Deploy stage's provider is unavailable);
- `describe-images` reports every size as 0.

Evidence is in `outputs/lab-12-ex*.txt` and `outputs/lab-12-release-evidence.md` (git-ignored); the screenshots are `screenshots/lab12/ex1.png` to `ex5.png`.

---

## Exercise 1 - Basic: a second base image, and a smaller one

The same `dist/` (release r7, `VERSION` untouched) was built on Lab 04's base, `public.ecr.aws/nginx/nginx:stable-alpine`. The Dockerfile's `FROM` was rewritten through a pipe into `docker build -f -`, so the committed Dockerfile is unchanged. It was pushed as **`r7-alt`** and not deployed.

| | `r7` (nginx:1.27-alpine) | `r7-alt` (public.ecr.aws/nginx/nginx:stable-alpine) |
|---|---|---|
| `describe-images` `imageSizeInBytes` | **0** | **0** |
| registry manifest, sum of compressed layers | **21.0 MB**, 9 layers | **26.1 MB**, 9 layers |
| local daemon (`docker images`) | 73.6 MB | 92.8 MB |
| `docker history` entries | 21 | 22 |
| manifest digest | `sha256:1b0e248a…` | `sha256:68e244b7…` |

**`describe-images` was not usable for sizes**: Floci reports 0 for every image. So I read the registry's own manifests (`/v2/000000000000/us-east-1/usms-enrolment/manifests/<tag>`, following the OCI index to the amd64 manifest) and summed the layer sizes. That is the number real ECR's `imageSizeInBytes` reports.

**Why the two measurements differ** (about 21 MB against 74 MB for the same image):
- **Compression.** The registry stores and reports **compressed** layer blobs, while the local daemon reports the **uncompressed** filesystem it has unpacked. Text, Alpine's binaries and nginx's modules compress about 3.5:1. That is most of the difference.
- **Shared layers.** `docker images` counts every layer of the image, including those shared with other local images, while a registry reports each layer once per manifest.
- **History entries.** `docker history` lists every Dockerfile step, including metadata-only ones (`EXPOSE`, `CMD`, `LABEL`) that create no filesystem layer. That is why it shows 21 entries for 9 real layers.

**What the 5 MB compressed difference consists of.** Both images are nginx on Alpine with the same 45 KB `COPY dist/` layer on top. The difference is entirely in the **base image**, as checked with `nginx -v` and `/etc/alpine-release` in each base:

| | nginx | Alpine | dynamic modules |
|---|---|---|---|
| `nginx:1.27-alpine` | 1.27.5 | 3.21.3 | 12 |
| `stable-alpine` on ECR Public | **1.30.5** | **3.24.2** | **14** |

The newer release, newer OS packages and two more modules account for 92.8 MB uncompressed against 73.6 MB. The application layer is identical in both. Choosing a base image is mostly choosing what you inherit, both in bytes and in CVEs.

---

## Exercise 2 - Intermediate: argue for immutable tags, then implement it

**`aws ecr put-image-tag-mutability … IMMUTABLE`** succeeded and read back `IMMUTABLE`. Then:

1. **Re-pushing `r7` with identical bytes** succeeded with the same digest. Real ECR would answer `ImageAlreadyExistsException` for the same tag and digest; an identical re-push is not a mutation.
2. **Pushing different bytes to an existing tag** (the `r6` image as `r7-alt`) **moved the tag**: `r7-alt` went from `sha256:68e244b7…` to `sha256:eae7dc82…`. **Floci does not enforce immutability.** The push goes straight to the `registry:2` container, which Floci's ECR API stores settings for but never sees. `aws ecr put-image`, the API real ECR enforces on, is `UnsupportedOperation` here.

Real ECR would have rejected step 2 with `ImageTagAlreadyExistsException`. `r7-alt` was restored to its own bytes by pulling its original digest back from the registry.

**The buildspec change** is `IMAGE_TAG_MODE` (default `release`). In `unique` mode the image tag becomes

```text
<release>-<CODEBUILD_BUILD_NUMBER, or "local">-<UTC timestamp to the second>
```

and the same `IMAGE_TAG` flows into `docker build`/`push`, `build-metadata.json`'s `imageUri`, and `imagedefinitions.json`. So the file always names the tag the build pushed.
- **Why not the build number alone:** Floci restarted its build counter after a restart, so `usms-enrolment-build:1` was used twice in this lab. On real AWS `CODEBUILD_BUILD_NUMBER` is unique per project, and the timestamp is then belt and braces.
- **The local runner** sets neither variable, so its fallback is `local-<timestamp>`.

Tested:
- two local builds gave `r7-local-20261127184959` and `r7-local-20261127185006`;
- the second was built, pushed to the IMMUTABLE repository, and appears in `describe-images`, so the `imagedefinitions.json` it produced is **deployable**: it names a tag that exists;
- default mode still gives `r7`.

**The decision: set back to `MUTABLE`, deliberately.**
- **The release tags are the deploy contract here.** On this build CodeBuild has no Docker, so release tags (`r6`, `r7`) are pushed by hand, and Steps 17 and 18 and Exercise 5 use them.
- **`IMMUTABLE` here would claim a protection that does not exist**, because Floci does not enforce it.

`configs/lab-12.env` records `MUTABLE` so a later lab is not surprised. On real AWS I would keep **IMMUTABLE with `IMAGE_TAG_MODE=unique` as the default**.

**What immutable tags buy:** a tag becomes as trustworthy as a digest. `r7` means one set of bytes forever, so a task definition naming a tag can no longer be silently re-pointed (Exercise 5's attack). Audits and rollbacks can also trust tag names.

**What they cost:**
- every build needs a unique tag, so "latest" or "stable" convenience tags are impossible;
- a broken push cannot be fixed by re-pushing, only by publishing a new tag;
- tags accumulate, so lifecycle rules become necessary.

---

## Exercise 3 - Problem solving: build the blue/green scaffolding

- **`usms-enrolment-tg-green`** was created with settings **read from** `usms-enrolment-tg`, not retyped: HTTP:80, target type `ip`, the same VPC, health check HTTP `/` on the traffic port, matcher 200, 30 s interval, 2/2 thresholds and a 5 s timeout. The two target groups match row for row.
- **A test listener on port 8080** of `usms-enrolment-alb` forwards to green. Port 80 still forwards to blue.
- **`usms-alb-sg` was not opened to 8080.** A test listener must admit testers only. On AWS I would add tcp/8080 from the test or VPN CIDR, never `0.0.0.0/0`, which would undo Lab 09 Step 14.
- **`templates/lab-12-codedeploy-deployment-group.json`** now holds the real production (`…/39f68b4c8de94b15`, port 80) and test (`…/1859373887fc4c9f`, port 8080) listener ARNs, substituted with Python. **0 angle-bracket placeholders** remain, it is valid JSON, and both target-group names and both listener ARNs resolve.
- **The ECS service's deployment controller was not changed.** It reads `null`, the default `ECS`.

**Would an account with CodeDeploy accept it?** Structurally yes, but two things outside the document would still block it:
- `serviceRoleArn` names `usms-codedeploy-role`, which does not exist (`NoSuchEntity`). It needs a role trusting `codedeploy.amazonaws.com` with `AWSCodeDeployRoleForECS`.
- **`usms-enrolment-svc` uses the `ECS` deployment controller.** CodeDeploy can only manage a service created with `CODE_DEPLOY`, and that requires recreating the service (Step 19's danger admonition), which was not done.

This build's probe reported CodeDeploy as answering. I did not create an application or a deployment group, because a group referencing an ECS-controlled service would be accepted here and rejected there, and that would prove nothing.

---

## Exercise 4 - Challenge: close the hole in the pipeline policy

**The attack, with v2 as written.** A compromised pipeline role (say, a poisoned build step, or a stolen session from the pipeline) calls `RegisterTaskDefinition` for a revision in `usms-enrolment` whose container runs an attacker's image or command, with **`taskRoleArn` `usms-ecs-task-role`**, which v2 lets it pass to `ecs-tasks`. It then calls `UpdateService` to run it. The task's credentials carry Lab 01's `USMSStudentDataReadWrite`, so the attacker's code reads and writes every transcript. v2 even allowed registering any **other** family, privileged containers and oversized tasks, and pointing the service at any revision.

**Checked against the documentation.** The [Service Authorization Reference for Amazon ECS](https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazonelasticcontainerservice.html) gives:
- **`RegisterTaskDefinition`:** resource type **`task-definition*`**, so it **can** be scoped, contrary to Step 15. Its condition keys are exactly `aws:RequestTag/${TagKey}`, `aws:ResourceTag/${TagKey}`, `aws:TagKeys`, `ecs:compute-compatibility`, **`ecs:privileged`**, `ecs:ResourceTag/${TagKey}`, **`ecs:task-cpu`**, **`ecs:task-memory`**.
- **`UpdateService`:** resource type `service*`, with condition keys including **`ecs:task-definition`** (an ARN).
- **No condition key exists for a container's image, command, entry point or task role.**

**v3** (`policies/usms-codepipeline-policy-v3.json`, created as version 3 and set as default). Compared with v2:
- **`RegisterTaskDefinition` and `DescribeTaskDefinition`** are allowed only on `task-definition/usms-enrolment:*`, with `BoolIfExists ecs:privileged false` and `NumericLessThanEqualsIfExists` `ecs:task-cpu ≤ 256`, `ecs:task-memory ≤ 1024`.
- **`DescribeServices` and `UpdateService`** are allowed on the one service only when `ecs:task-definition` is an `usms-enrolment` revision.
- **`ListTaskDefinitions`** stays on `*` (it has no resource). The two `PassRole` statements are unchanged.

**Simulated** (`simulate-principal-policy` on `usms-codepipeline-role`, with context keys), v2 then v3:

| request | v2 | v3 |
|---|---|---|
| register `usms-enrolment:9` | allowed | allowed |
| register `attacker-family:1` | allowed | **implicitDeny** |
| register `usms-enrolment:9`, privileged | allowed | **implicitDeny** |
| register `usms-enrolment:9`, cpu 4096 | allowed | **implicitDeny** |
| update service → `usms-enrolment:9` | allowed | allowed |
| update service → `attacker-family:1` | allowed | **implicitDeny** |
| pass `usms-ecs-task-role` to ecs-tasks | allowed | allowed |

**Not broken:** execution `55c44d64…` ran under v3. Source and Build succeeded, and Deploy is the Floci provider gap, not v3. `floci-ecs-deploy.sh` then registered `usms-enrolment:6` from that execution's artifact and the service settled, with both containers serving `release: r7`. Floci does not enforce IAM, so the simulator table, not this run, is the evidence that v3 still permits the deploy's own calls.

**The argument: the core hole cannot be closed with IAM alone.** v3 still allows "register an `usms-enrolment` revision with **any image and any command**, passing the task role", because no condition key can see the image. The simulator confirms both halves: that registration is `allowed`, and `usms-ecs-task-role` can `s3:GetObject` on `usms-student-data`. The pipeline must be able to do exactly this, since it is the deploy. The control belongs elsewhere:
- **Image provenance at deploy time.** Accept only images from our own ECR repository, by digest, signed by the build: AWS Signer with ECS/ECR signature verification, or an admission check in the deploy step that compares `imagedefinitions.json` with the build's recorded digest.
- **Least privilege on the task role.** The enrolment service probably does not need `PutObject` and `DeleteObject` on every transcript (Lab 09 Step 6 made the same point). A compromised task can then do only what the service legitimately does.
- **Detection.** A CloudTrail/EventBridge rule on `RegisterTaskDefinition` whose `containerDefinitions[].image` is not under our repository.

v3 is still worth having: it turns "anything in ECS" into "this one family, unprivileged, this size, this service".

---

## Exercise 5 - Integration: prove a release end to end, for an auditor

**`outputs/lab-12-release-evidence.md`** is generated by `outputs/lab-12-release-evidence.sh`. Every value appears beside the command that printed it, in order:

| link | value | from |
|---|---|---|
| service's current task definition | `usms-enrolment:6` | `describe-services` |
| image that revision names | `…/usms-enrolment:r7` | `describe-task-definition` |
| digest the tag resolves to | `sha256:1b0e248a…` | `ecr describe-images` |
| what the running containers serve | `"release":"r7"` (and `buildId "local"`: the image was built by hand, see notes item 7) | `docker exec … wget build-metadata.json` |
| pipeline execution | `55c44d64…` (Deploy failed on the provider gap, deployed by the script) | `get-pipeline-execution` |
| S3 source version it consumed | `11eb5330…`, which **contains `VERSION r7`** | `artifactRevisions`, `list-object-versions`, `get-object --version-id` |
| build | `usms-enrolment-build:3` | `list-action-executions` |
| the build's artifact | `imagedefinitions.json` → `…:r7`, metadata `release r7`, `buildId usms-enrolment-build:3` | `get-object` + `unzip` |
| revision registered from it | `usms-enrolment:6`, cpu 256, memory 1024 | `describe-task-definition` |
| digest ledger | `r6 eae7dc82…`, `r7 1b0e248a…` | `outputs/lab-12-image-digest.txt` |

**Breaking one link.** `r7` was retagged in the registry to point at the `r6` image (`floci-ecr-push.sh usms-enrolment:r6 r7`) and **not deployed**. `describe-images r7` then returned `sha256:eae7dc82…`, and the ledger got a second `r7` line for the new digest.

- **Still proven:** the source version, the execution, the build, the artifact, and that revision 6 names the string `usms-enrolment:r7`. These are all immutable or versioned records.
- **No longer proven: which bytes revision 6 runs.** The task definition names a tag, and the tag now resolves to other bytes. The running containers hold the old bytes, but the next task ECS starts (a scale-out, a replaced task, a host failure) would run `r6`'s code while every record still says `r7`. Nothing in the chain would change or warn. Only the ledger, written at push time, shows the tag moved.

That is exactly the link a mutable tag breaks. The fix is a digest in `imagedefinitions.json`, which Floci cannot undermine, or an enforced IMMUTABLE repository, which Floci does not enforce (Exercise 2).

After writing the analysis, `r7` was restored to `sha256:1b0e248a…` by pulling the ledger's digest back from the registry, giving a third ledger line. Nothing was deployed in between.

# Lab 12 Notes

**Deploy path: A** (`outputs/lab-12-deploy-probe.txt`). Docker is reachable, ECR creates a pushable-looking repository (`000000000000.dkr.ecr.us-east-1.localhost:5100/…`), ECS answers, and on this build **CodeDeploy answers too** (`USMS_CODEDEPLOY_SUPPORTED=yes`).

Path A held for the registry and the service. It did **not** hold for the pipeline's deploy action, which is the course's Known Issue for Lab 12. Every gap is below, with what was done and what it does and does not prove.

## What this build does

| # | Behaviour on Floci 1.7.0 | How it showed up | What I did |
|---|---|---|---|
| 1 | **The ECR registry is a sibling container** (`floci-floci-course-ecr-registry`, `registry:2`) that publishes host port 5100 **itself** | Step 4's uncommented `5100-5104` collided with it: `Bind for 0.0.0.0:5100 failed: port is already allocated`, and **Floci did not start** | Restored `docker-compose.yml` from the Step 4 backup (so it has no change to commit), brought Floci back up, and confirmed by read-back that nothing was lost. Step 4 is unnecessary on this build |
| 2 | **`docker push` to the ECR host name fails**: `http: server gave HTTP response to HTTPS client` | The registry speaks plain HTTP. Docker allows plain HTTP only for `localhost` and `127.0.0.0/8`, and `000000000000.dkr.ecr.us-east-1.localhost` resolves (glibc) to **`::1`**, outside that range | Pushed to the same registry as `localhost:5100/…`, which Docker accepts over HTTP (`scripts/utilities/floci-ecr-push.sh`). The lab's fix (`insecure-registries` in `/etc/docker/daemon.json` and a Docker restart) needs `sudo` and would restart every container on this machine, including unrelated kind clusters, so I did not do it |
| 3 | **Floci's ECR API reads images from `<account>/<region>/<repo>`**, not `<repo>` | After a push to `localhost:5100/usms-enrolment`, `describe-images` was empty (the course's "describe-images is inconsistent" Known Issue). Floci's own registry log showed it asking for `/v2/000000000000/us-east-1/usms-enrolment/manifests/r6` | `floci-ecr-push.sh` derives that path from `describe-repositories` and pushes there. `describe-images` then showed `r6` with **the push's own manifest digest** (`sha256:eae7dc82…`). `imageSizeInBytes` is always 0 |
| 4 | **ECS tasks are real Docker containers started from the host daemon's cache.** A pull of the ECR host name fails the same HTTPS way | Revision 3's relaunch: `Failed to start ECS task … failed to resolve reference "…usms-enrolment:r6" … HTTP response to HTTPS client`. That is a `CannotPullContainerError`, observed | `floci-ecs-deploy.sh` step **E1** pulls the image **from the registry by digest** and gives it the name the task definition uses. The bytes come from ECR, checked by digest; only the delivery path (a shared daemon cache, not a pull) is emulated |
| 5 | **`update-service` (and `--force-new-deployment`) changes the record and never replaces running tasks** | After `update-service --task-definition :3`, the service read **2/2 running, COMPLETED on `:3`** while both containers were the revision-2 placeholder ("Welcome to nginx!"), created before the update | Step **E2** stops tasks on other revisions, and Floci's reconciler starts new ones on the current revision. Read-back is always the container's own `GET /` |
| 6 | **The CodePipeline ECS deploy provider is unavailable** | The Deploy stage: `Provider ECS is not available in Floci CodePipeline`. Source and Build succeed | The Known Issues page's manual route, scripted as `floci-ecs-deploy.sh <execution>`. It reads `imagedefinitions.json` from **that execution's** Build artifact, derives a revision from the service's current one by changing only the image (describe, strip, register), and runs `update-service`. That is the action's documented four steps, from the action's input |
| 7 | **The build container has no Docker** (`python:3.12-slim`, Lab 11's Known Issue image), so `privilegedMode` changes nothing | The buildspec's guard printed `no docker daemon in this build container - skipping the image build` | Images `r6` and `r7` were built and pushed by hand, as the lab's Step 17 warning instructs. The pipeline's build produces the artifact that **names** the image, not the image. Recorded as such |
| 8 | **Smaller divergences** | | Floci's build counter **restarted at 1** after the Step 4 recreate (`usms-enrolment-build:1` was used twice), so build ids are not unique across restarts here. **`describe-task-definition <family>` returns the latest revision even when INACTIVE** (revision 5). **`list-task-definitions` ignores `--sort DESC`**. **`list-tasks` also returns long-stopped tasks** (33 listed, 2 running), so `--desired-status RUNNING` is needed. Service `events` is `null`, and `rolloutState` reads `COMPLETED` on a deployment whose tasks failed to start. **Tag immutability is stored, not enforced**, and `ecr put-image` is `UnsupportedOperation`. **ECS `healthCheck` and `logConfiguration` are absent from revisions 1–2**, so revisions 3+ have none either; the lab's "Lab 04 Step 14 health check" is not in this account's family |

**One more hazard I found.** The local runner's guarded `docker build` tags `…/usms-enrolment:r7` **in the same Docker daemon Floci starts tasks from**. A local build therefore replaced the cached `r7` with different bytes. I re-seeded it from the registry by digest before any task started, and on real AWS this cannot happen. But it shows that "the image a task runs" is only as trustworthy as the place it came from: here, a daemon cache anyone with Docker access can retag.

**What is observed** on this build:
- an image built, pushed, read back by digest, deleted locally and pulled back **by digest**;
- revisions derived with one field changed;
- containers serving `release: r7` and `ok`, read from inside each running container;
- a three-stage pipeline whose Source and Build stages run;
- an unpullable image failing to start, with ECS saying nothing;
- a manual rollback by naming a revision;
- the green target group and test listener;
- IAM v2 and v3 evaluated by the simulator.

**What is recorded, not observed:**
- the managed Deploy stage, the circuit breaker, service events and `rolloutState`;
- push permissions and the second `PassRole`, as enforcement (they were simulated);
- tag immutability and scan-on-push;
- CodeDeploy blue/green.

## Adaptations to this repository

- **Step 14 merged instead of overwriting.** The lab rewrites `buildspec.yml` from scratch, which would have thrown away Lab 11's exercises:
  - the parse-based config check (Ex 3);
  - `finally` and `build-summary.txt` (Ex 2);
  - the existing `imagedefinitions.json` writer (Ex 5).

  I added the lab's pieces to the existing file instead:
  - `IMAGE_REPO_URI` default `nginx`;
  - the guarded `docker login` in `pre_build`;
  - the guarded build and push;
  - `imageUri` in `build-metadata.json`;
  - `imagedefinitions.json` naming `${IMAGE_REPO_URI}:<tag>`;
  - `cat imagedefinitions.json` in `post_build`.

  The previous file is kept as `buildspec.yml.lab08a`, the lab's name. The lab's eighth smoke assertion was already present from Lab 11 Exercise 5, and its own patch script reported exactly that.
- **`USMSCodeBuildBase` v2 also allows `/aws/codebuild/usms-results-build`.** This closes the gap Lab 11 Exercise 1 found by simulation (`implicitDeny`, now `allowed`).
- **Step 13's template** keeps `aws/codebuild/standard:7.0` (the real-AWS document); the live update uses `python:3.12-slim`, as in Lab 11.
- **`configs/lab-12.env`** is generated by the re-runnable `outputs/lab-12-write-env.sh`. Its task-revision lookup takes the numeric maximum of the **ACTIVE** list, because of item 8. It has 26 exports.
- **`verify-lab-12.sh`, two edits, each commented:**
  - the `.gitkeep` exclusion (the same defect as Labs 08–11);
  - "USMSCodePipelineBase default is v2" now accepts **v2 or later**, because Exercise 4 adds v3. The check's intent ("created *and* made default") still holds.

  Result: **`PASS=44 FAIL=1`**. The one failure is "source type is still CODEPIPELINE", which is Lab 11's Floci workaround (item 3 in Lab 11's notes), left visible.
- **`verify-lab-11.sh` is now 43/3.** Its "pipeline has 2 stages" check fails because this lab added Deploy, exactly as the Known Issues page warns, and its two existing workaround failures remain.
- **Every lab command ran under `bash`.** `floci snapshot` returns HTTP 400, so the data was archived to `~/floci-data-lab-12.tar.gz` (47 MB, now including the registry's images) with Floci stopped.
- **After the restart:**
  - Labs 02–12 read `36/0, 36/0, 39/0, 47/2, 39/3, 48/2, 51/0, 43/3, 44/1`;
  - the service came back on `:6` with both containers serving `r7`;
  - `usms-web-01` was started again.

## Step 12 "Your turn": my pipeline v2, before reading Step 15

`notes/lab-12-my-pipeline-policy.json` has five statements:
1. the artifact store;
2. one build project;
3. `PassRole` of the build role to CodeBuild;
4. one statement for **all** the ECS calls Steps 10–11 made by hand (`DescribeServices`, `UpdateService`, `DescribeTaskDefinition`, `RegisterTaskDefinition`), scoped to the service ARN **and** `task-definition/usms-enrolment:*`;
5. `PassRole` of the two ECS roles to `ecs-tasks.amazonaws.com`.

The two that differ from Step 15 are the ECS statements.
- **Step 15 splits them in two** and puts `RegisterTaskDefinition`, `DescribeTaskDefinition` and `ListTaskDefinitions` on `Resource: "*"`, with the reason that a registration "creates a resource with no ARN yet".
- **I scoped them to the family**, and I also left out `ListTaskDefinitions`, which the deploy action uses.

AWS's Service Authorization Reference supports my scoping. Exercise 4 has the details: `RegisterTaskDefinition`'s resource type is `task-definition*`, so the family ARN is valid. Step 15's `*` is broader than necessary.

## Step 16 "Your turn": Deploy reading `SourceOutput`

The Deploy action would look for **`imagedefinitions.json` at the root of `SourceOutput`**, the source zip, and not find it. The file exists only in the **Build** output: the build writes it into `dist/`, and `base-directory: dist` puts it at the artifact root. Its absence from the source zip is not a symptom of anything. So the failure would be reported by the **Deploy** stage (an `imagedefinitions.json`-not-found error), although the mistake is in the pipeline document's artifact wiring. Build would succeed and look innocent.

## Step 18 "Your turn": revision 5

**Decision: deregistered.** `usms-enrolment:5` names `…/usms-enrolment:r8`, an image that was never pushed. An `ACTIVE` revision is an invitation: anyone running `update-service --task-definition usms-enrolment:5`, or a script picking "the latest active revision", would deploy a guaranteed `CannotPullContainerError`. Deregistering marks it `INACTIVE`. It stays describable, so the history of the failed deploy is preserved, but it cannot be used by new services or tasks.

**How someone would notice in six months without being told:** `list-task-definitions --status ACTIVE` would not show it. An audit script that walks the family and checks every revision's image against `ecr describe-images` would flag `:5` as naming a tag that does not exist. That check is worth running in CI after every deploy, because nothing in ECS warns about it.

On this build there is a catch: `describe-task-definition usms-enrolment` (no revision) still returns `:5`, because Floci ignores the INACTIVE status. A script trusting the family-name form would pick the wrong revision, which is why `lab-12.env` derives the latest **ACTIVE** revision explicitly.

## Step 18: what the drill showed

My first attempt stopped a task that `list-tasks` returned first, and that task turned out to be long STOPPED (item 8). So no new task started, yet the service record read **`:5`, COMPLETED, running 2** while both containers served `r7`. The record was simply wrong, and nothing said so.

The redo stopped **one running** `r7` task, to mimic a rolling deployment that starts new tasks before draining old ones:
- the replacement on `:5` failed with `failed to resolve reference …usms-enrolment:r8`;
- the other `r7` task kept serving throughout;
- the service showed no event and no failed rollout state.

Rollback was `update-service --task-definition usms-enrolment:4` plus replacing the failed task. Both containers then served `r7` again.

## Review questions

**1. Three changes that cannot travel through the ECS deploy action, and how to deploy each.**

The action copies the service's current revision and changes only `image`.
- **A new environment variable or secret** (for example, a database URL from Secrets Manager). It is a field of the container definition, so the action carries the old value forward. Deploy it by registering a revision with the new `environment`/`secrets` (describe, strip, edit, register), then `update-service`. Better: keep a task-definition **template in the repository** that the build renders, and use the CodeDeploy ECS action (or CloudFormation), which takes a whole task definition.
- **More memory or CPU** after an out-of-memory incident. `cpu`/`memory` are task-level fields, so the same route applies. Note it also needs the pipeline policy to allow the new size (v3 caps it at 256/1024).
- **A change to the service itself:** desired count, the load balancer's container port, network configuration, deployment percentages, or the deployment controller. None of these are task definition fields. They need `update-service` with those parameters, by hand or through infrastructure as code (the CloudFormation lab). The controller needs the service to be **recreated** (Step 19).

**2. Are `GetAuthorizationToken` on `*` and `RegisterTaskDefinition` on `*` the same kind of exception?**

*Same:* both are actions where Step 15's author felt no resource ARN fit, and both are bounded by something else. The token is useless without push permissions on a repository; the registration is useless without `PassRole` and `UpdateService`.

*Different:* `ecr:GetAuthorizationToken` genuinely has **no repository to name**. It returns one credential for the whole registry, and the lab's Step 12 notes that scoping it simply denies it. I did not check the ECR page of the Service Authorization Reference myself; that is what I would read to confirm. So `*` is the only workable value, and the exception is structural. `ecs:RegisterTaskDefinition` **does** have a resource type, `task-definition*`, so `*` there is a **choice**. It also creates something that can carry any image, any command and any passable role.

**Answer:** they are not the same kind. The first is unavoidable, harmless alone, and correct. The second was avoidable, and v3 scopes it to `task-definition/usms-enrolment:*`. Lab 12's text treats them alike, and that is the mistake.

**3. Digest versus tag.**

*For the digest:* a tag is a pointer anyone with push access can move, so a task definition naming a tag says "whatever `r7` is when this task starts". A digest is the content's hash, so "`@sha256:1b0e…`" means exactly the bytes that were tested and approved. Exercise 5 showed the difference concretely: retagging `r7` changed nothing in the pipeline, build or task definition records, yet the next task to start would have run `r6`'s code. Only the digest ledger revealed the move. Pinning digests turns "which bytes ran" from a matter of timing into a fact.

*The strongest case against:* **base-image security patches.** If every task definition pins a digest, then a CVE fix in `nginx:1.27-alpine` reaches production only through a full rebuild and redeploy of every service. With tags, a rebuilt-and-retagged image, or one under a moving tag such as `stable`, rolls out on the next task replacement. Pinning also makes rollbacks and diffs less readable (a revision says `@sha256:…`, not `r7`). In practice, the answer is to pin digests **and** automate the rebuild, not to rely on tags.

**4. A failure the circuit breaker would not catch.**

The breaker trips only when tasks **fail to start or fail their health checks**. It would not catch a release that starts, answers `GET /` with 200, and is **wrong**. For example, an enrolment page that renders but submits enrolments to the wrong term, or a `config/service.json` change that points at the test database. Every task is healthy, so the deployment completes and the old tasks are drained. There is nothing left to roll back to automatically.

What catches it is a **business-level signal** on the new version **before** it takes all traffic: CodeDeploy blue/green with an `AfterAllowTestTraffic` hook running real transactions against the test listener, or a canary/linear shift with CloudWatch alarms on error rates and application metrics (`DEPLOYMENT_STOP_ON_ALARM`, in Step 19's document) that roll back during the shift.

**5. What replace-only APIs have in common, and what a merge-based `update-pipeline` would have to decide.**

Each manages **one document that is meaningful only as a whole**: a pipeline's ordered stages, a bucket's notification set (which must not overlap), a trust policy, a bucket policy. Validity is a property of the whole document: stage order, artifact wiring from one stage to the next, statement interaction. So the service validates and stores whole versions, and "the document you sent is the document" is the only semantics that is never ambiguous.

A merge-based `update-pipeline` would have to decide:
- **identity:** is a stage matched by name or by position, and what if names collide?
- **order:** where does a new stage go?
- **deletion:** how do you remove something, given that absent cannot mean "delete" in a merge?
- **nesting:** how do changes merge inside an action's `configuration`?
- **conflicts:** two concurrent merges.

A replace-based API decides none of these and makes the caller responsible, which is why every lab that used one did get-modify-put and checked the stage count afterwards.

**6. Why `create-policy-version` is not `--set-as-default` by default.**

Because changing a managed policy changes the permissions of **every principal it is attached to, at once**. The design protects a **stage, review, then switch** workflow:
1. Create the new version without activating it.
2. Review its document (or simulate it, as Exercise 4 did: `simulate-principal-policy` against v3's cases before trusting it).
3. Switch the default deliberately, keeping the previous version.

That makes rollback a one-call `set-default-policy-version v2`, with no document to rewrite under pressure. It is the same reasoning as immutable versions and movable aliases in Lab 10. The cost is the silent mistake the lab warns about: a version that was created and never made the default.

**7. The claim that the service runs unreviewed code.**

- **`outputs/lab-12-deploy-evidence.txt`** helps. It ties an execution id to the revision before and after and the image URI, so it shows the running revision came from a pipeline run, not a hand `update-service`. On this build it also records that the deploy was the scripted equivalent of the action.
- **The pipeline execution history** helps. Each execution records the S3 source **version** it consumed, and that version can be downloaded and compared with the repository.
- **`outputs/lab-12-image-digest.txt`** helps only partly, and on its own it does not settle the question. It maps tags to digests at push time, but nothing links a digest to a reviewed commit. Exercise 5 showed the tag can move afterwards, and Step 17's image was built by hand (`buildId: local` inside it).

**What I should have recorded at build time** is the **commit hash** of the reviewed source, written into the source zip by the packer (refusing a dirty tree), and the **image digest** written into `imagedefinitions.json` instead of a tag. One command would then settle it: read the running revision's image digest, look it up in the build artifact's metadata, and compare that metadata's commit with the reviewed merge, for example with `git merge-base --is-ancestor <commit> main`.

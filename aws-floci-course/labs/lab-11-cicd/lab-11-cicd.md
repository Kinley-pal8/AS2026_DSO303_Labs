# AWS Practical Laboratory Report

**Student Name:** Kinley Palden

**Student ID:** 02230287

**Course:** DSO303

**Lab Number / Title:** Lab 11: Building a CI/CD Pipeline with AWS CodePipeline and CodeBuild

**Date:** 2026-11-28

---

## 1. Aim / Objective

To build the first half of a delivery pipeline for the USMS enrolment service: a source tree whose build instructions live beside the code, a build that runs those instructions in a disposable container, and a pipeline that joins a versioned source to that build. The work covers:

- creating a versioned, private S3 artifact store, and proving versioning by create, perturb, read back;
- writing the enrolment service's source tree and a four-phase `buildspec.yml`, and running it in CodeBuild and in a local runner;
- creating separate, scoped CodeBuild and CodePipeline service roles, including a conditioned `iam:PassRole`;
- building a two-stage pipeline (S3 Source, CodeBuild Build), proving from the artifact's contents which source it consumed, and diagnosing a deliberate failure down to the failing command.

---

## 2. Introduction

**AWS CodeBuild** is a managed build service. For each build it starts a fresh container from a build image, downloads the source, and runs the phases of a **buildspec** (`install`, `pre_build`, `build`, `post_build`). It then zips the files named under `artifacts` and uploads them. Builds bill per minute, there are no build servers to patch, and every build runs under a service **role**, so the build's permissions are an IAM question.

**AWS CodePipeline** orchestrates **stages** of **actions** (source, build, test, deploy, approval). Each action hands the next a **zip file in an S3 artifact store**: nothing streams between stages, and every hand-off is an object you can inspect.

Together they are the AWS-native continuous integration and delivery service. Every change becomes a recorded, repeatable, reviewable sequence instead of a person's terminal session. Typical applications include building and testing on every commit, producing a container image or deployment bundle, and promoting it through environments. An **S3 source** is used here because AWS CodeCommit has been closed to new customers since July 2024.

This lab ran on **Floci 1.7.0**, support **path A**: CodeBuild and CodePipeline both answer, and builds really execute in a Docker container. Four emulator behaviours forced workarounds:
- the standard build image cannot be pulled;
- the `buildspec` field is always read as inline YAML;
- a pipeline-sourced build is never given its input artifact;
- artifacts are written under different keys.

Each is documented below, with what it does and does not let me claim.

---

## 3. Use Case

Every team that ships software continuously uses this shape:
- a web team builds and tests every merge to `main`;
- a data team packages a job and stores the artifact for audit;
- a regulated organisation proves which source produced which release.

The two-role split and the artifact store are what make that last one possible.

For USMS, the enrolment service until now ran a placeholder nginx image chosen by hand in Lab 04. This lab gives it:
- a real source tree, with a release marker (`VERSION`), a validated configuration and smoke tests;
- a build that turns that tree into an artifact recording its release and build id;
- a pipeline that does it the same way every time.

Lab 12 adds the third stage, which deploys that artifact to the ECS service behind Lab 05's load balancer.

---

## 4. System Architecture / Design

```mermaid
flowchart LR
    DEV["labs/lab-11-cicd/app/\nVERSION, src/, config/service.json,\ntests/smoke.sh, buildspec.yml"]
    subgraph S3["s3://usms-pipeline-artifacts  (versioning Enabled, public access blocked)"]
        SRC["source/usms-enrolment-src.zip\nr3, r4, r5 ... every upload a version"]
        ART["usms-enrolment-build-N.zip\n(Floci's artifact key)\nbuild-metadata.json, index.html,\nimagedefinitions.json (Ex 5)"]
    end
    subgraph CP["CodePipeline: usms-enrolment-pipeline  (role usms-codepipeline-role)"]
        ST1["Stage 1 Source\nS3 provider\nrecords the version id"]
        ST2["Stage 2 Build\nCodeBuild provider\nProjectName usms-enrolment-build"]
    end
    subgraph CB["CodeBuild: usms-enrolment-build  (role usms-codebuild-role)"]
        PH["container python:3.12-slim (Known Issue)\ninstall -> pre_build (config parse)\n-> build (substitute, metadata, imagedefinitions)\n-> post_build (8 smoke tests)"]
    end
    EB["EventBridge rule usms-enrolment-source-changed (Ex 4)\nObject Created on one key\ntarget: pipeline (not implemented on Floci)"]
    DEV -- "usms-pack-source.sh + put-object" --> SRC
    SRC --> ST1 --> ST2
    ST2 -- "StartBuild + iam:PassRole\n(only usms-codebuild-role, only to codebuild)" --> PH
    SRC -. "project reads the same key\n(Floci workaround)" .-> PH
    PH --> ART
    SRC -. "Object Created" .-> EB -. "StartPipelineExecution" .-> CP
```

*Image Source: Mermaid diagram authored for this report from the lab's Section 5 architecture, with the workarounds this build required shown as dashed paths.*

---

## 5. Implementation Procedure

All commands were run with AWS CLI v2 against Floci from `aws-floci-course/`, continuing from Labs 01 to 10, and every lab command under `bash`. Heredoc files were reproduced from the lab text exactly, by a small extractor rather than by retyping.

<br>

#### Step 1: Start Floci

`floci-up.sh` found Floci running. This repository's storage check printed five `[ok]` sections and no failures, and `whoami.sh` reported account `000000000000`.

![Step 1 screenshot](../../screenshots/lab11/s1.png)

<br>

#### Step 2: Source every earlier lab's environment

All ten env files were `sourced`, including Lab 09's. Nothing read `MISSING`: the cluster is `usms-ecs-cluster`, the service `usms-enrolment-svc`, the container **`enrolment-api`**, along with the target group ARN and `usms-ecs-exec-role`.

![Step 2 screenshot](../../screenshots/lab11/s2.png)

<br>

#### Step 3: Probe CI/CD support (Checkpoint 1)

CodeBuild answered, accepted the throwaway project and deleted it. CodePipeline, ECR **and** CodeDeploy all answered: **PATH A**, recorded in `outputs/lab-11-support-probe.txt`.

![Step 3 screenshot](../../screenshots/lab11/s3.png)

<br>

#### Step 4: Create this lab's directories

`app/config`, `app/src` and `app/tests` were created.

![Step 4 screenshot](../../screenshots/lab11/s4.png)

<br>

#### Step 5: Create the pipeline artifact bucket

`usms-pipeline-artifacts` reads back with versioning **`Enabled`**, three tags, and all four public-access-block settings `True`.

![Step 5 screenshot](../../screenshots/lab11/s5.png)

<br>

#### Step 6: Prove versioning is on (Checkpoint 2)

Two puts at `probe/versioning.txt` gave **two rows**: 7 bytes `Latest True` and 6 bytes `False`. After reading the danger admonition, both versions were deleted by version id, and the count read **`0`**.

![Step 6 screenshot](../../screenshots/lab11/s6.png)

<br>

#### Step 7: The enrolment service source tree

The tree has `VERSION r3`, `index.html` with the `__RELEASE__` and `__BUILT_AT__` placeholders, `healthz.html`, a validated `config/service.json`, and `tests/smoke.sh` with seven assertions, of which four check a placeholder's absence.

![Step 7 screenshot](../../screenshots/lab11/s7.png)

<br>

#### Step 8: `buildspec.yml` (Checkpoint 3)

The buildspec is `version 0.2`, four phases, `base-directory: dist`, written with an outer **quoted** heredoc and an inner **unquoted** `META` heredoc, and it parses with PyYAML. For the **"Your turn"** I added a port-80 check. My first pattern, `"port": 80`, also matched `8080`, so it was anchored to `80([^0-9]|$)`. With the port changed to 8080, the local build stopped in `pre_build` with a message saying what to fix and why.

![Step 8 screenshot](../../screenshots/lab11/s8.png)

<br>

#### Step 9: The CodeBuild role and policy

`usms-codebuild-role` trusts **`codebuild.amazonaws.com`** under `aws:SourceAccount`, with exactly one policy, `USMSCodeBuildBase`:
- logs on its own log group (with and without `:*`);
- five S3 actions on the artifact bucket (bucket and object ARNs separate);
- an explicit **Deny** on `usms-student-data`.

![Step 9 screenshot](../../screenshots/lab11/s9.png)

<br>

#### Step 10: The CodeBuild project (Checkpoint 4)

The template, written with an unquoted heredoc, had **0** unexpanded `$`. `usms-enrolment-build` was created with source `S3` at `usms-pipeline-artifacts/source/usms-enrolment-src.zip`, image `standard:7.0` and a 15-minute timeout.

![Step 10 screenshot](../../screenshots/lab11/s10.png)

<br>

#### Step 11: Package and upload the source

`usms-pack-source.sh` produced a zip with `buildspec.yml` and `VERSION` **at the root**, and no `app/` prefix (9 entries with `zip`). The upload returned version id `fee4cd24…`, and `git check-ignore` names `.gitignore:8:outputs/*`.

![Step 11 screenshot](../../screenshots/lab11/s11.png)

<br>

#### Step 12: Run the build on its own

**Build 1: `FAULT`.** `aws/codebuild/standard:7.0` cannot be pulled (`pull access denied`), the course's Known Issue for Lab 11. I applied its workaround, image **`python:3.12-slim`**. Builds 2 to 4 then **"succeeded" in one second having run nothing**: Floci reads the project's `buildspec: buildspec.yml` as **inline YAML**, so the file name parsed as an empty buildspec.

I found this by watching the container: Floci's log showed each build container started and stopped within a second, with nothing logged in between. With the field removed, which on real AWS also means "`buildspec.yml` at the source root", **build 5** ran every phase in the container (8 `docker exec` calls).

![Step 12 screenshot](../../screenshots/lab11/s12.png)

<br>

#### Step 13: Read the build output, the logs and the artifact (Checkpoint 5)

Build 5 shows all eleven phases `SUCCEEDED`. The log stream exists but is **empty** (the lab's Floci limitation). The artifact is the evidence: Floci ignores `artifacts.path` and `name` and writes **`usms-enrolment-build-5.zip`** at the bucket root. Inside are four files at the root and `build-metadata.json` with **`release r3`** and **`buildId usms-enrolment-build:5`**, not `local`.

![Step 13 screenshot](../../screenshots/lab11/s13.png)

<br>

#### Step 14: The local buildspec runner (Checkpoint 6)

`usms-buildspec-run.sh` parsed the buildspec with PyYAML (4 phases) and ran it locally: **7 smoke tests ok, exit 0**, with `buildId local`, which is the marker of a laptop build. `dist/` was added to `.gitignore`.

![Step 14 screenshot](../../screenshots/lab11/s14.png)

<br>

#### Step 15: The CodePipeline role and policy

`USMSCodePipelineBase` (`v1`, attached once) grants:
- five S3 actions on the artifact store;
- `StartBuild`, `BatchGetBuilds` and `StopBuild` on **one project ARN**;
- **`iam:PassRole` on `usms-codebuild-role` only, conditioned on `iam:PassedToService = codebuild.amazonaws.com`**.

IAM's simulator confirms it:
- passing the build role to CodeBuild is **allowed**;
- passing it to EC2 is **implicitDeny**;
- passing `usms-ecs-task-role` to CodeBuild is **implicitDeny**.

![Step 15 screenshot](../../screenshots/lab11/s15.png)

<br>

#### Step 16: The pipeline definition

The pipeline document has `actionTypeId`s with all four parts, every configuration value a string (`"PollForSourceChanges": "false"`), and **0** unexpanded `$`.

![Step 16 screenshot](../../screenshots/lab11/s16.png)

<br>

#### Step 17: Create the pipeline (Checkpoint 7)

`usms-enrolment-pipeline` was created: role `usms-codepipeline-role`, **2 stages**. Unlike real AWS, **creation started no execution** (`executions: 0`). `get-pipeline-state` returns the two actions with `None` status on this build, then and later, so status was read from `get-pipeline-execution` and `list-action-executions` from here on.

![Step 17 screenshot](../../screenshots/lab11/s17.png)

<br>

#### Step 18: Hand the project to the pipeline

`update-project` set source and artifacts to **`CODEPIPELINE`**. I left out `buildspec=` for the inline-YAML reason. On real AWS a plain `start-build` is then refused. **Floci accepted it** (build 6) and the override too (build 7). Both builds **failed** with `No buildspec found in source or request`, and the override was ignored: the source stayed `CODEPIPELINE`. "Cannot be built directly" is recorded, not observed.

![Step 18 screenshot](../../screenshots/lab11/s18.png)

<br>

#### Step 19: Run the pipeline end to end (Checkpoint 8)

`VERSION` went to `r4` and was uploaded as `64feae41…`, so the source then had two versions. The first execution **failed**: a `CODEPIPELINE`-source build is never given the Source stage's output on Floci. With the buildspec inlined (`floci-inline-buildspec.sh`), `pre_build` reported **`VERSION file is missing`**. With the project reading the **same S3 key itself**, execution **`b8607939…` Succeeded**. The chain reads:
- the execution's recorded source revision **= `64feae41…`**, the r4 upload;
- the Build action's external id is **`usms-enrolment-build:10`**;
- its artifact holds **`release r4`, `buildId usms-enrolment-build:10`**, with files at the root.

For the **"Your turn"**, `r5` gave **3 source versions**, **0 objects under `BuildOutput/`** (Floci writes no pipeline-scoped artifacts) and 3 build artifacts. The notes explain why the two counts are unrelated.

![Step 19 screenshot](../../screenshots/lab11/s19.png)

<br>

#### Step 20: Fail on purpose, diagnose, fix (Checkpoint 9)

The container was renamed `enrolment-api-v2`, and execution `b9ac3c83…` **Failed**. The diagnosis went stage → build → phase → command:
1. `get-pipeline-execution`: *Action BuildArtifact failed: … build 12 finished with FAILED*;
2. `list-action-executions`: Source `Succeeded`, Build `Failed`;
3. `list-builds-for-project`: build 12 is newest;
4. `contexts[0].message`: **`PRE_BUILD`**, *config/service.json names the wrong container*.

The fix was validated locally first (`local build passes again`), and execution `d7b966a6…` succeeded (build 13, r5). One test defect surfaced: Floci ran `post_build` after the failed `pre_build`, and two placeholder tests printed `ok` with no `index.html` at all. Exercise 3 fixes that.

![Step 20 screenshot](../../screenshots/lab11/s20.png)

<br>

#### Step 21: `configs/lab-11.env`, and commit (Checkpoint 10)

**26 exports, all populated**: `versioning=Enabled`, `stages=2`, `release=r5`, `path=A`. Two fixes went into the re-runnable writer:
- the lab's `^[A-Z_]+$` rejected the source type **`S3`** (a digit), writing `not-created`;
- `USMS_BUILD_IMAGE` is now read from the project rather than hard-coded.

`git status` showed nothing under `outputs/` and no `.zip`. It did show Exercise 1's **`app-results/dist/`**, which the lab's ignore rule (`app/dist/` only) did not cover, so the rule became `labs/lab-11-cicd/*/dist/`.

![Step 21 screenshot](../../screenshots/lab11/s21.png)
![Step 21 git log](../../screenshots/lab11/s21b.png)

<br>

#### Section 8.1: `verify-lab-11.sh`

**`PASS=44 FAIL=2`.** The first run's third failure, "no secret is tracked", was the deliberately tracked `outputs/.gitkeep`, the same script defect as Labs 08 to 10, fixed with a comment. The two remaining failures are the workarounds, left visible rather than edited out of the checks:
- **project image is standard:7.0:** that image cannot be pulled on this build;
- **project source type is CODEPIPELINE:** on this build a pipeline-sourced build never receives its input, and Step 18 shows the conversion was made and what happened.

![Section 8.1 screenshot](../../screenshots/lab11/s22.png)

<br>

#### Section 8.2 and Section 16: cleanup script and next-lab readiness

`lab-11-cleanup.sh` passes `bash -n` and was **not run**. It refuses while the pipeline has three stages (Lab 12 not cleaned up), needs `DELETE USMS PIPELINE` typed, and deletes:
1. the pipeline;
2. the project;
3. the roles and policies (non-default versions first);
4. every object **version**, then the bucket.

`floci snapshot` returned HTTP 400, so the data was archived with Floci stopped (`~/floci-data-lab-11.tar.gz`, 1.8 MB). After the restart, with `usms-web-01` started again, Labs 02 to 11 read **36/0, 36/0, 39/0, 47/2, 39/3, 48/2, 51/0, 44/2**. The pipeline succeeded once more (`878dd721…`), and Docker is reachable for Lab 12.

![Section 8.2 screenshot](../../screenshots/lab11/s23.png)

<br>

#### Independent exercises

All five are documented in `labs/lab-11-cicd/exercises.md`:

1. **`usms-results-build`** reuses `usms-codebuild-role` and builds `app-results/` (`results r1`, build 1 SUCCEEDED, distinguishable by its metadata). The simulator shows **`USMSCodeBuildBase` allows its S3 keys but not its log group** (`implicitDeny`): on real AWS the build would fail to log. The fix is folded into Lab 12's policy version 2.
2. **A `finally` block** writes `dist/build-summary.txt`. **Floci does not run `finally`**: even a passing build had no summary. I extended the local runner to model it, and a broken test then gave `tests_exit=1` in the summary with exit 1. The claim is limited to "correct under the runner's model".
3. **The config check now parses JSON.** It passes 4-space and compact JSON (the old grep failed a correct compact file) and fails with *container: expected 'enrolment-api', found 'enrolment-api-v2'*, locally and in CodeBuild's `PRE_BUILD` context. The smoke tests' vacuous assertions are fixed. The trust policy now has `SourceAccount` **and** `SourceArn` (both project ARNs).
4. **An event-driven trigger:** the bucket's EventBridge notifications, a rule matching `Object Created` on one key, and a target role that can only start this pipeline. Upload → EventBridge → rule match is **observed** in Floci's log, but **the CodePipeline target is not implemented** (`unsupported target ARN type`), and the target's `RoleArn` was dropped. The CloudTrail-data-events alternative is compared in the write-up.
5. **`imagedefinitions.json`** takes its container from `service.json` and its image from `IMAGE_URI` (default: the placeholder nginx image). It is a one-entry array at the artifact root (build 20), with an eighth smoke assertion that rejects an object. `outputs/lab-11-lab08b-readiness.txt` is written for Lab 12.

![Exercise 1](../../screenshots/lab11/ex1.png)
![Exercise 2](../../screenshots/lab11/ex2.png)
![Exercise 3](../../screenshots/lab11/ex3.png)
![Exercise 4](../../screenshots/lab11/ex4.png)
![Exercise 5](../../screenshots/lab11/ex5.png)

---

## 6. Results and Evidence

### 6.1 CLI Output

**Screenshot 1: the build that ran nothing, and the one that ran everything (Step 12)**

![Step 12](../../screenshots/lab11/s12.png)

*Image Source: `aws-floci-course/screenshots/lab11/s12.png`*

<br>

**Screenshot 2: the pipeline's execution, source version, build and artifact naming `r4` (Checkpoint 8, Step 19)**

![Checkpoint 8](../../screenshots/lab11/s19.png)

*Image Source: `aws-floci-course/screenshots/lab11/s19.png`*

<br>

**Screenshot 3: a deliberate failure diagnosed to the failing command (Checkpoint 9, Step 20)**

![Checkpoint 9](../../screenshots/lab11/s20.png)

*Image Source: `aws-floci-course/screenshots/lab11/s20.png`*

<br>

**Screenshot 4: `verify-lab-11.sh` at `PASS=44 FAIL=2` (Section 8.1)**

![verify-lab-11](../../screenshots/lab11/s22.png)

*Image Source: `aws-floci-course/screenshots/lab11/s22.png`*

<br>

**Screenshot 5: `imagedefinitions.json` at the artifact root (Exercise 5)**

![Exercise 5](../../screenshots/lab11/ex5.png)

*Image Source: `aws-floci-course/screenshots/lab11/ex5.png`*

<br>

All screenshots referenced in Section 5 are stored in `aws-floci-course/screenshots/lab11/`.

### 6.2 AWS Console Verification

Not applicable. Floci is a CLI-only emulator with no web console.

---

## 7. Analysis and Discussion

**What was built and proven:**
- a versioned, private artifact store;
- a source tree whose build instructions, configuration checks and smoke tests travel with the code;
- two scoped roles;
- a two-stage pipeline that executes.

Every successful execution's record links an exact S3 version id to a build id to an artifact naming the release that was uploaded (r4, then r5). A deliberate failure was traced to its command in four calls. Labs 02 to 10 are unchanged, and everything survived a restart.

**Observed, recorded, conceptual.**
- **Observed:**
  - builds executing in a container;
  - phases, contexts, and artifacts' contents;
  - versioning;
  - executions recording source versions;
  - a failed `pre_build`;
  - S3 events reaching EventBridge.
- **Simulated:** the scoped `PassRole` (allowed and denied cases), and the results-build log gap.
- **Recorded only:**
  - role enforcement, the explicit `Deny` and the trust conditions;
  - the CODEPIPELINE `start-build` refusal;
  - CodeBuild's `finally`;
  - EventBridge starting the pipeline;
  - pipeline-scoped `SourceOutput`/`BuildOutput` artifacts.
- **Not available:** KMS-encrypted artifacts, build cost and caching, approvals, build reports.

**The most important finding is about green.** Builds 2, 3 and 4 were `SUCCEEDED`, with eleven phases each, and did nothing. That status would have passed every check in the lab except reading the artifact, and there was no artifact. The lab's own rule, "a green pipeline is not evidence; the artifact's contents are", caught a failure mode its authors did not predict. The same rule caught:
- a smoke test that passed against a missing file;
- a port check that would have accepted 8080;
- an env file that recorded `not-created` for a project that exists.

Issues encountered and how each was resolved:

- **`standard:7.0` unpullable:** the course's Known Issue workaround (`python:3.12-slim`), recorded and left visible in the verifier.
- **`source.buildspec` read as inline YAML:** found by watching Docker events, then the field was removed. That is correct on real AWS too.
- **A pipeline build never receives its input artifact:** the project reads the same S3 key itself, the pipeline still drives it, and the verifier check is left failing.
- **Artifacts at `<project>-<n>.zip`:** looked up by build id from `list-action-executions`.
- **`get-pipeline-state` with no status:** `get-pipeline-execution` and `list-action-executions` used instead.
- **Port grep matching 8080:** anchored, then replaced by a parse in Exercise 3.
- **Vacuous smoke assertions:** guarded with `test -f`.
- **The env file's `[A-Z_]` regex and hard-coded image:** fixed in the re-runnable writer.
- **`app-results/dist/` not ignored:** the rule was widened.
- **The `.gitkeep` verifier defect:** fixed with a comment.
- **`floci snapshot` HTTP 400 and the restart stopping `usms-web-01`:** archived the data directory, then started the instance.

---

## 8. Reflection

**1. What did you learn about this AWS service?**

That CodePipeline does almost nothing itself. It records which version of which input each execution used, calls other services, and passes zip files through S3. Everything that matters happens in places I can inspect: the source object's version, the build's phases, the artifact. I learned to think of the buildspec as code, reviewed and versioned with the application, not as project configuration. I also learned to treat `iam:PassRole` and `aws:SourceArn` as two ends of the same question: which code may run with which permissions.

**2. What challenges did you encounter?**

Telling "the emulator did it" from "it happened". Four times the emulator diverged from AWS in a way that produced success:
- a build that ran nothing;
- a `start-build` that should have been refused;
- an EventBridge target that silently did not fire;
- `finally` blocks that never ran.

Finding each needed a different second path: Docker events, the artifact's contents, Floci's own log, a missing summary file. The other challenge was keeping workarounds honest. I wanted each one written down with its cost, and the verifier left failing where the lab's intent was not met, rather than edited until it passed.

**3. How would you apply this service in a real-world cloud environment?**

I would:
- keep build instructions in the repository and validate configuration in `pre_build`;
- make smoke tests fail loudly on missing inputs;
- give the build and the pipeline separate roles, with `PassRole` scoped to one role and one service, and trust policies pinned by `SourceArn`;
- trigger pipelines with EventBridge, not polling;
- encrypt the artifact store with KMS and add object lock for release artifacts;
- write the commit hash into every source bundle, so the audit chain does not depend on a hand upload.

**4. What additional concepts or features would you like to explore?**

Pipeline type V2 with Git triggers and variables, CodeBuild report groups for test results, build caching (local and S3), manual approval actions with SNS, cross-account deployment pipelines, and signing artifacts and container images (AWS Signer, Sigstore) so a deploy stage can verify what it is deploying.

---

## 9. Conclusion

The objectives were achieved on support path A, with four documented emulator workarounds:

- `usms-pipeline-artifacts` is versioned and private, proven by two versions at one key;
- the enrolment service has a source tree, a four-phase buildspec, eight smoke tests and a parse-based configuration check, run in CodeBuild and by a local runner;
- `usms-codebuild-role` and `usms-codepipeline-role` are separate, scoped, and connected by a conditioned `iam:PassRole` that the simulator confirms;
- `usms-enrolment-pipeline` executes Source → Build, and its artifacts prove which release was built (r4, r5); a deliberate failure was diagnosed to the failing command and fixed;
- `configs/lab-11.env` has 26 populated exports, `verify-lab-11.sh` is at `44/2` (both failures are the workarounds), and Lab 12's readiness file is written.

Key concepts learned:
- artifacts as zip files in S3, and why the source must be versioned;
- buildspec phases, `artifacts.base-directory` and `finally`;
- quoted versus unquoted heredocs;
- the build and pipeline identities, and `iam:PassRole`;
- `aws:SourceAccount` versus `aws:SourceArn`;
- diagnosing a pipeline stage → build → phase → command;
- event-driven triggers.

Skills developed include packaging source correctly, running a build locally before pushing it, and proving a pipeline result from its artifact rather than its status.

---

## 10. Appendix

| Item | Path |
|---|---|
| Enrolment service source tree | `aws-floci-course/labs/lab-11-cicd/app/` (`buildspec.yml`, `VERSION`, `src/`, `config/service.json`, `tests/smoke.sh`) |
| Results service (Exercise 1) | `aws-floci-course/labs/lab-11-cicd/app-results/` |
| Policy documents | `aws-floci-course/policies/trust-codebuild.json`, `trust-codepipeline.json`, `usms-codebuild-policy.json`, `usms-codepipeline-policy.json`; Exercise 4: `trust-events.json`, `usms-events-start-pipeline-policy.json` |
| Request bodies | `aws-floci-course/templates/lab-11-codebuild-project.json`, `lab-11-pipeline.json`, `lab-11-results-project.json`, `lab-11-eventbridge-pattern.json`, `lab-11-eventbridge-targets.json` |
| Generated names and values | `aws-floci-course/configs/lab-11.env` (26 exports) |
| Scripts | `aws-floci-course/scripts/utilities/cicd-support-probe.sh`, `usms-pack-source.sh`, `usms-buildspec-run.sh` (with `finally`, Exercise 2), `floci-inline-buildspec.sh` (Floci workaround), `verify-lab-11.sh` |
| Cleanup script (not run) | `aws-floci-course/scripts/cleanup/lab-11-cleanup.sh` |
| `.gitignore` | `labs/lab-11-cicd/*/dist/` |
| Exercises write-up | `aws-floci-course/labs/lab-11-cicd/exercises.md` |
| Notes, workarounds, review questions | `aws-floci-course/notes/lab-11-notes.md` |
| Evidence files (git-ignored) | `aws-floci-course/outputs/lab-11-*`, including `lab-11-lab08b-readiness.txt` for Lab 12 |
| Floci data archive | `~/floci-data-lab-11.tar.gz` (outside the repository) |
| All screenshots | `aws-floci-course/screenshots/lab11/` |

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

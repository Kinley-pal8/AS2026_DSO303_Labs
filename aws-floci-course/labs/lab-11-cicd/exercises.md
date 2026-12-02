# Lab 11 - Independent Exercises

Floci 1.7.0, support path A with the four workarounds in `notes/lab-11-notes.md`:
1. the build image is `python:3.12-slim` (the Known Issue);
2. projects have no `source.buildspec` field;
3. the pipeline's build reads its source key itself;
4. artifacts are found from their build id.

Evidence for every exercise is in `outputs/lab-11-ex*.txt` (git-ignored); the screenshots are `screenshots/lab11/ex1.png` to `ex5.png`.

---

## Exercise 1 - Basic: a second build project for the results service

**Source tree** `labs/lab-11-cicd/app-results/` contains:
- `VERSION` (`r1`);
- `src/index.html` with a `__RELEASE__` placeholder;
- a three-phase `buildspec.yml` that substitutes the release, writes `build-metadata.json` (`"service": "results"`), and checks both in `post_build`.

It passes the local runner.

**Project** `usms-results-build`, from `templates/lab-11-results-project.json`. That is Step 10's template with exactly these fields changed (shown by `diff`):
- `name` and `description`;
- `source.location` → `source/usms-results-src.zip`;
- `artifacts.name` → `usms-results-build.zip`;
- the `USMS_SERVICE` variable;
- the log group name.

It **reuses `usms-codebuild-role`**, with source type `S3`. It was created with the same two Floci adjustments as the enrolment project: no `source.buildspec`, and `python:3.12-slim`.

**Result:** standalone build `usms-results-build:1` `SUCCEEDED`. The two artifacts are told apart by their metadata:

```text
outputs/lab-11-buildoutput.zip           enrolment r5 usms-enrolment-build:13
outputs/lab-11-results-artifact.zip      results r1 usms-results-build:1
```

**Does `USMSCodeBuildBase` already permit this build?** Only half of it. `simulate-principal-policy` on `usms-codebuild-role`:

```text
s3:GetObject          …usms-pipeline-artifacts/source/usms-results-src.zip                 allowed
s3:PutObject          …usms-pipeline-artifacts/build/usms-results-build.zip                allowed
logs:CreateLogStream  …log-group:/aws/codebuild/usms-results-build:log-stream:x            implicitDeny
logs:CreateLogStream  …log-group:/aws/codebuild/usms-enrolment-build:log-stream:x          allowed
```

In one sentence: the S3 statement covers the whole artifact bucket, so the new source and artifact keys are already allowed, but the log statement names **only** `/aws/codebuild/usms-enrolment-build`, so on real AWS this build would fail to create its log stream. Floci does not enforce IAM, so the build passed here; that pass is not evidence the policy is right.

The fix is a new version of `USMSCodeBuildBase` adding the results log group. Lab 12 creates version 2 of that policy anyway, so it is folded in there rather than spending a version now. It is recorded in `outputs/lab-11-lab08b-readiness.txt`.

---

## Exercise 2 - Intermediate: a `finally` block and a build report

**The buildspec change** (`post_build`):
- the smoke test's exit status is captured to `/tmp/usms-smoke-status`, and the phase still fails if it is non-zero;
- a `finally:` block, a sibling of `commands:`, always writes `dist/build-summary.txt`:

```text
release=<VERSION> tests_exit=<0|n|not-run> at=<UTC timestamp>
```

The status file lives in `/tmp` inside the build container, not in the source tree, so a local run can never pack a stale status into the next source zip.

**What happened on Floci:** **Floci does not run `finally` blocks.** Even the **passing** pipeline build (`usms-enrolment-build:14`) produced an artifact with no `build-summary.txt`. The deliberately broken build (`healthz.html` said `down`, so 1 smoke test failed, build 15) also shipped an artifact through `UPLOAD_ARTIFACTS`, again without the summary. One real-AWS behaviour was observed: a failed build's artifacts are still uploaded, which is what makes a `finally` summary useful.

**What I changed about how I tested.** The Step 14 local runner did not implement `finally`, so I extended `scripts/utilities/usms-buildspec-run.sh`:
1. a phase with a `finally:` block runs its commands in a subshell under `set -e`;
2. the `finally` commands **always** run next;
3. the phase's own exit status is then applied, so `finally` runs but does not rescue the build.

The limitation is commented in the script: variables assigned inside such a phase do not reach later phases. The parser line now reports `finally blocks: post_build`.

```text
tests pass   -> release=r5 tests_exit=0 at=…    local build exit status: 0
1 test fails -> release=r5 tests_exit=1 at=…    local build exit status: 1   (summary still written)
```

**What that means for the claim.** I can claim the buildspec's `finally` logic is **correct under the runner's model of CodeBuild's semantics**, and that Floci's CodeBuild does **not** execute `finally`. I cannot claim "CodeBuild produced a summary for a failed build"; that is untested on any real CodeBuild. The runner is a model I wrote, so it proves my reading of the documentation, not AWS's behaviour.

---

## Exercise 3 - Problem solving: make the configuration check robust

**The check.** Both `grep` checks (Step 8's container check and my port check) became one standard-library parse:

```python
cfg = json.load(open("config/service.json"))
expected = {"container": "enrolment-api", "port": 80}
bad = ["%s: expected %r, found %r" % (k, v, cfg.get(k)) for k, v in expected.items() if cfg.get(k) != v]
```

It is a `- |` block containing a quoted `<< 'CHECK'` heredoc, so YAML and bash both leave the Python alone.

| Test | Old `grep` | New parse |
|---|---|---|
| 4-space indentation | passes (only `": "` matters) | **passes**, locally and in CodeBuild (build 17) |
| compact JSON, no spaces | **fails a correct file** (`old grep: NO MATCH`) | **passes** |
| container `enrolment-api-v2` | "names the wrong container" | `config/service.json does not match the ECS task definition - container: expected 'enrolment-api', found 'enrolment-api-v2'`, locally **and** as CodeBuild's `PRE_BUILD` context (build 18) |

The original file was then restored, and build 19 succeeded.

**The smoke test got the same treatment:**
- its container assertion now parses instead of grepping;
- the two "placeholder was replaced" assertions now start with `test -f dist/index.html &&`. Step 20 showed they printed `ok` when `index.html` did not exist, because `! grep -q X missing-file` is true.

**The trust policy** `policies/trust-codebuild.json` now has **two conditions**: `StringEquals aws:SourceAccount` and `ArnLike aws:SourceArn`. The `SourceArn` lists **both** project ARNs (enrolment and results), because both projects use the role. A `project/*` wildcard would re-admit any future project. It was applied with `update-assume-role-policy` and read back. Floci stores it without evaluating it.

**What `aws:SourceArn` closes that `aws:SourceAccount` does not.** `SourceAccount` stops a **different account's** CodeBuild from assuming the role. It does nothing about a **different project in our own account**. Anyone allowed to create CodeBuild projects here (a developer or another team's pipeline) could create a project naming `usms-codebuild-role` and run their own buildspec with its permissions. That includes writing `usms-pipeline-artifacts`, which means replacing the enrolment service's build output or source. With `SourceArn` pinned to the two projects, CodeBuild can assume the role only on behalf of those projects. It is the same defence as `iam:PassRole` scoping, applied from the trust side; the two together close the path from both ends.

---

## Exercise 4 - Challenge: trigger the pipeline without polling

**The design, event-driven with no polling:**
1. **The bucket sends events to EventBridge:** `put-bucket-notification-configuration … '{"EventBridgeConfiguration": {}}'`. This bucket had no other notifications, so the replace-only call loses nothing; that was checked first with `get-bucket-notification-configuration`.
2. **The rule `usms-enrolment-source-changed`** (`templates/lab-11-eventbridge-pattern.json`) matches `source aws.s3`, `detail-type "Object Created"`, bucket `usms-pipeline-artifacts`, and **exactly one key**, `source/usms-enrolment-src.zip`. Every upload to a versioned bucket is an `Object Created` event, including overwrites of the same key.
3. **The target** (`templates/lab-11-eventbridge-targets.json`) is `arn:aws:codepipeline:…:usms-enrolment-pipeline`, with role `usms-events-pipeline-role`.
4. **That role:**
   - its trust allows `events.amazonaws.com`, conditioned on the account and on **this rule's ARN**;
   - its only permission is `codepipeline:StartPipelineExecution` on **this pipeline's ARN** (`USMSEventsStartPipeline`).

   It is **not** the pipeline role. The pipeline role is assumed by CodePipeline to do the pipeline's work (read artifacts, start a build, pass a role). The target role is assumed by EventBridge to do one thing: start the pipeline. Reusing the pipeline role would give EventBridge `iam:PassRole` and S3 write, and would require adding `events.amazonaws.com` to its trust. Both breaches are pointless.

**The CloudTrail dependency.** There are two ways S3 object events reach EventBridge, and they are not equivalent:

| Route | Requires | Event shape | Notes |
|---|---|---|---|
| S3 → EventBridge notifications (this design) | the bucket's `EventBridgeConfiguration` | `detail-type "Object Created"`, `detail.bucket.name`, `detail.object.key` | No trail needed. Delivered by S3 itself |
| CloudTrail data events | a trail logging S3 **data events** for that bucket/key (charged per event) | `detail-type "AWS API Call via CloudTrail"`, `detail.eventName` in `PutObject`, `CompleteMultipartUpload`, `CopyObject`, plus `requestParameters.bucketName` / `key` | What CodePipeline's own documentation ("change-detection methods for an S3 source") and the console set up. Without the trail, nothing ever matches |

I chose the first: it is cheaper, has no trail to forget, and matches on the key directly. On real AWS I would confirm that the S3 source action's documentation does not require the CloudTrail route, by testing one upload in a sandbox account.

**What ran and what did not on this build:**
- **Ran:** the role, policy, bucket setting, rule and target were all created (`FailedEntryCount 0`) and read back. The rule is `ENABLED` with the pattern intact.
- **Not stored:** the target's `RoleArn` reads back `None`, so Floci dropped it.
- **Not delivered:** an upload did **not** start the pipeline. There were 12 executions before and 12 after 45 s, and the newest triggers were all `manual`.

**Which link is missing**, from Floci's own log: the S3 upload **did** reach EventBridge and **did** match the rule. The invoker fired immediately after each upload, and after a hand-made `put-events`. It then logged:

```text
WARN EventBridgeInvoker: unsupported target ARN type: arn:aws:codepipeline:us-east-1:000000000000:usms-enrolment-pipeline
```

So bucket → EventBridge → rule match is **observed**, and EventBridge → CodePipeline is **not implemented** on this build. A temporary CloudWatch Logs target, added only to locate the break, was also "unsupported". It and its log group were removed afterwards.

---

## Exercise 5 - Integration: prepare the deployment contract for Lab 12

**`build` phase:** a `- |` block runs a quoted `<< 'IMGDEF'` Python heredoc. It:
- reads the container name from `config/service.json` (written once, never hard-coded twice);
- takes the image from `IMAGE_URI`, defaulting to the current placeholder `public.ecr.aws/nginx/nginx:stable-alpine` (read from the live `usms-enrolment:2` task definition);
- writes `dist/imagedefinitions.json` as a **one-entry array**.

**Eighth smoke assertion:** `imagedefinitions.json` must be a list of length 1 whose `name` equals the container in `service.json` and whose `imageUri` is non-empty. Tested both ways:
- the real file passes;
- an object `{"name":…}` written in its place **fails** (`smoke tests failed: 1`).

`IMAGE_URI=…/usms-enrolment:r5` overrides the default, which is the project-level environment variable path Lab 12 will use.

**Through the pipeline:** execution `968d8693…` Succeeded, build `usms-enrolment-build:20`. The artifact `usms-enrolment-build-20.zip` has `imagedefinitions.json` **at its root**, next to `index.html`, with no `dist/` prefix:

```json
[
  {
    "name": "enrolment-api",
    "imageUri": "public.ecr.aws/nginx/nginx:stable-alpine"
  }
]
```

**`outputs/lab-11-lab08b-readiness.txt`** (git-ignored, confirmed with `git check-ignore -v`) records:
- the pipeline (2 stages) and its last execution;
- the source version, the build id and the **artifact key**, with the warning that Floci writes `<project>-<build>.zip` at the bucket root, so Lab 12 must look the artifact up by build id;
- the file's contents;
- the service's current task definition;
- the live project image and source type;
- the `USMSCodeBuildBase` log-group gap from Exercise 1.

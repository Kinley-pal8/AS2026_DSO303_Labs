# AWS Practical Laboratory Report

**Student Name:** Kinley Palden

**Student ID:** 02230287

**Course:** DSO303

**Lab Number / Title:** Lab 10: Edge Functions with AWS Lambda

**Date:** 2026-11-24

---

## 1. Aim / Objective

To put code on the USMS transcript request path and behind the transcripts bucket, and to learn where each kind of function belongs. The work covers:

- creating `usms-student-data`, the bucket Lab 01's `USMSStudentDataReadWrite` has named since the first day, as the CloudFront origin;
- building two Lambda@Edge functions (viewer-request and origin-response), invoking them with real CloudFront events, publishing immutable versions, and checking them against the edge restrictions;
- associating both with a CloudFront distribution and proving they compose, in CloudFront's order, with `usms-edge-simulate.sh`;
- building a regional S3-triggered notifier with an alias and a scoped resource policy, and proving it ran;
- proving everything survives a restart, and saving the identifiers to `configs/lab-10.env`.

---

## 2. Introduction

**AWS Lambda** runs a function in response to an event, with no server to manage. You supply code and configuration, AWS supplies the runtime, and you pay per request and per GB-second. Its key features are:
- **versions**, which are immutable snapshots of code and configuration;
- **aliases**, which are movable names for a version;
- an **execution role** for what the code may do;
- a **resource policy** for who may invoke it;
- event sources such as S3 notifications.

**Lambda@Edge** runs a Lambda function inside **Amazon CloudFront**, at one of four trigger points on a request: viewer-request, origin-request, origin-response and viewer-response. It can rewrite or reject requests and responses close to the viewer. In exchange it has strict rules:
- Node.js or Python only;
- `us-east-1` only;
- no environment variables, VPC or layers;
- 128 MB and 5 s at the viewer triggers;
- a published **version** is the only thing CloudFront will accept.

The lighter **CloudFront Functions** runtime covers the viewer triggers for simple rewrites. This matters because the choice between a CloudFront Function, Lambda@Edge and a regional function is a decision about latency, cost and where data lives. Edge code is for what must happen before a viewer is answered. Everything else belongs in a region, near the data.

This lab ran on **Floci 1.7.0**. Lambda, S3, S3 event delivery and CloudWatch Logs all worked. CloudFront answered (Path A) but stores the distribution **without** its function associations, so the association configuration was also validated structurally (Path B). No emulator executes Lambda@Edge on a request path, so the functions were invoked directly with genuine CloudFront events and chained by a script.

---

## 3. Use Case

Edge functions are used wherever a decision must be made before the cache or the origin is involved:
- authenticating a token before serving private content (paywalled media, signed downloads, student records);
- normalising URIs so one object has one cache entry;
- redirects and A/B routing at the edge;
- adding security headers a storage origin cannot set.

Regional functions handle everything that happens after the fact. Image thumbnails on upload, notifications, indexing and audit trails are all S3-triggered Lambdas.

For USMS, a student requests `/transcripts/2026/stu-00417.json`:
- `usms-edge-viewer-request` lowercases the URI and returns a `403` itself if the authentication header is missing, so the origin is never contacted;
- on a cache miss CloudFront fetches from `usms-student-data`, and `usms-edge-origin-response` adds HSTS, `nosniff`, a frame policy, a referrer policy and a transcript cache policy before the object is cached;
- separately, every `.json` upload under `transcripts/` triggers the regional `usms-transcript-notifier`, which the SNS lab will turn into a real notification.

---

## 4. System Architecture / Design

```mermaid
flowchart TB
    V(("Student's browser\nGET /transcripts/2026/STU-00417.json"))
    subgraph CF["usms-transcript-cdn  (ECVSW1LX1S885Y; associations validated from the template, Path A + B)"]
        VR["(1) viewer-request\nusms-edge-viewer-request:2\nnodejs20.x 128 MB 5 s, no env vars\nlowercase URI; no x-usms-student -> 403"]
        C[("edge cache\nkey: uri + x-usms-student\nno cookies, no query")]
        OR["(3) origin-response\nusms-edge-origin-response:3\n4 security headers + CSP (Ex 1)\ncache-control; x-usms-edge-chain"]
    end
    subgraph S3["usms-student-data  (us-east-1, created Step 5)"]
        OBJ["transcripts/evidence/*.json\nno bucket policy yet (S3 lab)"]
        N["notification usms-transcript-upload\nObjectCreated:*  prefix transcripts/  suffix .json"]
    end
    subgraph REG["regional"]
        NOT["usms-transcript-notifier:live -> 1\npython3.12 256 MB 30 s, env vars\nresource policy: s3.amazonaws.com, SourceArn bucket"]
        LG["/aws/lambda/usms-transcript-notifier\nUSMS_NOTIFY lines"]
    end
    subgraph IAM["IAM"]
        ER["usms-edge-exec-role (Ex 2)\ntrust lambda + edgelambda + SourceAccount\nUSMSEdgeBasic: logs on /aws/lambda/*usms-edge-* only"]
        LR["usms-lambda-exec-role (Lab 01)\ntrust lambda + edgelambda + SourceAccount (Step 6)\nUSMSLambdaBasic: logs + s3:GetObject"]
    end
    V --> VR
    VR -- "403, origin never contacted" --> V
    VR -- allow --> C
    C -- miss --> OBJ
    OBJ --> OR --> C --> V
    OBJ -. upload .-> N -. "s3:ObjectCreated" .-> NOT --> LG
    VR -. runs as .-> ER
    OR -. runs as .-> ER
    NOT -. runs as .-> LR
```

*Image Source: Mermaid diagram authored for this report from the lab's Section 5 architecture, with the versions, roles and identifiers as they were left on this build.*

---

## 5. Implementation Procedure

All commands were run with AWS CLI v2 against Floci from `aws-floci-course/`, continuing from Labs 01 to 09. Every lab command was run under `bash`, because the tool shell's zsh corrupts ARNs (Lab 09).

<br>

#### Step 1: Start the environment

`floci-up.sh` found Floci running under Compose (idempotent) and verified `/app/data -> /home/kp/floci-data`. This repository's `floci-storage-check.sh` is Lab 01's six-section version, which prints `[ok]` per section rather than a `PASS=16` total. Every check was `[ok]`, including storage mode `hybrid`, and none failed.

![Step 1 screenshot](../../screenshots/lab10/s1.png)

<br>

#### Step 2: Source every lab environment file

All nine env files were `sourced` in the lab's order. `whoami.sh` reported account `000000000000` and `[ok] … this is Floci, not real AWS`. `USMS_BUCKET_NAME` is `usms-student-data` and the account is `000000000000`. `USMS_ROLE_LAMBDA` holds the role's **ARN** in this repository, so `--role-name` gets `${USMS_ROLE_LAMBDA##*/}`. `COURSE_ROOT` points at `~/aws-floci-course`, which does not exist here, so it was exported as the real path for this lab's shells.

![Step 2 screenshot](../../screenshots/lab10/s2.png)

<br>

#### Step 3: Create this lab's directories

`labs/lab-10-lambda-edge/` was created with one directory per function, because each archive is built from inside its own directory, and `source tree ready` printed.

![Step 3 screenshot](../../screenshots/lab10/s3.png)

<br>

#### Step 4: Probe what this build supports

Lambda (functions and layers), S3 and Logs were SUPPORTED, and so was **CloudFront**, which selects **Path A** for Step 15. `iam get-role` first read UNSUPPORTED, but that was the lab passing the ARN; re-probed by name, it was SUPPORTED. The log behaviour found in Step 10 was appended to `outputs/lab-10-support-probe.txt`.

![Step 4 screenshot](../../screenshots/lab10/s4.png)

<br>

#### Step 5: Create the origin bucket (Checkpoint 1)

`create-bucket` returned `/usms-student-data` with no `LocationConstraint` (the `us-east-1` rule), and three tags were added. `head-bucket` exited **0**: for the first time in the course, Lab 03's probe would succeed. `USMSStudentDataReadWrite`'s resources are `arn:aws:s3:::usms-student-data` and `…/*`, so **from this step on it grants real access** to `usms-ec2-app-role`, `usms-ecs-task-role` and `usms-eks-node-role`. Lab 09's `USMSStudentDataReadOnly` does the same for `usms-transcripts-reader-role`.

![Step 5 screenshot](../../screenshots/lab10/s5.png)

<br>

#### Step 6: Give the execution role the edge principal (Checkpoint 2)

`usms-lambda-exec-role` trusted `lambda.amazonaws.com` only, but **with Lab 09's confused-deputy conditions**. The lab's document has no Condition, and applying it as written would have undone Lab 09 Exercise 2. The committed `policies/trust-lambda-edge.json` therefore names `lambda` **and** `edgelambda` in one statement and keeps **`aws:SourceAccount`**. It drops the `SourceArn …:function:*` condition, which edge replication does not satisfy. The verify read **`2`** and **`edgelambda.amazonaws.com`**, and the Lab 09 audit stays at HIGH=0.

![Step 6 screenshot](../../screenshots/lab10/s6.png)

<br>

#### Step 7: Write the viewer-request handler

The handler was written with a **quoted** heredoc, so its 55 lines contain `studentId` 3 times, and line 51 keeps `${studentId.toLowerCase()}` intact. There is no local Node.js, so it was syntax-checked in `node:22-alpine`: `syntax OK`.

![Step 7 screenshot](../../screenshots/lab10/s7.png)

<br>

#### Step 8: Package and create the function

The archive has one entry, `index.mjs`, at its root. `create-function` returned `arn:aws:lambda:us-east-1:000000000000:function:usms-edge-viewer-request`. The configuration reads `nodejs20.x`, `index.handler`, **128 MB, 5 s** (the viewer caps), `State Active`, `Version $LATEST`.

![Step 8 screenshot](../../screenshots/lab10/s8.png)

<br>

#### Step 9: Invoke with a real CloudFront event (Checkpoint 3)

The first invoke took 43 s, which is the runtime image's cold start. `Status 200`, `Error None`. The returned **request** has `uri` `/transcripts/2026/stu-00417.json` (lower case) and a new `x-usms-edge: viewer-request-allow;student=stu-00417`, and the assertion printed `viewer-request allow path: correct`. In the "Your turn", the same event without the header returned a **response** object: `status 403`, `Forbidden`, `x-usms-edge: viewer-request-deny`, a JSON body and **no `uri` key**.

![Step 9 screenshot](../../screenshots/lab10/s9.png)

<br>

#### Step 10: Read the function's logs

This build returns **no `LogResult`**. The field is `None`, and the lab's pipe into `openssl base64 -d` turns that text into garbage, so it was printed raw instead. The log group `/aws/lambda/usms-edge-viewer-request` and one stream exist, with 0 events: the handler never logs, and Floci writes no `START`/`END`/`REPORT` lines. As the lab directs, the evidence that it ran is the returned payload.

![Step 10 screenshot](../../screenshots/lab10/s10.png)

<br>

#### Step 11: Publish a version (Checkpoint 4)

`publish-version` returned **1**, and the qualified ARN is `…:usms-edge-viewer-request:1`. `list-versions-by-function` shows `$LATEST` and `1`, and the `grep -qE ':[0-9]+$'` check printed `ARN is version-qualified - the edge would accept this`.

![Step 11 screenshot](../../screenshots/lab10/s11.png)

<br>

#### Step 12: The origin-response function

The handler declares its four headers as data in `SECURITY_HEADERS`. It was created with the same shape (128 MB, 5 s, `Active`), deliberately sized to the work and not to the origin-trigger allowance of 10,240 MB and 30 s.

![Step 12 screenshot](../../screenshots/lab10/s12.png)

<br>

#### Step 13: Invoke it and publish its version

The response kept the origin's `content-type`, `etag` and `server`, and added the four security headers, `cache-control: public, max-age=300, s-maxage=3600` and **`x-usms-edge-chain: viewer-request-allow;student=stu-00417;origin-response`**. That chain header is the first evidence the two functions compose. Version 1 was published: `…:usms-edge-origin-response:1`.

![Step 13 screenshot](../../screenshots/lab10/s13.png)

<br>

#### Step 14: Check against the edge restrictions (Checkpoint 5)

Setting two environment variables on the viewer function **succeeded**. Lambda allows them, and only a CloudFront association would refuse them. Clearing them took `Variables={}`. `edge_eligibility` then printed six `ok` lines for each function, and `grep -c '  NO   '` printed `0`, followed by `0 failures - both functions are edge-eligible`. Version 1 was published before the mistake, so it never carried the variables.

![Step 14 screenshot](../../screenshots/lab10/s14.png)

<br>

#### Step 15: Associate with CloudFront (Checkpoint 6)

The config (an **unquoted** heredoc, so the version ARNs expand) names `viewer-request → …:1` and `origin-response → …:1`, and forwards one header and no cookies. **Path A:** `create-distribution` returned `ECVSW1LX1S885Y`, `ECVSW1LX1S885Y.cloudfront.net`, `Deployed`, enabled. Floci had **dropped some of the config**:
- **`LambdaFunctionAssociations` reads back `Quantity: 0`**;
- `ForwardedValues` and the TTLs are missing;
- `AllowedMethods` has `CachedMethods` merged in, giving 4 items.

`update-distribution` did the same. So I also ran **Path B**'s eleven structural checks on the template: **11 ok, 0 errors**.

![Step 15 screenshot](../../screenshots/lab10/s15.png)

<br>

#### Step 16: Run the edge chain end to end (Checkpoint 7)

`usms-edge-simulate.sh` runs viewer-request, then a simulated S3 origin, then origin-response, by direct invocation. **Allow:** a three-stage chain, URI normalised, status 200, five added headers, and `x-usms-edge-chain` holding the first function's stamp plus the second's marker, which only genuine composition produces. **Deny:** a chain of one, `403`, origin never contacted. The allow trace was restored for Exercise 5. I also fixed one small defect in the script: the deny path exited before deleting its temporary file.

![Step 16 screenshot](../../screenshots/lab10/s16.png)

<br>

#### Step 17: Write the regional notifier

`notifier.py` was written with a quoted heredoc and passed `py_compile`. Its two `os.environ.get` calls are exactly what the edge functions are not allowed to have.

![Step 17 screenshot](../../screenshots/lab10/s17.png)

<br>

#### Step 18: Create, publish and alias the notifier (Checkpoint 8)

The notifier is `python3.12`, `notifier.handler`, 256 MB and 30 s, with `USMS_BUCKET` and `USMS_NOTIFY_CHANNEL`. Version **1** was published, and alias **`live → 1`** is `…:usms-transcript-notifier:live`. In the "Your turn", publishing unchanged code gave version **2** on Floci (real AWS would return version 1). `live` moved to **2** and back to **1**, and `$LATEST`, `1` and `2` were listed throughout. On this build `get-function-configuration --qualifier` ignores the qualifier and always reports `$LATEST`; `get-alias` reports the real mapping.

![Step 18 screenshot](../../screenshots/lab10/s18.png)

<br>

#### Step 19: Let S3 invoke the function

`add-permission --qualifier live` created `usms-s3-transcript-upload`: `s3.amazonaws.com`, `lambda:InvokeFunction` only, on `…:live`, with `ArnLike AWS:SourceArn arn:aws:s3:::usms-student-data`. The assertion printed `resource policy: scoped to one bucket in one account`, but the readback shows Floci **silently dropped `--source-account`**. Because S3 bucket ARNs carry no account ID, on real AWS that condition is what stops a re-created bucket of the same name in another account. The unqualified function has no policy: the statement is on the alias only.

![Step 19 screenshot](../../screenshots/lab10/s19.png)

<br>

#### Step 20: Wire the notification and fire it (Checkpoint 9)

The notification `usms-transcript-upload` targets `…:live`, for `s3:ObjectCreated:*`, with `prefix transcripts/` and `suffix .json`. The candidate loop picked **Lab 08's** `outputs/lab-08-scaling-evidence.json`, which was uploaded as `transcripts/evidence/lab-08-scaling-evidence.json` (3118 bytes). It is the first object in the course's transcripts bucket.

![Step 20 screenshot](../../screenshots/lab10/s20.png)

<br>

#### Step 21: Prove the notifier ran

**S3 event delivery works on this build.** About 45 s after the upload (the Python cold start), the log group held `usms-transcript-notifier: 1 record(s)…` and `USMS_NOTIFY {… "key": "transcripts/evidence/lab-08-scaling-evidence.json", "readable": true, "size": 3118}`. `boto3` inside the container reached Floci's S3 and found the object. The synthetic-event fallback also ran: `processed: 1`, with `read_error: ClientError` for its non-existent key. In the "Your turn", `notes/ignore-me.json` (wrong prefix) and `transcripts/evidence/ignore-me.txt` (wrong suffix) were uploaded. The `USMS_NOTIFY` count stayed at 3 and no log line names `ignore-me`, so the **filter** excluded them before the function was invoked.

![Step 21 screenshot](../../screenshots/lab10/s21.png)

<br>

#### Step 22: Restart and read everything back (Checkpoint 10)

The inventory covers:
- 3 functions with runtimes and memory;
- viewer version 1;
- `live 1`;
- 3 objects;
- the notification id.

It was identical after `floci-down.sh` and `floci-up.sh`: **`IDENTICAL - every Lab 10 artefact survived the restart`**. The distribution, resource policy and two-principal trust also survived. The stronger check, re-running `usms-edge-simulate.sh`, still produced the composed chain header, so the code survived, not just the names. The restart stopped `usms-web-01` (as in Labs 08 and 09), so it was started again, and Labs 02 to 09's verifiers then matched the pre-lab baseline exactly: **`NOTHING BROKE`**.

![Step 22 screenshot](../../screenshots/lab10/s22.png)

<br>

#### Step 23: `configs/lab-10.env`

**25 exports**, `all values populated`, and `sources cleanly`. The CloudFront lines carry real values (`yes`, `ECVSW1LX1S885Y`, its domain). The file is generated by a re-runnable script and was regenerated after the exercises, so the version ARNs follow the distribution config (viewer `:2`, origin `:3`) and `USMS_EDGE_ROLE_ARN` is `usms-edge-exec-role`.

![Step 23 screenshot](../../screenshots/lab10/s23.png)

<br>

#### Step 24: Check what Git sees, and commit (Checkpoint 11)

The look before staging found a problem the lab says cannot happen. **`git status` listed `labs/lab-10-lambda-edge/transcript-notifier/__pycache__/notifier.cpython-314.pyc`**: this repository's `.gitignore` had no `__pycache__` rule, and the lab's `git add labs/lab-10-lambda-edge` would have committed bytecode. I added `__pycache__/` and `*.pyc`, and `git check-ignore -v` now names the rule. No `outputs/` path or `.zip` appears, the archive and trace are ignored by `.gitignore:8:outputs/*`, and `git ls-files outputs/` lists only `.gitkeep`. Paths were then added explicitly.

![Step 24 screenshot](../../screenshots/lab10/s24.png)
![Step 24 git log](../../screenshots/lab10/s24b.png)

<br>

#### Section 8.1: `verify-lab-10.sh`

**`PASS=51 FAIL=0`.** The first run gave `PASS=46 FAIL=5`, from two defects in the script's text, each fixed with a comment:
- `ROLE_NAME` was the role ARN from `lab-01.env`, which failed all four execution-role checks;
- the "no secret is tracked" check matched the deliberately tracked `outputs/.gitkeep` (the same bug as Labs 08 and 09).

The two checks that substitute for enforcement Floci lacks both pass: the template literal survived, and every associated ARN is version-qualified.

![Section 8.1 screenshot](../../screenshots/lab10/s25.png)

<br>

#### Section 8.2 and Section 16: cleanup script and next-lab readiness

`lab-10-cleanup.sh` is built and passes `bash -n`, and was **not run**. It needs `DELETE USMS EDGE FUNCTIONS` typed in full, and works inside-out:
1. the notification first;
2. then the distribution;
3. then the permission and alias;
4. then the functions (all versions);
5. then the objects and the bucket.

It leaves Lab 01's role alone. Section 16's checks:
- `verify-lab-10.sh` is `51/0`;
- 25 exports;
- the bucket is present;
- `get-bucket-policy` fails (correct, the S3 lab applies it);
- `live` points at `1`.

`floci snapshot save` returned HTTP 400, so the data was archived with Floci stopped to `~/floci-data-lab-10.tar.gz` (951 KB). After that second restart `usms-web-01` was started again, and all seven verifiers matched.

![Section 8.2 screenshot](../../screenshots/lab10/s26.png)

<br>

#### Independent exercises

All five are documented in `labs/lab-10-lambda-edge/exercises.md`:

1. **`Content-Security-Policy: default-src 'self'`** was added as one data line, deployed and published as **version 2**, and the distribution config was pointed at `:2`. Floci runs `$LATEST` for every qualifier, so version 1 was proven through its bytes instead: the archive rebuilt from the Step 12 source has **the same SHA-256 as version 1's recorded `CodeSha256`**, and running it gives **4** security headers, against **5** for version 2.
2. **`usms-edge-exec-role`** with **`USMSEdgeBasic`** grants logs only, on `/aws/lambda/usms-edge-*` and the replicas' `/aws/lambda/us-east-1.usms-edge-*` in any region. Simulated: own logs allowed, the notifier's logs and `s3:GetObject` denied. Both edge functions were repointed and published (viewer `:2`, origin `:3`). `list-versions-by-function` shows **version 1 still on `usms-lambda-exec-role`**: a version freezes its role, so a rollback restores the old privileges too.
3. **`usms-edge-report.sh`** emits one JSON array with a `reasons` list. Both edge functions are eligible, and the notifier is not because of its environment variables. It was tested for stdout/stderr separation, runs from `~` and `/`, functions with no `Environment` key, and an empty prefix. Under the exercise's own caps the notifier fails one rule, not two, and the write-up explains where the "two" comes from.
4. **`notes/lab-10-edge-design.md`** gives:
   - one CloudFront Function at viewer-request;
   - response headers and cache policies instead of response-path code;
   - a cache key of the URI alone;
   - invalidation-on-correction against ETag revalidation, with what to measure;
   - the refusal report from CloudFront standard logs via Athena;
   - origin failover as the requirement an edge function is the wrong tool for.
5. **`usms-s3-readiness.sh`** validates Lab 09's draft against the real bucket (PASS) and confirms it is **not** applied (`NoSuchBucketPolicy`). It also warns that the draft's `Deny` + `NotPrincipal` with role ARNs would lock out the listed roles on real AWS. The allow trace was uploaded and the notifier saw it **through real event delivery**. The readiness file is reproducible and git-ignored.

![Exercise 1](../../screenshots/lab10/ex1.png)
![Exercise 2](../../screenshots/lab10/ex2.png)
![Exercise 3](../../screenshots/lab10/ex3.png)
![Exercise 4](../../screenshots/lab10/ex4.png)
![Exercise 5](../../screenshots/lab10/ex5.png)

---

## 6. Results and Evidence

### 6.1 CLI Output

**Screenshot 1: the viewer-request function on both paths: request continued, or 403 returned (Checkpoint 3, Step 9)**

![Checkpoint 3](../../screenshots/lab10/s9.png)

*Image Source: `aws-floci-course/screenshots/lab10/s9.png`*

<br>

**Screenshot 2: the CloudFront distribution record, the dropped associations, and the structural validation (Checkpoint 6, Step 15)**

![Checkpoint 6](../../screenshots/lab10/s15.png)

*Image Source: `aws-floci-course/screenshots/lab10/s15.png`*

<br>

**Screenshot 3: the edge chain composing, and the deny path stopping at the edge (Checkpoint 7, Step 16)**

![Checkpoint 7](../../screenshots/lab10/s16.png)

*Image Source: `aws-floci-course/screenshots/lab10/s16.png`*

<br>

**Screenshot 4: an S3 upload invoking the notifier through `live`, and the filter excluding two keys (Step 21)**

![Step 21](../../screenshots/lab10/s21.png)

*Image Source: `aws-floci-course/screenshots/lab10/s21.png`*

<br>

**Screenshot 5: `verify-lab-10.sh` at `PASS=51 FAIL=0` (Section 8.1)**

![verify-lab-10](../../screenshots/lab10/s25.png)

*Image Source: `aws-floci-course/screenshots/lab10/s25.png`*

<br>

All screenshots referenced in Section 5 are stored in `aws-floci-course/screenshots/lab10/`.

### 6.2 AWS Console Verification

Not applicable. Floci is a CLI-only emulator with no web console.

---

## 7. Analysis and Discussion

The lab built what it set out to:
- the origin bucket the IAM policies had named since Lab 01;
- two edge functions that are edge-eligible, versioned and associated by version-qualified ARN;
- a regional notifier behind an alias, with a resource policy scoped to one bucket;
- an S3 notification that delivered real events and honoured its filter.

All of it survived a restart, and Labs 02 to 09 report exactly what they did before. `verify-lab-10.sh` is at `PASS=51 FAIL=0`.

**Observed, recorded, conceptual.**

- **Observed** on this build:
  - functions created and invoked, and the CloudFront event structure;
  - a request modified and a request refused;
  - a response modified, and the two functions composing;
  - versions, aliases and the rollback;
  - the resource policy, the bucket and objects;
  - S3 event delivery and the filter;
  - the function's own `boto3` call reaching S3;
  - persistence.
- **Recorded only:**
  - the two-principal trust rule;
  - the distribution's associations (Floci drops them);
  - the qualified-ARN rule;
  - the no-environment-variables rule and the caps;
  - the resource policy's enforcement.
- **Not available at all, and not claimed:** replication to edge locations, the cache and its hit ratio, edge latency, cold-start behaviour at the edge, and cost.

The most useful findings were again about **evidence**. Four commands returned success and did something other than what was asked:
- `create-distribution` dropped both associations;
- `add-permission` dropped `--source-account`;
- `invoke --qualifier 1` ran `$LATEST`;
- `get-function-configuration --qualifier 1` described `$LATEST`.

The lab's own `verify` checks passed on three of them, because they test for presence, not for the exact value. Each was caught by reading back through a second path. For Exercise 1 that path was a hash comparison against the per-version `CodeSha256`, which turned "Floci cannot show version 1" into a proof about version 1's exact bytes.

Issues encountered and how each was resolved:

- **Role variables stored as ARNs:** stripped with `${VAR##*/}` in Step 4's probe, Step 6 and `verify-lab-10.sh`.
- **`COURSE_ROOT` pointing at a non-existent directory:** exported as the real path for this lab's shells.
- **Lab 09's trust conditions vs the lab's unconditioned trust document:** merged, keeping `SourceAccount`.
- **No local Node.js:** syntax-checked in `node:22-alpine`.
- **No `LogResult`:** printed raw instead of decoding `None`. The handler's own output was read from the log group with `filter-log-events`.
- **CloudFront dropping associations:** Path A plus Path B, with the template as the record.
- **`--qualifier` ignored:** per-version `CodeSha256` and `Role` from `list-versions-by-function`, plus a byte-exact rebuild of version 1.
- **`--source-account` dropped:** recorded, with why it matters for S3.
- **Two `verify-lab-10.sh` defects:** fixed with comments.
- **No `__pycache__` rule in `.gitignore`:** added before anything was staged.
- **Restarts stopping `usms-web-01`:** started again through the API after both restarts.
- **`floci snapshot` returning HTTP 400:** the data directory was archived instead.

---

## 8. Reflection

**1. What did you learn about this AWS service?**

That a Lambda function is two separate permission questions and one immutable artefact. The **execution role** says what the code may do, and the **resource policy** says who may start it. A **version** freezes code, configuration and role together, which is exactly why CloudFront accepts only a version: it replicates non-transactionally to hundreds of locations, so the thing it replicates must never change. An alias is the right tool for a regional trigger for the opposite reason: it can move. I also learned to place code by asking "must this happen before the viewer is answered?":
- the auth gate and URI normalisation, yes, at viewer-request;
- headers that can be cached, once per miss at origin-response;
- notifying the registrar, never, so it is regional.

**2. What challenges did you encounter?**

Telling the emulator's behaviour from the service's. CloudFront "supported" the API but kept the associations nowhere, and Lambda accepted a qualifier and ignored it. In both cases the friendly reading, that it worked, would have produced confident claims about things that never happened. The other challenge was the course's own accumulated state:
- Lab 09's trust conditions, which the lab's document would have silently removed;
- a `.gitignore` that did not do what this lab assumed;
- environment variables holding ARNs where the lab expected names.

**3. How would you apply this service in a real-world cloud environment?**

I would:
- put cheap, stateless request logic (rewrites, redirects, token checks) in **CloudFront Functions** first, and use Lambda@Edge only where a network call or the origin triggers are needed;
- set static security headers with a **response headers policy** rather than code;
- check edge eligibility in CI before any association (no environment variables, caps, version-qualified ARNs), because CloudFront rejects mistakes late and in a different API call;
- give edge functions their own logs-only role, as in Exercise 2;
- scope every service-invoke permission with source ARN **and** source account;
- deploy regional functions through aliases with weighted traffic shifting (CodeDeploy) so a rollback is one pointer move.

**4. What additional concepts or features would you like to explore?**

CloudFront KeyValueStore with CloudFront Functions for token verification, signed URLs and cookies, and origin access control for S3. I would also like to explore origin groups and failover, Lambda function URLs, Lambda SnapStart and provisioned concurrency for cold starts, S3 Event Notifications through EventBridge instead of direct Lambda targets, and CloudFront real-time logs into Kinesis for the kind of refusal reporting the registrar asked for.

---

## 9. Conclusion

The objectives were achieved on this Floci build, with the CloudFront association recorded rather than observed:

- `usms-student-data` exists, so `USMSStudentDataReadWrite` grants real access for the first time;
- `usms-edge-viewer-request` and `usms-edge-origin-response` are edge-eligible, published, and composed by `usms-edge-simulate.sh` (allow passes three stages, deny stops at one);
- the distribution `ECVSW1LX1S885Y` exists, and its association config passed all eleven structural checks;
- `usms-transcript-notifier:live` is invoked by real S3 events, filtered to `transcripts/*.json`, and allowed to be invoked only by `s3.amazonaws.com` from this bucket;
- everything survived a restart, the earlier verifiers are unchanged, and `configs/lab-10.env` has 25 populated exports.

Key concepts learned:
- the CloudFront event structure and header shape;
- the four trigger points, their caps, and the cache's position between them;
- request-or-response returns;
- versions versus aliases, and why the edge refuses aliases;
- the execution role versus the resource policy;
- the confused deputy and source conditions;
- S3 event notifications and filters;
- CloudFront Functions versus Lambda@Edge versus regional functions.

Skills developed include packaging and versioning functions, building events by hand to test handlers in isolation, validating configuration an emulator will not validate, and proving a claim about an immutable artefact by its hash.

---

## 10. Appendix

| Item | Path |
|---|---|
| Function source | `aws-floci-course/labs/lab-10-lambda-edge/edge-viewer-request/index.mjs`, `edge-origin-response/index.mjs`, `transcript-notifier/notifier.py` |
| Policy documents | `aws-floci-course/policies/trust-lambda-edge.json`; Exercise 2: `usms-edge-basic-policy.json` |
| Events and request bodies | `aws-floci-course/templates/lab-10-*.json` (viewer allow and deny events, origin-response event, distribution config, bucket notification, S3 event) |
| Generated names and values | `aws-floci-course/configs/lab-10.env` (25 exports) |
| Scripts | `aws-floci-course/scripts/utilities/usms-edge-simulate.sh`, `verify-lab-10.sh`; Exercises: `usms-edge-report.sh`, `usms-s3-readiness.sh` |
| Cleanup script (not run) | `aws-floci-course/scripts/cleanup/lab-10-cleanup.sh` |
| Exercises write-up | `aws-floci-course/labs/lab-10-lambda-edge/exercises.md` |
| Edge design (Exercise 4) | `aws-floci-course/notes/lab-10-edge-design.md` |
| Notes, limitations, review questions | `aws-floci-course/notes/lab-10-notes.md` |
| `.gitignore` | `__pycache__/` and `*.pyc` added (Step 24) |
| Evidence files (git-ignored) | `aws-floci-course/outputs/lab-10-*`, the three `.zip` archives |
| Floci data archive | `~/floci-data-lab-10.tar.gz` (outside the repository) |
| All screenshots | `aws-floci-course/screenshots/lab10/` |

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

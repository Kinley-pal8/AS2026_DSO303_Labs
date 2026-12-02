# Lab 10 Notes

## Support path

Floci **1.7.0**. Step 4's probe:

| Probe | Result |
|---|---|
| lambda `list-functions`, `list-layers` | SUPPORTED |
| s3 `list-buckets` | SUPPORTED |
| logs `describe-log-groups` | SUPPORTED |
| cloudfront `list-distributions` | **SUPPORTED**, so Step 15 took **Path A** |
| iam `get-role` | UNSUPPORTED on the first run. That was the lab's command, not Floci: it passes `$USMS_ROLE_LAMBDA`, which this repository's `lab-01.env` stores as an **ARN**. Re-probed with `${USMS_ROLE_LAMBDA##*/}`: SUPPORTED |

Path A held only partly. `create-distribution` returns a distribution (`ECVSW1LX1S885Y`, `Deployed`, enabled), but this build **drops several fields** from the config:

- `LambdaFunctionAssociations` comes back as `Quantity: 0`;
- `ForwardedValues`, `MinTTL`, `DefaultTTL` and `MaxTTL` are missing;
- `CachedMethods` is merged into `AllowedMethods` (4 items).

`update-distribution` with the same config does the same, so the associations cannot be read back from the API at all. I therefore ran Path A (the distribution record) **and** Path B's eleven structural checks on `templates/lab-10-distribution-config.json` (11 ok, 0 errors). The template file is the record of the associations, which is also what `verify-lab-10.sh` reads.

## What this build does and does not do with Lambda

| Behaviour | Observed on Floci 1.7.0 | Real AWS |
|---|---|---|
| Runtimes | `nodejs20.x` and `python3.12` both accepted, run in `public.ecr.aws/lambda/nodejs:20` and `python:3.12` containers; the first invoke took **43 s** (cold image start) | Same contract, much faster cold starts |
| `--log-type Tail` | **No `LogResult` at all**; the field is `None`. The lab's `\| openssl base64 -d -A` then decodes the text `None` into garbage bytes | Always returns the last 4 KB |
| Log group | `/aws/lambda/<fn>` and a stream are created on the first invoke. The handler's `print()` lines are captured (the notifier's `USMS_NOTIFY` lines are searchable with `filter-log-events`), but there are **no `START`/`END`/`REPORT` platform lines** | Platform lines on every invocation |
| `get-function-configuration --qualifier X` and `get-function --qualifier X` | **Ignore the qualifier**: `live`, `1` and `2` all return the `$LATEST` record (Version `$LATEST`, current role, current CodeSha256) | Return that version's frozen configuration |
| `invoke --qualifier X` | **Runs `$LATEST`'s code for every qualifier**: `ExecutedVersion` is always `$LATEST`, and after Exercise 1 `--qualifier 1` returned five headers | Runs exactly that version |
| Stored code | **One code snapshot per function** (`awslambda-us-east-1-tasks/snapshots/000000000000/<fn>`), overwritten by `update-function-code` | Every version's code kept |
| Version metadata | `list-versions-by-function` keeps each version's own `CodeSha256` and **`Role`** correctly, and `get-alias` resolves correctly | Same |
| `publish-version` on unchanged code | Creates a new version (Step 18's "Your turn" got version 2) | Returns the **existing** latest version when neither code nor configuration changed |
| `add-permission --source-account` | **Silently dropped**: the stored statement has the `ArnLike AWS:SourceArn` condition only | Both conditions stored and enforced |
| S3 → Lambda notification | **Delivered**, about 45 s after the upload on a cold container and about 10 s warm. Prefix and suffix filters honoured | Seconds |
| Outbound S3 call from the function | `boto3` inside the container reached Floci's S3 (`readable: true` on a real object, `ClientError` on the synthetic key) | Uses the execution role's credentials |
| Resource policy, trust policy, execution role | Stored, not evaluated (the lab says so) | Enforced |

Because `--qualifier` is ignored, two things the exercises ask to show by invoking or reading a version were proven another way:
- **Exercise 1** (version 1 still returns four headers): version 1's archive was rebuilt from the Step 12 source with its original timestamp. Its SHA-256 equals version 1's recorded `CodeSha256` (`N6z7Fn2/…`) byte for byte, and running those bytes in `node:22-alpine` gives four security headers, against five for version 2.
- **Exercise 2** (version 1 keeps the old role): read from `list-versions-by-function`, which stores the role per version.

## Adaptations to this repository

- **`COURSE_ROOT` in `configs/course.env` points at `~/aws-floci-course`, which does not exist.** The repository is at `~/Desktop/DSO303/aws-floci-course`. Steps 8, 12 and 18 write the `.zip` to `"$COURSE_ROOT/outputs/…"`, so I exported `COURSE_ROOT=$PWD` for this lab's shells. I did not edit the committed `course.env`, because earlier labs' scripts derive the path from `${BASH_SOURCE[0]}` and never needed it.
- **`USMS_ROLE_LAMBDA` is an ARN** (as in Lab 09), so `--role-name` gets `${USMS_ROLE_LAMBDA##*/}`. `verify-lab-10.sh`'s `ROLE_NAME` has the same fix, with a comment.
- **`floci-storage-check.sh` in this repository is the six-section version from Lab 01.** It prints `[ok]` per section and no `PASS=16 FAIL=0` total. All five checks it prints were `[ok]` and none failed.
- **Every command ran under `bash`**: the tool shell is zsh, whose `:r` modifier corrupted ARNs in Lab 09.
- **No local Node.js.** `node --check` fell through to the lab's message, so I syntax-checked both handlers with `docker run node:22-alpine node --check` as well.
- **Step 6 trust policy, merged with Lab 09.** Lab 09 Exercise 2 had already pinned this role's trust to `aws:SourceAccount 000000000000` and `ArnLike aws:SourceArn arn:aws:lambda:us-east-1:000000000000:function:*`. The lab's two-principal document has no Condition. Applying it as written would have undone Lab 09's confused-deputy fix and brought back a HIGH finding. The committed `policies/trust-lambda-edge.json` names both principals in one statement, so the lab's `Statement[0]` checks still read 2, and it keeps the **`aws:SourceAccount`** condition. It drops the function-ARN `SourceArn`, because edge replication and invocation through `edgelambda.amazonaws.com` are not a regional Lambda function source. AWS's Lambda@Edge examples use no condition at all, so **on real AWS I would test the `SourceAccount` condition against a real association before relying on it**. The Lab 09 IAM audit stays at HIGH=0.
- **Tags say `Lab=06`** on the bucket and functions because the lab text uses that value (this lab was Lab 06 in an earlier numbering). I kept the lab's values.
- **`verify-lab-10.sh` defects, fixed with comments:**
  - `ROLE_NAME` was the ARN, which broke four checks;
  - the "no secret is tracked" check matched the deliberately tracked `outputs/.gitkeep` (Lab 08's and Lab 09's bug again).
  Result: `PASS=51 FAIL=0`.
- **`.gitignore` had no `__pycache__` rule.** The lab says it does (Step 17), and Step 24's `git add labs/lab-10-lambda-edge` would have committed `notifier.cpython-314.pyc`. Added `__pycache__/` and `*.pyc`, and confirmed with `git check-ignore -v`.
- **`usms-edge-simulate.sh` deny path** exited before deleting `outputs/.edge-step1.json`. Added an `rm -f` before its `exit 0`.
- **`floci snapshot save`** returned HTTP 400, so the data directory was archived to `~/floci-data-lab-10.tar.gz` (951 KB) with Floci stopped, as Section 16 describes.
- **`configs/lab-10.env` was regenerated after the exercises** by the re-runnable `outputs/lab-10-write-env.sh`. The version ARNs follow the distribution config (viewer `:2`, origin `:3`), and `USMS_EDGE_ROLE_ARN` is the role of the associated version (`usms-edge-exec-role`). It still has 25 exports and no empty values.
- **Restarts stop EC2 instances** (as in Labs 08 and 09). After both restarts (Step 22 and the Section 16 archive), `usms-web-01` was started again through the API. Labs 02 to 09 then read `36/0, 36/0, 39/0, 47/2, 39/3, 48/2`, identical to before Lab 10.

## Step 9 "Your turn": the deny path

`templates/lab-10-viewer-request-denied.json` is the allow event without the `x-usms-student` header and with `requestId` `lab06-deny-0001` (a `diff` shows exactly those two changes). The invoke returned `Status 200`, `Error None`. The output is a **response** object with `status: "403"`, `statusDescription: "Forbidden"`, `x-usms-edge: viewer-request-deny`, `cache-control: no-store` and a JSON body, and **no `uri` key**. The function did not fail; it decided.

## Step 18 "Your turn": roll forward and back

`publish-version` with no change produced version **2** (real AWS would have returned version 1, see the table). `update-alias live → 2` and `get-alias` read `live 2`, then `update-alias live → 1` read `live 1`. `list-versions-by-function` showed `$LATEST`, `1` and `2` throughout. No trigger was touched: the bucket notification targets `…:live` and never named a number.

## Step 21: delivery worked, and the filter held

The Step 20 upload produced, in `/aws/lambda/usms-transcript-notifier`:

```text
usms-transcript-notifier: 1 record(s), channel=stdout, bucket_hint=usms-student-data
USMS_NOTIFY {"bucket": "usms-student-data", "event": "ObjectCreated:Put", "key": "transcripts/evidence/lab-08-scaling-evidence.json", "readable": true, "size": 3118}
```

I ran the part 2 fallback anyway as a second proof: `processed: 1`, with `read_error: ClientError` because the synthetic key does not exist.

**"Your turn":** after uploading `notes/ignore-me.json` and `transcripts/evidence/ignore-me.txt` and waiting 45 s, the `USMS_NOTIFY` count stayed at 3, and no log line names `ignore-me`, not even a `skipping` line. So the function was never invoked, which is the filter working rather than the handler's own prefix check. `list-objects-v2` shows all three objects, so the uploads themselves succeeded.
- `notes/ignore-me.json` was excluded by the **prefix** rule (`transcripts/`).
- `transcripts/evidence/ignore-me.txt` was excluded by the **suffix** rule (`.json`).

## Step 22

The five-part inventory was identical before and after `floci-down.sh` / `floci-up.sh`: **`IDENTICAL - every Lab 10 artefact survived the restart`**. The distribution, the resource policy and the two-principal trust also survived. The stronger check, `usms-edge-simulate.sh`, still produced `viewer-request-allow;student=stu-00417;origin-response`, so the code survived, not just the names.

## Exercise notes

- **Ex 1:** the distribution config named origin `:2` at the end of Exercise 1. Exercise 2 then moved both associations to the versions that run as `usms-edge-exec-role` (viewer `:2`, origin `:3`, the same code as `:2`). Both earlier states are kept in `outputs/lab-10-distribution-config-v1.json` and `-ex1.json`.
- **Ex 3:** under the exercise's own rules, the notifier is ineligible for **one** reason (environment variables). The "two independent reasons" in the expected outcome comes from Step 14's `edge_eligibility`, which applies the 5 s viewer timeout to every function. Exercise 3 gives non-viewer functions the 30 s origin cap, which 30 s meets. The script prints a `reasons` list so a `false` is never unexplained.
- **Ex 5:** the Lab 09 draft validates (both resources are this bucket; all six roles exist; the seventh principal is the account root). The readiness file carries one **warning** for the S3 lab: `DenyEveryoneElse` uses `Deny` + `NotPrincipal` with role ARNs. On real AWS a role's requests are made by its assumed-role **session** ARN, which `NotPrincipal` does not match, so applied as drafted it would deny the very roles it lists. The fix belongs to the S3 lab: a `Condition` on `aws:PrincipalArn`. This lab reports it and does not edit the draft.

## Review questions

**1. Move the enrolment API to Lambda@Edge "because it will be faster for everyone"?**

The two strongest arguments against are **data locality** and **the edge's constraints**.

- **Data locality.** The enrolment API is a write path against one database in `us-east-1`. Running its code in Thimphu or São Paulo does not move the database, so every request still crosses the planet, now from a function that pays a cross-region round trip per query instead of one round trip from the viewer. The latency is only moved, and connection pooling becomes impossible because each edge location opens its own connections.
- **The edge's constraints.** There are no environment variables, no VPC (so no private route to `usms-db-01` at all), no layers, a 30 s origin-side ceiling, and only immutable versions with minutes-long replication. Secrets and configuration would have to be baked into code, the private data tier would have to be exposed, and every deploy and rollback would take minutes across hundreds of locations.

They **would be right** for a part of the API that needs no origin data at request time and is the same for everyone: request validation, authentication of a signed token, redirects, A/B routing, or rejecting bad requests before they cost an origin trip. That is exactly what `usms-edge-viewer-request` does with transcripts.

**2. CloudFront Functions versus Lambda@Edge.**

| | CloudFront Functions | Lambda@Edge |
|---|---|---|
| Runtime | `cloudfront-js` (a restricted JavaScript), sub-millisecond, at all edge locations | Node.js or Python, in regional edge caches |
| Trigger points | viewer-request, viewer-response only | all four, including origin-request and origin-response |
| Capabilities | No network calls, no filesystem, tiny memory and package size, about 1 ms of compute. Can read the KeyValueStore | Network calls, request body access, up to 30 s on origin triggers, larger memory |
| Cost | Roughly a sixth of Lambda@Edge per request, with no duration charge | Per request plus per GB-second |

- **Add `/index.html` to a URI:** CloudFront Functions. A pure string rewrite on every viewer request is the case it was built for: cheapest and fastest.
- **Check a JWT signature:** CloudFront Functions in most cases. Its `crypto` module can verify an HMAC signature within the time limit, with the key in KeyValueStore. If the token is RS256 and the keys must be fetched from a JWKS endpoint, that is a network call, so Lambda@Edge at viewer-request.
- **Fetch a per-user redirect from DynamoDB:** Lambda@Edge, because it needs a network call to another service, which CloudFront Functions cannot make. I would put it at **origin-request** if the result can be cached per user key, so the lookup runs on cache misses only, and accept that the DynamoDB table is in one region, or use a global table.

**3. Security headers at origin-response, not viewer-response.**

Origin-response runs **once per cache miss**, after the origin answers and **before** the object is stored, so the headers are cached with the object and every later hit serves them for free. Viewer-response runs on **every** response, hits included, so the same output costs an invocation per request: for a 95 % hit rate, about twenty times as many. A requirement that forces viewer-response is any header whose value **depends on the individual viewer or request** and must not be cached, such as:
- a per-request `Content-Security-Policy` nonce;
- a `Set-Cookie` or correlation id for this session;
- a header that differs by the viewer's country or device where the cache key does not vary on it.

If it were computed at origin-response, the first viewer's value would be cached and served to everyone.

**4. Is the execution role's `s3:GetObject` redundant with the resource policy?**

No. They authorise **different callers making different calls**.

- **The resource policy** on `usms-transcript-notifier:live` is evaluated when **S3** calls `lambda:InvokeFunction`. It answers "may `s3.amazonaws.com`, on behalf of this bucket, start this function?"
- **The execution role** is what the **function's code** assumes once it is running. Its `s3:GetObject` is evaluated when the handler calls `head_object`/`get_object` on the bucket: "may this code read the object?"

Delete them separately:
- **Without the resource policy**, S3 cannot invoke the function. Uploads succeed, the notification silently does nothing, no log appears, and the role is never used.
- **Without the role's `s3:GetObject`**, the function is still invoked on every upload, but `head_object` returns `AccessDenied`. The handler records `readable: false` with `read_error: ClientError` instead of failing, so the event is processed but the object cannot be read.

One is the door in, the other is what you may touch once inside.

**5. `--source-arn` and `--source-account` on a permission that worked without them.**

Without them the statement says "**any** S3 bucket may invoke this function". An attacker who learns the function's ARN creates a bucket in **their own** account, configures a notification targeting `arn:aws:lambda:us-east-1:000000000000:function:usms-transcript-notifier:live`, and uploads objects. S3, acting as the confused deputy, invokes our function with events the attacker controls, using our compute and bill and anything the function does with the event. `--source-arn arn:aws:s3:::usms-student-data` limits the caller to our bucket.

`--source-account` matters separately, because **S3 bucket ARNs contain no account ID**. If we ever deleted `usms-student-data`, anyone could re-create a bucket of that name in their account, and the ARN condition would still match. Only the account condition stops that. (This build silently dropped `--source-account` from the stored statement, so the policy here protects by bucket name only. That was caught by reading it back.)

The Lab 09 equivalent is the `aws:SourceAccount` / `aws:SourceArn` conditions added to the ECS and Lambda **trust** policies. They are the same idea: when an AWS **service** acts on our behalf, the service principal alone says nothing about **whose** request it is carrying, so the policy must also name the originating resource and account. The difference is only direction: Lab 09 conditioned who may **assume our role**, and this step conditions who may **invoke our function**.

**6. Environment variables on an edge function: the call succeeded, yet the configuration is invalid.**

Validation happens in **CloudFront**, at `create-distribution` or `update-distribution`, when a function version is associated with a cache behaviour, and again at replication. It does not happen in Lambda at `update-function-configuration`. To Lambda, environment variables are a legal feature of a regional function, and Lambda does not know the function will ever be used at the edge: "edge function" is a property of an association that does not exist yet, in a different service, about a different resource. So the mistake is accepted where it is made and rejected minutes later somewhere else (`InvalidLambdaFunctionAssociation`), or, on Floci, never rejected at all.

That means edge configuration has to be **checked statically, against the rules, before association**. That is what Step 14's `edge_eligibility`, Exercise 3's report and `verify-lab-10.sh` do. It is the same lesson as the rest of the course: an exit code of 0 proves only that the API accepted a request, not that the result is what you meant. This lab had several commands that succeeded while doing something else:
- `create-distribution` that dropped both associations;
- `add-permission` that dropped `--source-account`;
- `invoke --qualifier 1` that ran `$LATEST`;
- a log decode of `None`.

Each was caught by reading the state back through a second path.

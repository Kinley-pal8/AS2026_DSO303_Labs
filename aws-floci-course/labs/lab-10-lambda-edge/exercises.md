# Lab 10 - Independent Exercises

Floci 1.7.0. Evidence for every exercise is in `outputs/lab-10-ex*.txt` (git-ignored); the screenshots are `screenshots/lab10/ex1.png` to `ex5.png`.

One Floci behaviour shapes Exercises 1 and 2, so it comes first. On this build:
- `get-function-configuration --qualifier X` **ignores the qualifier**;
- `invoke --qualifier X` **always runs `$LATEST`** (`ExecutedVersion: $LATEST`);
- only **one** code snapshot per function is stored;
- `list-versions-by-function` **does** keep each version's own `CodeSha256` and `Role`.

Wherever an exercise asks to show a version by invoking it or reading it with `--qualifier`, the proof below uses the per-version record, and says so.

---

## Exercise 1 - Basic: extend the security header set

**Change:** one data line in `SECURITY_HEADERS` (`labs/lab-10-lambda-edge/edge-origin-response/index.mjs`), and no new code block:

```js
  'referrer-policy':           { key: 'Referrer-Policy',           value: 'strict-origin-when-cross-origin' },
  'content-security-policy':   { key: 'Content-Security-Policy',   value: "default-src 'self'" }
```

The value is double-quoted in JavaScript because the CSP keyword `'self'` contains single quotes. The `for … of Object.keys(SECURITY_HEADERS)` loop picks it up unchanged.

**Deploy:**
1. `node --check` passed (in `node:22-alpine`).
2. The archive was rebuilt from inside the function directory.
3. `update-function-code --zip-file fileb://…`, then `publish-version` gave **version 2**.

Versions 1 and 2 now have different code hashes:

```text
$LATEST  eUbLCSz2PnKuE6o4T+0oZ53URbSsjUp066mwJxvhN7I=
1        N6z7Fn2/BqAmIaQx/qMTrs0OF0s7c0wGDxlwrnCVpYE=   Lab 10 - initial edge release
2        eUbLCSz2PnKuE6o4T+0oZ53URbSsjUp066mwJxvhN7I=   Lab 10 Ex1 - adds Content-Security-Policy
```

**Version 1 was not deleted or overwritten**: it is still listed, with its original hash.

**Proving version 1 still returns four headers.** The exercise's hint is `invoke --qualifier 1`. On this build that ran `$LATEST` and returned **five** headers for every qualifier (`ExecutedVersion=$LATEST` each time). This is a Floci limitation, not evidence about version 1. So the proof goes through the bytes instead:

1. Rebuild version 1's archive from the Step 12 source (taken verbatim from the lab), with the original file timestamp: `outputs/lab-10-ex1-version1-rebuilt.zip`.
2. Its SHA-256 is `N6z7Fn2/BqAmIaQx/qMTrs0OF0s7c0wGDxlwrnCVpYE=`, **identical** to version 1's recorded `CodeSha256`. So these are byte for byte the bytes version 1 froze, and they contain `content-security` **0** times.
3. Run both archives' handler on the same origin-response event in Node 22:

```text
version 1 bytes (sha N6z7...)  security headers=4  strict-transport-security,x-content-type-options,x-frame-options,referrer-policy
version 2 / $LATEST bytes      security headers=5  ...,referrer-policy,content-security-policy
```

**Distribution config:** `templates/lab-10-distribution-config.json` was updated to `usms-edge-origin-response:2`, as valid JSON with every ARN still version-qualified. Exercise 2 later moves it to `:3` (same code, new role); the Ex 1 state is kept in `outputs/lab-10-distribution-config-ex1.json`.

**Why this matters on real AWS:** CloudFront associates a **version**. Version 1 still serves four headers at every edge until the distribution is updated, and rolling back means pointing the association back at `:1`. The old code needs no redeploy because it was never changed.

---

## Exercise 2 - Intermediate: a dedicated edge execution role

**Why:** the edge functions never touch the bucket, but `usms-lambda-exec-role` carries `USMSLambdaBasic`, whose `s3:GetObject` on `usms-student-data/*` is the notifier's permission. An edge function compromised through a malicious request could read transcripts with it.

**`policies/usms-edge-basic-policy.json` → `USMSEdgeBasic`:** `logs:CreateLogGroup`, `CreateLogStream` and `PutLogEvents` only, on two resources:

```text
arn:aws:logs:*:000000000000:log-group:/aws/lambda/usms-edge-*:*
arn:aws:logs:*:000000000000:log-group:/aws/lambda/us-east-1.usms-edge-*:*
```

Both are scoped to the edge functions and neither is `*`:
- **The region is `*` on purpose.** Lambda@Edge writes its logs in the region nearest each viewer, so a `us-east-1`-only ARN would deny every replica's logging.
- **The second name form is what replicas use.** They name their group `/aws/lambda/us-east-1.<function>`.
- **The trailing `:*` covers the streams.**

**`usms-edge-exec-role`:** trust is `policies/trust-lambda-edge.json` **as-is** (both principals plus the `SourceAccount` condition), with `USMSEdgeBasic` attached and nothing else. `simulate-principal-policy` (Lab 09 path A):

```text
logs:PutLogEvents  …:us-east-1:…:log-group:/aws/lambda/usms-edge-viewer-request:*            allowed
logs:PutLogEvents  …:ap-south-1:…:log-group:/aws/lambda/us-east-1.usms-edge-viewer-request:* allowed
logs:PutLogEvents  …:us-east-1:…:log-group:/aws/lambda/usms-transcript-notifier:*            implicitDeny
s3:GetObject       arn:aws:s3:::usms-student-data/transcripts/evidence/lab-08-scaling-evidence.json implicitDeny
```

**Repoint and publish:** `update-function-configuration --role` on both edge functions, then `publish-version`. The viewer function became **version 2** and the origin function **version 3**. The per-version record:

```text
usms-edge-viewer-request
  $LATEST  usms-edge-exec-role
  1        usms-lambda-exec-role     Lab 10 - initial edge release
  2        usms-edge-exec-role       Lab 10 Ex2 - runs as usms-edge-exec-role
usms-edge-origin-response
  $LATEST  usms-edge-exec-role
  1        usms-lambda-exec-role
  2        usms-lambda-exec-role     Lab 10 Ex1 - adds Content-Security-Policy
  3        usms-edge-exec-role       Lab 10 Ex2 - runs as usms-edge-exec-role
```

`get-function-configuration --qualifier 1` printed `usms-edge-exec-role` here, because this build ignores the qualifier (see the top of this file). The per-version listing above is the correct readback. `usms-edge-simulate.sh` still composes, and the notifier still runs as `usms-lambda-exec-role` with `USMSLambdaBasic`: nothing was detached from or modified on the old role.

**What happened to version 1's role:** nothing. **A published version freezes its configuration, including the execution role, together with its code.** `update-function-configuration --role` changes only `$LATEST`. The next `publish-version` snapshots that new state, and every earlier version keeps the role it was published with. Two consequences:
- **Rollback restores the old privileges.** Pointing an association (or an alias) back at version 1 runs version 1's code **as `usms-lambda-exec-role`**, with `s3:GetObject` on the transcripts. A rollback is a rollback of permissions too, which a change review should say out loud.
- **The old role cannot be cleaned up while old versions reference it.** Deleting `usms-lambda-exec-role` (or detaching `USMSLambdaBasic`) would break version 1 and the notifier. The least-privilege change is complete only when nothing still associates a version published under the old role. Here, the distribution config now names viewer `:2` and origin `:3`.

**Audit:** the Lab 09 audit, run over a fresh inventory (`outputs/lab-10-identity-inventory.json`, rebuilt with Lab 09 Step 4's code), gives `HIGH=0 MED=33 ACCEPTED=6 roles=12`. The one new MED is the new role's missing permissions boundary, like every other role's.

---

## Exercise 3 - Problem solving: an edge-readiness report

**`scripts/utilities/usms-edge-report.sh`** does the following:
- prints one JSON array on stdout, with the diagnostic line on stderr;
- finds the repository from `${BASH_SOURCE[0]}`;
- runs under `set -uo pipefail`;
- takes the function list from `list-functions` filtered by prefix (default `usms-`), with no names hard-coded;
- builds the JSON in Python;
- reads every optional key (`Environment`, `VpcConfig`) with `.get(...) or {}`, so a function with no `Environment` key is normal, not a crash.

It adds a `reasons` list, so `edge_eligible: false` always says why.

```text
usms-edge-origin-response    edge_eligible=True  -
usms-edge-viewer-request     edge_eligible=True  -
usms-transcript-notifier     edge_eligible=False 2 environment variable(s) set
```

**Edge cases tested** (`outputs/lab-10-ex3.txt`):

| Case | Result |
|---|---|
| stdout alone, stderr discarded | `python3 -m json.tool` accepts it |
| stderr alone | exactly one line: `reporting on 3 function(s) with prefix usms-` |
| run from `~` and from `/` | output identical to a run from the repository |
| functions with **no** `Environment` key (both edge functions) | no `unbound variable`, `env_vars: false` |
| a prefix matching nothing | `[]`, exit 0 |

**One reason, not two.** The expected outcome says the notifier fails "for two independent reasons". Under this exercise's own rules it fails for **one**. Its environment variables break the rule, but the other rules are all met:
- `python3.12` is an edge runtime;
- there is no VPC;
- it has published versions;
- 256 MB and 30 s are within the **origin** caps (10,240 MB and 30 s) that the exercise sets for names without `viewer`.

The second reason appears only under Step 14's `edge_eligibility`, which applies the 5 s viewer timeout to every function, so 30 s fails there. I kept the exercise's rule, and the `reasons` field makes the difference visible instead of hiding it.

---

## Exercise 4 - Challenge: design the transcript delivery policy

The design is in **`notes/lab-10-edge-design.md`**. In short:

- **One edge function:** a CloudFront Function at viewer-request that verifies the session token's HMAC with the key in KeyValueStore. It also checks that the token's subject matches the student id in the URI, and lowercases the URI. Lambda@Edge viewer-request is the fallback if the token needs a JWKS fetch.
- **No code on the response path:** security headers come from a response headers policy, and freshness from the cache policy and object metadata.
- **Cache key:** the normalised URI only. The token is deliberately left out, which is safe only because authorisation runs on every request, hits included.
- **Five-minute corrections:** browser `max-age=300`, edge `s-maxage` long, plus **event-driven invalidation** from the regional notifier on the corrected upload. The alternative, `s-maxage=300` with ETag revalidation (a `304`, no body), is costed, with what I would measure to choose between them.
- **Refusal report:** from **CloudFront standard logs in one bucket**, queried by Athena and joined to faculty. It does not come from Lambda@Edge logs, which land in the region nearest each viewer.
- **Wrong tool for an edge function:** surviving an unreachable origin. The answer is an origin group with failover to a cross-region replica, plus `stale-if-error`. The Dean's report is not on the request path either.

---

## Exercise 5 - Integration: hand the S3 lab a bucket it can start from

1. **The draft exists:** `outputs/lab-09-bucket-policy-draft.json`, from Lab 09 Exercise 5 (13 statements). The fallback that generates the minimal equivalent is built into the script, and was not needed.
2. **Validated** by `scripts/utilities/usms-s3-readiness.sh`:
   - every resource is `arn:aws:s3:::usms-student-data` or `…/*`, and the bucket now exists;
   - six of the seven principals are existing roles, and the seventh is the account root;
   - **validation: PASS**.

   It also reports one **warning**, and does not fix it: `DenyEveryoneElse` is a `Deny` with `NotPrincipal` naming **role** ARNs. On real AWS a role's requests carry its assumed-role **session** ARN (`arn:aws:sts::000000000000:assumed-role/<role>/<session>`), which `NotPrincipal` does not match. So the Deny would apply to the listed roles too and lock them out. The S3 lab should use a `Condition` with `StringNotLike aws:PrincipalArn [role ARNs]` instead.
3. **Not applied:** `get-bucket-policy` fails with `NoSuchBucketPolicy`, which is correct.
4. **The allow trace uploaded** to `transcripts/evidence/lab-10-edge-trace.json`. The notifier **saw it through real S3 event delivery**:
   ```text
   USMS_NOTIFY {"bucket": "usms-student-data", "event": "ObjectCreated:Put", "key": "transcripts/evidence/lab-10-edge-trace.json", "readable": true, "size": 676}
   ```
   There are now 3 objects under `transcripts/`, which meets "at least two".
5. **`outputs/lab-10-s3-readiness.txt`** is regenerated from the API on every run. It records:
   - the bucket name and ARN;
   - the 3 object keys;
   - the notification (id, `…:live` target, events, prefix and suffix filter);
   - the three functions with their published versions (origin `1,2,3`, viewer `1,2`, notifier `1,2`);
   - CloudFront: supported, with 0 associations stored by this build;
   - the validation result and the warning.

   A second run from `~` is identical apart from the timestamp line, and `git check-ignore -v` names `.gitignore:8:outputs/*` for the readiness file and the draft.

The script is read-only against AWS: it never calls `put-bucket-policy`.

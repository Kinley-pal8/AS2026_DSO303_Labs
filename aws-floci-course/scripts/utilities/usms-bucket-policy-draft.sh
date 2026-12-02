#!/usr/bin/env bash
# Lab 09 Exercise 5: DRAFT the resource policy the S3 configuration lab will apply to the
# transcripts bucket. Applies nothing. Works whether or not the bucket exists.
#
# Inputs : outputs/lab-09-identity-inventory.json (Step 4) and, from IAM, every customer managed
#          policy whose document names the transcripts bucket (USMSStudentDataReadWrite,
#          USMSStudentDataReadOnly, USMSLambdaBasic on this account).
# Outputs: outputs/lab-09-bucket-policy-draft.json, outputs/lab-09-lab10-readiness.txt,
#          and USMS_BUCKET_POLICY_DRAFT appended once to configs/lab-09.env.
#
# The bucket name is DERIVED from Lab 01's policy document, never typed. No credential is read.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1090
source "$REPO_ROOT/configs/course.env" 2>/dev/null || true
# shellcheck disable=SC1090
source "$REPO_ROOT/configs/lab-01.env" 2>/dev/null || true

INVENTORY=outputs/lab-09-identity-inventory.json
DRAFT=outputs/lab-09-bucket-policy-draft.json
READY=outputs/lab-09-lab10-readiness.txt
[ -f "$INVENTORY" ] || { echo "no $INVENTORY - run Lab 09 Step 4 first" >&2; exit 2; }

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
RW_ARN="${USMS_POLICY_S3_RW:-arn:aws:iam::$ACCOUNT:policy/USMSStudentDataReadWrite}"

# 1. The bucket, from the first S3 resource in Lab 01's policy (default version).
VER=$(aws iam get-policy --policy-arn "$RW_ARN" --query 'Policy.DefaultVersionId' --output text)
FIRST_S3_ARN=$(aws iam get-policy-version --policy-arn "$RW_ARN" --version-id "$VER" \
  --query 'PolicyVersion.Document' --output json | python3 -c "
import json, sys
d = json.load(sys.stdin)
for s in (d['Statement'] if isinstance(d['Statement'], list) else [d['Statement']]):
    for r in (s['Resource'] if isinstance(s['Resource'], list) else [s['Resource']]):
        if r.startswith('arn:aws:s3:::'):
            print(r); raise SystemExit
")
# Parameter expansion, not another python call: strip the fixed 'arn:aws:s3:::' prefix (#), then
# anything from the first '/' on (%%), so 'arn:aws:s3:::<bucket>/*' becomes '<bucket>'.
BUCKET=${FIRST_S3_ARN#arn:aws:s3:::}
BUCKET=${BUCKET%%/*}
[ -n "$BUCKET" ] || { echo "could not derive the bucket name from $RW_ARN" >&2; exit 1; }

# 2. Every customer managed policy whose default document names that bucket.
POLICIES_JSON=$(mktemp)
trap 'rm -f "$POLICIES_JSON"' EXIT
python3 - "$BUCKET" > "$POLICIES_JSON" << 'PY'
import json, subprocess, sys
bucket = sys.argv[1]
def aws(*a):
    o = subprocess.run(["aws", *a, "--output", "json"], capture_output=True, text=True)
    return json.loads(o.stdout) if o.returncode == 0 and o.stdout.strip() else {}
out = []
for p in aws("iam", "list-policies", "--scope", "Local").get("Policies", []):
    doc = aws("iam", "get-policy-version", "--policy-arn", p["Arn"],
              "--version-id", p["DefaultVersionId"]).get("PolicyVersion", {}).get("Document")
    if doc and f"arn:aws:s3:::{bucket}" in json.dumps(doc):
        out.append({"name": p["PolicyName"], "arn": p["Arn"], "document": doc})
print(json.dumps(out))
PY

# 3. Principals, actions, the draft, the checks and the readiness file.
python3 - "$BUCKET" "$ACCOUNT" "$INVENTORY" "$POLICIES_JSON" "$DRAFT" "$READY" << 'PY'
import json, sys, fnmatch, datetime
bucket, account, inv_f, pol_f, draft_f, ready_f = sys.argv[1:7]
B, O = f"arn:aws:s3:::{bucket}", f"arn:aws:s3:::{bucket}/*"
L = lambda x: x if isinstance(x, list) else [x]
transcripts = json.load(open(pol_f))
names = {p["name"] for p in transcripts}

grants = {}          # role ARN -> {resource ARN -> set(actions)}
holders = {}         # policy name -> [role names]
for r in json.load(open(inv_f)):
    for p in r.get("attachedPolicies", []) + r.get("inlinePolicies", []):
        doc = p.get("document") or {}
        for s in L(doc.get("Statement", [])):
            if s.get("Effect") != "Allow":
                continue
            acts = [a for a in L(s.get("Action", [])) if a.lower().startswith("s3:")]
            for res in L(s.get("Resource", [])):
                # A wildcard Resource ("*", "arn:aws:s3:::*") is rewritten to the bucket ARN(s) it
                # matches: a bucket policy may only name this bucket and its objects.
                for target in (B, O):
                    if acts and (res == target or fnmatch.fnmatch(target, res)):
                        grants.setdefault(r["arn"], {}).setdefault(target, set()).update(acts)
                if acts and (res in (B, O) or fnmatch.fnmatch(B, res) or fnmatch.fnmatch(O, res)):
                        if p["name"] in names:
                            holders.setdefault(p["name"], [])
                            if r["role"] not in holders[p["name"]]:
                                holders[p["name"]].append(r["role"])

root = f"arn:aws:iam::{account}:root"
stmts = []
for arn in sorted(grants):
    for res, acts in sorted(grants[arn].items()):
        role = "".join(w.capitalize() for w in arn.split("/")[-1].split("-"))
        stmts.append({"Sid": f"Allow{role}{'Objects' if res.endswith('/*') else 'Bucket'}",
                      "Effect": "Allow", "Principal": {"AWS": arn},
                      "Action": sorted(acts), "Resource": res})
stmts.append({"Sid": "DenyInsecureTransport", "Effect": "Deny", "Principal": "*",
              "Action": "s3:*", "Resource": [B, O],
              "Condition": {"Bool": {"aws:SecureTransport": "false"}}})
stmts.append({"Sid": "DenyEveryoneElse", "Effect": "Deny",
              "NotPrincipal": {"AWS": sorted(grants) + [root]},
              "Action": "s3:*", "Resource": [B, O]})
draft = {"Version": "2012-10-17", "Id": f"usms-transcripts-draft-{datetime.date.today()}", "Statement": stmts}
json.dump(draft, open(draft_f, "w"), indent=2)

# Mechanical checks (requirement 2).
problems = []
for s in stmts:
    for key in ("Principal", "NotPrincipal"):
        if key not in s:
            continue
        v = s[key]
        if v == "*":
            if s["Sid"] != "DenyInsecureTransport":
                problems.append(f"{s['Sid']}: Principal \"*\"")
        else:
            for a in L(v.get("AWS", [])):
                if not a.startswith("arn:aws:iam::"):
                    problems.append(f"{s['Sid']}: {a} is not an ARN")
text = json.dumps(draft)
if f'"{B}"' not in text: problems.append("bucket ARN without /* missing")
if f'"{O}"' not in text: problems.append("bucket ARN with /* missing")
print("valid JSON:", draft_f, f"({len(stmts)} statements)")
print("checks:", "PASS - every Principal is an ARN except the insecure-transport Deny; bucket ARN with and without /*"
      if not problems else "FAIL - " + "; ".join(problems))

roles = sorted(grants)
lines = [
    f"bucket name (from USMSStudentDataReadWrite's document): {bucket}",
    f"transcripts policies: {', '.join(sorted(names))}",
] + [f"  {n} -> {', '.join(holders.get(n, [])) or '(attached to nothing)'}" for n in sorted(names)] + [
    "role ARNs granted any s3: action on the bucket:",
] + [f"  {a}  {sorted(set().union(*grants[a].values()))}" for a in roles] + [
    f"principal count: {len(roles)} roles (+ the account root in the NotPrincipal Deny)",
    "what changes at create-bucket: when Lab 10 creates the bucket, these "
    f"{len(roles)} roles can use the grants above at once, and nothing restricts anyone else until "
    "the S3 configuration lab applies this draft as the bucket policy.",
]
open(ready_f, "w").write("\n".join(lines) + "\n")
print("readiness file:", ready_f)
PY

# 4. Record the draft's path once.
if ! grep -q '^export USMS_BUCKET_POLICY_DRAFT=' configs/lab-09.env; then
  printf '\n# Lab 09 Exercise 5 - applied by the (still unwritten) S3 configuration lab, validated by Lab 10\nexport USMS_BUCKET_POLICY_DRAFT=%s\n' "$DRAFT" >> configs/lab-09.env
fi
echo "configs/lab-09.env exports: $(grep -c '^export' configs/lab-09.env)"

#!/usr/bin/env bash
# Lab 10 Exercise 5: what the S3 configuration lab inherits.
#
# Validates Lab 09's bucket policy draft against the bucket that now exists,
# confirms the draft is NOT applied, and writes outputs/lab-10-s3-readiness.txt.
# Read-only against AWS (it never calls put-bucket-policy). Re-runnable: the
# readiness file is regenerated from the API every time.
#
# Usage: usms-s3-readiness.sh            (prints the file as well as writing it)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091
source configs/course.env 2>/dev/null || true
# shellcheck disable=SC1091
source configs/lab-01.env 2>/dev/null || true
# shellcheck disable=SC1091
source configs/lab-10.env 2>/dev/null || true

BUCKET="${USMS_BUCKET_NAME:-usms-student-data}"
DRAFT="outputs/lab-09-bucket-policy-draft.json"
READY="outputs/lab-10-s3-readiness.txt"
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)

# 1. The draft: Lab 09's if present, otherwise the minimal equivalent the
#    exercise describes (the roles carrying USMSStudentDataReadWrite, GetObject).
DRAFT_SOURCE="Lab 09 Exercise 5"
if [ ! -f "$DRAFT" ]; then
  DRAFT_SOURCE="generated here (Lab 09 draft was missing)"
  RW_ARN=$(aws iam list-policies --scope Local \
    --query "Policies[?PolicyName=='USMSStudentDataReadWrite'].Arn | [0]" --output text)
  aws iam list-entities-for-policy --policy-arn "$RW_ARN" --query 'PolicyRoles[].RoleName' --output json \
    | python3 -c '
import json, sys
acct, bucket, roles = sys.argv[1], sys.argv[2], json.load(sys.stdin)
print(json.dumps({"Version": "2012-10-17", "Statement": [{
    "Sid": "ReadWriteRolesMayReadObjects", "Effect": "Allow",
    "Principal": {"AWS": ["arn:aws:iam::%s:role/%s" % (acct, r) for r in roles]},
    "Action": "s3:GetObject", "Resource": "arn:aws:s3:::%s/*" % bucket}]}, indent=2))
' "$ACCOUNT" "$BUCKET" > "$DRAFT"
fi

# 2. Facts from the API, gathered once.
BUCKET_EXISTS=$(aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1 && echo yes || echo no)
ROLES_JSON=$(aws iam list-roles --query 'Roles[].Arn' --output json)
if POLICY_NOW=$(aws s3api get-bucket-policy --bucket "$BUCKET" --query Policy --output text 2>&1); then
  APPLIED="APPLIED - this lab must not apply it; investigate"
else
  APPLIED="not applied (get-bucket-policy fails: $(printf '%s' "$POLICY_NOW" | grep -oE 'NoSuchBucketPolicy|[A-Za-z]+Exception|not exist' | head -1)) - correct, the S3 configuration lab applies it"
fi
OBJECTS=$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix transcripts/ --query 'Contents[].Key' --output json)
NOTIF=$(aws s3api get-bucket-notification-configuration --bucket "$BUCKET" --output json)
FUNCS=$(aws lambda list-functions --query 'Functions[?starts_with(FunctionName, `usms-`)].FunctionName' --output json)
VERSIONS=$(for f in $(printf '%s' "$FUNCS" | python3 -c 'import json,sys;print(" ".join(json.load(sys.stdin)))'); do
  printf '%s %s\n' "$f" "$(aws lambda list-versions-by-function --function-name "$f" \
    --query "Versions[?Version!='\$LATEST'].Version" --output text | tr '\t' '\n' | sort -n | paste -sd, -)"; done | sort)
if aws cloudfront list-distributions >/dev/null 2>&1; then
  CF="yes - distribution ${USMS_CLOUDFRONT_DIST_ID:-?}; stored LambdaFunctionAssociations: $(aws cloudfront get-distribution-config \
      --id "${USMS_CLOUDFRONT_DIST_ID:-none}" --query 'DistributionConfig.DefaultCacheBehavior.LambdaFunctionAssociations.Quantity' \
      --output text 2>/dev/null || echo '?') (this build drops them; templates/lab-10-distribution-config.json is the record)"
else
  CF="no - Path B, configuration validated only"
fi

# 3. Validate the draft and write the readiness file. Mismatches are REPORTED, never fixed.
python3 - "$BUCKET" "$ACCOUNT" "$DRAFT" "$DRAFT_SOURCE" "$BUCKET_EXISTS" "$ROLES_JSON" "$APPLIED" \
         "$OBJECTS" "$NOTIF" "$VERSIONS" "$CF" "$READY" << 'PY'
import json, sys, datetime
(bucket, account, draft_f, draft_src, exists, roles_json, applied,
 objects_json, notif_json, versions_txt, cf, ready_f) = sys.argv[1:13]
L = lambda x: x if isinstance(x, list) else [x]
roles = set(json.loads(roles_json))
draft = json.load(open(draft_f))
B, O = "arn:aws:s3:::" + bucket, "arn:aws:s3:::" + bucket + "/*"

problems, warnings, principals, resources = [], [], set(), set()
for s in L(draft["Statement"]):
    for r in L(s.get("Resource", [])):
        resources.add(r)
        if r not in (B, O):
            problems.append("%s: resource %s is not this bucket or its objects" % (s.get("Sid"), r))
    for key in ("Principal", "NotPrincipal"):
        p = s.get(key)
        if p is None or p == "*":
            continue
        for a in L(p.get("AWS", [])):
            principals.add(a)
            if a == "arn:aws:iam::%s:root" % account:
                continue                                   # the account itself - always exists
            if a not in roles:
                problems.append("%s: principal %s is not an existing role" % (s.get("Sid"), a))
    if "NotPrincipal" in s and s.get("Effect") == "Deny":
        warnings.append(
            "%s: Deny + NotPrincipal names role ARNs. On real AWS a role's request is made by its SESSION "
            "(arn:aws:sts::%s:assumed-role/<role>/<session>), which NotPrincipal does not match, so this Deny "
            "would also deny the listed roles. The S3 lab should use Condition "
            "StringNotLike aws:PrincipalArn [role ARNs] instead." % (s.get("Sid"), account))
if exists != "yes":
    problems.append("bucket %s does not exist" % bucket)

objects = json.loads(objects_json) or []
cfgs = (json.loads(notif_json) or {}).get("LambdaFunctionConfigurations", [])
lines = [
    "S3 readiness for the S3 configuration lab - generated %s by scripts/utilities/usms-s3-readiness.sh"
    % datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "",
    "bucket            : %s  (exists: %s)" % (bucket, exists),
    "bucket ARN        : %s" % B,
    "objects under transcripts/ : %d" % len(objects),
] + ["    %s" % k for k in objects] + [
    "notification      : %d configuration(s)" % len(cfgs),
] + ["    id=%s  target=%s  events=%s  filter=%s" % (
        c.get("Id"), c.get("LambdaFunctionArn"), ",".join(c.get("Events", [])),
        " ".join("%s=%s" % (r["Name"], r["Value"]) for r in c.get("Filter", {}).get("Key", {}).get("FilterRules", [])))
     for c in cfgs] + [
    "functions and published versions:",
] + ["    %-28s %s" % tuple((l.split(" ", 1) + [""])[:2]) for l in versions_txt.strip().splitlines()] + [
    "cloudfront supported : %s" % cf,
    "",
    "bucket policy draft  : %s  (source: %s)" % (draft_f, draft_src),
    "    statements: %d   principals: %d   resources: %s" % (len(L(draft["Statement"])), len(principals), ", ".join(sorted(resources))),
    "    applied?   : %s" % applied,
    "    validation : %s" % ("PASS - every bucket ARN is this bucket, every principal is an existing role or the account root"
                            if not problems else "FAIL - " + "; ".join(problems)),
] + ["    WARNING    : " + w for w in warnings]
open(ready_f, "w").write("\n".join(lines) + "\n")
PY
cat "$READY"

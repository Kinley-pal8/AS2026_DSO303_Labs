#!/usr/bin/env bash
# Verify every Lab 01 artefact exists and is configured correctly.
# Exit 1 if anything is missing. Read-only; safe to run at any time.
#
# Written at Project Checkpoint 1: this file had been committed empty since Lab 01, so Lab 01 was the
# only practical with no automated check. It checks what Lab 01 BUILT ("What exists after this lab"),
# as "present", not "exactly this": later labs legitimately add to these resources (Lab 13 attaches
# USMSObservabilityWrite to two roles, Lab 10 adds edgelambda to the Lambda trust, Lab 09 adds users).
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
source "$REPO_ROOT/configs/course.env"
source "$REPO_ROOT/configs/lab-01.env" 2>/dev/null || true

: "${USMS_ACCOUNT_ID:=000000000000}"
: "${USMS_ADMIN_USER:=usms-admin-01}"
: "${USMS_DEV_USER:=usms-dev-01}"
: "${USMS_AUDIT_USER:=usms-audit-01}"
: "${USMS_INSTANCE_PROFILE:=usms-ec2-app-profile}"
POL="arn:aws:iam::${USMS_ACCOUNT_ID}:policy"

PASS=0; FAIL=0
check() {
  if eval "$2" >/dev/null 2>&1; then printf "  ok   %s\n" "$1"; PASS=$((PASS+1))
  else printf "  FAIL %s\n" "$1"; FAIL=$((FAIL+1)); fi
}

# Helpers: is $2 among the words of a text list?  (exact word, not a substring)
has() { tr '\t' '\n' | grep -qx "$1"; }
group_users()    { aws iam get-group --group-name "$1" --query 'Users[].UserName' --output text; }
group_policies() { aws iam list-attached-group-policies --group-name "$1" --query 'AttachedPolicies[].PolicyName' --output text; }
role_policies()  { aws iam list-attached-role-policies --role-name "$1" --query 'AttachedPolicies[].PolicyName' --output text; }
role_trust()     { aws iam get-role --role-name "$1" --query 'Role.AssumeRolePolicyDocument' --output json; }

echo "== Environment =="
check "Floci container running" \
  "test \"\$(docker container inspect $FLOCI_CONTAINER_NAME --format '{{.State.Running}}')\" = true"
check "Storage mode is NOT memory" \
  "docker container inspect $FLOCI_CONTAINER_NAME --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -qE '^FLOCI_STORAGE_MODE=(hybrid|persistent|wal)$'"
check "AWS CLI reaches Floci" "aws sts get-caller-identity"
check "Account is $USMS_ACCOUNT_ID" \
  "test \"\$(aws sts get-caller-identity --query Account --output text)\" = $USMS_ACCOUNT_ID"

echo "== Groups and users =="
for pair in "usms-admins:$USMS_ADMIN_USER" "usms-developers:$USMS_DEV_USER" "usms-auditors:$USMS_AUDIT_USER"; do
  g=${pair%%:*}; u=${pair#*:}
  check "group $g exists" "aws iam get-group --group-name $g"
  check "user $u exists" "aws iam get-user --user-name $u"
  check "$u is a member of $g" "group_users $g | has $u"
done

echo "== Group permissions =="
check "usms-auditors has AWS managed ReadOnlyAccess"   "group_policies usms-auditors | has ReadOnlyAccess"
check "usms-developers has USMSDeveloperBase"          "group_policies usms-developers | has USMSDeveloperBase"
check "usms-admins has USMSDeveloperBase"              "group_policies usms-admins | has USMSDeveloperBase"
check "usms-developers may assume app roles"           "group_policies usms-developers | has USMSAssumeAppRoles"
check "usms-admins may assume app roles"               "group_policies usms-admins | has USMSAssumeAppRoles"
check "inline USMSSelfManageCredentials on $USMS_DEV_USER" \
  "aws iam list-user-policies --user-name $USMS_DEV_USER --query PolicyNames --output text | has USMSSelfManageCredentials"

echo "== Customer managed policies =="
for p in USMSDeveloperBase USMSStudentDataReadWrite USMSAssumeAppRoles USMSLambdaBasic; do
  check "$p exists" "aws iam get-policy --policy-arn $POL/$p"
done
check "USMSDeveloperBase default version is v2 (Step 27)" \
  "test \"\$(aws iam get-policy --policy-arn $POL/USMSDeveloperBase --query Policy.DefaultVersionId --output text)\" = v2"

echo "== Roles: trust (who may assume) and permissions (what they may do) =="
check "usms-ec2-app-role is trusted by ec2.amazonaws.com" \
  "role_trust usms-ec2-app-role | grep -q '\"ec2.amazonaws.com\"'"
check "usms-ec2-app-role has USMSStudentDataReadWrite" "role_policies usms-ec2-app-role | has USMSStudentDataReadWrite"
check "usms-lambda-exec-role is trusted by lambda.amazonaws.com" \
  "role_trust usms-lambda-exec-role | grep -q '\"lambda.amazonaws.com\"'"
check "usms-lambda-exec-role has USMSLambdaBasic" "role_policies usms-lambda-exec-role | has USMSLambdaBasic"
check "usms-developer-role is trusted by an IAM principal in this account, not a service" \
  "role_trust usms-developer-role | grep -q 'arn:aws:iam::$USMS_ACCOUNT_ID:'"
check "usms-developer-role has USMSDeveloperBase" "role_policies usms-developer-role | has USMSDeveloperBase"
check "usms-developer-role sessions last at most 1 hour" \
  "test \"\$(aws iam get-role --role-name usms-developer-role --query Role.MaxSessionDuration --output text)\" -le 3600"
check "instance profile $USMS_INSTANCE_PROFILE holds usms-ec2-app-role" \
  "aws iam get-instance-profile --instance-profile-name $USMS_INSTANCE_PROFILE --query 'InstanceProfile.Roles[].RoleName' --output text | has usms-ec2-app-role"

echo "== Least privilege, tested without acting (Step 32) =="
check "$USMS_DEV_USER may NOT create IAM users" \
  "aws iam simulate-principal-policy --policy-source-arn arn:aws:iam::$USMS_ACCOUNT_ID:user/$USMS_DEV_USER \
     --action-names iam:CreateUser --query 'EvaluationResults[0].EvalDecision' --output text | grep -qv '^allowed$'"

echo "== Files and Git hygiene =="
check "configs/lab-01.env exists" "test -f configs/lab-01.env"
check "configs/lab-01.env has no empty values" "! grep -qE 'export [A-Z_]+=$|=None$' configs/lab-01.env"
# Credential FILES, by name. Not a bare 'credentials' match: policies/usms-self-manage-credentials.json
# is Lab 01's own (safe) policy document and would be a false positive.
check "no access-key file is tracked (Step 31)" \
  "! git ls-files | grep -qiE 'access-key[^/]*\.json$|(^|/)\.aws/credentials$|credentials\.csv$'"
check "no secret pattern in tracked text files" \
  "! git grep -qIE 'AKIA[0-9A-Z]{16}|aws_secret_access_key *= *[A-Za-z0-9/+]{20}' -- ."

echo; echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

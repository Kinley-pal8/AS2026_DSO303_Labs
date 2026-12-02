#!/usr/bin/env bash
# FLOCI WORKAROUND (Lab 12) - what CodePipeline's ECS deploy action does, by hand.
#
# On Floci 1.7.0 the Deploy stage fails: "Provider ECS is not available in Floci CodePipeline"
# (the course's Known Issue for Lab 12). This script performs the same four steps the action
# performs, from the same input, so the pipeline's Build output is what gets deployed:
#   1. read imagedefinitions.json from the build artifact the pipeline's Build action produced
#   2. read the service's CURRENT task definition
#   3. replace the image of the container named in imagedefinitions.json; register a new revision
#   4. update-service to that revision
# Plus two emulator-only steps, each labelled where it runs:
#   E1. seed: the host Docker daemon cannot pull the ECR host name over plain HTTP (it resolves
#       to ::1, outside Docker's 127.0.0.0/8 allowance), and Floci starts task containers from
#       that shared daemon. So the image is pulled FROM THE REGISTRY BY DIGEST and given the
#       name the task definition uses. Skip with SEED=no.
#   E2. replace: Floci changes the service record on update-service but never replaces running
#       tasks, so tasks on any other revision are stopped and the service reconciler starts
#       new ones on the new revision. Skip with REPLACE=no.
#
# Usage: floci-ecs-deploy.sh <execution-id>     (deploys what that execution's Build produced)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091
source configs/course.env

EXEC_ID="${1:-}"; [ -n "$EXEC_ID" ] || { echo "usage: $0 <pipeline-execution-id>" >&2; exit 2; }
PIPE=usms-enrolment-pipeline; CLUSTER=usms-ecs-cluster; SERVICE=usms-enrolment-svc
BUCKET=usms-pipeline-artifacts; REPO=usms-enrolment
TMP="${TMPDIR:-/tmp}/usms-deploy-$$"; mkdir -p "$TMP"; trap 'rm -rf "$TMP"' EXIT

echo "== 1. the build artifact this execution produced =="
BUILD=$(aws codepipeline list-action-executions --pipeline-name "$PIPE" --filter "pipelineExecutionId=$EXEC_ID" \
  --query "actionExecutionDetails[?stageName=='Build'].output.executionResult.externalExecutionId | [0]" --output text)
[ -n "$BUILD" ] && [ "$BUILD" != None ] || { echo "execution $EXEC_ID has no Build action" >&2; exit 1; }
KEY="usms-enrolment-build-${BUILD##*:}.zip"          # Floci's artifact key (Lab 11 notes, item 4)
aws s3api get-object --bucket "$BUCKET" --key "$KEY" "$TMP/out.zip" >/dev/null || exit 1
python3 -c "import zipfile,sys; z=zipfile.ZipFile(sys.argv[1]); open(sys.argv[2],'wb').write(z.read('imagedefinitions.json'))" \
  "$TMP/out.zip" "$TMP/imagedefinitions.json" || { echo "no imagedefinitions.json at the artifact root" >&2; exit 1; }
printf 'execution %s -> build %s -> s3://%s/%s\n' "$EXEC_ID" "$BUILD" "$BUCKET" "$KEY"
cat "$TMP/imagedefinitions.json"; echo

echo "== 2-3. derive a revision from the service's current one, changing only the image =="
CUR=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].taskDefinition' --output text)
echo "current: $CUR"
aws ecs describe-task-definition --task-definition "$CUR" --query taskDefinition --output json > "$TMP/cur.json"
python3 - "$TMP/cur.json" "$TMP/imagedefinitions.json" "$TMP/new.json" << 'PY'
import json, sys
td, defs, out = json.load(open(sys.argv[1])), json.load(open(sys.argv[2])), sys.argv[3]
assert isinstance(defs, list), "imagedefinitions.json must be an array"
for f in ("taskDefinitionArn", "revision", "status", "requiresAttributes", "compatibilities",
          "registeredAt", "registeredBy", "deregisteredAt"):
    td.pop(f, None)
names = {c["name"]: c for c in td["containerDefinitions"]}
for d in defs:
    if d["name"] not in names:
        sys.exit("imagedefinitions.json names container %r, task definition has %s" % (d["name"], list(names)))
    print("  %s: %s -> %s" % (d["name"], names[d["name"]]["image"], d["imageUri"]))
    names[d["name"]]["image"] = d["imageUri"]
json.dump(td, open(out, "w"))
PY
[ $? -eq 0 ] || exit 1
NEW=$(aws ecs register-task-definition --cli-input-json "file://$TMP/new.json" --query taskDefinition.taskDefinitionArn --output text) || exit 1
echo "registered: $NEW"

echo "== 4. point the service at it =="
aws ecs update-service --cluster "$CLUSTER" --service "$SERVICE" --task-definition "$NEW" \
  --query 'service.{TaskDef:taskDefinition,Desired:desiredCount}' --output text

if [ "${SEED:-yes}" = yes ]; then
  echo "== E1 (emulator only). seed the shared Docker daemon from the REGISTRY, by digest =="
  python3 -c "import json,sys;[print(d['imageUri']) for d in json.load(open(sys.argv[1]))]" "$TMP/imagedefinitions.json" |
  while read -r URI; do
    TAG="${URI##*:}"; HOST="${URI%%/*}"; PORT="${HOST##*:}"; ACCT="${HOST%%.*}"; REGION=$(printf '%s' "$HOST" | cut -d. -f4)
    DIGEST=$(aws ecr describe-images --repository-name "$REPO" --image-ids "imageTag=$TAG" --query 'imageDetails[0].imageDigest' --output text 2>/dev/null)
    case "$DIGEST" in sha256:*) ;; *) echo "  $TAG is NOT in the registry - nothing seeded; the task will fail to pull (as on AWS)"; continue ;; esac
    docker pull -q "localhost:$PORT/$ACCT/$REGION/$REPO@$DIGEST" >/dev/null && \
    docker tag "localhost:$PORT/$ACCT/$REGION/$REPO@$DIGEST" "$URI" && \
    echo "  $URI  <=  registry $DIGEST"
  done
fi

if [ "${REPLACE:-yes}" = yes ]; then
  echo "== E2 (emulator only). stop tasks not on $NEW, so the reconciler replaces them =="
  # --desired-status RUNNING: Floci's list-tasks otherwise also returns long-stopped tasks.
  for T in $(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$SERVICE" --desired-status RUNNING --query 'taskArns' --output text); do
    TD=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$T" --query 'tasks[0].taskDefinitionArn' --output text)
    if [ "$TD" != "$NEW" ]; then
      aws ecs stop-task --cluster "$CLUSTER" --task "$T" --reason "deploy $NEW" --query 'task.lastStatus' --output text >/dev/null
      echo "  stopped ${T##*/} (was ${TD##*/})"
    fi
  done
fi
echo "$NEW"

#!/usr/bin/env bash
# FLOCI WORKAROUND (Lab 12) - on real AWS, `docker push "$ECR_URI:$TAG"` is the whole job.
#
# On Floci 1.7.0:
#   - repositoryUri is <acct>.dkr.ecr.<region>.localhost:<port>/<repo>. The registry behind it
#     (a sibling registry:2 container) speaks plain HTTP, and Docker only allows plain HTTP to
#     hosts named exactly "localhost" or 127.x - so a push to the ECR host name fails with
#     "http: server gave HTTP response to HTTPS client" unless the daemon is reconfigured.
#   - Floci's ECR API (describe-images, batch-get-image) reads images from the registry path
#     <acct>/<region>/<repo>, not <repo>. An image pushed under the bare name is invisible to it.
# So this script pushes to localhost:<port>/<acct>/<region>/<repo>:<tag> - the same registry and
# the same bytes - with every part DERIVED from describe-repositories, never typed.
#
# Usage: floci-ecr-push.sh <local-image> <tag> [repository]
#   prints the manifest digest on the last line
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/configs/course.env"

SRC="${1:-}"; TAG="${2:-}"; REPO="${3:-usms-enrolment}"
[ -n "$SRC" ] && [ -n "$TAG" ] || { echo "usage: $0 <local-image> <tag> [repository]" >&2; exit 2; }

URI=$(aws ecr describe-repositories --repository-names "$REPO" --query 'repositories[0].repositoryUri' --output text) \
  || { echo "no repository $REPO" >&2; exit 1; }
HOST="${URI%%/*}"                                   # 000000000000.dkr.ecr.us-east-1.localhost:5100
PORT="${HOST##*:}"                                  # 5100
ACCOUNT="${HOST%%.*}"                               # 000000000000
REGION=$(printf '%s' "$HOST" | cut -d. -f4)         # us-east-1
TARGET="localhost:$PORT/$ACCOUNT/$REGION/$REPO:$TAG"

echo "ECR URI (what a task definition names): $URI:$TAG"
echo "push path on this emulator             : $TARGET"
docker tag "$SRC" "$TARGET" || exit 1
docker push "$TARGET" 2>&1 | tail -1
aws ecr describe-images --repository-name "$REPO" --image-ids "imageTag=$TAG" \
  --query 'imageDetails[0].imageDigest' --output text

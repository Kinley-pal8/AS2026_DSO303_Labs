#!/usr/bin/env bash
# FLOCI WORKAROUND (Lab 11) - not needed, and not wanted, on real AWS.
#
# On Floci 1.7.0 a CodeBuild project's source.buildspec is always read as INLINE YAML:
#   - buildspec=buildspec.yml        -> parsed as the YAML text "buildspec.yml" -> no phases,
#                                       the build "SUCCEEDS" having run nothing
#   - no buildspec, source S3        -> buildspec.yml is read from the zip root (works)
#   - no buildspec, source CODEPIPELINE -> DOWNLOAD_SOURCE FAILED "No buildspec found"
# So for a pipeline build, the only way to give Floci a buildspec is its CONTENTS.
# This script copies the committed buildspec.yml into the project inline, keeping the
# project's current source type. The source tree, not this script, stays the truth:
# re-run it every time buildspec.yml changes.
#
# Usage: floci-inline-buildspec.sh [project] [buildspec-file]
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091
source configs/course.env

PROJECT="${1:-usms-enrolment-build}"
SPEC="${2:-labs/lab-11-cicd/app/buildspec.yml}"
[ -f "$SPEC" ] || { echo "no such buildspec: $SPEC" >&2; exit 2; }

SRC_JSON=$(aws codebuild batch-get-projects --names "$PROJECT" --query 'projects[0].source' --output json) \
  || { echo "cannot read project $PROJECT" >&2; exit 1; }

python3 - "$SPEC" "$SRC_JSON" > "${TMPDIR:-/tmp}/usms-inline-src-$$.json" << 'PY'
import json, sys
spec, src = open(sys.argv[1]).read(), json.loads(sys.argv[2])
src["buildspec"] = spec
print(json.dumps(src))
PY

aws codebuild update-project --name "$PROJECT" \
  --source "file://${TMPDIR:-/tmp}/usms-inline-src-$$.json" \
  --query 'project.source.{type:type,location:location,buildspecLines:length(buildspec)}' --output json
rm -f "${TMPDIR:-/tmp}/usms-inline-src-$$.json"

# Proof the inline copy is byte-identical to the committed file (read as JSON: --output text
# appends a newline of its own).
aws codebuild batch-get-projects --names "$PROJECT" --query 'projects[0].source.buildspec' --output json \
  | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin) == open(sys.argv[1]).read() else 1)' "$SPEC" \
  && echo "inline buildspec == $SPEC (byte for byte)" || echo "WARNING: inline buildspec differs from $SPEC"

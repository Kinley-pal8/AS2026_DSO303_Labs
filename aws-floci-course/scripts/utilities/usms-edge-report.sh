#!/usr/bin/env bash
# Lab 10 Exercise 3: edge-readiness report for every usms- Lambda function.
#
# Prints ONE JSON document on stdout; every diagnostic goes to stderr, so
#   ./usms-edge-report.sh 2>/dev/null | jq .
# always parses. Works from any directory. No function names are hard-coded:
# the list comes from list-functions.
#
# edge_eligible is true only when ALL of these hold:
#   - runtime is Node.js or Python
#   - no environment variables
#   - no VPC configuration
#   - at least one published version
#   - memory <= 128 and timeout <= 5      if the name contains "viewer"
#     memory <= 10240 and timeout <= 30   otherwise (origin-side caps)
# "reasons" names every rule a function breaks, so a false is never unexplained.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/configs/course.env" 2>/dev/null || true

PREFIX="${1:-usms-}"

FUNCTIONS_JSON=$(aws lambda list-functions --output json 2>/dev/null) || {
  echo "list-functions failed - is Floci up?" >&2; exit 1; }

# Python does the JSON work. Each function's versions and aliases are fetched
# from inside it so that a function added tomorrow is reported without edits.
printf '%s' "$FUNCTIONS_JSON" | python3 -c '
import json, subprocess, sys

prefix = sys.argv[1]

def aws(*args):
    r = subprocess.run(["aws", *args, "--output", "json"], capture_output=True, text=True)
    if r.returncode != 0:
        print("warning: aws " + " ".join(args[:2]) + " failed: " + r.stderr.strip()[:120], file=sys.stderr)
        return {}
    return json.loads(r.stdout or "{}")

fns = [f for f in json.load(sys.stdin).get("Functions", []) if f["FunctionName"].startswith(prefix)]
print("reporting on %d function(s) with prefix %s" % (len(fns), prefix), file=sys.stderr)

report = []
for f in sorted(fns, key=lambda f: f["FunctionName"]):
    name = f["FunctionName"]
    # .get(...) or {} everywhere: an absent Environment or VpcConfig key is normal.
    env = (f.get("Environment") or {}).get("Variables") or {}
    subnets = (f.get("VpcConfig") or {}).get("SubnetIds") or []
    versions = [v for v in aws("lambda", "list-versions-by-function", "--function-name", name).get("Versions", [])
                if v.get("Version") != "$LATEST"]
    aliases = aws("lambda", "list-aliases", "--function-name", name).get("Aliases", [])
    runtime = f.get("Runtime") or ""
    memory, timeout = f.get("MemorySize", 0), f.get("Timeout", 0)
    viewer = "viewer" in name
    mem_cap, t_cap = (128, 5) if viewer else (10240, 30)

    reasons = []
    if not runtime.startswith(("nodejs", "python")):
        reasons.append("runtime %s is not Node.js or Python" % (runtime or "none"))
    if env:
        reasons.append("%d environment variable(s) set" % len(env))
    if subnets:
        reasons.append("VPC configuration (%d subnets)" % len(subnets))
    if not versions:
        reasons.append("no published version")
    if memory > mem_cap:
        reasons.append("memory %d MB > %d MB %s cap" % (memory, mem_cap, "viewer" if viewer else "origin"))
    if timeout > t_cap:
        reasons.append("timeout %d s > %d s %s cap" % (timeout, t_cap, "viewer" if viewer else "origin"))

    report.append({
        "name": name, "runtime": runtime, "memory": memory, "timeout": timeout,
        "versions": len(versions), "aliases": len(aliases), "env_vars": bool(env),
        "edge_eligible": not reasons, "reasons": reasons,
    })

print(json.dumps(report, indent=2))
' "$PREFIX"

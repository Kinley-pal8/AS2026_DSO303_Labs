#!/usr/bin/env bash
# FLOCI SUBSTITUTE (Lab 13) for installed CloudWatch Logs metric filters.
#
# This build answers `put-metric-filter`, `describe-metric-filters` and `test-metric-filter` with
# UnsupportedOperation. The filter definitions live in templates/lab-13-metric-filters.json, exactly
# the requests `put-metric-filter` would take. This script does what an installed filter does, but
# EXPLICITLY and AFTER the fact (the Known Issues page's wording: "extraction is explicit, not an
# installed filter"):
#   for each filter: read the group's events since the last run, match each with the same
#   filter-pattern text dialect (scripts/utilities/usms-filter-pattern.py), and publish one data
#   point per one-minute bucket - matches x metricValue - stamped with the bucket's own time.
#   Minutes with no match get defaultValue, if the filter has one.
# metricValue may be a constant, or $field with a space-delimited [a, b, c] pattern - Lab 13
# Exercise 1. State (the last event read per filter) is kept in outputs/, so an event is
# never counted twice.
#
# Real AWS evaluates a filter at INGESTION, within seconds, for every event. This runs when you run it.
#
# Usage: usms-metric-filter-shim.sh [lookback-minutes]     (default 60, first run only)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091
source configs/course.env

DEFS="${USMS_METRIC_FILTER_DEFS:-templates/lab-13-metric-filters.json}"
STATE="outputs/.lab-13-metric-filter-shim.json"
LOOKBACK="${1:-60}"

python3 - "$DEFS" "$STATE" "$LOOKBACK" << 'PY'
import json, os, subprocess, sys, time
from importlib.machinery import SourceFileLoader

defs_f, state_f, lookback = sys.argv[1], sys.argv[2], int(sys.argv[3])
fp = SourceFileLoader("fp", "scripts/utilities/usms-filter-pattern.py").load_module()

def aws(*args):
    r = subprocess.run(["aws", *args, "--output", "json"], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip()[:200])
    return json.loads(r.stdout or "{}")

state = json.load(open(state_f)) if os.path.exists(state_f) else {}
now_ms = int(time.time() * 1000)

for f in json.load(open(defs_f)):
    key = f["logGroupName"] + "|" + f["filterName"]
    start = state.get(key, now_ms - lookback * 60_000) + 1
    events, token = [], None
    while True:
        args = ["logs", "filter-log-events", "--log-group-name", f["logGroupName"],
                "--start-time", str(start), "--end-time", str(now_ms)]
        if token:
            args += ["--next-token", token]
        page = aws(*args)
        events += page.get("events", [])
        token = page.get("nextToken")
        if not token:
            break
    t = f["metricTransformations"][0]
    buckets = {}
    for e in events:
        if not fp.matches(f["filterPattern"], e["message"]):
            continue
        v = fp.extract(f["filterPattern"], e["message"], t["metricValue"])
        if v is None:
            continue                        # a non-numeric field: CloudWatch publishes nothing either
        b = e["timestamp"] // 60_000 * 60_000
        buckets.setdefault(b, []).append(v)
    if "defaultValue" in t:
        for b in range(start // 60_000 * 60_000, now_ms // 60_000 * 60_000, 60_000):
            buckets.setdefault(b, [float(t["defaultValue"])])
    data = []
    for b, vals in sorted(buckets.items()):
        ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(b / 1000))
        if t["metricValue"].startswith("$"):     # an extracted value: one observation each
            data += [{"MetricName": t["metricName"], "Timestamp": ts, "Value": v} for v in vals]
        else:                                     # a count: the bucket's sum
            data.append({"MetricName": t["metricName"], "Timestamp": ts, "Value": sum(vals)})
    for i in range(0, len(data), 20):
        aws("cloudwatch", "put-metric-data", "--namespace", t["metricNamespace"],
            "--metric-data", json.dumps(data[i:i + 20]))
    matched = sum(1 for e in events if fp.matches(f["filterPattern"], e["message"]))
    print("%-22s %-40s events read %4d  matched %3d  -> %s/%s  %d data points"
          % (f["filterName"], f["logGroupName"], len(events), matched,
             t["metricNamespace"], t["metricName"], len(data)))
    state[key] = now_ms

json.dump(state, open(state_f, "w"))
PY

#!/usr/bin/env bash
# Lab 13 Exercise 3: are these thresholds defensible?
#
# For every alarm whose name starts usms-, one JSON object: its configuration, and the OBSERVED
# minimum / average / maximum / sample count of its metric (same statistic dimensions) over the last
# 24 hours, plus threshold_ever_breached - was the alarm's own statistic ever on the wrong side of
# the threshold in any of its periods. Valid JSON on stdout only; diagnostics on stderr. Works from
# any directory, with or without dimensions or data. No alarm or metric name is hard-coded.
#
# Composite alarms have no metric: they are reported with nulls. This Floci build cannot store a
# composite (put-composite-alarm is unsupported), so any templates/lab-13-composite-alarm*.json
# document is reported too, marked "source": "document".
#
# Usage: usms-threshold-report.sh [hours]   (default 24)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091
source configs/course.env 2>/dev/null || true
HOURS="${1:-24}"

python3 - "$HOURS" << 'PY'
import datetime, glob, json, subprocess, sys

hours = int(sys.argv[1])

def aws(*a):
    r = subprocess.run(["aws", *a, "--output", "json"], capture_output=True, text=True)
    if r.returncode != 0:
        print("warning: aws %s %s: %s" % (a[0], a[1], r.stderr.strip()[:120]), file=sys.stderr)
        return None
    return json.loads(r.stdout or "{}")

end = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
start = end - datetime.timedelta(hours=hours)
fmt = lambda t: t.strftime("%Y-%m-%dT%H:%M:%SZ")
breach = {"GreaterThanThreshold": lambda v, t: v > t, "GreaterThanOrEqualToThreshold": lambda v, t: v >= t,
          "LessThanThreshold": lambda v, t: v < t, "LessThanOrEqualToThreshold": lambda v, t: v <= t}

out = []
alarms = (aws("cloudwatch", "describe-alarms", "--alarm-name-prefix", "usms-") or {}).get("MetricAlarms", [])
print("metric alarms with prefix usms-: %d" % len(alarms), file=sys.stderr)
for a in sorted(alarms, key=lambda a: a["AlarmName"]):
    stat = a.get("Statistic")
    period = a.get("Period", 300)
    args = ["cloudwatch", "get-metric-statistics", "--namespace", a["Namespace"], "--metric-name", a["MetricName"],
            "--start-time", fmt(start), "--end-time", fmt(end), "--period", str(max(period, 60)),
            "--statistics", "Minimum", "Average", "Maximum", "SampleCount"]
    if stat and stat not in ("Minimum", "Average", "Maximum", "SampleCount"):
        args.append(stat)
    if a.get("Dimensions"):
        args += ["--dimensions"] + ["Name=%s,Value=%s" % (d["Name"], d["Value"]) for d in a["Dimensions"]]
    pts = (aws(*args) or {}).get("Datapoints", [])
    observed = None
    ever = None
    if pts:
        n = sum(p["SampleCount"] for p in pts)
        observed = {"min": round(min(p["Minimum"] for p in pts), 3),
                    "avg": round(sum(p["Average"] * p["SampleCount"] for p in pts) / n, 3),
                    "max": round(max(p["Maximum"] for p in pts), 3),
                    "samples": int(n), "periods_with_data": len(pts)}
        op = breach.get(a.get("ComparisonOperator"))
        if op and stat in pts[0]:
            ever = any(op(p[stat], a["Threshold"]) for p in pts)
    out.append({
        "alarm": a["AlarmName"], "type": "metric", "source": "cloudwatch",
        "namespace": a["Namespace"], "metric": a["MetricName"],
        "dimensions": {d["Name"]: d["Value"] for d in a.get("Dimensions", [])},
        "statistic": stat, "period": period, "evaluation_periods": a.get("EvaluationPeriods"),
        "datapoints_to_alarm": a.get("DatapointsToAlarm"),            # Floci drops this: null here
        "threshold": a.get("Threshold"), "operator": a.get("ComparisonOperator"),
        "missing_data": a.get("TreatMissingData"),                    # Floci drops this: null here
        "state": a.get("StateValue"),
        "observed": observed, "threshold_ever_breached": ever,
    })

comps = (aws("cloudwatch", "describe-alarms", "--alarm-types", "CompositeAlarm", "--alarm-name-prefix", "usms-") or {}).get("CompositeAlarms", [])
docs = []
for f in sorted(glob.glob("templates/lab-13-composite-alarm*.json")):
    d = json.load(open(f))
    if d["AlarmName"].startswith("usms-") and d["AlarmName"] not in {c["AlarmName"] for c in comps}:
        docs.append(dict(d, _source="document:" + f))
for c in comps + docs:
    out.append({"alarm": c["AlarmName"], "type": "composite", "source": c.get("_source", "cloudwatch"),
                "rule": c["AlarmRule"], "namespace": None, "metric": None, "statistic": None,
                "threshold": None, "operator": None, "missing_data": None,
                "observed": None, "threshold_ever_breached": None})

print(json.dumps(out, indent=2))
PY

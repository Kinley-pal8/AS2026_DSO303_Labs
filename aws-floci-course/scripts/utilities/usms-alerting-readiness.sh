#!/usr/bin/env bash
# Lab 13 Exercise 5: hand a future alerting (SNS/SQS) lab what it needs. Re-runnable.
#   1. writes outputs/lab-13-alarm-actions-draft.json - one entry per alarm, placeholder SNS ARNs
#      built from USMS_ACCOUNT_ID and AWS_REGION_COURSE (no literal account id)
#   2. validates it: every alarm exists (metric alarm, or the composite's committed document on a
#      build without composites), every ARN has six well-formed fields. Mismatches are REPORTED.
#   3. does NOT apply it - put-metric-alarm replaces the whole alarm
#   4. captures TranscriptLagSeconds over the session into outputs/lab-13-latency-baseline.json
#   5. writes outputs/lab-13-alerting-readiness.txt
# Usage: usms-alerting-readiness.sh [session-hours]   (default 2)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091
source configs/course.env
# shellcheck disable=SC1091
source configs/lab-01.env
# shellcheck disable=SC1091
source configs/lab-13.env 2>/dev/null || true
HOURS="${1:-2}"

python3 - "$USMS_ACCOUNT_ID" "$AWS_REGION_COURSE" "$HOURS" << 'PY'
import datetime, json, re, subprocess, sys

acct, region, hours = sys.argv[1], sys.argv[2], int(sys.argv[3])
def aws(*a):
    r = subprocess.run(["aws", *a, "--output", "json"], capture_output=True, text=True)
    return json.loads(r.stdout) if r.returncode == 0 and r.stdout.strip() else None

composite = json.load(open("templates/lab-13-composite-alarm.json"))
draft = [
  {"alarm": "usms-transcript-pipeline-down", "meaning": "the transcript pipeline is failing or silent",
   "urgency": "page", "alarm_actions": ["arn:aws:sns:%s:%s:usms-oncall-page" % (region, acct)],
   "ok_actions": ["arn:aws:sns:%s:%s:usms-oncall-page" % (region, acct)], "actions_enabled": True},
  {"alarm": "usms-transcript-lag-high", "meaning": "notification latency above 2 s for 2 of 3 minutes",
   "urgency": "ticket", "alarm_actions": ["arn:aws:sns:%s:%s:usms-platform-tickets" % (region, acct)],
   "actions_enabled": False, "note": "child of the composite: actions off, so one incident is one page"},
  {"alarm": "usms-notify-silence", "meaning": "no notifications for 15 minutes",
   "urgency": "ticket", "alarm_actions": ["arn:aws:sns:%s:%s:usms-platform-tickets" % (region, acct)],
   "actions_enabled": False, "note": "child of the composite; see the threshold report before enabling"},
]
json.dump(draft, open("outputs/lab-13-alarm-actions-draft.json", "w"), indent=2)

metric = {a["AlarmName"]: a for a in (aws("cloudwatch", "describe-alarms", "--alarm-names",
          *[d["alarm"] for d in draft]) or {}).get("MetricAlarms", [])}
arn_re = re.compile(r"^arn:aws:sns:[a-z]{2}-[a-z]+-\d:\d{12}:[A-Za-z0-9_-]{1,256}$")
problems = []
for d in draft:
    exists = d["alarm"] in metric or d["alarm"] == composite["AlarmName"]
    if not exists:
        problems.append("%s does not exist" % d["alarm"])
    for a in d["alarm_actions"] + d.get("ok_actions", []):
        if not arn_re.match(a) or len(a.split(":")) != 6:
            problems.append("%s: malformed ARN %s" % (d["alarm"], a))
applied = {n: a.get("AlarmActions") for n, a in metric.items()}

end = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
start = end - datetime.timedelta(hours=hours)
f = lambda t: t.strftime("%Y-%m-%dT%H:%M:%SZ")
pts = (aws("cloudwatch", "get-metric-statistics", "--namespace", "USMS/Application",
           "--metric-name", "TranscriptLagSeconds", "--dimensions", "Name=Stage,Value=notify",
           "--start-time", f(start), "--end-time", f(end), "--period", "60",
           "--statistics", "SampleCount", "Minimum", "Average", "Maximum") or {}).get("Datapoints", [])
pts.sort(key=lambda p: p["Timestamp"])
json.dump({"metric": "USMS/Application TranscriptLagSeconds {Stage=notify}", "window": [f(start), f(end)],
           "period": 60, "datapoints": pts}, open("outputs/lab-13-latency-baseline.json", "w"), indent=2)
n = sum(p["SampleCount"] for p in pts)
mx = max((p["Maximum"] for p in pts), default=None)

alias = (aws("lambda", "get-alias", "--function-name", "usms-transcript-notifier", "--name", "live") or {}).get("FunctionVersion")
tracing = [v.get("TracingConfig", {}).get("Mode") for v in (aws("lambda", "list-versions-by-function",
           "--function-name", "usms-transcript-notifier") or {}).get("Versions", []) if v["Version"] == alias]
metrics = sorted({m["MetricName"] for m in (aws("cloudwatch", "list-metrics", "--namespace", "USMS/Application") or {}).get("Metrics", [])})
sent = {a["AlarmName"]: a for a in json.load(open("templates/lab-13-alarms.json"))}

lines = ["Lab 13 -> alerting lab readiness - generated %s by scripts/utilities/usms-alerting-readiness.sh" % f(end), "",
         "alarms (missing-data policy as SENT - this Floci build does not store TreatMissingData):"]
for name in ("usms-transcript-lag-high", "usms-notify-silence"):
    a = metric.get(name, {})
    lines.append("  %-28s %-8s state %-17s missing-data %-13s (stored: %s)"
                 % (name, a.get("MetricName", "?"), a.get("StateValue", "ABSENT"), sent[name]["TreatMissingData"], a.get("TreatMissingData")))
lines += ["  %-28s composite, rule %s   (document: put-composite-alarm unsupported here)" % (composite["AlarmName"], composite["AlarmRule"]),
          "namespace USMS/Application, metrics: %s" % ", ".join(metrics),
          "notifier: alias live -> version %s, tracing %s" % (alias, tracing[0] if tracing else "?"),
          "X-Ray supported: %s   Logs Insights: start-query answers but returns only projected fields (no filter/stats)"
          % ("yes" if aws("xray", "get-sampling-rules") else "no"),
          "draft outputs/lab-13-alarm-actions-draft.json: %d entries, validation %s"
          % (len(draft), "PASS - every alarm exists, every ARN well formed" if not problems else "FAIL - " + "; ".join(problems)),
          "draft applied?  AlarmActions now: %s  (must be empty - the alerting lab applies it)" % applied,
          "latency baseline: %d samples over %d minutes with data, observed maximum %s s (outputs/lab-13-latency-baseline.json)"
          % (n, len(pts), mx)]
open("outputs/lab-13-alerting-readiness.txt", "w").write("\n".join(lines) + "\n")
print("\n".join(lines))
PY

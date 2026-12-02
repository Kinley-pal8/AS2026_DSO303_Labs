#!/usr/bin/env bash
# FLOCI SUBSTITUTE (Lab 13) for a rendered CloudWatch dashboard.
#
# This build answers put-dashboard / get-dashboard / list-dashboards with UnsupportedOperation, so
# the dashboard exists as its document, templates/lab-13-dashboard.json - byte for byte what
# put-dashboard would take. This script checks the layout the way Lab 13 Step 22's verify does
# (24-column grid, no overlaps) and prints each widget as a terminal summary:
#   text   -> its first line;  metric -> each series' latest value over the widget's period;
#   alarm  -> each alarm's state (a composite is evaluated by usms-composite-eval.sh).
# The Known Issues page's own words: "terminal summary - not CloudWatch widgets".
#
# Usage: usms-dashboard-summary.sh [dashboard-document] [lookback-minutes]
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091
source configs/course.env

DOC="${1:-templates/lab-13-dashboard.json}"
LOOKBACK="${2:-180}"

python3 - "$DOC" "$LOOKBACK" << 'PY'
import datetime, json, subprocess, sys

doc, lookback = json.load(open(sys.argv[1])), int(sys.argv[2])
w = doc["widgets"]

def aws(*a):
    r = subprocess.run(["aws", *a, "--output", "json"], capture_output=True, text=True)
    return json.loads(r.stdout) if r.returncode == 0 and r.stdout.strip() else None

boxes = [(x["x"], x["y"], x["x"] + x["width"], x["y"] + x["height"]) for x in w]
overlap = any(a[0] < b[2] and b[0] < a[2] and a[1] < b[3] and b[1] < a[3]
              for i, a in enumerate(boxes) for b in boxes[i + 1:])
print("dashboard document %s: %d widgets, types %s, grid width %d, overlapping %s"
      % (sys.argv[1], len(w), ", ".join(sorted({x["type"] for x in w})),
         max(b[2] for b in boxes), overlap))

end = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
start = end - datetime.timedelta(minutes=lookback)
fmt = lambda t: t.strftime("%Y-%m-%dT%H:%M:%SZ")

for x in sorted(w, key=lambda x: (x["y"], x["x"])):
    p = x["properties"]
    head = "[%s @ x%d,y%d %dx%d]" % (x["type"], x["x"], x["y"], x["width"], x["height"])
    if x["type"] == "text":
        print("%s %s" % (head, p["markdown"].splitlines()[0]))
    elif x["type"] == "metric":
        print("%s %s" % (head, p.get("title", "")))
        for m in p["metrics"]:
            opts = m[-1] if isinstance(m[-1], dict) else {}
            parts = m[:-1] if opts else m
            ns, name, dims = parts[0], parts[1], parts[2:]
            stat = opts.get("stat", p.get("stat", "Average"))
            args = ["cloudwatch", "get-metric-statistics", "--namespace", ns, "--metric-name", name,
                    "--start-time", fmt(start), "--end-time", fmt(end),
                    "--period", str(p.get("period", 300)), "--statistics", stat]
            if dims:
                args += ["--dimensions"] + ["Name=%s,Value=%s" % (dims[i], dims[i + 1]) for i in range(0, len(dims), 2)]
            pts = sorted((aws(*args) or {}).get("Datapoints", []), key=lambda d: d["Timestamp"])
            label = opts.get("label") or (name + ("{" + ",".join(dims[1::2]) + "}" if dims else ""))
            if pts:
                print("    %-34s %-8s latest %8.2f  over %d points (max %.2f)"
                      % (label, stat, pts[-1][stat], len(pts), max(d[stat] for d in pts)))
            else:
                print("    %-34s %-8s NO DATA in the last %d min" % (label, stat, lookback))
        for h in p.get("annotations", {}).get("horizontal", []):
            print("    --- %s at %s" % (h.get("label", "line"), h["value"]))
    elif x["type"] == "alarm":
        print("%s %s" % (head, p.get("title", "")))
        names = [a.rsplit(":alarm:", 1)[1] for a in p["alarms"]]
        got = dict((aws("cloudwatch", "describe-alarms", "--alarm-names", *names,
                         "--query", "MetricAlarms[].[AlarmName,StateValue]") or []))
        for n in names:
            if n in got:
                print("    %-34s %s" % (n, got[n]))
            else:
                r = subprocess.run(["scripts/utilities/usms-composite-eval.sh"], capture_output=True, text=True)
                line = [l for l in r.stdout.splitlines() if l.startswith("composite")]
                print("    %-34s %s" % (n, (line[0].split()[3] + "  (composite, evaluated locally)") if line
                                       else "not found"))
PY

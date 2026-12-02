#!/usr/bin/env bash
# Lab 13 Exercise 2: GENERATE templates/lab-13-dashboard.json from configuration, so no account id
# or region is typed into it. Re-runnable; writes the document, then validates it.
#
# Account: USMS_ACCOUNT_ID (configs/lab-01.env). Region: AWS_REGION_COURSE (configs/course.env).
# Widgets 1-5 are Step 22's; widget 6 is CentralErrorCount over the last three hours.
#
# On this Floci build put-dashboard is unsupported, so the document is the dashboard and
# usms-dashboard-summary.sh renders it in the terminal. On real AWS:
#   aws cloudwatch put-dashboard --dashboard-name usms-overview \
#     --dashboard-body file://templates/lab-13-dashboard.json --query DashboardValidationMessages
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091
source configs/course.env
# shellcheck disable=SC1091
source configs/lab-01.env

: "${USMS_ACCOUNT_ID:?USMS_ACCOUNT_ID is not set - source configs/lab-01.env}"
: "${AWS_REGION_COURSE:?AWS_REGION_COURSE is not set - source configs/course.env}"
OUT="${1:-templates/lab-13-dashboard.json}"
ALARM_ARN="arn:aws:cloudwatch:${AWS_REGION_COURSE}:${USMS_ACCOUNT_ID}:alarm"

# Unquoted heredoc on purpose: the file must contain VALUES, as Step 25's env file does.
cat > "$OUT" << EOF
{
  "widgets": [
    {
      "type": "text",
      "x": 0, "y": 0, "width": 24, "height": 2,
      "properties": {
        "markdown": "# USMS - transcript delivery\nOwner: platform team · Runbook: notes/lab-13-runbook.md · Alarms page the composite alarm only."
      }
    },
    {
      "type": "metric",
      "x": 0, "y": 2, "width": 12, "height": 6,
      "properties": {
        "title": "Transcripts processed, by faculty",
        "region": "${AWS_REGION_COURSE}",
        "stat": "Sum",
        "period": 300,
        "view": "timeSeries",
        "stacked": false,
        "metrics": [
          [ "USMS/Application", "TranscriptsProcessed", "Faculty", "science", "Stage", "notify" ],
          [ "USMS/Application", "TranscriptsProcessed", "Faculty", "engineering", "Stage", "notify" ]
        ]
      }
    },
    {
      "type": "metric",
      "x": 12, "y": 2, "width": 12, "height": 6,
      "properties": {
        "title": "Notification latency - max and average",
        "region": "${AWS_REGION_COURSE}",
        "period": 60,
        "view": "timeSeries",
        "metrics": [
          [ "USMS/Application", "TranscriptLagSeconds", "Stage", "notify", { "stat": "Maximum", "label": "max" } ],
          [ "USMS/Application", "TranscriptLagSeconds", "Stage", "notify", { "stat": "Average", "label": "avg" } ]
        ],
        "annotations": {
          "horizontal": [
            { "label": "alarm threshold", "value": 2 }
          ]
        }
      }
    },
    {
      "type": "metric",
      "x": 0, "y": 8, "width": 8, "height": 4,
      "properties": {
        "title": "Notifications in the last 5 minutes",
        "region": "${AWS_REGION_COURSE}",
        "stat": "Sum",
        "period": 300,
        "view": "singleValue",
        "metrics": [
          [ "USMS/Application", "NotifyCount" ],
          [ "USMS/Application", "CentralErrorCount" ]
        ]
      }
    },
    {
      "type": "alarm",
      "x": 8, "y": 8, "width": 16, "height": 4,
      "properties": {
        "title": "Pipeline alarms",
        "alarms": [
          "${ALARM_ARN}:usms-transcript-pipeline-down",
          "${ALARM_ARN}:usms-transcript-lag-high",
          "${ALARM_ARN}:usms-notify-silence"
        ]
      }
    },
    {
      "type": "metric",
      "x": 0, "y": 12, "width": 24, "height": 6,
      "properties": {
        "title": "Central application errors - last 3 hours",
        "region": "${AWS_REGION_COURSE}",
        "stat": "Sum",
        "period": 300,
        "start": "-PT3H",
        "view": "timeSeries",
        "metrics": [
          [ "USMS/Application", "CentralErrorCount", { "label": "errors per 5 min" } ]
        ],
        "annotations": {
          "horizontal": [
            { "label": "proposed paging level (no alarm on this metric yet)", "value": 3 }
          ]
        }
      }
    }
  ]
}
EOF

python3 - "$OUT" "$USMS_ACCOUNT_ID" << 'PY'
import json, sys
d = json.load(open(sys.argv[1]))
w = d["widgets"]
b = [(x["x"], x["y"], x["x"] + x["width"], x["y"] + x["height"]) for x in w]
overlap = any(a[0] < c[2] and c[0] < a[2] and a[1] < c[3] and c[1] < a[3] for i, a in enumerate(b) for c in b[i + 1:])
print("generated %s: %d widgets, grid width %d, overlapping %s - account and region came from configs/"
      % (sys.argv[1], len(w), max(x[2] for x in b), overlap))
sys.exit(1 if overlap or max(x[2] for x in b) > 24 else 0)
PY

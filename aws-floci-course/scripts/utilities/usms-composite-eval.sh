#!/usr/bin/env bash
# FLOCI SUBSTITUTE (Lab 13) for a CloudWatch composite alarm.
#
# This build answers `put-composite-alarm` with UnsupportedOperation. The composite's definition
# is kept as the exact request in templates/lab-13-composite-alarm.json. This script evaluates its
# AlarmRule against the CURRENT states of the child alarms (read live with describe-alarms), using
# the rule language's own operators: ALARM("x"), OK("x"), INSUFFICIENT_DATA("x"), TRUE, FALSE,
# AND, OR, NOT, parentheses. It prints the parent state CloudWatch would compute and why.
# It also appends a timestamped snapshot line to outputs/lab-13-alarm-snapshots.jsonl - the Known
# Issues page's substitute for alarm history, which this build does not keep.
#
# It is evaluated when you run it; real CloudWatch re-evaluates a composite whenever a child changes,
# and invokes its actions. Nothing here sends a notification.
#
# Usage: usms-composite-eval.sh [composite-document]
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"
# shellcheck disable=SC1091
source configs/course.env

DOC="${1:-templates/lab-13-composite-alarm.json}"

python3 - "$DOC" << 'PY'
import datetime, json, re, subprocess, sys

doc = json.load(open(sys.argv[1]))
rule = doc["AlarmRule"]
names = sorted(set(re.findall(r'(?:ALARM|OK|INSUFFICIENT_DATA)\("([^"]+)"\)', rule)))

out = subprocess.run(["aws", "cloudwatch", "describe-alarms", "--alarm-names", *names,
                      "--query", "MetricAlarms[].[AlarmName,StateValue]", "--output", "json"],
                     capture_output=True, text=True, check=True)
states = dict(json.loads(out.stdout))
missing = [n for n in names if n not in states]
if missing:
    sys.exit("rule names alarms that do not exist: %s (CloudWatch would refuse the composite)" % missing)

# Translate the rule into a Python boolean expression over the live states - no eval of input text
# beyond the rule's own fixed grammar: every token is checked first.
tokens = re.findall(r'(ALARM|OK|INSUFFICIENT_DATA)\("([^"]+)"\)|(AND|OR|NOT|TRUE|FALSE|\(|\))|(\S)', rule)
py = []
for fn, name, kw, junk in tokens:
    if junk:
        sys.exit("unexpected character in rule: %r" % junk)
    if fn:
        py.append(repr(states[name] == fn))
    else:
        py.append({"AND": "and", "OR": "or", "NOT": "not", "TRUE": "True", "FALSE": "False"}.get(kw, kw))
result = eval(" ".join(py), {"__builtins__": {}}, {})
parent = "ALARM" if result else "OK"

now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
print("rule      : %s" % rule)
for n in names:
    print("  child   : %-26s %s" % (n, states[n]))
print("composite : %-26s %s   (evaluated locally at %s)" % (doc["AlarmName"], parent, now))
with open("outputs/lab-13-alarm-snapshots.jsonl", "a") as fh:
    fh.write(json.dumps({"observed_at": now, "children": states, "composite": {doc["AlarmName"]: parent}}) + "\n")
PY

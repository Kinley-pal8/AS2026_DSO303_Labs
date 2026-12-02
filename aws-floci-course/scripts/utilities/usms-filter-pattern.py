#!/usr/bin/env python3
"""FLOCI SUBSTITUTE (Lab 13) for `aws logs test-metric-filter`, which this build does not support.

Evaluates the CloudWatch Logs filter-pattern TEXT dialect against sample messages, offline:
  ERROR timeout        every term must appear            (AND)
  ?ERROR ?WARN         at least one ?term must appear    (OR)
  ERROR -Test          the -term must NOT appear
  "render timeout"     a quoted term is one literal, spaces included
  [m=USMS_EVENT, payload, seconds]   SPACE-DELIMITED: one field per token, field=literal must match,
                       a trailing ... absorbs the rest; metricValue $seconds extracts a field
                       (added for Lab 13 Exercise 1)
Matching is case-sensitive, as in CloudWatch. A term matches where it appears in the message;
this is an approximation of CloudWatch's matcher, not a reimplementation of it - the JSON dialect
({ $.field = ... }) is NOT supported, and says so.

Usage: usms-filter-pattern.py '<pattern>' '<message 1>' ['<message 2>' ...]
Prints a table like test-metric-filter (1-based event numbers of matches). Also importable:
  from usms_filter_pattern import matches   (see usms-metric-filter-shim.sh)
"""
import shlex
import sys


def parse_delimited(pattern):
    """[a, b=LITERAL, c, ...] -> list of (name, literal-or-None); '...' as the last field means
    'and anything after'. Lab 13 Exercise 1 added this dialect."""
    body = pattern.strip()[1:-1]
    fields = []
    for part in [p.strip() for p in body.split(",")]:
        if part == "...":
            fields.append(("...", None))
        elif "=" in part:
            n, v = part.split("=", 1)
            fields.append((n.strip(), v.strip().strip('"')))
        else:
            fields.append((part, None))
    return fields


def delimited_fields(pattern, message):
    """Return {name: token} if the space-delimited pattern matches the message, else None."""
    fields = parse_delimited(pattern)
    tokens = message.split()
    open_end = fields and fields[-1][0] == "..."
    named = fields[:-1] if open_end else fields
    if len(tokens) < len(named) or (not open_end and len(tokens) != len(named)):
        return None
    got = {}
    for (name, lit), tok in zip(named, tokens):
        if lit is not None:
            if lit.endswith("*") and not tok.startswith(lit[:-1]):
                return None
            if not lit.endswith("*") and tok != lit:
                return None
        got[name] = tok
    return got


def extract(pattern, message, value):
    """The number a metric filter publishes for one matching message: a constant, or $field."""
    if not value.startswith("$"):
        return float(value)
    if pattern.strip().startswith("["):
        f = delimited_fields(pattern, message)
        try:
            return float(f[value[1:]]) if f else None
        except (KeyError, ValueError):
            return None                   # non-numeric: CloudWatch publishes nothing for it either
    return None


def parse(pattern):
    if pattern.strip().startswith("{"):
        raise ValueError("the JSON dialect is not supported by this substitute")
    must, any_of, never = [], [], []
    for tok in shlex.split(pattern):
        if tok.startswith("?") and len(tok) > 1:
            any_of.append(tok[1:])
        elif tok.startswith("-") and len(tok) > 1:
            never.append(tok[1:])
        else:
            must.append(tok)
    return must, any_of, never


def matches(pattern, message):
    if pattern.strip().startswith("["):
        return delimited_fields(pattern, message) is not None
    must, any_of, never = parse(pattern)
    if pattern.strip() == "":
        return True                      # an empty pattern matches everything, as in CloudWatch
    return (all(t in message for t in must)
            and (not any_of or any(t in message for t in any_of))
            and not any(t in message for t in never))


def main(argv):
    if len(argv) < 3:
        print(__doc__.split("Usage:")[1].split("\n")[0].strip(), file=sys.stderr)
        return 2
    pattern, messages = argv[1], argv[2:]
    hits = [(i, m) for i, m in enumerate(messages, 1) if matches(pattern, m)]
    print("pattern: %r   messages: %d   matches: %d   (local substitute for test-metric-filter)"
          % (pattern, len(messages), len(hits)))
    for i, m in hits:
        print("  %d  %s" % (i, m[:100]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

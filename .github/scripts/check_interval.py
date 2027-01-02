#!/usr/bin/env python3
"""Single implementation of the watchers' timestamp-based check intervals.

Both state files (state/app_versions.json and state/patch_sources.json) carry an
optional `last_check` ISO-8601 UTC timestamp on each entry plus an optional
`check_interval` in hours (local entry key, or top-level `_check_interval` for
entries without a local one). Precedence: local -> top-level -> default.

Defaults: 8h for app groups, 24h for blocked patch sources, 0 (every CI run)
for healthy patch sources. A missing/empty last_check means "due now", so
existing state files need no migration; a malformed non-empty timestamp or a
non-boolean/non-numeric/<=0 interval is rejected loudly rather than guessed.

CLI (used by the bash watcher as well as sync_patch_sources.py):
  now                                  print current ISO-8601 UTC timestamp
  resolve <local_json> <top_json> <default_hours>
                                       print effective interval in hours; exit 2 on invalid
  due <last_check> <hours>             exit 0 due, 1 not due, 2 invalid timestamp
  validate <json_literal>              exit 0 valid positive interval, 2 invalid
"""
import argparse
import json
import math
import re
import sys
from datetime import datetime, timezone

TS_RE = re.compile(
    r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$"
)


def now_utc():
    return datetime.now(timezone.utc)


def now_iso():
    return now_utc().strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_ts(value):
    """Parse an ISO-8601 UTC timestamp, tolerating fractional seconds and offsets."""
    if not isinstance(value, str) or not TS_RE.match(value):
        raise ValueError(f"invalid last_check timestamp {value!r} (expected ISO-8601 UTC)")
    return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc)


def validate_interval(value, allow_zero=False):
    """Check an interval in hours; return float. Reject bool, strings and negatives."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"invalid check_interval {value!r} (expected a positive number of hours)")
    if not math.isfinite(value) or value < 0 or (value == 0 and not allow_zero):
        raise ValueError(f"invalid check_interval {value!r} (expected a positive number of hours)")
    return float(value)


def resolve_interval(local, top, default, allow_zero_default=True):
    """Local check_interval > top-level _check_interval > default."""
    for candidate, label in ((local, "check_interval"), (top, "_check_interval")):
        if candidate is not None and candidate != "":
            try:
                return validate_interval(candidate)
            except ValueError as exc:
                raise ValueError(f"{label}: {exc}") from exc
    return validate_interval(default, allow_zero=allow_zero_default)


def is_due(last_check, interval_hours, now=None):
    """True when enough time has elapsed since last_check; missing = due now."""
    if last_check is None or last_check == "":
        return True
    last = parse_ts(last_check)
    now = now or now_utc()
    return (now - last).total_seconds() >= interval_hours * 3600


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("now")
    p_res = sub.add_parser("resolve")
    p_res.add_argument("local")
    p_res.add_argument("top")
    p_res.add_argument("default")
    p_due = sub.add_parser("due")
    p_due.add_argument("last_check")
    p_due.add_argument("hours")
    p_val = sub.add_parser("validate")
    p_val.add_argument("value")
    args = parser.parse_args(argv)

    try:
        if args.cmd == "now":
            print(now_iso())
            return 0
        if args.cmd == "resolve":
            local = json.loads(args.local)
            top = json.loads(args.top)
            default = float(args.default)
            print(f"{resolve_interval(local, top, default):g}")
            return 0
        if args.cmd == "due":
            return 0 if is_due(args.last_check, float(args.hours)) else 1
        if args.cmd == "validate":
            validate_interval(json.loads(args.value))
            return 0
    except (ValueError, json.JSONDecodeError) as exc:
        print(f"::error::{exc}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    sys.exit(main())

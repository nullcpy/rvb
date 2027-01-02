#!/usr/bin/env bash
# Regression tests for timestamp-based watcher check intervals.
#
# Covers the shared helper, the patch-source sync (blocked 24h default, healthy
# every-run default, local/top-level check_interval precedence, last_check only
# advancing on an actual check, top-level key preserved in state) and the app
# version watcher (8h default, overrides, skipped groups left untouched).
#
# Offline: sync_patch_sources.py is driven with fetch_github_releases replaced;
# ci_fetch_app_versions.sh runs in a sandbox with the real utils.sh and stubbed
# store scrapes. Nothing touches the repo's configs/ or state/.
set -u
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
HELPER="$REPO/.github/scripts/check_interval.py"
t=$(mktemp -d)
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$t"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
jqx() { jq -c "$@" | tr -d '\r'; }
ts_ago() { # <hours> -> ISO UTC timestamp that many hours ago
	python3 -c "
from datetime import datetime, timezone, timedelta
print((datetime.now(timezone.utc) - timedelta(hours=$1)).strftime('%Y-%m-%dT%H:%M:%SZ'))"
}

# ============================================================ helper CLI
[[ "$(python3 "$HELPER" now)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
	fail "now did not print ISO-8601 UTC"
[[ "$(python3 "$HELPER" resolve 'null' 'null' 8)" == "8" ]] || fail "default 8h"
[[ "$(python3 "$HELPER" resolve 'null' '12' 8)" == "12" ]] || fail "top-level override"
[[ "$(python3 "$HELPER" resolve '2' '12' 8)" == "2" ]] || fail "local takes precedence"
[[ "$(python3 "$HELPER" resolve 'null' 'null' 0)" == "0" ]] || fail "every-run default"
for bad in '"8h"' 'true' '0' '-1' '[]'; do
	python3 "$HELPER" resolve "$bad" 'null' 8 >/dev/null 2>&1 && fail "invalid local $bad accepted"
done
python3 "$HELPER" resolve 'null' '"12h"' 8 >/dev/null 2>&1 && fail "invalid top-level accepted"
python3 "$HELPER" due "$(ts_ago 7)" 8 && fail "7h ago should not be due at 8h"
python3 "$HELPER" due "$(ts_ago 9)" 8 || fail "9h ago should be due at 8h"
python3 "$HELPER" due "" 8 || fail "missing last_check should be due"
python3 "$HELPER" due "not-a-timestamp" 8 >/dev/null 2>&1 && fail "invalid timestamp accepted"
python3 "$HELPER" due "$(python3 -c 'from datetime import datetime,timezone,timedelta; print((datetime.now(timezone.utc)-timedelta(hours=9)).isoformat())')" 8 ||
	fail "+00:00 offset timestamp rejected"
echo "PASS: helper CLI"

# ============================================================ sync_patch_sources.py
SYNC="$t/sync"
mkdir -p "$SYNC/configs/patches" "$SYNC/state"
cat >"$SYNC/configs/patches/a.toml" <<'TOML'
[HealthyApp]
enabled = true
patches-source = "owner/healthy"
patches-source-host = "github"

[BlockedApp]
enabled = true
patches-source = "owner/blocked"
patches-source-host = "github"
TOML

# Driver: imports the real module, replaces only the forge call, records which
# repos were actually asked, and writes GITHUB_OUTPUT.
cat >"$t/drive_sync.py" <<'PY'
import json
import os
import sys

sys.path.insert(0, os.environ["RVB_GITHUB_SCRIPTS"])
import sync_patch_sources as m

CALLS = []
BLOCKED_REPOS = set(json.loads(os.environ.get("BLOCKED_REPOS", "[]")))
RELEASES = [{"tag_name": "v1.0.0", "published_at": "2027-01-01T00:00:00Z"}]


def fake_fetch(repo, token):
    CALLS.append(repo)
    if repo in BLOCKED_REPOS:
        return None, True
    return RELEASES, False


m.fetch_github_releases = fake_fetch
m.main()
with open(os.environ["CALLS_FILE"], "w", encoding="utf-8") as f:
    json.dump(CALLS, f)
PY

run_sync() { # <name> <state-json> <blocked-repos-json>
	local name=$1 state=$2 blocked=$3 d="$SYNC"
	printf '%s\n' "$state" >"$d/state/patch_sources.json"
	(
		cd "$d" || exit 1
		RVB_GITHUB_SCRIPTS="$REPO/.github/scripts" \
		BLOCKED_REPOS="$blocked" CALLS_FILE="$d/calls.json" \
		GITHUB_OUTPUT="$d/gho" python3 "$t/drive_sync.py" >"$d/log" 2>&1
	) || fail "sync/$name: driver exited non-zero"
	SYNC_LOG=$(cat "$d/log")
	SYNC_OUT=$(cat "$d/state/patch_sources.json")
	SYNC_CALLS=$(cat "$d/calls.json")
	SYNC_TS=$(sed -n 's/^TRIGGER_STATE_TIMESTAMPS=//p' "$d/gho" | tail -1)
	SYNC_BLOCKED=$(sed -n 's/^TRIGGER_BLOCKED=//p' "$d/gho" | tail -1)
}

# 1. Fresh state: both checked, last_check stamped, blocked trigger fires.
run_sync fresh '{}' '["owner/blocked"]'
[[ "$(jqx -r '.["owner/healthy"].last_check' <<<"$SYNC_OUT")" =~ ^[0-9]{4}- ]] ||
	fail "sync/fresh: healthy last_check not stamped: $SYNC_OUT"
[[ "$(jqx -r '.["owner/blocked"].last_check' <<<"$SYNC_OUT")" =~ ^[0-9]{4}- ]] ||
	fail "sync/fresh: blocked last_check not stamped: $SYNC_OUT"
[[ "$SYNC_TS" == "1" && "$SYNC_BLOCKED" == "1" ]] || fail "sync/fresh: triggers wrong: $SYNC_LOG"
FRESH_STAMP=$(jqx -r '.["owner/blocked"].last_check' <<<"$SYNC_OUT")

# 2. Two hours later: healthy checked every run, blocked still within 24h.
TWO_HOURS=$(ts_ago 2)
STATE_2H=$(jqx --arg ts "$TWO_HOURS" --arg stamp "$FRESH_STAMP" '
	.["owner/healthy"].last_check = $ts | .["owner/blocked"].last_check = $stamp
' <<<"$SYNC_OUT")
run_sync throttle "$STATE_2H" '["owner/blocked"]'
[[ "$(jqx -c . <<<"$SYNC_CALLS")" == '["owner/healthy"]' ]] ||
	fail "sync/throttle: blocked source called within 24h: $SYNC_CALLS"
[[ "$(jqx -r '.["owner/blocked"].last_check' <<<"$SYNC_OUT")" == "$FRESH_STAMP" ]] ||
	fail "sync/throttle: skipped blocked source advanced last_check"
[[ "$SYNC_BLOCKED" == "0" ]] || fail "sync/throttle: spurious TRIGGER_BLOCKED"

# 3. Blocked source older than 24h is rechecked; still blocked => no new trigger.
OLD_25H=$(ts_ago 25)
STATE_25H=$(jqx --arg ts "$OLD_25H" '.["owner/blocked"].last_check = $ts' <<<"$SYNC_OUT")
run_sync recheck "$STATE_25H" '["owner/blocked"]'
[[ "$(jqx -c . <<<"$SYNC_CALLS")" == '["owner/blocked","owner/healthy"]' ]] ||
	fail "sync/recheck: blocked source not rechecked after 24h: $SYNC_CALLS"
[[ "$(jqx -r '.["owner/blocked"].last_check' <<<"$SYNC_OUT")" != "$OLD_25H" ]] ||
	fail "sync/recheck: last_check not refreshed"
[[ "$SYNC_BLOCKED" == "0" ]] || fail "sync/recheck: stable block re-fired TRIGGER_BLOCKED"

# 4. Top-level _check_interval=12 overrides the 24h blocked default and 0h healthy
# default, and is preserved verbatim in the written state.
STATE_TOP=$(jqx --arg ts "$TWO_HOURS" '
	._check_interval = 12
	| .["owner/healthy"].last_check = $ts
	| .["owner/blocked"].last_check = $ts
' <<<"$SYNC_OUT")
run_sync top "$STATE_TOP" '["owner/blocked"]'
[[ "$(jqx -c . <<<"$SYNC_CALLS")" == '[]' ]] || fail "sync/top: sources checked inside top-level 12h: $SYNC_CALLS"
[[ "$(jqx -r '._check_interval' <<<"$SYNC_OUT")" == "12" ]] || fail "sync/top: top-level key dropped"
[[ "$(jqx -r '.["owner/healthy"].last_check' <<<"$SYNC_OUT")" == "$TWO_HOURS" ]] ||
	fail "sync/top: skipped healthy source advanced last_check"

# 5. Local check_interval wins over top-level for that entry only.
STATE_LOCAL=$(jqx --arg ts "$(ts_ago 13)" --arg recent "$(ts_ago 2)" '
	.["owner/healthy"].check_interval = 1
	| .["owner/healthy"].last_check = $ts
	| .["owner/blocked"].last_check = $recent
' <<<"$SYNC_OUT")
run_sync local "$STATE_LOCAL" '["owner/blocked"]'
[[ "$(jqx -c . <<<"$SYNC_CALLS")" == '["owner/healthy"]' ]] ||
	fail "sync/local: local override did not recheck healthy, or blocked leaked: $SYNC_CALLS"
[[ "$(jqx -r '.["owner/healthy"].check_interval' <<<"$SYNC_OUT")" == "1" ]] ||
	fail "sync/local: local check_interval dropped"

# 6. Falsy values (false / 0) must not be mistaken for an absent key.
STATE_FALSY=$(jqx '.["owner/healthy"].check_interval = false' <<<"$SYNC_OUT")
run_sync falsy_local "$STATE_FALSY" '["owner/blocked"]'
grep -q '::error::owner/healthy' <<<"$SYNC_LOG" || fail "sync/falsy_local: false accepted as absent"
STATE_FALSY_TOP=$(jqx '._check_interval = 0' <<<"$SYNC_OUT")
printf '%s\n' "$STATE_FALSY_TOP" >"$SYNC/state/patch_sources.json"
(
	cd "$SYNC" || exit 1
	RVB_GITHUB_SCRIPTS="$REPO/.github/scripts" BLOCKED_REPOS='[]' \
		CALLS_FILE="$SYNC/calls.json" GITHUB_OUTPUT="$SYNC/gho" \
		python3 "$t/drive_sync.py" >"$SYNC/log" 2>&1
) && fail "sync/falsy_top: top-level 0 accepted"
grep -q '::error::Invalid _check_interval' <<<"$(cat "$SYNC/log")" || fail "sync/falsy_top: no loud error: $(cat "$SYNC/log")"

# 7. Malformed local interval: loud error, entry preserved, no API call.
STATE_BAD=$(jqx '.["owner/healthy"].check_interval = "1h"' <<<"$SYNC_OUT")
run_sync bad "$STATE_BAD" '["owner/blocked"]'
grep -q '::error::owner/healthy' <<<"$SYNC_LOG" || fail "sync/bad: no loud error: $SYNC_LOG"
[[ "$(jqx -c '.["owner/healthy"]' <<<"$SYNC_OUT")" == "$(jqx -c '.["owner/healthy"]' <<<"$STATE_BAD")" ]] ||
	fail "sync/bad: invalid entry was rewritten"
echo "PASS: sync_patch_sources.py"

# ============================================================ ci_fetch_app_versions.sh
FETCH="$t/fetch"
mkdir -p "$FETCH/scripts" "$FETCH/state" "$t/bin"
# Windows jq emits CRLF, which would leak a trailing \r into check_list.txt.
REAL_JQ=$(command -v jq)
cat >"$t/bin/jq" <<EOF
#!/usr/bin/env bash
exec "$REAL_JQ" "\$@" | tr -d '\r'
EOF
chmod +x "$t/bin/jq"
eval "$(grep -m1 '^DL_SRCS=' "$REPO/scripts/utils.sh")"
{
	cat <<STUB
source "$REPO/scripts/utils.sh"
set_prebuilts() { :; }
sleep() { :; }
STUB
	for s in "${DL_SRCS[@]}"; do
		cat <<STUB
get_${s}_resp() { printf '%s %s\n' "${s}" "\$1" >> "\$ASKED"; return 0; }
get_${s}_vers() { printf '%s\n' "9.9.9"; }
STUB
	done
} >"$FETCH/scripts/utils.sh"

run_fetch() { # <name> <state-json>
	local name=$1 d="$FETCH"
	: >"$d/asked"
	printf '%s\n' "$2" >"$d/state/app_versions.json"
	printf '%s\n' '{"Alpha-x":{"enabled":true,"apkmirror-dlurl":"https://example.invalid/alpha"}}' >"$d/config.stable.json"
	(
		cd "$d" || exit 1
		PATH="$t/bin:$PATH" ASKED="$d/asked" GITHUB_OUTPUT="$d/gho" \
			bash "$REPO/.github/scripts/ci_fetch_app_versions.sh" >"$d/log" 2>&1
	) || fail "fetch/$name: script exited non-zero"
	FETCH_LOG=$(cat "$d/log")
	FETCH_STATE=$(cat "$d/state/app_versions.json")
	FETCH_ASKED=$(cat "$d/asked" 2>/dev/null || true)
	FETCH_GOT=$(cat "$d/fetched_app_versions.json")
	FETCH_TS=$(sed -n 's/^TRIGGER_STATE_TIMESTAMPS=//p' "$d/gho" | tail -1)
}

# 1. Fresh state: checked, last_check stamped, version still fetched and compared later.
run_fetch fresh '{"_check_only_listed":true,"Alpha":{"keys":["Alpha-x"],"version":"1.0.0"}}'
[[ "$(jqx -r '.Alpha.last_check' <<<"$FETCH_STATE")" =~ ^[0-9]{4}- ]] ||
	fail "fetch/fresh: last_check not stamped"
[[ "$(jqx -r '.Alpha' <<<"$FETCH_GOT")" == "9.9.9" ]] || fail "fetch/fresh: version not fetched"
[[ "$FETCH_TS" == "1" ]] || fail "fetch/fresh: timestamp trigger not set"

# 2. Within 8h: skipped, no store request, last_check unchanged, nothing in fetched.
FRESH_STAMP=$(jqx -r '.Alpha.last_check' <<<"$FETCH_STATE")
RECENT=$(ts_ago 2)
run_fetch throttle "$(jqx --arg ts "$RECENT" '.Alpha.last_check = $ts' <<<"$FETCH_STATE")"
[[ -z "$FETCH_ASKED" ]] || fail "fetch/throttle: store queried within 8h: $FETCH_ASKED"
[[ "$(jqx -r '.Alpha.last_check' <<<"$FETCH_STATE")" == "$RECENT" ]] ||
	fail "fetch/throttle: skipped group advanced last_check"
[[ "$FETCH_GOT" == "{}" ]] || fail "fetch/throttle: skipped group appeared in fetched versions"
[[ "$FETCH_TS" == "0" ]] || fail "fetch/throttle: timestamp trigger set on all-skipped run"

# 3. Older than 8h: checked again.
run_fetch due "$(jqx --arg ts "$(ts_ago 9)" '.Alpha.last_check = $ts' <<<"$FETCH_STATE")"
[[ -n "$FETCH_ASKED" ]] || fail "fetch/due: group not checked after 8h"
[[ "$(jqx -r '.Alpha.last_check' <<<"$FETCH_STATE")" != "$(ts_ago 9)" ]] ||
	fail "fetch/due: last_check not refreshed"

# 4. Top-level _check_interval applies to groups without a local key; local wins.
run_fetch top "$(jqx --arg ts "$(ts_ago 2)" '._check_interval = 12 | .Alpha.last_check = $ts' <<<"$FETCH_STATE")"
[[ -z "$FETCH_ASKED" ]] || fail "fetch/top: top-level interval ignored: $FETCH_ASKED"
run_fetch local "$(jqx --arg ts "$(ts_ago 2)" '.Alpha.check_interval = 1' <<<"$FETCH_STATE")"
[[ -n "$FETCH_ASKED" ]] || fail "fetch/local: local interval did not override top-level"
[[ "$(jqx -r '.Alpha.check_interval' <<<"$FETCH_STATE")" == "1" ]] ||
	fail "fetch/local: check_interval dropped from state"

# 5. Falsy local interval (false / 0) must be rejected, not treated as absent.
run_fetch falsy "$(jqx '.Alpha.check_interval = false' <<<"$FETCH_STATE")"
grep -q '::error::Invalid check_interval for Alpha' <<<"$FETCH_LOG" ||
	fail "fetch/falsy: false accepted as absent"

# 6. Invalid local interval: loud error, no store request, state preserved.
BAD_STATE=$(jqx '.Alpha.check_interval = "8h"' <<<"$FETCH_STATE")
run_fetch bad "$BAD_STATE"
grep -q '::error::Invalid check_interval for Alpha' <<<"$FETCH_LOG" ||
	fail "fetch/bad: no loud error: $FETCH_LOG"
[[ -z "$FETCH_ASKED" ]] || fail "fetch/bad: store queried for invalid interval"
[[ "$(jqx -c '.Alpha' <<<"$FETCH_STATE")" == "$(jqx -c '.Alpha' <<<"$BAD_STATE")" ]] ||
	fail "fetch/bad: state modified on invalid interval"
echo "PASS: ci_fetch_app_versions.sh"

echo "ALL CHECK INTERVAL TESTS PASSED"

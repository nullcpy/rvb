#!/usr/bin/env bash
# Regression tests for the per-group include_prerelease opt-in in
# state/app_versions.json, driving the real watcher fetch/compare scripts in sandbox
# trees (no network, stubbed store functions). The contract:
#   - absent/false keeps prerelease versions filtered and the historical comparator;
#   - true passes __AAV__=true for that group only, resets it for the next, and does
#     not share a cached store answer with a group using the other flag;
#   - equal-base channel moves alpha -> beta -> prod trigger, while prod -> beta is
#     refused; the flag itself survives version updates;
#   - a non-boolean include_prerelease is rejected loudly, never guessed as false.
set -u
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$REPO" || exit 1
fail() { echo "FAIL: $*"; exit 1; }
pass() { printf 'ok  %-56s %s\n' "$1" "$2"; }
command -v jq >/dev/null 2>&1 || fail "jq is required"

t=$(mktemp -d)
cleanup() { rm -rf "$t" 2>/dev/null || true; }
trap cleanup EXIT

stub_fetch() { # $1=sandbox dir
	local fx=$1
	mkdir -p "$fx/scripts" "$fx/state"
	cat >"$fx/scripts/utils.sh" <<STUB
source "$REPO/scripts/utils.sh"
set_prebuilts() { :; }
sleep() { :; }
get_apkmirror_resp() { printf '%s %s AAV=%s\n' apkmirror "\$1" "\${__AAV__:-false}" >> "\$ASKED"; return 0; }
get_apkmirror_vers() {
	if [ "\${__AAV__:-false}" = true ]; then
		printf '%s\n' "\${V_PRERELEASE:-2.0.0-beta.1}" "\${V_STABLE:-1.0.0}"
	else
		printf '%s\n' "\${V_STABLE:-1.0.0}"
	fi
	return 0
}
STUB
}

run_fetch() { # $1=name $2=state json $3=config stable json
	local fx="$t/fetch-$1"
	stub_fetch "$fx"
	printf '%s\n' "$2" >"$fx/state/app_versions.json"
	printf '%s\n' "$3" >"$fx/config.stable.json"
	printf '%s\n' '{"patches-version":"beta"}' >"$fx/config.beta.json"
	: >"$fx/asked.txt"
	(
		cd "$fx" || exit 1
		env ASKED="$fx/asked.txt" RVB_PATCHERS_SH="$REPO/.github/scripts/patchers.sh" \
			bash "$REPO/.github/scripts/ci_fetch_app_versions.sh" >"$fx/log" 2>&1
	)
	FETCH_RC=$?
	FETCH_JSON=$(cat "$fx/fetched_app_versions.json" 2>/dev/null || echo '{}')
	FETCH_LOG=$(cat "$fx/log")
	FETCH_ASKED=$(cat "$fx/asked.txt")
}

run_compare() { # $1=name $2=state json $3=fetched json
	local fx="$t/cmp-$1"
	mkdir -p "$fx/state" "$fx/scripts"
	printf '%s\n' "$2" >"$fx/state/app_versions.json"
	printf '%s\n' "$3" >"$fx/fetched_app_versions.json"
	cp "$REPO/scripts/utils.sh" "$fx/scripts/utils.sh"
	(
		cd "$fx" || exit 1
		RVB_PATCHERS_SH="$REPO/.github/scripts/patchers.sh" \
			GITHUB_OUTPUT="$fx/gho" bash "$REPO/.github/scripts/ci_compare_app_versions.sh" >"$fx/log" 2>&1
	)
	CMP_RC=$?
	CMP_TRIGGER=$(sed -n 's/^TRIGGER_APP_UPDATE=//p' "$fx/gho" 2>/dev/null | tail -1)
	CMP_STATE=$(cat "$fx/state/app_versions.json")
	CMP_LOG=$(cat "$fx/log")
}

TWO_APPS_CFG='{"patches-version":"stable",
 "AlphaApp-x":{"enabled":true,"pkg-name":"com.alpha","app-name":"Alpha","apkmirror-dlurl":"https://apkmirror.example/app"},
 "StableApp-x":{"enabled":true,"pkg-name":"com.stable","app-name":"Stable","apkmirror-dlurl":"https://apkmirror.example/app"}}'

# --- 1. flag true only for AlphaApp; same URL used by both groups tests cache isolation
run_fetch flags '{"_check_only_listed":true,
 "AlphaApp":{"keys":["AlphaApp-x"],"version":"1.0.0","include_prerelease":true},
 "StableApp":{"keys":["StableApp-x"],"version":"1.0.0"}}' "$TWO_APPS_CFG"
[ "$FETCH_RC" = 0 ] || fail "fetch flags exited $FETCH_RC: $FETCH_LOG"
[[ "$(jq -r .AlphaApp <<<"$FETCH_JSON")" == "2.0.0-beta.1" ]] ||
	fail "AlphaApp did not get prerelease: $FETCH_JSON log=$FETCH_LOG"
[[ "$(jq -r .StableApp <<<"$FETCH_JSON")" == "1.0.0" ]] ||
	fail "StableApp got prerelease or cached leak: $FETCH_JSON"
grep -q "apkmirror https://apkmirror.example/app AAV=true" <<<"$FETCH_ASKED" ||
	fail "AlphaApp did not pass allow_all: $FETCH_ASKED"
grep -q "apkmirror https://apkmirror.example/app AAV=false" <<<"$FETCH_ASKED" ||
	fail "StableApp did not reset allow_all: $FETCH_ASKED"
[ "$(grep -c 'apkmirror https://apkmirror.example/app' <<<"$FETCH_ASKED")" = 2 ] ||
	fail "same-URL groups shared a cached answer: $FETCH_ASKED"
pass "fetch: per-group flag, reset, cache key" "ok"

# --- 2. invalid flag fails loudly for that group and is not fetched ----------------
run_fetch invalid '{"_check_only_listed":true,
 "BadApp":{"keys":["BadApp-x"],"version":"1.0.0","include_prerelease":"yes"}}' \
 '{"patches-version":"stable","BadApp-x":{"enabled":true,"pkg-name":"com.bad","app-name":"Bad","apkmirror-dlurl":"https://apkmirror.example/bad"}}'
[ "$FETCH_RC" = 0 ] || fail "fetch invalid aborted instead of failing soft (rc=$FETCH_RC)"
grep -q "Invalid include_prerelease for BadApp" <<<"$FETCH_LOG" ||
	fail "invalid flag was not rejected loudly: $FETCH_LOG"
[ "$FETCH_ASKED" = "" ] || fail "invalid flag group was still fetched: $FETCH_ASKED"
[[ "$(jq -r .BadApp <<<"$FETCH_JSON")" == "null" ]] ||
	fail "invalid flag group entered fetched JSON: $FETCH_JSON"
pass "fetch: non-boolean flag rejected loudly" "ok"

# --- 3. build-table lookup finds the group and strips the arch suffix --------------
mkdir -p "$t/lookup/state"
printf '%s\n' '{"Twitter":{"keys":["Twitter-Piko-Experimental"],"version":"12.58.0-alpha.01","include_prerelease":true}}' \
	>"$t/lookup/state/app_versions.json"
got=$(cd "$t/lookup" && source "$REPO/scripts/utils.sh" >/dev/null 2>&1 && _app_versions_json_include_prerelease "Twitter-Piko-Experimental (arm64-v8a)")
[ "$got" = true ] || fail "build-table flag lookup gave '$got'"
pass "lookup: table name and arch suffix resolve group" "true"

# --- 4. compare: channel moves with flag, historical comparator without -------------
STATE_A='{"_check_only_listed":true,"AlphaApp":{"keys":["AlphaApp-x"],"version":"2.0.0-alpha.01","include_prerelease":true}}'
run_compare alpha_to_beta "$STATE_A" '{"AlphaApp":"2.0.0-beta.01"}'
[ "$CMP_TRIGGER" = 1 ] || fail "alpha->beta did not fire: $CMP_LOG"
[[ "$(jq -r .AlphaApp.version <<<"$CMP_STATE")" == "2.0.0-beta.01" ]] || fail "alpha->beta not recorded: $CMP_STATE"
[[ "$(jq -r .AlphaApp.include_prerelease <<<"$CMP_STATE")" == "true" ]] || fail "flag lost on update: $CMP_STATE"

run_compare beta_to_prod '{"_check_only_listed":true,"AlphaApp":{"keys":["AlphaApp-x"],"version":"2.0.0-beta.01","include_prerelease":true}}' \
	'{"AlphaApp":"2.0.0-prod.01"}'
[ "$CMP_TRIGGER" = 1 ] || fail "beta->prod did not fire: $CMP_LOG"
[[ "$(jq -r .AlphaApp.version <<<"$CMP_STATE")" == "2.0.0-prod.01" ]] || fail "beta->prod not recorded: $CMP_STATE"

run_compare prod_to_beta '{"_check_only_listed":true,"AlphaApp":{"keys":["AlphaApp-x"],"version":"2.0.0-prod.01","include_prerelease":true}}' \
	'{"AlphaApp":"2.0.0-beta.01"}'
[ "$CMP_TRIGGER" = 0 ] || fail "prod->beta fired a downgrade: $CMP_LOG"
[[ "$(jq -r .AlphaApp.version <<<"$CMP_STATE")" == "2.0.0-prod.01" ]] || fail "downgrade rewrote baseline: $CMP_STATE"

run_compare discord_beta_to_stable '{"_check_only_listed":true,"Discord":{"keys":["Discord-revenge"],"version":"349.9 - Beta","include_prerelease":true}}' \
	'{"Discord":"349.9 - Stable"}'
[ "$CMP_TRIGGER" = 1 ] || fail "Discord beta->stable did not fire: $CMP_LOG"

run_compare default_no_prerelease '{"_check_only_listed":true,"AlphaApp":{"keys":["AlphaApp-x"],"version":"12.58.0-alpha.01"}}' \
	'{"AlphaApp":"12.58.0-beta.01"}'
[ "$CMP_TRIGGER" = 0 ] || fail "default comparator fired same-base alpha->beta: $CMP_LOG"
[[ "$(jq -r .AlphaApp.version <<<"$CMP_STATE")" == "12.58.0-alpha.01" ]] || fail "default baseline changed: $CMP_STATE"

run_compare invalid_flag '{"_check_only_listed":true,"AlphaApp":{"keys":["AlphaApp-x"],"version":"1.0.0","include_prerelease":1}}' \
	'{"AlphaApp":"2.0.0"}'
grep -q "Invalid include_prerelease for AlphaApp" <<<"$CMP_LOG" ||
	fail "compare did not reject invalid flag: $CMP_LOG"
[ "$CMP_TRIGGER" = 0 ] || fail "invalid flag compare fired"
pass "compare: opt-in channel ordering and preservation" "ok"

echo "APP PRERELEASE TESTS: PASS"

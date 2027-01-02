#!/usr/bin/env bash
# Offline regression tests for APKPure version discovery and the pre-download availability
# gate. The contract: a pinned version is proved present from the richest listing first
# (/versions -> main app page -> the version's download page), version suffixes survive
# parsing, the APKPure-app promo tile never enters an app's version list, and dl_apkpure
# refuses a version APKPure does not list before fetching any download link or bytes.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# shellcheck disable=SC1091
source scripts/utils.sh >/dev/null 2>&1

fail() { echo "FAIL: $*"; exit 1; }
pass() { printf 'ok  %-56s %s\n' "$1" "$2"; }
pr() { :; }
wpr() { :; }
epr() { :; }

VERSIONS_HTML='<div class="versions-main" data-pkg="com.twitter.android">
<div class="ver-top-down" data-dt-version="12.54.4-prod.01" data-dt-versioncode="312544001" dt-params="package_name=com.twitter.android"></div>
<div class="ver_download_link dt-old-versions-item-new" data-dt-version="12.54.3-prod.01" data-dt-versioncode="312543001"></div>
<a class="dl-ref" data-dt-version="3.20.8503" data-dt-version_code="3208537" href="https://apkpure.com/apkpure/com.apkpure.aegon/download/3.20.8503?utm_content=1012"></a>
</div>'
APP_HTML='<span class="version one-line">12.54.4-prod.01</span>
<h3 class="version-name double-lines">X 12.54.3-prod.01</h3>
<script>{"versionName":"12.54.4-prod.01","versionCode":312544001}</script>'
DL_PAGE_HTML='<h2>X Download APK 12.54.4-prod.01 (198.9 MB)</h2>
<span class="info-version">Latest Version:&nbsp;12.54.4-prod.01</span>
<div class="version-item" data-dt-version="12.54.3-prod.01"></div>
<a href="https://d.apkpure.com/b/XAPK/com.twitter.android?versionCode=312544001&amp;nc=arm64-v8a"></a>'
DL_REDIRECT_HTML='<html><head><title>Free APK Downloader Online</title></head><body>
<h2>Download Region-Limited Free Apps &amp; Games</h2><h2>Verification Code</h2></body></html>'

# --- parser keeps suffixes, ignores sizes and the APKPure promo tile -------------------
vers=$(_apkpure_parse_versions "$VERSIONS_HTML")
grep -Fxq '12.54.4-prod.01' <<<"$vers" || fail "versions page latest lost: $vers"
grep -Fxq '12.54.3-prod.01' <<<"$vers" || fail "versions page old row lost: $vers"
if grep -Fxq '3.20.8503' <<<"$vers"; then fail "APKPure promo tile entered the version list: $vers"; fi
pass "parser: versions page keeps app rows only" "$(tr '\n' ' ' <<<"$vers")"

vers=$(_apkpure_parse_versions "$DL_PAGE_HTML")
grep -Fxq '12.54.4-prod.01' <<<"$vers" || fail "download page suffix truncated: $vers"
if grep -Fxq '198.9' <<<"$vers"; then fail "download page h2 size parsed as a version: $vers"; fi
pass "parser: download page keeps full version suffix" "$(tr '\n' ' ' <<<"$vers")"

# --- prerelease filter follows __AAV__ (per-app include_prerelease) ------------------
PRE_HTML='<div class="ver_download_link" data-dt-version="12.58.0-prod.01"></div>
<div class="ver_download_link" data-dt-version="12.58.0-beta.01"></div>
<div class="ver_download_link" data-dt-version="12.58.0-alpha.01"></div>
<div class="ver_download_link" data-dt-version="12.54.4-prod.01"></div>'
__APKPURE_RESP__="$PRE_HTML"
__AAV__=false
got=$(get_apkpure_vers)
grep -Fxq '12.58.0-prod.01' <<<"$got" || fail "stable version dropped by APKPure filter: $got"
if grep -Eq 'alpha|beta' <<<"$got"; then fail "prerelease leaked without opt-in: $got"; fi
__AAV__=true
got=$(get_apkpure_vers)
grep -Fxq '12.58.0-alpha.01' <<<"$got" || fail "opt-in lost alpha: $got"
grep -Fxq '12.58.0-beta.01' <<<"$got" || fail "opt-in lost beta: $got"
__AAV__=false
pass "get_apkpure_vers: prerelease opt-in filter" "false/true"

# --- arch selection on a versioned download page --------------------------------------
# Real /download/<version> shape (measured on Twitter 12.54.4): the featured anchor is
# armeabi-v7a, the per-ABI rows carry the same versionCode with their own nc= spelling.
DL_MULTI_HTML='<h2>What'"'"'s New in Version 12.54.4-prod.01</h2>
<a id="download_link" href="https://d.apkpure.com/b/XAPK/com.twitter.android?versionCode=312544001&amp;nc=armeabi-v7a&amp;sv=32"></a>
<a href="https://d.apkpure.com/b/XAPK/com.twitter.android?versionCode=312544001&amp;nc=arm64-v8a&amp;sv=32"></a>'
got=$(_apkpure_pick_link "$DL_MULTI_HTML" arm64-v8a "" "")
[[ "$got" == *"versionCode=312544001&nc=arm64-v8a"* ]] || fail "arm64 picked '$got'"
got=$(_apkpure_pick_link "$DL_MULTI_HTML" arm-v7a "" "")
[[ "$got" == *"versionCode=312544001&nc=armeabi-v7a"* ]] || fail "arm-v7a picked '$got'"
got=$(_apkpure_pick_link "$DL_MULTI_HTML" all "" "") || got=""
[ -z "$got" ] || fail "catch-all adopted a single-ABI row: $got"
pass "arch: versioned page picks the requested ABI" "arm64 / arm-v7a"

# --- stubbed page fetch for the availability helper -----------------------------------
declare -A __DL_RESP_CACHE__=()
_APKPURE_PAGE_VERSIONS=""
FETCHED=()
MAP_VERSIONS=""
MAP_APP=""
MAP_DL=""
_cf_get() { # $1=url
	FETCHED+=("$1")
	case "$1" in
		*/versions) html="$MAP_VERSIONS" ;;
		*/downloading/*) html="$MAP_DL" ;;
		*/downloading/) html="$MAP_DL" ;;
		*/) html="$MAP_APP" ;;
		*) html="$MAP_DL" ;;
	esac
	[ -n "$html" ]
}

BASE="https://apkpure.com/x-formerly-twitter/com.twitter.android"

# latest version found on the versions page alone: app page is not asked
FETCHED=(); __DL_RESP_CACHE__=(); MAP_VERSIONS="$VERSIONS_HTML"; MAP_APP="$APP_HTML"; MAP_DL="$DL_REDIRECT_HTML"
rc=0; _apkpure_version_known "$BASE" "12.54.4-prod.01" "" || rc=$?
[ "$rc" = 0 ] || fail "known latest not found (rc=$rc)"
[ "${#FETCHED[@]}" = 1 ] && [[ "${FETCHED[0]}" == */versions ]] || fail "known latest fetched too much: ${FETCHED[*]}"
pass "known: versions page answers first" "1 fetch"

# missing alpha: versions and app pages contradict, redirect page names nothing
FETCHED=(); __DL_RESP_CACHE__=(); MAP_VERSIONS="$VERSIONS_HTML"; MAP_APP="$APP_HTML"; MAP_DL="$DL_REDIRECT_HTML"
rc=0; _apkpure_version_known "$BASE" "12.58.0-alpha.01" "$DL_REDIRECT_HTML" || rc=$?
[ "$rc" = 1 ] || fail "missing alpha was not contradicted (rc=$rc)"
[ "${FETCHED[0]}" = "$BASE/versions" ] && [ "${FETCHED[1]}" = "$BASE/" ] || fail "pages not tried versions->app: ${FETCHED[*]}"
pass "missing: versions then app page contradict" "rc=1"

# older version absent from app page's three-row preview but present on its own download page
FETCHED=(); __DL_RESP_CACHE__=()
MAP_VERSIONS='<html></html>'
MAP_APP='<span class="version one-line">12.54.4-prod.01</span>'
MAP_DL='<h2>X Download APK 12.54.2-prod.01 (216.3 MB)</h2>'
rc=0; _apkpure_version_known "$BASE" "12.54.2-prod.01" "$MAP_DL" || rc=$?
[ "$rc" = 0 ] || fail "download page could not rescue an old version (rc=$rc)"
pass "old version: download page rescues" "rc=0"

# no page exposes a version at all -> unknown (fail soft, bytes judged later)
FETCHED=(); __DL_RESP_CACHE__=(); MAP_VERSIONS='<html></html>'; MAP_APP='<html></html>'; MAP_DL='<html></html>'
rc=0; _apkpure_version_known "$BASE" "1.2.3" '<html></html>' || rc=$?
[ "$rc" = 2 ] || fail "unknown markup was not fail-soft (rc=$rc)"
pass "unknown: no version markup -> rc 2" "rc=2"

# --- get_apkpure_resp walks versions -> app -> download and get_apkpure_vers parses it
FETCHED=(); __DL_RESP_CACHE__=()
MAP_VERSIONS='<html></html>'
MAP_APP='<span class="version one-line">9.9.9</span>'
MAP_DL="$DL_PAGE_HTML"
get_apkpure_resp "$BASE" || fail "get_apkpure_resp failed with app page fallback"
[ "${FETCHED[0]}" = "$BASE/versions" ] && [ "${FETCHED[1]}" = "$BASE/" ] || fail "resp order wrong: ${FETCHED[*]}"
[ "$(get_apkpure_vers)" = "9.9.9" ] || fail "get_apkpure_vers did not parse app page: $(get_apkpure_vers)"
pass "get_apkpure_resp: versions -> app page" "9.9.9"

FETCHED=(); __DL_RESP_CACHE__=()
MAP_VERSIONS='<html></html>'; MAP_APP='<html></html>'; MAP_DL="$DL_PAGE_HTML"
get_apkpure_resp "$BASE" || fail "get_apkpure_resp failed with download-page fallback"
[ "${FETCHED[2]}" = "$BASE/downloading/" ] || fail "download page not third fallback: ${FETCHED[*]}"
grep -Fxq '12.54.4-prod.01' <<<"$(get_apkpure_vers)" || fail "get_apkpure_vers lost download page version"
pass "get_apkpure_resp: download page last resort" "ok"

# --- dl_apkpure refuses a missing pinned version before touching a download link ------
FETCHED=(); __DL_RESP_CACHE__=()
MAP_VERSIONS="$VERSIONS_HTML"; MAP_APP="$APP_HTML"; MAP_DL="$DL_REDIRECT_HTML"
__APKPURE_BASE_URL__="$BASE"; __APKPURE_PKG__="com.twitter.android"
_dlurl_index_lookup() { fail "index consulted after version rejection"; }
_cf_cffi_download() { fail "bytes downloaded after version rejection"; }
out="$(mktemp -u)"
rc=0
dl_apkpure "$BASE" "12.58.0-alpha.01" "$out" "arm64-v8a" "nodpi" "" "" || rc=$?
[ "$rc" = 1 ] || fail "dl_apkpure did not reject missing version (rc=$rc)"
[ ! -e "$out" ] || { rm -f "$out"; fail "dl_apkpure created output for a missing version"; }
grep -q "$BASE/downloading/12.58.0-alpha.01" <<<"${FETCHED[*]}" || fail "versioned download page was not the entry point: ${FETCHED[*]}"
pass "dl_apkpure: rejects before download" "rc=1"

echo "APKPURE VERSION TESTS: PASS"

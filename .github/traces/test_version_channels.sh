#!/usr/bin/env bash
# Regression tests for app-version channel classification (scripts/version_channel.py
# and the matching shell helpers in scripts/utils.sh) and for the scraper filters that
# consume it (APKMirror/Uptodown). The contract: a channel marker is a delimited token
# anywhere in the version string, not a fixed position and not a raw substring; the
# app title never takes part in the decision; equal-base channel ordering is
# alpha < beta < pre/preview < rc < stable.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
# shellcheck disable=SC1091
source scripts/utils.sh >/dev/null 2>&1

fail() { echo "FAIL: $*"; exit 1; }
pass() { printf 'ok  %-56s %s\n' "$1" "$2"; }
command -v python3 >/dev/null 2>&1 || fail "python3 is required"

py() { (cd scripts && python3 -c "$1" "${@:2}"); }

# version|is_prerelease|rank
CASES=(
	'12.58.0-alpha.01|true|1'
	'12.54.4-prod.01|false|5'
	'12.19.1-release.0|false|5'
	'12.22.0-beta.01|true|2'
	'12.7.0-alpha.3|true|1'
	'349.9 - Stable|false|5'
	'349.9 - Beta|true|2'
	'460.0.0.45.74|false|5'
	'460.0.0.45.74 - Beta|true|2'
	'460.0.0.45.74-beta.1|true|2'
	'1.0.0-beta2|true|2'
	'1.0.0-preview|true|3'
	'1.0.0.pre.2|true|3'
	'1.0.0-rc.1|true|4'
	'1.0.0-experimental.3|true|0'
	'1.0.0-secondary|true|1'
	'1.0.0-alphabet|false|5'
	'1.0.0-arch|false|5'
	'1.0.0-device|false|5'
	'1.0.0-express.1|false|5'
	'1.0.0-previewed|false|5'
)
n_true=0
n_false=0
for entry in "${CASES[@]}"; do
	ver=${entry%%|*}
	rest=${entry#*|}
	want_pre=${rest%%|*}
	want_rank=${rest##*|}
	got_pre=$(_version_is_prerelease "$ver" && echo true || echo false)
	got_rank=$(_version_channel_rank "$ver")
	[ "$got_pre" = "$want_pre" ] || fail "shell prerelease '$ver': got $got_pre, want $want_pre"
	[ "$got_rank" = "$want_rank" ] || fail "shell rank '$ver': got $got_rank, want $want_rank"
	py_pre=$(py "import sys, version_channel as vc; print(str(vc.is_prerelease(sys.argv[1])).lower())" "$ver") ||
		fail "python could not classify '$ver'"
	py_rank=$(py "import sys, version_channel as vc; print(vc.channel_rank(sys.argv[1]))" "$ver") ||
		fail "python could not rank '$ver'"
	[ "$py_pre" = "$want_pre" ] || fail "python prerelease '$ver': got $py_pre, want $want_pre"
	[ "$py_rank" = "$want_rank" ] || fail "python rank '$ver': got $py_rank, want $want_rank"
	[ "$want_pre" = true ] && n_true=$((n_true + 1)) || n_false=$((n_false + 1))
done
[ "$n_true" -ge 8 ] && [ "$n_false" -ge 8 ] ||
	fail "case table is one-sided: $n_true prerelease, $n_false not"
pass "channel classifier: shell and python agree" "$n_true prerelease / $n_false stable"

# --- newer-than: channel ordering only when opted in ---------------------------------
newer_case() { # $1=old $2=new $3=aware $4=want
	local got
	if _version_newer_than "$1" "$2" "$3"; then got=true; else got=false; fi
	[ "$got" = "$4" ] || fail "newer-than '$1' -> '$2' ($3): got $got, want $4"
}
newer_case "12.58.0-alpha.01" "12.58.0-beta.01" true true
newer_case "12.58.0-beta.01" "12.58.0-prod.01" true true
newer_case "12.58.0-prod.01" "12.58.0-beta.01" true false
newer_case "12.58.0-alpha.01" "12.58.0-alpha.02" true true
newer_case "349.9 - Beta" "349.9 - Stable" true true
newer_case "349.9 - Stable" "349.9 - Beta" true false
newer_case "349.9" "349.9 - Stable" true false
newer_case "12.54.4-prod.01" "12.58.0-alpha.01" true true
# Negative control: without the opt-in the historical comparator sees equal bases as
# the same release, so an alpha->beta move must not be treated as an update.
newer_case "12.58.0-alpha.01" "12.58.0-beta.01" false false
newer_case "349.9" "350.8" false true
pass "newer-than: channel rank gated by opt-in" "ok"

got=$(printf '%s\n' "12.58.0-prod.01" "12.58.0-beta.01" "12.58.0-alpha.01" | _version_highest_of true)
[ "$got" = "12.58.0-prod.01" ] || fail "aware highest picked '$got'"
pass "highest-of: stable beats same-base prerelease" "$got"

# --- scraper filters classify the version token, not the anchor text -----------------
out=$(py "
import apkmirror_search as a
html = '''<div id=\"primary\">
<a class=\"fontBlack\" href=\"/apk/x/x-1-2-3-release/\">Alpha Browser 1.2.3</a>
<a class=\"fontBlack\" href=\"/apk/x/x-1-2-4-beta-1-release/\">X 1.2.4-beta.1</a>
</div>'''
print(','.join(a.extract_versions(html, False)))
print(','.join(a.extract_versions(html, True)))
") || fail "apkmirror extract_versions crashed"
[ "$(sed -n '1p' <<<"$out")" = "1.2.3" ] ||
	fail "APKMirror default filter wrong: $(sed -n '1p' <<<"$out")"
[ "$(sed -n '2p' <<<"$out")" = "1.2.3,1.2.4-beta.1" ] ||
	fail "APKMirror allow_all wrong: $(sed -n '2p' <<<"$out")"
pass "APKMirror: app name 'Alpha' no longer filters" "1.2.3 kept"

out=$(py "
import uptodown as u
u.fetch_web_page = lambda url: '<html><span class=\"version\">2.0.0-beta.1</span><span class=\"version\">1.9.0</span></html>'
print(','.join(u.get_versions('https://x.en.uptodown.com/android', False)))
print(','.join(u.get_versions('https://x.en.uptodown.com/android', True)))
") || fail "uptodown get_versions crashed"
[ "$(sed -n '1p' <<<"$out")" = "1.9.0" ] || fail "Uptodown default filter wrong: $(sed -n '1p' <<<"$out")"
[ "$(sed -n '2p' <<<"$out")" = "2.0.0-beta.1,1.9.0" ] || fail "Uptodown allow_all wrong: $(sed -n '2p' <<<"$out")"
pass "Uptodown: delimited token filter" "ok"

echo "VERSION CHANNEL TESTS: PASS"

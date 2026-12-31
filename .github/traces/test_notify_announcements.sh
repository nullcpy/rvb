#!/usr/bin/env bash
# Regression tests for .github/scripts/ci_notify_announcements.sh: the "New App(s) Added!"
# notice that goes to the announcement topic (and the Discord mirror).
#
# The bug this locks in: a mixed app — one whose `patches-source` is a TOML list
# ("'MorpheApp/morphe-patches' 'southstar21dev/southstar21-patches'") — used to render the
# whole value as ONE link with a space inside the label and a %20 inside the URL. The
# release notes had already been taught to name every source comma-joined; the announcement
# had not. So the contract asserted here is:
#
#   * every source in a multi-source app gets its own link, comma-separated on one line;
#   * a source's host is paired with it by position (GitLab second source -> gitlab.com);
#   * a single-source app still renders exactly one link (the negative control that stops
#     the fix from turning every app into a list);
#   * nothing is posted when the payloads are empty (a stub that always "succeeds" would
#     otherwise make the other cases pass vacuously).
#
# Offline: `curl` is a stub that records the Telegram text it was handed, so assertions read
# exactly what would have been posted. Anchors stay ASCII-only under LC_ALL=C because Git
# Bash's grep is unreliable with multibyte patterns (see test_failure_report.sh for why).
set -u
export LC_ALL=C
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

mkdir -p "$t/bin" "$t/work"
cat > "$t/bin/curl" << 'STUB'
#!/usr/bin/env bash
out=${ANN_OUT:?}
for arg in "$@"; do
	case "$arg" in
	text=*) printf '%s\n----MESSAGE----\n' "${arg#text=}" >> "$out" ;;
	esac
done
exit 0
STUB
chmod +x "$t/bin/curl"

cat > "$t/work/config.stable.json" << 'JSON'
{
  "YouTube-southstar21-Experimental": {
    "app-name": "YouTube",
    "brand": "southstar21",
    "variant": "Experimental",
    "pkg-name": "com.google.android.youtube",
    "patches-source": "'MorpheApp/morphe-patches' 'southstar21dev/southstar21-patches'"
  },
  "YouTubeMusic-southstar21": {
    "app-name": "YouTube Music",
    "brand": "southstar21",
    "pkg-name": "com.google.android.apps.youtube.music",
    "arch": "arm64-v8a, arm-v7a",
    "patches-source": "'MorpheApp/morphe-patches'"
  },
  "MixedHosts-hxreborn": {
    "app-name": "Mixed Hosts",
    "brand": "hxreborn",
    "patches-source": "'MorpheApp/morphe-patches' 'foo/bar-patches'",
    "patches-source-host": "'github' 'gitlab'"
  }
}
JSON

run_announce() { # $1=new_apps json, $2=changed_apps json
	printf '%s\n' "$1" > "$t/work/new_apps.json"
	printf '%s\n' "$2" > "$t/work/changed_apps.json"
	rm -f "$t/out"
	: > "$t/out"
	(
		cd "$t/work" || exit 1
		PATH="$t/bin:$PATH" ANN_OUT="$t/out" \
			TG_TOKEN=dummy TG_CHAT_ID=-100123 TG_THREAD_ANNOUNCE=7 \
			WEBSITE_LINK=https://example.test/store \
			DISCORD_WEBHOOK_GITHUB_LOG="" \
			bash "$ROOT/.github/scripts/ci_notify_announcements.sh"
	) > "$t/stdout" 2>&1
}

# ---- 1. empty payloads: nothing is sent --------------------------------------
run_announce '{"stable":[],"beta":[]}' '{"stable":{},"beta":{}}'
grep -q 'No announcement' "$t/stdout" || fail "empty payload did not say 'No announcement'"
[ -s "$t/out" ] && fail "empty payload still posted a message"

# ---- 2. mixed app renders one comma-joined link per source -------------------
run_announce '{"stable":["YouTube-southstar21-Experimental","YouTubeMusic-southstar21","MixedHosts-hxreborn"],"beta":[]}' \
	'{"stable":{},"beta":{}}'
msg=$(cat "$t/out")
grep -qF '[MorpheApp/morphe-patches](https://github.com/MorpheApp/morphe-patches), [southstar21dev/southstar21-patches](https://github.com/southstar21dev/southstar21-patches)' <<< "$msg" ||
	fail "multi-source Patches line is not comma-joined links: $msg"
grep -q '%20' <<< "$msg" && fail "URL still percent-encodes a space: $msg"
grep -qF 'morphe-patches southstar21dev' <<< "$msg" && fail "both sources collapsed into one label: $msg"
# One Patches line per app: three apps, three lines, never a second bullet.
[ "$(grep -cF 'Patches:' <<< "$msg")" -eq 3 ] || fail "expected exactly 3 Patches lines: $msg"

# ---- 3. host is paired with its source by position ---------------------------
grep -qF '[foo/bar-patches](https://gitlab.com/foo/bar-patches)' <<< "$msg" ||
	fail "second source did not get the second host (gitlab): $msg"
grep -qF '[MorpheApp/morphe-patches](https://gitlab.com/' <<< "$msg" &&
	fail "first source inherited the second host: $msg"

# ---- 4. single-source app is unchanged (negative control) --------------------
music_line=$(grep -F 'Patches:' <<< "$msg" | grep -F 'MorpheApp/morphe-patches' | grep -v 'southstar21dev' | grep -v 'foo/bar-patches')
[ -n "$music_line" ] || fail "single-source app's Patches line vanished: $msg"
[ "$(grep -o '](' <<< "$music_line" | wc -l | tr -d ' ')" -eq 1 ] ||
	fail "single-source app grew extra links: $music_line"
grep -qF '[MorpheApp/morphe-patches](https://github.com/MorpheApp/morphe-patches)' <<< "$music_line" ||
	fail "single-source link wrong: $music_line"

# ---- 5. arch is still expanded and sorted on the same block ------------------
grep -qF 'arm-v7a, arm64-v8a' <<< "$msg" || fail "arch expansion lost: $msg"

echo "PASS: test_notify_announcements.sh"

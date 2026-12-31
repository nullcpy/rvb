#!/usr/bin/env bash
# Regression tests for the permanent-archive-mirror CI scripts. Grown alongside the
# feature: (a) generate_release_notes.py emits a second note whose ONLY delta is the
# per-file download-link base; (b) build_notify_telegram.sh honours the NOTES_FILE
# override and falls back when it is absent; (c) push_archive_manifest.sh publishes
# manifests/<tag>.json to the mirror repo's website branch idempotently and fails
# soft; (d) build_upload_release.sh, called with an overridden repository, targets
# the mirror repo and names title/body/prerelease; (e) release creation retries a
# transient API error; (f) a multi-source app names every patch source in its
# release-note heading. Each block has a negative control, because an absence
# assertion that has nothing to fail against proves nothing.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
ROOT="$PWD"
fail() { echo "FAIL: $*"; exit 1; }
have() { grep -qF -- "$2" "$1" || fail "$1: missing [$2]"; }
hasnt() { grep -qF -- "$2" "$1" && fail "$1: unexpected [$2]"; }

# ---------------------------------------------------------------------------
# (a) generate_release_notes.py — the two-note split
# ---------------------------------------------------------------------------
notes_fixture() { # $1 = dir to build the fixture in
	mkdir -p "$1/build"
	cat > "$1/build.json" <<'JSON'
{
  "youtube": {
    "name": "youtube-morphe",
    "display_name": "YouTube",
    "version": "19.16.39",
    "patches_source": "MorpheApp/morphe-patches",
    "patches": "MorpheApp/morphe-patches:v1.2.3.mpp",
    "changelog": "https://github.com/MorpheApp/morphe-patches/releases/tag/v1.2.3"
  }
}
JSON
	: > "$1/build/youtube-morphe-v19.16.39-arm64-v8a.apk"
	: > "$1/build/youtube-morphe-v19.16.39-arm-v7a.apk"
	: > "$1/build/youtube-morphe-module-v19.16.39-arm64-v8a.zip"
}

t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
notes_fixture "$t"
(
	cd "$t" || exit 1
	export NEXT_VER_CODE=260999 GITHUB_REPOSITORY=nullcpy/rvb GITHUB_SERVER_URL=https://github.com
	export RELEASE_NOTES_DISCORD_LINK="https://discord.gg/x" RELEASE_NOTES_WEBSITE_LINK="https://nullcpy.github.io"
	unset ARCHIVE_REPO
	python3 "$ROOT/.github/scripts/generate_release_notes.py" >/dev/null

	# Negative control: opt-in off means no archive note and rvb links in build.md.
	[ ! -f build.archive.md ] || fail "archive note written while ARCHIVE_REPO unset"
	have build.md "nullcpy/rvb/releases/download/260999/"
	hasnt build.md "nullcpy/archive"

	# Feature on.
	ARCHIVE_REPO=nullcpy/archive python3 "$ROOT/.github/scripts/generate_release_notes.py" >/dev/null
	[ -f build.archive.md ] || fail "archive note not written when ARCHIVE_REPO set"
	have build.archive.md "nullcpy/archive/releases/download/260999/"
	hasnt build.archive.md "nullcpy/rvb/releases/download/260999/"
	# Footer's canonical-home link must NOT move to the archive repo.
	have build.archive.md "[GitHub](https://github.com/nullcpy/rvb)"

	# The ONLY difference is the download base: normalise both repo segments to one
	# token and require the notes to be byte-identical. A stray extra change (a
	# shifted header, a dropped footer entry) would survive the link swap and this
	# cmp would then report a difference.
	sed 's#github.com/nullcpy/\(rvb\|archive\)/releases#github.com/LINKBASE/releases#g' build.md > md.norm
	sed 's#github.com/nullcpy/\(rvb\|archive\)/releases#github.com/LINKBASE/releases#g' build.archive.md > arch.norm
	cmp -s md.norm arch.norm || fail "notes differ beyond the download base"
)
echo "PASS: generate_release_notes two-note split"

# ---------------------------------------------------------------------------
# (d) build_upload_release.sh — the same uploader pointed at the mirror repo
# ---------------------------------------------------------------------------
t2=$(mktemp -d)
trap 'rm -rf "$t" "$t2"' EXIT
mkdir -p "$t2/bin" "$t2/build"
: > "$t2/build/one.apk"
: > "$t2/build/two.zip"
printf 'archive body\n' > "$t2/build.archive.md"
cat > "$t2/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
if [ "${1:-}" = "release" ] && [ "${2:-}" = "view" ]; then exit 1; fi
exit 0
STUB
chmod +x "$t2/bin/gh"
(
	cd "$t2" || exit 1
	export PATH="$t2/bin:$PATH" GH_LOG="$t2/gh.log"
	export GH_TOKEN=fake GITHUB_REPOSITORY=nullcpy/rvb RELEASE_REPO=nullcpy/archive
	export RELEASE_TAG=260999 RELEASE_TITLE="Build No. 260999"
	export RELEASE_BODY_FILE=build.archive.md IS_PRERELEASE=true UPLOAD_FILES="./build/*"
	bash "$ROOT/.github/scripts/build_upload_release.sh" >/dev/null
	# RELEASE_REPO must win over a conflicting GITHUB_REPOSITORY (the runner
	# default is rvb) — the exact regression that made the mirror re-upload to rvb.
	have gh.log "-R nullcpy/archive"
	grep -qE 'release create 260999 -t Build No\. 260999 -F build\.archive\.md --prerelease -R nullcpy/archive' gh.log \
		|| fail "create call missing title/body/prerelease: $(cat gh.log)"
	grep -qE 'release upload 260999 .*/one\.apk --clobber -R nullcpy/archive' gh.log \
		|| fail "assets not uploaded to the mirror repo: $(cat gh.log)"
	# Negative control: it uploaded the archive body, never the rvb build.md.
	hasnt gh.log "build.md"
)
echo "PASS: build_upload_release cross-repo mirror"

# ---------------------------------------------------------------------------
# (c) push_archive_manifest.sh — publish to the mirror repo's website branch
# ---------------------------------------------------------------------------
t3=$(mktemp -d)
trap 'rm -rf "$t" "$t2" "$t3"' EXIT
mkdir -p "$t3/temp/manifest" "$t3/bin"
printf '{"schema":1,"files":{}}\n' > "$t3/temp/manifest/build.json"
cat > "$t3/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "ARGS: $*" >> "$GH_LOG"
: > "$GH_BODY"
m=GET nx=0 path="" nxin=0
args=("$@")
for ((i=0;i<${#args[@]};i++)); do
  a=${args[i]}
  if [ "$nxin" = 1 ]; then cp "$a" "$GH_BODY" 2>/dev/null; nxin=0; continue; fi
  if [ "$a" = "--input" ]; then nxin=1; continue; fi
  if [ "$nx" = 1 ]; then m="$a"; nx=0; continue; fi
  if [ "$a" = "-X" ]; then nx=1; continue; fi
  case "$a" in repos/*) path="$a";; esac
done
base=${path%%\?*}
mode=${GH_STUB_MODE:-absent}
case "$base" in
  repos/nullcpy/archive) echo '{"default_branch":"main"}';;
  repos/nullcpy/archive/branches/website) { [ "$mode" = present ] && echo '{}'; } || exit 1;;
  repos/nullcpy/archive/git/ref/heads/main) echo '{"object":{"sha":"DEAD"}}';;
  repos/nullcpy/archive/git/refs) echo '{}';;
  repos/nullcpy/archive/contents/manifests/260999.json)
    if [ "$m" = GET ]; then { [ "$mode" = present ] && echo '{"sha":"OLD123"}'; } || exit 1
    else { [ "$mode" = fail ] && exit 1; }; echo '{"content":{"sha":"NEW456"}}'; fi;;
  *) echo '{}';;
esac
STUB
chmod +x "$t3/bin/gh"

run_push() { # $1 = stub mode; leaves output in $t3/out.<mode>, body in $t3/body.json
	local out rc
	: > "$t3/gh.log"
	: > "$t3/gha.out"
	out=$( cd "$t3" && PATH="$t3/bin:$PATH" GH_LOG="$t3/gh.log" GH_BODY="$t3/body.json" GH_TOKEN=fake \
		GITHUB_OUTPUT="$t3/gha.out" \
		ARCHIVE_REPO=nullcpy/archive BUILD_TAG=260999 GH_STUB_MODE="$1" \
		bash "$ROOT/.github/scripts/push_archive_manifest.sh" 2>&1 )
	rc=$?
	printf '%s\n' "$out" > "$t3/out.$1"
	return $rc
}

# absent: no website branch and no existing manifest -> seed branch + create (no sha)
run_push absent || fail "push (absent) must exit 0"
have "$t3/gh.log" '-X POST repos/nullcpy/archive/git/refs'
grep -F 'PUT repos/nullcpy/archive/contents/manifests/260999.json' "$t3/gh.log" > "$t3/put" || fail "no manifest PUT (absent)"
# The payload must travel as a request body, never as an argv string.
have "$t3/put" '--input'
hasnt "$t3/put" '-f content='
have "$t3/body.json" '"content"'
have "$t3/body.json" 'chore: publish'
hasnt "$t3/body.json" '"sha"'
have "$t3/gha.out" 'PUBLISHED=true'

# present: branch and file exist -> do not re-create, update in place with the prior sha
run_push present || fail "push (present) must exit 0"
hasnt "$t3/gh.log" '-X POST repos/nullcpy/archive/git/refs'
have "$t3/body.json" 'OLD123'
have "$t3/body.json" 'chore: update'
have "$t3/gha.out" 'PUBLISHED=true'

# fail: the PUT is rejected -> the publisher must stay non-fatal (fail-soft)
rcf=0
run_push fail || rcf=$?
[ "$rcf" = 0 ] || fail "push_archive_manifest did not fail soft (rc=$rcf)"
have "$t3/out.fail" '::warning::'
# ... but a refused push must not claim the manifest landed, or the page rebuild
# would be asked to render a manifest the archive repo never received.
hasnt "$t3/gha.out" 'PUBLISHED=true'

# oversized: the real 260368 condition. A full-pool manifest's base64 payload
# overruns MAX_ARG_STRLEN (131072 B, the Linux cap on ONE argument), so passing
# it in argv died with "Argument list too long" before gh ever ran — silently
# skipping exactly the biggest builds. The fixture must cross that line or this
# assertion proves nothing.
python3 - "$t3/temp/manifest/build.json" <<'PY'
import json, sys
files = {("app-%05d-v1.2.3-arm64-v8a.apk" % i): {"name": "app", "version": "1.2.3",
         "arch": "arm64", "appliedPatches": ["patch-%02d" % j for j in range(24)]}
         for i in range(1500)}
json.dump({"schema": 1, "kind": "build",
           "meta": {"build": "260999", "channel": "beta", "publishedAt": "x"},
           "files": files}, open(sys.argv[1], "w"))
PY
raw=$(wc -c < "$t3/temp/manifest/build.json")
b64=$((raw * 4 / 3))
[ "$b64" -gt 131072 ] || fail "oversized fixture too small to cross MAX_ARG_STRLEN (raw=$raw)"
run_push absent || fail "oversized manifest push must exit 0"
[ "$(wc -c < "$t3/body.json")" -gt "$b64" ] || fail "oversized payload did not reach the request body"
echo "PASS: oversized manifest (${raw} B -> ${b64} B base64) sent as a body"
printf '{"schema":1,"files":{}}\n' > "$t3/temp/manifest/build.json"

echo "PASS: push_archive_manifest website publish"

# ---------------------------------------------------------------------------
# (b) build_notify_telegram.sh — NOTES_FILE override and fallback
# ---------------------------------------------------------------------------
t4=$(mktemp -d)
trap 'rm -rf "$t" "$t2" "$t3" "$t4"' EXIT
mkdir -p "$t4/bin"
cat > "$t4/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_LOG"
exit 0
STUB
chmod +x "$t4/bin/curl"
printf '### YouTube\n  * APK: [arm64](https://github.com/nullcpy/rvb/releases/download/260999/x.apk)\n' > "$t4/build.md"
printf '### YouTube\n  * APK: [arm64](https://github.com/nullcpy/archive/releases/download/260999/x.apk)\n' > "$t4/build.archive.md"

post_note() { # $1 = NOTES_FILE value; empty string leaves it unset
	local nf="$1"
	: > "$t4/curl.log"
	if [ -n "$nf" ]; then
		( cd "$t4" && PATH="$t4/bin:$PATH" CURL_LOG="$t4/curl.log" \
			TG_TOKEN=fake TG_CHAT_ID=-1001 TG_THREAD_ID=7 TG_CHAT_ID_BROADCAST=@bc \
			NEXT_VER_CODE=260999 TITLE_SUFFIX= NOTES_FILE="$nf" \
			bash "$ROOT/.github/scripts/build_notify_telegram.sh" >/dev/null 2>&1 )
	else
		( cd "$t4" && PATH="$t4/bin:$PATH" CURL_LOG="$t4/curl.log" \
			TG_TOKEN=fake TG_CHAT_ID=-1001 TG_THREAD_ID=7 TG_CHAT_ID_BROADCAST=@bc \
			NEXT_VER_CODE=260999 TITLE_SUFFIX= \
			bash "$ROOT/.github/scripts/build_notify_telegram.sh" >/dev/null 2>&1 )
	fi
}

# override to the archive note -> the mirror link is posted
post_note build.archive.md
have "$t4/curl.log" 'nullcpy/archive'
# unset -> fall back to build.md (rvb links) ...
post_note ''
have "$t4/curl.log" 'nullcpy/rvb'
hasnt "$t4/curl.log" 'nullcpy/archive'
# ... and a named-but-missing NOTES_FILE also falls back, never links a phantom
post_note 'build.does-not-exist.md'
have "$t4/curl.log" 'nullcpy/rvb'
hasnt "$t4/curl.log" 'nullcpy/archive'
echo "PASS: build_notify_telegram NOTES_FILE override"

# ---------------------------------------------------------------------------
# (e) build_upload_release.sh — release creation retries a transient API error
# ---------------------------------------------------------------------------
t5=$(mktemp -d)
trap 'rm -rf "$t" "$t2" "$t3" "$t4" "$t5"' EXIT
mkdir -p "$t5/bin" "$t5/build"
: > "$t5/build/one.apk"
cat > "$t5/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
if [ "${1:-}" = "release" ] && [ "${2:-}" = "view" ]; then
	[ -n "${GH_LANDED:-}" ] && [ -f "$GH_LANDED" ] && exit 0
	exit 1
fi
if [ "${1:-}" = "release" ] && [ "${2:-}" = "create" ]; then
	n=$(cat "$GH_FAIL_COUNT" 2>/dev/null || echo 0)
	n=$((n + 1))
	echo "$n" > "$GH_FAIL_COUNT"
	echo "HTTP 500 (https://api.github.com/repos/nullcpy/rvb/releases)" >&2
	# GH_LAND_ON=<n> models a 500 that arrived after the release was created.
	if [ -n "${GH_LANDED:-}" ] && [ "$n" -ge "${GH_LAND_ON:-999}" ]; then
		: > "$GH_LANDED"
	fi
	[ "$n" -le "${GH_FAIL_TIMES:-0}" ] && exit 1
fi
exit 0
STUB
chmod +x "$t5/bin/gh"
# The retry sleeps 5s between attempts; stub sleep so the trace suite stays fast.
cat > "$t5/bin/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$t5/bin/sleep"
(
	cd "$t5" || exit 1
	export PATH="$t5/bin:$PATH" GH_LOG="$t5/gh.log" GH_FAIL_COUNT="$t5/fail-count"
	export GH_FAIL_TIMES=1
	export GH_TOKEN=fake GITHUB_REPOSITORY=nullcpy/rvb
	export RELEASE_TAG=260999 RELEASE_TITLE="Build No. 260999"
	export UPLOAD_FILES="./build/*"
	bash "$ROOT/.github/scripts/build_upload_release.sh" > "$t5/out" 2>&1 \
		|| fail "release create retry did not recover from a single HTTP 500: $(cat "$t5/out")"
	# Two create attempts: the 500, then the retry that succeeded.
	[ "$(grep -cE 'release create 260999' gh.log)" = 2 ] \
		|| fail "expected 2 create attempts (1 failed + 1 retry), got $(grep -cE 'release create 260999' gh.log)"
	have "$t5/out" '::warning::Attempt 1/3 failed'
	have gh.log "release upload 260999 ./build/one.apk --clobber"
) || fail "transient 500 must be recovered by retry"
# Negative control: a persistent failure still fails the step after the retries,
# rather than being swallowed.
(
	cd "$t5" || exit 1
	: > "$t5/gh.log"
	: > "$t5/fail-count"
	export PATH="$t5/bin:$PATH" GH_LOG="$t5/gh.log" GH_FAIL_COUNT="$t5/fail-count"
	export GH_FAIL_TIMES=9
	export GH_TOKEN=fake GITHUB_REPOSITORY=nullcpy/rvb
	export RELEASE_TAG=260999 RELEASE_TITLE="Build No. 260999"
	export UPLOAD_FILES="./build/*"
	rc=0
	bash "$ROOT/.github/scripts/build_upload_release.sh" > "$t5/out2" 2>&1 || rc=$?
	[ "$rc" != 0 ] || fail "persistent create failure must still exit non-zero"
	[ "$(grep -cE 'release create 260999' gh.log)" = 3 ] \
		|| fail "expected 3 create attempts before giving up, got $(grep -cE 'release create 260999' gh.log)"
) || fail "persistent create failure must still fail loudly"
# A 500 can also arrive after the release was actually created: the retry must
# notice it exists instead of re-POSTing and failing on "already exists".
(
	cd "$t5" || exit 1
	: > "$t5/gh.log"
	: > "$t5/fail-count"
	rm -f "$t5/landed"
	export PATH="$t5/bin:$PATH" GH_LOG="$t5/gh.log" GH_FAIL_COUNT="$t5/fail-count"
	export GH_LANDED="$t5/landed" GH_LAND_ON=1 GH_FAIL_TIMES=9
	export GH_TOKEN=fake GITHUB_REPOSITORY=nullcpy/rvb
	export RELEASE_TAG=260999 RELEASE_TITLE="Build No. 260999"
	export UPLOAD_FILES="./build/*"
	bash "$ROOT/.github/scripts/build_upload_release.sh" > "$t5/out3" 2>&1 \
		|| fail "a 500 after the release landed must not fail the step: $(cat "$t5/out3")"
	[ "$(grep -cE 'release create 260999' gh.log)" = 1 ] \
		|| fail "must not re-POST a release that already exists, got $(grep -cE 'release create 260999' gh.log)"
	have "$t5/out3" 'reported an error but the release now exists'
) || fail "a 500 after creation must be recognised as success"
echo "PASS: build_upload_release retries release creation"

# ---------------------------------------------------------------------------
# (f) generate_release_notes.py — every patch source of a multi-source app
# ---------------------------------------------------------------------------
# build.json's `patches_source` holds only the FIRST source of a `patches-source`
# list, so a mixed-source app (YouTube built from morphe-patches + a second
# bundle) used to be headed by the first source alone and the rest vanished from
# the release note and the build-log table. Every source must be named in the
# heading, with the app listed once.
t6=$(mktemp -d)
trap 'rm -rf "$t" "$t2" "$t3" "$t4" "$t5" "$t6"' EXIT
mkdir -p "$t6/build"
cat > "$t6/build.json" <<'JSON'
{
  "youtube": {
    "name": "youtube-morphe",
    "display_name": "YouTube",
    "version": "20.14.43",
    "patches_source": "MorpheApp/morphe-patches",
    "patches": "MorpheApp/patches-2.8.0.mpp southstar21dev/patches-1.9.1.mpp",
    "changelog": "https://github.com/MorpheApp/morphe-patches/releases/tag/v2.8.0 https://github.com/southstar21dev/southstar21-patches/releases/tag/v1.9.1"
  },
  "protonmail": {
    "name": "protonmail-morphe",
    "display_name": "Proton Mail",
    "version": "1.2.3",
    "patches_source": "MorpheApp/morphe-patches",
    "patches": "MorpheApp/patches-2.8.0.mpp",
    "changelog": "https://github.com/MorpheApp/morphe-patches/releases/tag/v2.8.0"
  },
  "nourl": {
    "name": "nourl-morphe",
    "display_name": "NoUrl App",
    "version": "3.1.0",
    "patches_source": "MorpheApp/morphe-patches",
    "patches": "MorpheApp/patches-2.8.0.mpp someone/patches-3.1.0.mpp",
    "changelog": "https://github.com/MorpheApp/morphe-patches/releases/tag/v2.8.0"
  }
}
JSON
: > "$t6/build/youtube-morphe-v20.14.43-all.apk"
: > "$t6/build/protonmail-morphe-v1.2.3-arm64-v8a.apk"
: > "$t6/build/nourl-morphe-v3.1.0-arm64-v8a.apk"
(
	cd "$t6" || exit 1
	export NEXT_VER_CODE=260999 GITHUB_REPOSITORY=nullcpy/rvb GITHUB_SERVER_URL=https://github.com
	export RELEASE_NOTES_DISCORD_LINK="https://discord.gg/x" RELEASE_NOTES_WEBSITE_LINK="https://nullcpy.github.io"
	unset RELEASE_NOTES_DONATE_LINK
	python3 "$ROOT/.github/scripts/generate_release_notes.py" >/dev/null

	have build.md '### 🧩 MorpheApp/morphe-patches ([v2.8.0](https://github.com/MorpheApp/morphe-patches/releases/tag/v2.8.0)), southstar21dev/southstar21-patches ([v1.9.1](https://github.com/southstar21dev/southstar21-patches/releases/tag/v1.9.1))'
	[ "$(grep -cF '* **YouTube**' build.md)" = 1 ] || fail "mixed-source app must be listed once, not per source"
	# A source with no changelog URL still gets named (its ref carries the bundle
	# and the tag is read from the filename) instead of disappearing.
	have build.md '### 🧩 MorpheApp/morphe-patches ([v2.8.0](https://github.com/MorpheApp/morphe-patches/releases/tag/v2.8.0)), someone (v3.1.0)'
	# Negative control: an app built from one source stays under its own heading —
	# it must not be merged into the mixed group above.
	grep -qxF '### 🧩 MorpheApp/morphe-patches ([v2.8.0](https://github.com/MorpheApp/morphe-patches/releases/tag/v2.8.0))' build.md \
		|| fail "single-source group lost its own heading"
	# Negative control: the single-source fixture keeps exactly one heading, naming
	# that source alone (no comma-joined siblings appear out of nowhere).
	have "$t/build.md" '### 🧩 MorpheApp/morphe-patches ([v1.2.3](https://github.com/MorpheApp/morphe-patches/releases/tag/v1.2.3))'
	[ "$(grep -c '^### 🧩' "$t/build.md")" = 1 ] || fail "single-source fixture must keep exactly one heading"

	ARCHIVE_REPO=nullcpy/archive python3 "$ROOT/.github/scripts/generate_release_notes.py" >/dev/null
	have build.archive.md '### 🧩 MorpheApp/morphe-patches ([v2.8.0](https://github.com/MorpheApp/morphe-patches/releases/tag/v2.8.0)), southstar21dev/southstar21-patches ([v1.9.1](https://github.com/southstar21dev/southstar21-patches/releases/tag/v1.9.1))'
	# The build-log download table parses the same headings and must keep both
	# apps under the combined heading instead of dropping the group.
	python3 "$ROOT/.github/scripts/build_gh_download_table.py" build.archive.md > table.md
	have table.md '#### 🧩 MorpheApp/morphe-patches ([v2.8.0](https://github.com/MorpheApp/morphe-patches/releases/tag/v2.8.0)), southstar21dev/southstar21-patches ([v1.9.1](https://github.com/southstar21dev/southstar21-patches/releases/tag/v1.9.1))'
	have table.md '| YouTube | `v20.14.43` |'
)
echo "PASS: generate_release_notes multi-source heading"



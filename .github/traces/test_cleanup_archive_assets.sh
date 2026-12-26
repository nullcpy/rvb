#!/usr/bin/env bash
# Regression tests for cleanup-archive-assets.py retention:
#   - a release at or below 800 assets keeps up to 2 versions per app+arch+ext;
#   - above 800 it keeps only the newest version per group;
#   - both architectures of the newest version survive (20.3-arm64 + 20.3-arm),
#     while arches that are legitimately out of sync keep their own newest build;
#   - the count is per release (stable over 800 does not tighten beta);
#   - unmatched assets count toward the threshold but are never deleted.
# A mutated copy with the threshold disabled is the negative control.
set -u
export LC_ALL=C
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
have() { grep -qF -- "$2" "$1" || fail "$1: missing [$2]"; }
deleted_count() {
	if [ -f "$1/deleted" ]; then wc -l < "$1/deleted" | tr -d ' '; else echo 0; fi
}
assert_deleted_is() { # $1 = state dir, $2 = label
	sort "$1/deleted" > "$1/deleted.sorted" 2>/dev/null || : > "$1/deleted.sorted"
	sort "$1/expected-deleted.txt" > "$1/expected.sorted"
	cmp -s "$1/deleted.sorted" "$1/expected.sorted" || {
		echo "expected deletes:"; cat "$1/expected.sorted"
		echo "actual deletes:"; cat "$1/deleted.sorted"
		fail "$2: deleted asset ids differ"
	}
}
run_cleanup() { # $1 state dir, $2 script path
	PATH="$t/bin:$PATH" GH_STUB_STATE="$1" GITHUB_REPOSITORY=nullcpy/rvb \
		python3 "$2" > "$1/out.log" 2>&1 || { cat "$1/out.log"; fail "cleanup script failed for $1"; }
}

mkdir -p "$t/bin"
cat > "$t/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -u
state=${GH_STUB_STATE:?}
printf '%s\n' "$*" >> "$state/calls"
endpoint=""
for arg in "$@"; do
	case "$arg" in
	repos/*) endpoint=$arg ;;
	esac
done
[ -n "$endpoint" ] || exit 1
case "$endpoint" in
*/releases/tags/*)
	tag=${endpoint##*/}
	cat "$state/release-id-$tag"
	;;
*/releases/assets/*)
	id=${endpoint##*/}
	printf '%s\n' "$id" >> "$state/deleted"
	;;
*/releases/*/assets)
	rest=${endpoint#*/releases/}
	rel=${rest%/assets}
	cat "$state/assets-$rel.json"
	;;
*)
	exit 1
	;;
esac
STUB
chmod +x "$t/bin/gh"
cat > "$t/bin/gh.bat" <<'BAT'
@echo off
bash "%~dp0gh" %*
BAT

python3 - "$t" <<'PY'
import copy, datetime, json, os, shutil, sys

t = sys.argv[1]
clock = [0]

def ts():
    clock[0] += 1
    return (datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)
            + datetime.timedelta(seconds=clock[0])).strftime("%Y-%m-%dT%H:%M:%SZ")

next_id = [100]
def asset(name):
    a = {"id": next_id[0], "name": name, "created_at": ts()}
    next_id[0] += 1
    return a

def pairs(n):
    assets, old, new = [], [], []
    for i in range(n):
        o = asset(f"app{i:03d}-v1.0.0-arm64-v8a.apk")
        nw = asset(f"app{i:03d}-v2.0.0-arm64-v8a.apk")
        assets += [o, nw]
        old.append(o["id"])
        new.append(nw["id"])
    return assets, old, new

def youtube_pair():
    old = [asset("youtube-v20.0.0-arm64-v8a.apk"), asset("youtube-v20.0.0-arm-v7a.apk")]
    new = [asset("youtube-v20.3.0-arm64-v8a.apk"), asset("youtube-v20.3.0-arm-v7a.apk")]
    return old + new, [a["id"] for a in old], [a["id"] for a in new]

def tiktok_mismatch():
    return [
        asset("tiktok-kveld9-v47.7.3-arm-v7a.apk"),
        asset("tiktok-kveld9-v48.3.3-arm64-v8a.apk"),
    ]

def write_ids(path, ids):
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        for i in ids:
            f.write(f"{i}\n")

def write_release(state, tag, rid, assets):
    os.makedirs(state, exist_ok=True)
    with open(os.path.join(state, f"release-id-{tag}"), "w", encoding="utf-8", newline="\n") as f:
        f.write(f"{rid}\n")
    with open(os.path.join(state, f"assets-{rid}.json"), "w", encoding="utf-8", newline="\n") as f:
        json.dump(assets, f)

# A: exactly 800 assets keeps 2 versions per group, no deletes. Beta also has
# two versions per arch group and must stay untouched.
state_a = os.path.join(t, "stateA")
stable_a, _, _ = pairs(400)
beta_a, _, _ = youtube_pair()
write_release(state_a, "stable", 1001, stable_a)
write_release(state_a, "beta", 2001, beta_a)
write_ids(os.path.join(state_a, "expected-deleted.txt"), [])

# B: 801 assets (400 pairs + one unmatched) tightens only stable to keep 1;
# unmatched assets count toward the threshold and are never deleted.
state_b = os.path.join(t, "stateB")
stable_b, old_b, new_b = pairs(400)
mystery = asset("mystery-asset.bin")
stable_b.append(mystery)
beta_b, _, _ = youtube_pair()
write_release(state_b, "stable", 1002, stable_b)
write_release(state_b, "beta", 2002, beta_b)
write_ids(os.path.join(state_b, "expected-deleted.txt"), old_b)

# C: newest version keeps both arches; older version's arms are deleted;
# out-of-sync arch groups keep their own newest build rather than losing an arch.
state_c = os.path.join(t, "stateC")
stable_c, old_c, _ = pairs(398)
yt_assets, yt_old, yt_new = youtube_pair()
tt_assets = tiktok_mismatch()
stable_c += yt_assets + tt_assets
beta_c, _, _ = youtube_pair()
write_release(state_c, "stable", 1003, stable_c)
write_release(state_c, "beta", 2003, beta_c)
write_ids(os.path.join(state_c, "expected-deleted.txt"), old_c + yt_old)

# D: negative control reuses B's fixture; the mutated script threshold is raised.
state_d = os.path.join(t, "stateD")
shutil.copytree(state_b, state_d)
write_ids(os.path.join(state_d, "expected-deleted.txt"), [])

# Names that must never be in a delete log for B/C, written for shell asserts.
write_ids(os.path.join(state_b, "never-deleted.txt"),
          new_b + [mystery["id"]] + [a["id"] for a in beta_b])
write_ids(os.path.join(state_c, "never-deleted.txt"),
          yt_new + [a["id"] for a in tt_assets] + [a["id"] for a in beta_c])
PY

# --- A: boundary at 800 keeps two -----------------------------------------
run_cleanup "$t/stateA" "$ROOT/.github/scripts/cleanup-archive-assets.py"
[ "$(deleted_count "$t/stateA")" = 0 ] || fail "800 assets must not delete anything"
assert_deleted_is "$t/stateA" "800"
have "$t/stateA/out.log" "stable: 800 assets; keeping newest 2 version(s) per group"
have "$t/stateA/out.log" "beta: 4 assets; keeping newest 2 version(s) per group"
echo "PASS: 800 assets keep 2 versions"

# --- B: 801 assets trims with keep-1; unmatched counted, beta untouched ----
run_cleanup "$t/stateB" "$ROOT/.github/scripts/cleanup-archive-assets.py"
[ "$(deleted_count "$t/stateB")" = 400 ] || fail "801 fixture should delete 400 assets, got $(deleted_count "$t/stateB")"
assert_deleted_is "$t/stateB" "801"
while read -r id; do
	grep -Fxq "$id" "$t/stateB/deleted" && fail "kept asset $id was deleted"
done < "$t/stateB/never-deleted.txt"
have "$t/stateB/out.log" "stable: 801 assets; keeping newest 1 version(s) per group"
have "$t/stateB/out.log" "beta: 4 assets; keeping newest 2 version(s) per group"
have "$t/stateB/out.log" "mystery-asset.bin"
have "$t/stateB/out.log" "stable: kept 400, deleted 400/400 excess asset(s)"
echo "PASS: 801 assets keep 1 version per group, per release, unmatched safe"

# --- C: both arches of the kept version stay; out-of-sync arches survive --
run_cleanup "$t/stateC" "$ROOT/.github/scripts/cleanup-archive-assets.py"
[ "$(deleted_count "$t/stateC")" = 400 ] || fail "802 fixture should delete 400 assets, got $(deleted_count "$t/stateC")"
assert_deleted_is "$t/stateC" "802"
while read -r id; do
	grep -Fxq "$id" "$t/stateC/deleted" && fail "kept asset $id was deleted"
done < "$t/stateC/never-deleted.txt"
have "$t/stateC/out.log" "stable: 802 assets; keeping newest 1 version(s) per group"
grep -qF "Deleting: youtube-v20.0.0-arm64-v8a.apk" "$t/stateC/out.log" || fail "youtube 20.0 arm64 not deleted"
grep -qF "Deleting: youtube-v20.0.0-arm-v7a.apk" "$t/stateC/out.log" || fail "youtube 20.0 arm not deleted"
grep -qF "Deleting: youtube-v20.3.0-" "$t/stateC/out.log" && fail "youtube 20.3 wrongly deleted"
grep -qF "Deleting: tiktok-kveld9-" "$t/stateC/out.log" && fail "out-of-sync arch wrongly deleted"
echo "PASS: both arches of newest version kept; out-of-sync arch survives"

# --- D: negative control — disabled threshold keeps two on the 801 fixture --
cp "$ROOT/.github/scripts/cleanup-archive-assets.py" "$t/cleanup-disabled.py"
sed -i 's/^KEEP_ONE_THRESHOLD = 800$/KEEP_ONE_THRESHOLD = 1000/' "$t/cleanup-disabled.py"
grep -qF "KEEP_ONE_THRESHOLD = 1000" "$t/cleanup-disabled.py" || fail "negative-control mutation did not apply"
run_cleanup "$t/stateD" "$t/cleanup-disabled.py"
[ "$(deleted_count "$t/stateD")" = 0 ] || fail "disabled threshold should keep 2 versions on 801 fixture"
assert_deleted_is "$t/stateD" "disabled threshold"
have "$t/stateD/out.log" "stable: 801 assets; keeping newest 2 version(s) per group"
echo "PASS: negative control — threshold mutation restores keep-2"

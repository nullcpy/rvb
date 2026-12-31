#!/usr/bin/env bash
# Functional regression tests for the morphe bundle-passthrough helpers in
# scripts/utils.sh (_bundle_ext_of/_bundle_extract_base/_trim_bundle_for_arch/
# bundle cache probe+touch). The trace goldens don't cover this section.
set -u
RVB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$RVB_ROOT"
# shellcheck disable=SC1091
source scripts/utils.sh >/dev/null 2>&1
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
cd "$t" || exit 1

python3 - <<'PY'
import zipfile
parts=['base.apk','config.arm64_v8a.apk','config.armeabi_v7a.apk',
       'config.x86.apk','config.x86_64.apk','config.hdpi.apk','config.en.apk']
for n in parts:
    with zipfile.ZipFile(n,'w') as z: z.writestr('x','y')
with zipfile.ZipFile('vendor.xapk','w') as z:
    for n in parts: z.write(n,n)
    z.writestr('manifest.json','{}')
PY

fail() { echo "FAIL: $*"; exit 1; }
trim() { _trim_bundle_for_arch vendor.xapk "$1" "$2" || fail "trim rc $2"; unzip -Z1 "$1" | grep -E '\.apk$' | sort | tr '\n' ' '; }

L=$(trim t64.xapk arm64-v8a)
[[ "$L" == "base.apk config.arm64_v8a.apk config.en.apk config.hdpi.apk " ]] || fail "arm64 members: $L"
L=$(trim tar.xapk arm-v7a)
[[ "$L" == "base.apk config.armeabi_v7a.apk config.en.apk config.hdpi.apk " ]] || fail "arm-v7a members: $L"
L=$(trim tx8.xapk x86)
[[ "$L" == "base.apk config.en.apk config.hdpi.apk config.x86.apk " ]] || fail "x86 members: $L"
L=$(trim tx6.xapk x86_64)
[[ "$L" == "base.apk config.en.apk config.hdpi.apk config.x86_64.apk " ]] || fail "x86_64 members: $L"

_bundle_ext_of vendor.xapk >/dev/null || fail "ext detect"
_bundle_extract_base vendor.xapk extracted_base.apk && [ -s extracted_base.apk ] || fail "base extract"
_bundle_ext_of foo.apk >/dev/null 2>&1 && fail "false bundle"

# cache probe prefers the bundle only when _CACHE_BUNDLE_OK
apk_cache_dir="$t/cache"; mkdir -p "$apk_cache_dir"
declare -A args=([version_code]="" [cli_source]="")
cli_jar=""; patches_jar=""; cli_lv_extra=""; pkg_name="com.test"
cp vendor.xapk "$apk_cache_dir/com.test-1.0-all.xapk"
_CACHE_BUNDLE_OK=true
_cache_probe_apk 1.0 all || true
[[ "$_CACHE_CHECK_APK" == *.xapk ]] || fail "probe bundle: [$_CACHE_CHECK_APK]"
_CACHE_BUNDLE_OK=false
_cache_probe_apk 1.0 all || true
[[ -z "$_CACHE_CHECK_APK" ]] || fail "bundle leaked into disabled probe"

# touch refreshes bundle names too
touch -d "2020-01-01" "$apk_cache_dir/com.test-1.0-all.xapk"
_cache_touch_apks 1.0 all
[[ $(find "$apk_cache_dir/com.test-1.0-all.xapk" -newermt "2021-01-01") ]] || fail "touch bundle"

# --- arch-honesty predicate + learned download-link index (docs/decisions/0007) ---
python3 - <<'PY'
import zipfile
with zipfile.ZipFile('arm64only.xapk','w') as z:
    z.writestr('base.apk','x'); z.writestr('config.arm64_v8a.apk','y'); z.writestr('config.hdpi.apk','z')
with zipfile.ZipFile('noarch.apk','w') as z:
    z.writestr('AndroidManifest.xml','x')
PY

# _artifact_abis reads config splits (a bundle has no top-level lib/ entry).
_artifact_abis vendor.xapk | grep -qxF arm64-v8a || fail "vendor.xapk should read arm64-v8a"
_abis_satisfies "arm64-v8a arm-v7a" arm-v7a || fail "abis_satisfies: list contains arch"
_abis_satisfies "arm64-v8a" arm-v7a && fail "abis_satisfies: other single ABI must NOT satisfy"
_abis_satisfies "" arm-v7a || fail "abis_satisfies: empty ABIs satisfy any arch (arch-agnostic)"
_abis_satisfies "arm64-v8a" all || fail "abis_satisfies: catch-all arch satisfied by anything"

_artifact_satisfies_arch arm64only.xapk arm64-v8a || fail "arm64 artifact satisfies arm64"
_artifact_satisfies_arch arm64only.xapk arm-v7a && fail "arm64-only must NOT satisfy arm-v7a (this is the mislabel)"
_artifact_satisfies_arch vendor.xapk arm-v7a || fail "universal must keep the 32-bit build"
_artifact_satisfies_arch noarch.apk arm-v7a || fail "arch-agnostic apk satisfies any arch"

# --- a bundle whose native code sits in base.apk instead of a config.<abi> split ---
# Microsoft Office ships exactly this shape: the container lists base.apk plus language
# and density splits and names no ABI anywhere. Reading only the container called such a
# file arch-agnostic, so an arm64-only bundle was cached as <pkg>-…-all.apkm — the one
# key every architecture is allowed to adopt, which is how a Word build came to be
# labelled by an arch its bytes do not carry.
export TEMP_DIR="$t"
python3 - <<'PY'
import io, zipfile

def inner(paths):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w') as z:
        z.writestr('AndroidManifest.xml', 'M')
        for p in paths:
            z.writestr(p, 'x')
    return buf.getvalue()

with zipfile.ZipFile('baseonly.apkm', 'w', zipfile.ZIP_STORED) as z:
    z.writestr('base.apk', inner(['lib/arm64-v8a/libso.so']))
    z.writestr('split_config.en.apk', inner(['res/a.xml']))
    z.writestr('split_config.xxhdpi.apk', inner(['res/b.xml']))
with zipfile.ZipFile('basenoarch.apkm', 'w', zipfile.ZIP_STORED) as z:
    z.writestr('base.apk', inner(['resources.arsc']))
    z.writestr('split_config.en.apk', inner(['res/a.xml']))
PY

# The bug, pinned: the container alone names no ABI, which is exactly the empty read
# that used to be reported as "arch-agnostic" and cached under the shared key.
[ -z "$(_abis_of_listing baseonly.apkm)" ] \
	|| fail "expected a container with no ABI split to read empty (that was the bug)"
[ "$(_artifact_abis baseonly.apkm | tr '\n' ' ')" = "arm64-v8a " ] \
	|| fail "base-only bundle must read its ABI out of base.apk"
check_is_universal baseonly.apkm && fail "an arm64-only bundle is not universal"
[[ "$(_cache_arch_key baseonly.apkm arm64-v8a)" == "arm64-v8a" ]] || fail "key from base.apk (asked arm64)"
# The requested arch must not drag the key along with it.
[[ "$(_cache_arch_key baseonly.apkm arm-v7a)" == "arm64-v8a" ]] || fail "key must follow the bytes, not the ask"
_artifact_satisfies_arch baseonly.apkm arm-v7a \
	&& fail "an arm64-only base bundle must not satisfy an arm-v7a build"

# Negative control: a bundle with no ABI content in the container OR in base.apk is
# genuinely arch-agnostic and keeps the shared key — the fallback must not turn every
# empty read into a guess.
[[ "$(_cache_arch_key basenoarch.apkm arm-v7a)" == "all" ]] || fail "no-ABI-anywhere bundle should stay all"
# Negative control: an unreadable file fails, it is never evidence of "no ABI".
printf 'not a zip at all\n' > junk.apkm

# Build-label adoption (_adopt_artifact_arch): a catch-all request accepts whatever
# single ABI the store served, so the BUILD must take the arch its bytes prove — the
# output name, --striplibs keep-list and catalog metadata all follow arch_f, and
# leaving the request in place built AtvTools 1.3.2's arm-v7a fetch as "-all"
# (run 52691384634). Universal bytes keep the requested label (they carry every
# ABI); unreadable keeps the request (it can only ever be served to itself).
_artifact_abis junk.apkm && fail "a corrupt bundle must fail, not read as arch-agnostic"
[ -z "$(find "$t" -maxdepth 1 -name 'artifact_abis_*' 2> /dev/null)" ] \
	|| fail "the base.apk probe left a temp file behind"

[[ "$(_adopt_artifact_arch arm64only.xapk all)" == "arm64-v8a" ]] || fail "adopt: catch-all request takes the artifact's single ABI"
[[ "$(_adopt_artifact_arch arm64only.xapk auto)" == "arm64-v8a" ]] || fail "adopt: auto request takes the artifact's single ABI"
[[ "$(_adopt_artifact_arch vendor.xapk all)" == "all" ]] || fail "adopt: universal bytes keep the catch-all label"
[[ "$(_adopt_artifact_arch noarch.apk all)" == "all" ]] || fail "adopt: arch-agnostic bytes keep the catch-all label"
# A concrete request is never relabelled: its download gate already rejects a wrong
# ABI, and adoption firing here would mint an artifact nobody asked for — e.g. an
# "-arm" module id over an "-arm64-v8a" label, from a mislabeled cache entry that the
# cache-hit path (which runs no arch gate) handed over.
[[ "$(_adopt_artifact_arch arm64only.xapk arm-v7a)" == "arm-v7a" ]] || fail "adopt: concrete request must NOT be relabelled by a different ABI"
[[ "$(_adopt_artifact_arch arm64only.xapk arm64-v8a)" == "arm64-v8a" ]] || fail "adopt: matching concrete request unchanged"
[[ "$(_adopt_artifact_arch baseonly.apkm arm-v7a)" == "arm-v7a" ]] || fail "adopt: concrete request unchanged for a base.apk-only mis-serve"
[[ "$(_adopt_artifact_arch vendor.xapk arm64-v8a)" == "arm64-v8a" ]] || fail "adopt: universal bytes keep a concrete label"
[[ "$(_adopt_artifact_arch junk.apkm arm-v7a)" == "arm-v7a" ]] || fail "adopt: unreadable keeps the request (never a guess)"

# Wiring: the decision is only worth anything if build_rv takes it and the module branch
# reads it. A helper nothing calls is the partial fix this section exists to prevent -
# run 52691384634 had the right arch in the cache name and the wrong one on the artifact.
W_BRV=$(sed -n '/^build_rv() {/,/^}/p' "$RVB_ROOT/scripts/utils.sh")
[ -n "$W_BRV" ] || fail "could not read build_rv out of scripts/utils.sh"
grep -q '_adopt_artifact_arch "\$stock_apk" "\$arch_f"' <<<"$W_BRV" \
	|| fail "build_rv no longer adopts the stock artifact's arch"
grep -q 'arch_f="\$_adopted_arch"' <<<"$W_BRV" \
	|| fail "build_rv computes the adopted arch but never assigns it to arch_f"
grep -q 'module_config "\$base_template" "\$final_pkg_name" "\$version_f" "\$arch_f"' <<<"$W_BRV" \
	|| fail "module_config no longer follows the adopted arch_f"
# Negative control: those three patterns must not be matching something else in the body.
grep -q '_adopt_artifact_arch "\$stock_apk" "\$arch"' <<<"$W_BRV" \
	&& fail "the adoption call dropped arch_f (it would adopt the request against itself)"
grep -q 'module_config "\$base_template" "\$final_pkg_name" "\$version_f" "\$arch"' <<<"$W_BRV" \
	&& fail "module_config still reads the raw requested arch"

# Learned link index: fetch-once-then-adopt, refuse-without-refetch only on evidence.
export TEMP_DIR="$t/tmpidx"
_dlurl_index_record "https://store/x?vc=20" arm64only.xapk
[[ "$(_dlurl_index_lookup "https://store/x?vc=20" arm64-v8a)" == *.xapk ]] || fail "index adopts the right arch (no refetch)"
[[ "$(_dlurl_index_lookup "https://store/x?vc=20" arm-v7a)" == "REJECT" ]] || fail "index rejects a wrong single ABI"
# Negative control: an unknown link is fetched, never refused without evidence.
[[ -z "$(_dlurl_index_lookup "https://store/never-fetched" arm-v7a)" ]] || fail "unknown link must NOT be refused"
# A key whose blob vanished reads as unknown, not as a stale hit.
_b=$(cut -f2 "${TEMP_DIR}/urlindex/keys/$(_dlurl_sha "https://store/x?vc=20")")
rm -f "$_b"
[[ -z "$(_dlurl_index_lookup "https://store/x?vc=20" arm64-v8a)" ]] || fail "stale blob must read as unknown"
# A universal blob is adopted for either arch.
_dlurl_index_record "https://store/uni?vc=20" vendor.xapk
[[ "$(_dlurl_index_lookup "https://store/uni?vc=20" arm-v7a)" == *.xapk ]] || fail "universal adopt for arm-v7a"
[[ "$(_dlurl_index_lookup "https://store/uni?vc=20" arm64-v8a)" == *.xapk ]] || fail "universal adopt for arm64"

echo "BUNDLE HELPER TESTS: PASS"

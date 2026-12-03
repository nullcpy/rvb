#!/usr/bin/env bash
# Regression checks for the Reseam signing identity split (decisions/0020).
#
# Reseam signs only with an ECDSA P-256 key, so the `reseam-cli` flow must use
# RVB_KEYSTORE_RESEAM_P12 and never fall back to the RSA identity in
# RVB_KEYSTORE_P12. A stubbed native CLI records the argv it was handed, and a
# stubbed java records the apksigner store used by merge_splits. No network.
#
#   bash .github/traces/test_reseam_signing.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rvb-reseam-sign.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/temp" "$WORK/run"

BKS="$WORK/ks.keystore"
RSA="$WORK/ks-p12.keystore"
EC="$WORK/reseam-p12.keystore"
printf 'FAKE-BKS\n' >"$BKS"
printf 'FAKE-RSA-PKCS12\n' >"$RSA"
printf 'FAKE-EC-P256-PKCS12\n' >"$EC"
# get_apkeditor() only checks the cache file exists; the java stub fakes it.
printf 'FAKE-APKEDITOR\n' >"$WORK/temp/apkeditor.jar"
printf 'FAKE-STOCK\n' >"$WORK/run/stock.apk"

# One bundle whose listing answers every question patch_apk asks.
cat >"$WORK/run/bundle.json" <<'JSON'
{
  "apk": null,
  "bundles": [{"public_key": "ab12cd34", "version": "1.0", "trusted": false, "name": "mini", "author": "t", "description": "", "license": "", "files": [], "engine": "", "problem": null}],
  "patches": [
    {"name": "Hide ads", "hidden": false, "compatibility": {"kind": "packages", "packages": [{"package": "com.example.app", "versions": ["1.0"], "version_codes": []}]}, "enabled_by_default": true}
  ]
}
JSON

cat >"$WORK/bin/reseam" <<'STUB'
#!/usr/bin/env bash
set -u
{ printf 'RESEAM'; printf ' [%s]' "$@"; printf '\n'; } >>"${RESEAM_STUB_LOG:?}"
if [ "$1" = bundle ] && [ "$2" = list ]; then cat "${RESEAM_STUB_JSON:?}"; exit 0; fi
if [ "$1" = patch ]; then
	out=""
	prev=""
	for a in "$@"; do [ "$prev" = "--output" ] && out=$a; prev=$a; done
	echo "INFO patch{patch=mini/hideAds}: patch applied patch=mini/hideAds" >&2
	printf 'PATCHED\n' >"$out"
	exit 0
fi
echo "stub: unexpected args: $*" >&2
exit 22
STUB

cat >"$WORK/bin/java" <<'STUB'
#!/usr/bin/env bash
set -u
log_file="${SIGN_LOG:-/dev/null}"
{ printf 'JAVA'; printf ' [%s]' "$@"; printf '\n'; } >>"$log_file"
out=""
prev=""
for a in "$@"; do
	case "$prev" in
	-o | --out) out=$a ;;
	esac
	prev=$a
done
[ -n "$out" ] && printf 'FAKE-SIGNED\n' >"$out"
exit 0
STUB
chmod +x "$WORK/bin/reseam" "$WORK/bin/java"

export PATH="$WORK/bin:$PATH"
export RVB_PATCHERS_SH="$ROOT/.github/scripts/patchers.sh"
export RVB_PATCH_SOURCES_JSON="$WORK/run/no-state.json"
export RVB_KEYSTORE="$BKS" RVB_KEYSTORE_P12="$RSA" RVB_KEYSTORE_RESEAM_P12="$EC"
export RVB_KEYSTORE_PASS=tracepass RVB_KEY_ALIAS=tracealias
export RESEAM_STUB_JSON="$WORK/run/bundle.json"
export RESEAM_STUB_LOG="$WORK/run/reseam.log"
export SIGN_LOG="$WORK/run/sign.log"
: >"$RESEAM_STUB_LOG"
: >"$SIGN_LOG"

# shellcheck disable=SC1091
source <(tr -d '\r' <"$ROOT/scripts/utils.sh") || { echo "FATAL: source utils.sh"; exit 1; }
TEMP_DIR="$WORK/temp"
APKSIGNER="$WORK/bin/apksigner.jar"

declare -A args=()
args[included_patches]="'Hide ads'"
args[excluded_patches]=""
args[exclusive_patches]=false
args[inclusive_patches]=false
overall=0
check() { # $1=label $2=rc
	if [ "$2" -eq 0 ]; then echo "OK: $1"; else echo "FAIL: $1"; overall=1; fi
}

echo "=== Reseam patch invocation uses the EC store ==="
cd "$WORK/run" || exit 1
out=$(patch_apk "$WORK/run/stock.apk" "$WORK/run/out.apk" "" reseam "$WORK/run/p.reseam" Reseam/reseam "" "arm64-v8a" 2>&1)
rc=$?
[ "$rc" -eq 0 ] && [ -f "$WORK/run/out.apk" ]; check "patch produced output (rc=$rc)" $?
grep -Fq -- "[$EC]" "$RESEAM_STUB_LOG"; check "CLI was handed RVB_KEYSTORE_RESEAM_P12" $?
! grep -Fq -- "[$RSA]" "$RESEAM_STUB_LOG"; check "CLI was not handed the RSA store" $?
case "$out" in *tracepass*) false ;; *) true ;; esac; check "password never printed" $?

echo "=== negative control: unset EC store is refused before the CLI patch runs ==="
: >"$RESEAM_STUB_LOG"
rm -f "$WORK/run/out2.apk"
out2=$(RVB_KEYSTORE_RESEAM_P12= patch_apk "$WORK/run/stock.apk" "$WORK/run/out2.apk" "" reseam "$WORK/run/p.reseam" Reseam/reseam "" "arm64-v8a" 2>&1)
rc=$?
[ "$rc" -ne 0 ]; check "unset store fails (rc=$rc)" $?
[ ! -f "$WORK/run/out2.apk" ]; check "no artifact left behind" $?
if grep -Fq "patch " "$RESEAM_STUB_LOG"; then false; else true; fi; check "stub CLI patch was never invoked" $?
case "$out2" in *RVB_KEYSTORE_RESEAM_P12*) true ;; *) false ;; esac; check "message names the variable" $?

echo "=== negative control: set but missing EC store fails ==="
out3=$(RVB_KEYSTORE_RESEAM_P12="$WORK/run/missing.p12" patch_apk "$WORK/run/stock.apk" "$WORK/run/out2.apk" "" reseam "$WORK/run/p.reseam" Reseam/reseam "" "arm64-v8a" 2>&1)
rc=$?
[ "$rc" -ne 0 ]; check "missing file fails (rc=$rc)" $?
case "$out3" in *"not found"*) true ;; *) false ;; esac; check "message names the missing path" $?

echo "=== merge_splits signs with the store it is given ==="
stage="$WORK/run/stage"; mkdir -p "$stage"
printf 'BASE\n' >"$stage/base.apk"
printf 'CONFIG\n' >"$stage/config.arm64_v8a.apk"
(cd "$stage" && zip -q "$WORK/run/splits.apks" base.apk config.arm64_v8a.apk)
merge_out="$WORK/run/merged.apk"
: >"$SIGN_LOG"
op=$(_merge_splits_locked "$WORK/run/splits.apks" "$merge_out" "$EC" 2>&1)
rc=$?
[ "$rc" -eq 0 ] && [ -f "$merge_out" ]; check "merge with explicit store succeeded (rc=$rc)" $?
printf '%s\n' "$op" | sed 's/^/    /'
grep -Fq -- "[$EC]" "$SIGN_LOG"; check "apksigner used the EC store" $?
! grep -Fq -- "[$RSA]" "$SIGN_LOG"; check "apksigner did not use the RSA store" $?

: >"$SIGN_LOG"
rm -f "$merge_out"
op2=$(_merge_splits_locked "$WORK/run/splits.apks" "$merge_out" 2>&1)
rc=$?
[ "$rc" -eq 0 ] && [ -f "$merge_out" ]; check "merge without the argument still succeeded (rc=$rc)" $?
grep -Fq -- "[$RSA]" "$SIGN_LOG"; check "default merge keeps the RSA store" $?
! grep -Fq -- "[$EC]" "$SIGN_LOG"; check "default merge does not use the EC store" $?

exit "$overall"
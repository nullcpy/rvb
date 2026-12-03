#!/usr/bin/env bash
set -euo pipefail

# Materialize the maintainer signing identity for this build from CI secrets.
#
# There is deliberately no fallback. This repo used to carry ks.keystore /
# ks-p12.keystore inherited from the template it was forked from and silently use
# them when the secrets were absent - which means a missing secret signed the run
# with a key whose private half is public, and anyone holding the same template
# could then publish signature-compatible "updates" over these builds. A default
# that asserts an identity is exactly what docs/decisions/0001 says not to guess.
#
# KEYSTORE_B64        base64 of the BKS keystore handed to the patch CLIs and NPatch
# KEYSTORE_P12_B64    base64 of the PKCS12 keystore used by apksigner and LSPatch
# KEYSTORE_PASSWORD   password of every store; the engine has one password var and
#                     passes it as both store and key password, so they must match
# KEY_ALIAS           alias present in both RSA stores, both holding the
#                     SAME key pair
# KEYSTORE_RESEAM_P12_B64  base64 of the PKCS12 store the Reseam CLI signs with.
#                     Reseam accepts only an ECDSA P-256 key, so this is a
#                     separate key pair and therefore its own identity. Set
# KEYSTORE_RESEAM_PASSWORD  the Reseam store's password
# KEYSTORE_RESEAM_ALIAS     alias inside the Reseam store
#                     alongside it: they are the same password/alias only if
#                     you deliberately made the store that way.
#                     All three are optional for configs that use no Reseam;
#                     together they are required once a Reseam app is built, and
#                     patch_apk names whichever one is missing.
#
# The files are written to the repo root and the RVB_* vars are exported, so the
# engine never has to guess where the identity came from.

missing=
for v in KEYSTORE_B64 KEYSTORE_P12_B64 KEYSTORE_PASSWORD KEY_ALIAS; do
	[ -n "${!v:-}" ] || missing="$missing $v"
done
if [ -n "$missing" ]; then
	echo "::error::missing Actions secret(s):$missing - refusing to sign with the template keystore." >&2
	exit 1
fi

umask 077
printf '%s' "$KEYSTORE_B64" | base64 -d > ks.keystore
printf '%s' "$KEYSTORE_P12_B64" | base64 -d > ks-p12.keystore

# Catch a wrong secret here rather than at the first patch of every app.
# The BKS store is checked by its format magic, not through JCA: the BouncyCastle
# provider is only installed on runs that actually use NPatch, so keytool could
# not read BKS on an LSPatch-only config. BKS v2 starts with a 0x00000002 version
# int, BKS v1 with the literal "BKS-".
bks_magic=$(od -An -tx1 -N4 ks.keystore | tr -d ' \n')
case "$bks_magic" in
	00000002 | 424b532d) echo "[+] ks.keystore is a BouncyCastle keystore (magic $bks_magic)." ;;
	*)
		echo "::error::ks.keystore is not a BKS keystore (magic $bks_magic) - the patch CLIs and NPatch ask JCA for type BKS." >&2
		exit 1
	;;
esac

if command -v keytool >/dev/null 2>&1; then
	if keytool -list -keystore ks-p12.keystore -storetype PKCS12 \
		-storepass "$KEYSTORE_PASSWORD" -alias "$KEY_ALIAS" >/dev/null 2>&1; then
		echo "[+] ks-p12.keystore is PKCS12 and holds alias '$KEY_ALIAS'."
	else
		echo "::error::alias '$KEY_ALIAS' is not readable in ks-p12.keystore - KEYSTORE_PASSWORD or KEY_ALIAS does not match this keystore." >&2
		exit 1
	fi
else
	echo "[!] no keytool on PATH - skipped the PKCS12 alias check."
fi

# The Reseam CLI decodes the PKCS#8 key of the store it is given and refuses any
# algorithm but ECDSA P-256, so the RSA identity above cannot sign its output.
# Checked here rather than at the first patch: otherwise a wrong secret surfaces
# as Reseam's "the signing key is not an ECDSA P-256 key" once per app per arch,
# after the patch work, and reads like a patcher bug.
if [ -n "${KEYSTORE_RESEAM_P12_B64:-}" ]; then
	# The Reseam store is its own identity, so it carries its own password and
	# alias. Refuse a half-set triple instead of assuming the RSA pair's
	# password: that guess fails later with Reseam's "not an ECDSA P-256 key".
	reseam_missing=
	for v in KEYSTORE_RESEAM_PASSWORD KEYSTORE_RESEAM_ALIAS; do
		[ -n "${!v:-}" ] || reseam_missing="$reseam_missing $v"
	done
	if [ -n "$reseam_missing" ]; then
		echo "::error::KEYSTORE_RESEAM_P12_B64 is set but$reseam_missing is missing - the Reseam store needs its own password and alias." >&2
		exit 1
	fi
	printf '%s' "$KEYSTORE_RESEAM_P12_B64" | base64 -d > reseam-p12.keystore
	if command -v keytool >/dev/null 2>&1; then
		if ! reseam_info=$(keytool -list -v -keystore reseam-p12.keystore -storetype PKCS12 \
			-storepass "$KEYSTORE_RESEAM_PASSWORD" -alias "$KEYSTORE_RESEAM_ALIAS" 2>&1); then
			echo "::error::alias '$KEYSTORE_RESEAM_ALIAS' is not readable in the Reseam store - KEYSTORE_RESEAM_PASSWORD, KEYSTORE_RESEAM_ALIAS or KEYSTORE_RESEAM_P12_B64 does not match." >&2
			printf '%s\n' "$reseam_info" | sed 's/^/  /' >&2
			exit 1
		fi
		# JDK 21 prints "Subject Public Key Algorithm: 256-bit EC (secp256r1) key".
		# Require both the curve family and the size so an EC P-384/P-521 key,
		# which Reseam also rejects, cannot pass.
		case "$(printf '%s\n' "$reseam_info" | grep 'Subject Public Key Algorithm')" in
		*EC*256*)
			echo "[+] reseam-p12.keystore holds an EC P-256 key under alias '$KEYSTORE_RESEAM_ALIAS'."
			;;
		*)
			echo "::error::the Reseam store must hold an ECDSA P-256 key, not this certificate - see the keytool command in docs/contributing.md." >&2
			exit 1
			;;
		esac
	else
		echo "[!] no keytool on PATH - skipped the Reseam key-algorithm check."
	fi
	echo "[+] installed ks.keystore ($(stat -c%s ks.keystore) bytes), ks-p12.keystore ($(stat -c%s ks-p12.keystore) bytes) and reseam-p12.keystore ($(stat -c%s reseam-p12.keystore) bytes)"
else
	reseam_installed=false
	echo "[!] KEYSTORE_RESEAM_P12_B64 is not set - builds whose cli-source is Reseam will refuse to sign."
	echo "[+] installed ks.keystore ($(stat -c%s ks.keystore) bytes) and ks-p12.keystore ($(stat -c%s ks-p12.keystore) bytes)"
fi

{
	echo "RVB_KEYSTORE=ks.keystore"
	echo "RVB_KEYSTORE_P12=ks-p12.keystore"
	echo "RVB_KEYSTORE_PASS=$KEYSTORE_PASSWORD"
	echo "RVB_KEY_ALIAS=$KEY_ALIAS"
	[ "${reseam_installed:-true}" = false ] || {
		echo "RVB_KEYSTORE_RESEAM_P12=reseam-p12.keystore"
		echo "RVB_KEYSTORE_RESEAM_PASS=$KEYSTORE_RESEAM_PASSWORD"
		echo "RVB_KEYSTORE_RESEAM_ALIAS=$KEYSTORE_RESEAM_ALIAS"
	}
} >>"$GITHUB_ENV"
echo "[+] signing identity exported (alias: $KEY_ALIAS)."

# 0020 — Reseam signs with its own EC key, not the shared RSA identity

**Status:** accepted (2026-12-04)
**Affects:** `scripts/utils.sh` (`require_signing_identity`, `patch_apk`,
`merge_splits`), `.github/scripts/install_keystore.sh`,
`.github/workflows/build.yml`, Actions secrets `KEYSTORE_RESEAM_P12_B64`,
`reseam-p12.keystore`, `RVB_KEYSTORE_RESEAM_P12`, every artifact whose
`cli-source` is Reseam (today the `-anddea` `YouTube` / `YouTube Music` tables)

## Context

The identity every tool shares is an RSA-2048 key pair held as BKS + PKCS12
([decisions/0008](0008-signing-identity-is-secret-only.md)). ReVanced CLI, Morphe
and apksigner all accept it. Reseam does not: `reseam patch --keystore` decodes
the PKCS#8 private key with a hand-written P-256 parser (`crates/sign/src/pkcs8.rs`
in upstream) that returns `UnsupportedKey` for any algorithm other than
`id-ecPublicKey` + `prime256v1`, and both the `--keystore` and `--key/--cert`
paths go through it. CI run 47183430791 showed the exact failure: the patch work
succeeded, then `load_signing_key` printed `the signing key is not an ECDSA P-256
key` for every app × arch of the `-anddea` tables and the build aborted with
`All builds failed`. Nothing in `install_keystore.sh` looked at the key
algorithm, so it survived setup and surfaced late, once per build unit.

## Decision

Reseam gets a second identity, created once and stored in one new secret:

- `KEYSTORE_RESEAM_P12_B64` is a PKCS12 store holding an **ECDSA P-256** key pair
  under the same `KEY_ALIAS` and `KEYSTORE_PASSWORD` as the RSA identity. One
  alias and one password keeps every other variable, rule and `join_args` path
  unchanged; only the key differs.
- `install_keystore.sh` materialises it as `reseam-p12.keystore`, checks the alias
  is readable and that the certificate's public-key algorithm is EC 256 (a
  P-384/P-521 key is refused just as Reseam would refuse it), and exports
  `RVB_KEYSTORE_RESEAM_P12`.
- `patch_apk`'s `reseam-cli` branch passes that store, and the `merge_splits` call
  inside it re-signs with the same store, so multi-split output keeps the signer
  Reseam used. `merge_splits`'s third argument defaults to `RVB_KEYSTORE_P12`, so
  every other caller keeps the RSA identity.
- The secret is **optional at run level**: a config naming no Reseam app never
  opens it. `require_signing_identity` only refuses a *set* path that is missing,
  and the Reseam branch fails with an explicit message naming
  `RVB_KEYSTORE_RESEAM_P12` / `KEYSTORE_RESEAM_P12_B64` when it is unset.

## Rejected alternatives

- **A separate keystore *file* only, derived from the existing RSA key.** No
  conversion changes an RSA key into an EC key; the algorithm is the problem.
- **Switch the whole identity to EC P-256.** A single key everywhere is simpler,
  but it re-signs every app from every toolchain: all installed builds, across all
  brands, need a one-time uninstall. Scoping the EC key to Reseam confines that
  break to the apps actually built by Reseam.
- **Let Reseam generate its own key per build** (omit `--keystore`). The signer
  would then be a per-run `reseam.pk8` next to the output, not a stable identity:
  every build would be signed differently and nothing would update in place.
- **Convert the APK signature to RSA after Reseam signs.** Re-signing invalidates
  Reseam's signature with a second certificate; `apksigner` cannot replace the
  signer of an already signed APK, and the change would need a patch of the
  merged output's META-INF anyway — machinery on the signing path, for a
  toolchain that explicitly refuses RSA.
- **Move the Reseam store into `configs/**`.** Public branch, and it is a private
  key (same rule as 0008).

## Consequences

- A Reseam build installs over another Reseam build, but **not** over the
  RSA-signed build of the same app produced by Morphe/ReVanced. The `-anddea`
  entries change signer the first time they publish through Reseam; that is one
  user-visible reinstall for those apps. Switching a brand's `cli-source` between
  Reseam and anything else changes its signer in either direction.
- Two identities now exist. Rotating the RSA one still follows 0008; the Reseam
  one is rotated by replacing `KEYSTORE_RESEAM_P12_B64`, and must keep the alias
  and password, and the `install_keystore.sh` algorithm check keeps a wrong file
  from reaching the build.
- Like 0008, nothing verifies that the secret's key is stable across rotations
  beyond the setup check; `apksigner verify --print-certs` on a published Reseam
  APK is the ground truth.

## Verification

- `bash .github/traces/trace_runner.sh verify`: the `anddea.toml` fixtures show
  `--keystore 'trace-ks-reseam-p12.keystore'` on the `reseam patch` command and
  `trace-ks-p12.keystore` on the other CLI patchers; `trace-ks-reseam-p12.keystore`
  is exported by the harness beside the other fake stores.
- `temp/_install_keystore_check.sh` (stubbed `keytool` + `base64`): RSA secret
  alone leaves the Reseam branch refusing; a P-256 secret passes and exports the
  third store; an RSA store under the Reseam secret, a P-384 store, a wrong alias
  and a wrong password all fail the run with the intended message; absence of the
  Reseam secret passes setup with a warning.
- In CI, `install_keystore.sh` prints the Reseam key-algorithm line before any
  download; a Reseam build's `apksigner verify --print-certs` must show the EC
  certificate, and the RSA-built apps must keep the existing certificate.
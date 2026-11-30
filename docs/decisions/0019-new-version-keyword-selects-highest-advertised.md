# 0019 — `new` selects the highest advertised version

**Status:** accepted (2026-12-01)
**Affects:** the `version` config keyword, `scripts/utils.sh` version resolution,
`CONFIG.md`, `docs/build-engine.md`

## Context

`auto` asks Morphe's `list-versions` and picks the version with the highest
*patch count* — the first line of "Most common compatible versions". That is a
tested compatibility guarantee for a bundle with one build per app, but a bundle
can hold two builds of the same package. Piko 3.12.0-dev.7 advertises
`12.19.1-release.0` with 74 legacy patches and `12.45.1`/`12.46.1-prod.01` with
47 NewX patches each, so `auto` chose the old build and every NewX patch was
skipped as incompatible in CI job 141264793330. Pinning an explicit version
would work, but `-f` is added for every value other than `auto`/`exp`, which
forces *all* patches onto that APK — including the legacy ones that should be
skipped — and risks a hard patch failure.

## Decision

Add a `version = "new"` keyword that reads the same advertised table as `auto`
but selects the numerically highest version, ignoring patch counts. It honours
`included-patches` the same way `auto` does and falls back to
`state/app_versions.json` when the bundle advertises nothing.

- The listing is called **without `-x`** for both the named and default paths.
  Morphe's output carries no "experimental" marker, so the flag is the only way
  to keep experimental versions out; `exp` remains the only keyword that asks
  for them.
- `new` is **excluded from `-f`**. The compatibility check stays on, so a mixed
  bundle applies the patches that support the chosen build and Morphe skips the
  others instead of trying to force them and aborting.
- `auto` is unchanged: most-supported version, still the default.

## Rejected alternatives

- **Change `auto` to pick the highest version.** It would silently rewrite
  version selection for every app and discard the tested-compatibility
  guarantee that [0009](0009-effective-patch-set-decides-compatibility.md)
  records. A new keyword keeps existing configs byte-for-byte in meaning.
- **Reuse `_effective_patch_versions` unchanged.** Its Morphe listing hardcodes
  `-x` (`utils.sh` `patches_list`, and the default `list-versions` call), which
  can pull an experimental version into the resolver.
- **Pass `-f` for `new`, as other non-`auto` values do.** That would force
  legacy patches onto the new build; the failure is a patch error, not a clean
  "incompatible, skipped" line.
- **Fix it only in the app's TOML with an explicit pin.** Workable for one app,
  but it bakes a version string into human config and leaves the general
  mixed-bundle case unsolved.

## Consequences

A config must opt in explicitly; `new` is not a global policy change. Bundles
that advertise an unusually high test version (for example a developer build)
will get that version when a maintainer selects `new` — which is exactly the
keyword's meaning, and the reason it is not the default. The failure report's
`version_label` treats `new` as a placeholder rather than a version tag.

## Verification

`bash .github/traces/test_patch_versions.sh` — canned Morphe listings assert
that `auto` keeps the most-supported version, `new` takes the highest, the named
path agrees, no `-x` reaches the listing, and negative controls catch a
resolver that returns nothing. `bash .github/traces/trace_runner.sh verify`
keeps the existing patch-argv goldens unchanged.

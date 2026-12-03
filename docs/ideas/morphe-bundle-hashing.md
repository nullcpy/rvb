# Better per-app hashing for Morphe bundles

Status: **idea, not implemented**.

## Current behavior

CI treats Morphe (`.mpp`) and ReVanced bundles as diffable through
`ci_check_app_patches.py:process_zip()`. It downloads the bundle, walks its ZIP
entries, and assigns each entry to an app bucket using:

1. `patch-folder` values from the app's config;
2. app-name / package-name path components;
3. package-name bytes found in `.class` contents;
4. a `shared` bucket when none of those match.

The per-app and `shared` hashes are stored in
`state/patch_file_hashes.json`. A changed app hash queues that app; a changed
`shared` hash queues every app for the source. Unknown bundle layouts take the
conservative trigger-all path.

## What a real Morphe bundle contains

Inspection of `MorpheApp/morphe-patches` v2.4.0 and v2.5.0-dev.11 showed:

- a ZIP with `classes.dex`, individual `.class` files, and patch resource
  directories such as `app/morphe/patches/youtube/`, `music/`, `shared/`,
  `all/`, plus top-level resource folders;
- only a JAR `META-INF/MANIFEST.MF` with bundle name/version/CLI version;
- no Reseam-style `manifest.toml`, no per-patch fingerprint table, and no
  readable dependency graph;
- compatibility and dependency information embedded in compiled bytecode
  (`compatibleWith(...)`, `dependsOn(...)`), which would require a DEX parser
  and bytecode analysis to recover reliably.

So Reseam's approach cannot be copied directly. Reseam publishes exactly the
metadata CI needs; Morphe does not. We would have to derive our own patch
fingerprints and dependency graph from compiled code, which is much more
fragile than parsing a manifest.

Two concrete weaknesses in the current heuristic were also confirmed:

- `classes.dex` is skipped, but 1,632 of 4,226 classes in v2.4.0 exist **only**
  inside `classes.dex` (many universal/`all` patch lambdas). A change confined
  to one of those classes can be invisible to the current hasher.
- Package names can be centralized in shared constants classes. An individual
  patch class may reference that constant without containing the package
  literal, so the bytecode fallback cannot always attribute it.

## Recommended future direction

Improve Morphe hashing conservatively rather than reproducing Reseam's
manifest model:

1. **Hash `classes.dex` into a universal/shared bucket.** Every Morphe app then
   sees changes to code that exists only in the DEX. This avoids silently
   missing code-only updates. The tradeoff is more rebuilds when an unrelated
   universal class changes.
2. **Keep directory/component attribution for app-specific patches.** Entries
   under unambiguous YouTube/Music/Reddit paths should continue to feed only
   their corresponding app buckets.
3. **Treat unknown ownership as relevant to every app.** Entries not assigned
   by a configured `patch-folder` or a clear app path should not be allowed to
   suppress rebuilds. Preserve the trigger-all fallback for unsupported or
   ambiguous bundle shapes.
4. **Optionally use the Morphe CLI as a cross-check.**
   `morphe-desktop list-patches --with-packages --with-versions` reports patch
   names and compatibility from the bundle itself. It can validate the
   path-based app mapping, but it is not a source of implementation
   fingerprints: two bundles can list the same patches while their code differs.

Do not replace `process_zip()` with a DEX dependency-graph reimplementation
unless the conservative approach above proves insufficient. If that becomes
necessary, the implementation must define stable bytecode/module fingerprints,
handle obfuscation and lambda/class movement, and fail closed (trigger all apps)
when attribution is uncertain.

## Validation needed before implementing

- Unit tests with synthetic Morphe-like ZIPs for app-specific, `shared`, and
  `all` paths, including code present only in `classes.dex`.
- Regression checks on the real v2.4.0 and v2.5.0-dev.11 bundles to confirm
  YouTube-only changes do not queue YouTube Music, while shared/DEX changes do
  queue both.
- A comparison against the current stored `state/patch_file_hashes.json`
  semantics so the change doesn't cause an unexpected one-time rebuild storm.
- Golden trace verification (`bash .github/traces/trace_runner.sh verify`).
# Roadmap: Reseam CLI and Forgejo support

Status: **in progress** — phase 0 (this document) complete, implementation follows in
separate commits. This is the plan of record; each phase ends with a green
`bash .github/traces/trace_runner.sh verify` before the next one starts.

## Why

`Reseam/reseam` is a patcher CLI with its own bundle format and command grammar.
Adding it as a supported CLI is not a config-only change: rvb currently assumes
every patcher is a Java JAR driven by `java -jar … patch`, that patch bundles are
`.rvp`/`.mpp`/`.jar`, and that version/compatibility data comes from
`list-versions`/`list-patches`. Forgejo is related but distinct: its REST API is
the Gitea one that `codeberg` already uses, yet rvb hardcodes `codeberg.org` and
the Reseam releases carry no assets there.

## Verified facts (2026-12-03)

- CLI release `Reseam/reseam@v1.3.2` has exactly two assets: `reseam-linux-x64`
  and `reseam-windows-x64.exe`. Neither has a version in its filename, neither is
  a `.jar`/`.zip`. The binary needs Java 17+ at runtime and is invoked directly.
- Patch release `Reseam/patches@v1.9.0` ships one asset: `reseam-patches.reseam`
  (a ZIP: `mimetype`, `manifest.toml`, `manifest.pubkey`, `manifest.sig`, 235
  payload entries).
- `reseam bundle list --json <bundle>` prints `InspectResponse`:
  `apk`, `bundles[]` (with `public_key`, `version`, `trusted`, `problem`), and
  `patches[]`. `PatchSpec` is **flattened** into each patch object (`bundle`,
  `id`, `name`, `enabled_by_default`, `compatibility`, `fingerprint`), so a
  parser must not look for `patches[].spec`.
  `compatibility` is `{kind: "packages", packages: [{package, versions,
  version_codes}]}` or `{kind: "universal"}`.
- The signer key is readable without trust (`bundles[0].public_key`, observed
  `556c1b22…a1d`), so `--trust` can be derived from the bundle. No new TOML key
  is needed for it.
- Of 630 patches: 614 declare version names, 59 declare version codes, 16 are
  universal. Codes are plain integers with **no ABI mapping** — rvb must not
  invent `[versionCodes: ARM64_V8A=…]`.
- Applied patches are reported on stderr as `INFO …: patch applied
  patch=<bundle>/<id>` with no ANSI when captured; skipped as `WARN …: patch
  skipped patch=<…> reason="…"`. A zero-applied run still exits 0 and writes an
  APK, so rvb must gate on the scraped list, not on exit status.
- `reseam patch` accepts `.apkm`, `.xapk` and `.apks` directly (verified with an
  `.apks` zip whose APK sits at its root), supports `--abi arm64-v8a` /
  `armeabi-v7a`, and requires `.apks` output (or `--output-dir`) for split
  input. XAPK with OBB is not supported.
- `git.reseam.app/api/v1/repos/{reseam,patches}/releases?limit=1` works and has
  Gitea's `prerelease`/`published_at` shape, but both releases have
  `"assets": []`. Downloadable files exist only on the GitHub mirror.

## Design decisions

1. **New patcher kind, not a new generic mode.** `cli-source = "Reseam/reseam"`
   classifies as `reseam` / `reseam-cli`; all other kinds keep their current
   flags and argv. The registry remains the single classification point —
   `patchers.sh` for the engine and `patchers.py` for CI, kept in sync.
2. **Native binary is a capability, not a special-case command line.** Add a
   `PATCHER_BINARY` flag: asset selection picks `reseam-linux-x64`, stores it
   under a versioned cache name and `chmod +x` it; `patch_apk` calls it directly.
3. **No invented data.** Trust key comes from the bundle's signed metadata;
   version codes without ABI mapping are not synthesised. `version-code = auto`
   resolves empty for reseam and any explicit code still comes from config.
4. **Fail loud on discovery, fail soft per app** (repo rules 7 and 9): a missing
   Linux asset, missing signer key or unreadable bundle listing aborts preflight;
   a failing patch keeps other apps building.
5. **Watcher stays conservative.** Reseam is not added to
   `ci_bundle_diffable` until a hasher understands `.reseam` (the current
   `process_zip` keys on `patches/<component>/` and `.class` files). Until then,
   a patch release triggers all reseam apps — safe and noisy, never a silent
   skip.
6. **Phase 1 takes plain `.apk` stocks.** Bundle passthrough needs `.apks`
   output and an artifact pipeline that currently assumes one `.apk` path; it is
   a later phase, not a hidden reinterpretation of the filename grammar.
7. **Forgejo is independent.** Reseam integration uses
   `cli-source-host = "github"` / `patches-source-host = "github"`. Generic
   Forgejo support needs a configurable instance base URL and edits to every
   hardcoded `codeberg.org` site; it does not unblock Reseam downloads.

## Phases

| # | Scope | Files | Verification |
|---|---|---|---|
| 0 | This roadmap | `docs/roadmap-reseam-forgejo.md` | review |
| 1 | Registry + CLI asset acquisition | `.github/scripts/patchers.sh`, `.github/scripts/patchers.py`, `scripts/utils.sh` (`get_prebuilts`), `CONFIG.md`, `docs/build-engine.md` | trace verify; stubbed-`curl` negative control (Windows asset not selected) |
| 2 | Bundle metadata adapter (versions, patch names, trust key, applied-patch scrape) | `scripts/utils.sh` (`_reseam_*`, `patches_list*`, `write_build_info`), `docs/build-engine.md` | trace verify with a stub `reseam` that emits realistic JSON; negative control for missing key |
| 3 | Patch invocation (`--enable/--disable/--preset`, `--abi`, PKCS12 signing, `-f` filtering) | `scripts/utils.sh` (`build_rv`, `patch_apk`), `CONFIG.md`, `docs/build-engine.md` | trace verify + single-app manual build (needs the 4 `RVB_KEYSTORE*` vars) |
| 4 | CI impact review + docs consistency | `.github/scripts/patchers.py` (`ci_bundle_diffable` decision), `docs/ci-pipelines.md`, `docs/ai-context.md` | trace verify; inspect watcher trigger flags |
| 5 | Forgejo host (generic, opt-in) | `scripts/utils.sh` host helpers, `scripts/build.sh` validation, `.github/scripts/sync_patch_sources.py`, `ci_check_app_patches.py`, notify scripts, curl stubs, `CONFIG.md`, `docs/ci-pipelines.md`, `docs/architecture.md` | stubbed-forge harness with negative control; trace verify |
| 6 | Reseam bundle passthrough: reuse the bundle switch (now named `RVB_BUNDLE_PASSTHROUGH`, old name an alias); Reseam writes `.apks`, engine folds it back to the existing single-APK artifact | `scripts/utils.sh`, `.github/workflows/build.yml`, `CONFIG.md`, `docs/build-engine.md`; no naming/manifest change | trace verify + stubbed `.apks` harness |

Phases 1–4 are the "Reseam supported CLI" deliverable. 5 and 6 are tracked here
but are separate changes so a regression can be attributed to one step.

## Non-goals for phase 1

- No new TOML keys. An app is configured with the existing `cli-source`,
  `cli-version`, `patches-source`, `patches-version`, `included-patches`,
  `excluded-patches`, `exclusive-patches`, `inclusive-patches`, `version` and
  `patcher-args` keys.
- No change to asset filename grammar, `module.prop` `updateJson` paths,
  manifest schema keys, `data.json` keys, branch names or the `<channel>/<id>`
  pointer layout.
- No writes to `configs/` or `state/` on `main`; human config is published with
  `.github/scripts/push_data_configs.sh` after a build has been verified.
- No push, merge, release or PR.

## Completion checklist

- [x] 0 — roadmap written
- [x] 1 — registry + prebuilt acquisition (stubbed negative control in `temp/reseam-tests/phase1/`)
- [x] 2 — metadata adapter (stubbed-CLI harness in `temp/reseam-tests/phase2/`)
- [x] 3 — patch invocation (stubbed-CLI harness in `temp/reseam-tests/phase3/`)
- [x] 4 — CI/docs consistency
- [x] 5 — Forgejo host (opt-in URL host; stubbed harness in `temp/reseam-tests/phase5/`)
- [x] 6 — bundle passthrough (same switch, renamed `RVB_BUNDLE_PASSTHROUGH` with a legacy alias; stubbed `.apks` harness in `temp/reseam-tests/phase6/`)

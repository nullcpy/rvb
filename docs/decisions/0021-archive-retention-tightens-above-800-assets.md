# 0021 — Archive retention tightens above 800 assets

**Status:** accepted (2026-12-27)
**Affects:** `.github/scripts/cleanup-archive-assets.py`, the rolling `stable`/`beta`
archive releases, module `updateJson` pointer pruning, and website catalogue
live-filtering.

## Context

The rolling archive releases keep two newest versions per app + architecture by
`created_at`. GitHub caps a release at **1000 assets**, and the archive upload
runs before cleanup. `stable` had already reached **852 assets** (557 groups,
295 of them holding two versions), leaving too little headroom: a busy build
adds assets to the release before the cleanup job can trim it, so the upload can
fail against the cap first. The largest numbered release observed held 46
assets.

## Decision

Keep the existing grouping (`<app>-<arch>.<ext>`, modules separate) and
`created_at` ordering unchanged. Per archive release:

- at **800 assets or fewer**, keep the newest **2** versions per group;
- above **800 assets**, keep the newest **1** version per group;
- the check is `> 800`, counted over the release's full asset list, and applies
  independently to `stable` and `beta`.

A version keeps both architecture assets because each architecture is its own
group: aligned arches retain their shared newest version (`20.3-arm64` and
`20.3-arm` both stay, both `20.0` assets go); when arches are legitimately out
of sync, each keeps its own newest build rather than an arch disappearing.

Threshold 800 leaves roughly 200 assets of headroom below the hard cap. The
first run on the current `stable` release trims it from 852 to about 557 assets.

## Rejected alternatives

- **Threshold 900.** Only ~100 assets of headroom; one large build (pool/app/arch
  expansion) can cross 1000 before cleanup runs, and cleanup is triggered only
  after a successful build.
- **Group across architectures and keep one version string per app.** Stable has
  15 app+kind groups whose arches are out of sync (`tiktok-kveld9` arm-v7a is
  `v47.7.3` while arm64 is `v48.3.3`; `terabox-hxreborn`, `google-phone-balu100`,
  and `youtube-morphe-experimental` are similar). Keeping only the globally newest
  version would delete an architecture's only asset, violating the requested-arch
  guarantee in [0007](0007-requested-arch-is-a-hard-requirement.md).
- **Delete the oldest second versions only until under 800.** Keeps an arbitrary
  mix of versions per app instead of the stated rule that an over-limit release
  retains only one version per group.
- **Sort by semantic version instead of `created_at`.** Retention has always used
  upload order; parsing/comparing every filename version grammar is a larger
  change and unnecessary for the capacity guard.

## Consequences

- Retention is a sawtooth: an over-limit release drops to one version per group,
  regrows as new versions arrive, and resets again when it crosses 800. The
  second-newest version is therefore not guaranteed on a busy release.
- The first cleanup after this lands issues ~295 delete requests for `stable`.
  A failed per-asset delete is logged and retried on the next cleanup run.
- Pruned assets still drop out of the site on its next catalogue rebuild (the
  live-asset filter), and `cleanup_update_branch.sh` prunes any module pointer
  whose archive asset has gone. The permanent mirror in `nullcpy/archive` is
  unaffected.
- The threshold and mode are logged per release, with kept/deleted totals.

## Verification

`bash .github/traces/test_cleanup_archive_assets.sh` — stubbed `gh`: 800 assets
keep two versions, 801 tightens to one, both arches of the newest version stay,
out-of-sync arches survive, the count is per release, unmatched assets count
without being deleted, and a threshold-disabled negative control returns to
keep-2.

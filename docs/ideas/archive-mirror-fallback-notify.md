# Degrade gracefully when the archive mirror misses

Status: **idea, not implemented**.

## Current behavior

The publish chain mirrors every new build into `nullcpy/archive`
([decisions/0015](../decisions/0015-builds-are-mirrored-to-a-permanent-archive-repo.md)),
then notifies Telegram/Discord and the GitHub build log from `build.archive.md`
— the note whose download links point at the permanent mirror.

- The mirror step (`archive_mirror`) and the manifest step (`archive_manifest`)
  are `continue-on-error`.
- `build_notify_telegram.sh` receives `NOTES_FILE=build.archive.md` on mirror
  success and falls back to `build.md` (ephemeral rvb links) on failure.
- `build_notify_gh.sh` does the opposite: when `HAS_NEW_FILES=true` and
  `NOTES_FILE != build.archive.md` it **hard-fails** with
  "Refusing to link files that are not in the permanent mirror".

So a single transient GitHub 5xx during upload can still redden an otherwise
successful run — after the numbered release already shipped — and skips the
build log entirely. That sits awkwardly with ADR 0015's stated expectation that
a mirror miss "never loses the rvb release or reddens a run whose files already
shipped". The retry added to `build_upload_release.sh` shrinks the window but
does not close it.

## What a fallback would have to settle

1. **Which links to publish.** Linking rvb's numbered release is not permanent:
   retention prunes it to the newest builds, so an announcement written with
   those links quietly rots. That is exactly what the mirror exists to prevent,
   and why the fail-loud guard was written.
2. **Label the links as temporary.** A degraded message could carry the rvb
   links plus an explicit "temporary — may stop resolving once this build is
   pruned; re-run the build to get mirrored links" banner, instead of silently
   passing them off as permanent.
3. **Retry the mirror instead of falling back.** Publishing the assets a second
   time (e.g. a manual `workflow_dispatch` or a short follow-up job) restores
   the mirror without re-building and keeps every notification permanent.
   Nothing today can mirror an already-built tag without rebuilding it.
4. **Keep the failure visible.** A degraded notification must still be a loud
   warning in the run summary (`::warning::`), not a silent success — the
   ownership rule in ADR 0015 is that a shipped file should have a permanent
   home, not that the notice may lie about it.

## Recommended direction (if implemented)

- Prefer (3): make the mirror re-runnable for an existing build tag so a missed
  build can be mirrored later without touching its notification.
- Until then, make `build_notify_gh.sh` behave like the Telegram notifier on
  mirror miss — post the build log with temporary links and a visible
  `::warning::` banner — rather than aborting the run, and record the miss in
  the build log so it can be found and re-mirrored.

## Validation needed before implementing

- Extend `.github/traces/test_archive_mirror.sh`: a mirror-miss case for
  `build_notify_gh.sh` (temporary-link banner present, exit 0, warning emitted)
  plus the current hard-fail as the negative control, or a re-mirror trace with
  stubbed `gh`.
- Update [docs/ci-pipelines.md](../ci-pipelines.md) step 18 and ADR 0015 if the
  fail-loud rule is relaxed.

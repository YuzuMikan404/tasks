# Desktop fork maintenance

This branch tracks the official numeric `tasks/tasks` release tags. The
desktop customizations are kept as a small, guarded patch so the scheduled
workflow can carry them across future releases. When something breaks, the
fork's automation is at fault until proven otherwise; upstream is the
source of truth.

The independently distributed desktop build unlocks premium features
locally (`GenericSubscriptionProvider`). This does not create or
impersonate a Tasks.org Cloud subscription; cloud sync still requires a
real account.

Windows (x64 MSI) and Linux (DEB) builds check this repository's latest
Release once a day and ask before downloading anything; installation is
offered only after SHA-256 verification. The checksum is published in
the same release, so it detects corruption, not a compromised release.
ZIP, MSIX, tarball, and AppImage installs are never offered another
channel's installer. The fixed MSI
`upgradeUuid` lets that installer replace the existing installation.
macOS and Windows ARM64 have no auto-updatable package and are not
offered an update. A failed check is also recorded, so it retries at most
once a day.

## Automatic official releases

`.github/workflows/upstream-auto-release.yml` checks the official
`tasks/tasks` release tags once a day (12:17 JST). A lightweight Ubuntu
job exits before starting platform build runners when the published
release already matches the exact asset manifest
(`scripts/release_manifest.sh`).

For a new numeric release tag, the workflow merges that official tag,
restores fork-owned automation (the two release workflows,
`setup-project-jdk`, `install-conveyor`, `desktop JAR`, `scripts/fetch`),
removes upstream-only workflows, splices the fork README header onto the
current upstream README, then rebuilds the desktop changes from the small
reviewed delta in `scripts/windows-fork.patch` plus fork-only files
(`GenericSubscriptionProvider`, `WindowsAutoUpdater`). `.gitignore` rules
are unioned. It verifies patch markers, runs the Python tests on the
candidate tree, and runs `:desktopApp:desktopTest` without the write
token in the environment.

The candidate must satisfy invariants before it is pushed to
`automation/upstream-<version>` with a lease: it contains the upstream
tag, the version marker matches, no `composeApp/` residue remains, and
its diff against upstream stays inside the fork allowlist. Unknown merge
conflicts, missing managed paths (module renames, deleted files), and
JDK disagreement between `gradle/libs.versions.toml` and
`desktopApp/conveyor.conf` all fail by name.

Each build runner checks out the exact candidate SHA. A shared SQLite
native build and desktop JAR build are reused across platform packages.
Conveyor builds Windows MSIX and ZIP packages for x64 and ARM64, Linux
DEB and tar.gz packages for x86_64 and ARM64, and the Windows MSI is
built with Gradle. Linux tarballs are also used to build x86_64 and
aarch64 AppImages with zsync update metadata. macOS packages are only
built by the manual workflow and are not notarized.

Publishing is a state machine (`scripts/promote_windows_release.sh`):
draft release with the exact manifest assets, read-back digest
verification, compare-and-swap promotion of `main`, then publishing and
a final read-back. Drafts are located through the release list and
addressed by ID (the tags endpoint cannot see drafts). Re-running after
a failure completes the same release; a stale draft from an older
candidate is deleted and recreated, and a published release with
different assets is never overwritten.

All three workflows in this repository are fork-owned. `GITHUB_TOKEN`
cannot create or update workflow files, so upstream workflow changes
(including `check.yml`) are ported by hand; taking them automatically
would make candidate push and main promotion fail at the API.

If the version marker advanced but the release is missing, draft, or
asset-incomplete, the scheduled workflow rebuilds instead of treating it
as complete. A successful release closes the failure issue.

## Failure handling and the 60-day rule

GitHub disables scheduled workflows after 60 days without repository
activity. `scripts/keepalive.sh` records a dated heartbeat commit when
`main` has not moved in 45 days, including while updates are failing, so
the daily check cannot silently stop. Failures update a single labelled
issue (`upstream-update-failure`), assigned to the repository owner, with
a comment only when the failing version changes.

Runbook:
- Failure issue open: read the linked run; the prepare job names the
  exact conflict, missing path, or invariant that failed.
- Schedule disabled anyway: re-enable the workflow in the Actions tab,
  then dispatch it manually once.
- Partial release: re-dispatch the workflow; publishing resumes from the
  draft/asset state it finds. Do not delete assets by hand.
- Bad release published: publish a corrected build under the next
  upstream version; do not replace assets in place (auto-update checksums
  and App Installer manifests assume immutability).
- Secrets: `CONVEYOR_SIGNING_KEY` is the persistent Conveyor root key
  (MSIX/App Installer update identity); losing or rotating it breaks
  MSIX update continuity, so keep an offline backup. `POSTHOG_KEY` is
  embedded in distributed builds.

## Manual development update

Start from a clean `main` and run:

```powershell
.\scripts\update-upstream.ps1
```

This uses the same tag-merge, patch-reapply, verification, and test path
as the automatic release and leaves the result on a
`manual/upstream-candidate` branch. It requires Git Bash and `gh`.
MSI packaging needs SQLite natives; dispatch the manual
"Desktop build and release" workflow instead of building locally. That
workflow also builds the macOS ZIP packages.

## Adding fork changes

When a fork patch starts modifying another upstream-owned file, add that
file to `MANAGED_PATHS` and the patch only after adding a marker check or
test for the behavior. Fork-only implementation should remain in separate
files when possible. `.gitattributes` keeps the patch file's line endings
as LF so Windows checkouts can replay it reliably.

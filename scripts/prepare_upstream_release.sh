#!/usr/bin/env bash
# Prepare an isolated candidate merging the latest upstream release tag with
# the fork delta. Fails closed, by name, on anything it does not understand:
# unknown conflicts, missing managed paths, stale module residue, or a
# candidate diff outside the fork allowlist.
set -euo pipefail

if [ -z "${GITHUB_OUTPUT:-}" ]; then
  echo "GITHUB_OUTPUT must be set."
  exit 1
fi
touch "$GITHUB_OUTPUT"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release_manifest.sh
source "$script_dir/release_manifest.sh"

# Retry only idempotent network reads; deterministic failures must surface.
retry() {
  local attempt
  for attempt in 1 2 3; do
    if "$@"; then return 0; fi
    if [ "$attempt" -lt 3 ]; then sleep $((attempt * 5)); fi
  done
  return 1
}

upstream_url="${UPSTREAM_REMOTE_URL:-https://github.com/tasks/tasks.git}"
if git remote get-url upstream >/dev/null 2>&1; then
  git remote set-url upstream "$upstream_url"
else
  git remote add upstream "$upstream_url"
fi
if [ -n "${UPSTREAM_VERSION:-}" ]; then
  latest="$UPSTREAM_VERSION"
  if ! [[ "$latest" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "Resolved upstream version is not a numeric release tag: $latest"
    exit 1
  fi
else
  tag_listing="$(retry git ls-remote --tags --refs upstream)"
  latest="$(
    printf '%s\n' "$tag_listing" |
      awk '$2 ~ /^refs\/tags\/[0-9]+\.[0-9]+(\.[0-9]+)?$/ { sub(/^refs\/tags\//, "", $2); print $2 }' |
      LC_ALL=C sort -V |
      tail -n 1
  )"
fi
current="$(tr -d '[:space:]' < .github/upstream-version)"
base_sha="$(git rev-parse HEAD)"

if [ -z "$latest" ]; then
  echo "No official numeric release tag was found."
  exit 1
fi
if ! [[ "$current" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "Current upstream version marker is invalid: $current"
  exit 1
fi
newest_version="$(printf '%s\n' "$current" "$latest" | LC_ALL=C sort -V | tail -n 1)"
if [ "$newest_version" != "$latest" ]; then
  echo "Refusing to downgrade upstream from $current to $latest."
  exit 1
fi

echo "Latest official release: $latest"
echo "Current released fork version: $current"
tag_ref="refs/tags/$latest"
advertised_sha="$(
  retry git ls-remote --exit-code upstream "$tag_ref" |
    awk -v ref="$tag_ref" '$2 == ref { print $1 }'
)"
if [ -z "$advertised_sha" ]; then
  echo "Upstream release tag $latest disappeared before candidate preparation."
  exit 1
fi
retry git fetch --no-tags upstream "+$tag_ref:refs/tags/upstream-$latest"
fetched_sha="$(git rev-parse "refs/tags/upstream-$latest")"
if [ "$fetched_sha" != "$advertised_sha" ]; then
  echo "Upstream release tag $latest moved while it was being fetched."
  exit 1
fi
if [ -n "${UPSTREAM_TAG_REF_SHA:-}" ] && [ "$fetched_sha" != "$UPSTREAM_TAG_REF_SHA" ]; then
  echo "Upstream release tag $latest moved before candidate preparation."
  exit 1
fi
actual_tag_sha="$(git rev-parse "refs/tags/upstream-$latest^{commit}")"
if [ -n "${UPSTREAM_TAG_SHA:-}" ] && [ "$actual_tag_sha" != "$UPSTREAM_TAG_SHA" ]; then
  echo "Resolved upstream tag changed before candidate preparation."
  exit 1
fi

{
  echo "version=$latest"
  echo "base_sha=$base_sha"
} >> "$GITHUB_OUTPUT"

# Fork-owned deletions. The contents API cannot delete files, so a main
# that still carries these residue files must not fail candidate
# preparation: remove them from the working tree before tests and again
# after restoring fork automation (which would bring them back).
remove_fork_residue() {
  git rm -r -f --ignore-unmatch \
    .github/actions/desktop-jar \
    .github/actions/setup-fastlane \
    .github/workflows/dependency_diff.yml
}

same_upstream_tag=false
if [ "$latest" = "$current" ] && git merge-base --is-ancestor "$actual_tag_sha" "$base_sha"; then
  same_upstream_tag=true
elif [ "$latest" = "$current" ]; then
  echo "The upstream tag $latest is not in the current release history; preparing it as an update."
fi

if [ "$same_upstream_tag" = true ]; then
  # Complete means: published (not draft) and exactly the manifest asset set.
  release_complete=false
  if release_json="$(gh api --paginate \
      "repos/$GITHUB_REPOSITORY/releases?per_page=100" 2>/tmp/gh-release-view.err |
      jq -s --arg tag "$(release_tag "$latest")" --arg legacy "windows-v$latest" \
        '[.[][] | select(.tag_name == $tag or .tag_name == $legacy)] | first // empty')"; then
    if [ -z "$release_json" ]; then
      echo "Release $(release_tag "$latest") does not exist yet."
    else
      actual_assets="$(jq -r '.assets[].name' <<< "$release_json" | LC_ALL=C sort)"
      expected_assets="$(release_assets "$latest" | LC_ALL=C sort)"
      if [ "$(jq -r '.draft' <<< "$release_json")" = "false" ] &&
         [ "$(jq -r '.prerelease' <<< "$release_json")" = "false" ] &&
         [ "$actual_assets" = "$expected_assets" ]; then
        release_complete=true
      else
        echo "Release $(release_tag "$latest") is draft/prerelease or its asset set differs from the manifest."
        diff <(printf '%s\n' "$expected_assets") <(printf '%s\n' "$actual_assets") || true
      fi
    fi
  else
    echo "Could not read release windows-v$latest:"
    cat /tmp/gh-release-view.err
    exit 1
  fi

  if [ "$release_complete" = true ]; then
    echo "Desktop release $(release_tag "$latest") is published with the exact manifest asset set."
    echo "needs_update=false" >> "$GITHUB_OUTPUT"
    echo "candidate_sha=$base_sha" >> "$GITHUB_OUTPUT"
    echo "candidate_branch=" >> "$GITHUB_OUTPUT"
    echo "release_tag=$(release_tag "$latest")" >> "$GITHUB_OUTPUT"
    exit 0
  fi
  echo "Desktop release $(release_tag "$latest") is incomplete; rebuilding the full platform matrix from main."
  # Rebuild from main as-is: main already contains this upstream tag. The
  # fork delta must still be intact; never rebuild an unverified tree.
  python3 scripts/verify_windows_fork_patches.py
  env -u GH_TOKEN python3 -m unittest discover -s scripts -p 'test_*.py'
  candidate_branch="automation/upstream-$latest"
else
  fork_head="$base_sha"
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  remove_fork_residue
  if ! git diff --cached --quiet; then
    git commit -q -m "Remove fork residue files"
  fi
  env -u GH_TOKEN python3 -m unittest discover -s scripts -p 'test_*.py'

  merge_status=0
  git merge --no-ff --no-edit -X theirs "refs/tags/upstream-$latest" || merge_status=$?
  if [ "$merge_status" -ne 0 ] && ! git rev-parse -q --verify MERGE_HEAD >/dev/null; then
    echo "Merge failed for a reason other than conflicts (exit $merge_status); aborting."
    git merge --abort 2>/dev/null || true
    exit 1
  fi

  conflicts="$(git diff --name-only --diff-filter=U)"
  unknown_conflicts=()
  while IFS= read -r conflict; do
    [ -z "$conflict" ] && continue
    case "$conflict" in
      .gitattributes|.gitignore|README.md) ;;
      .github/workflows/*|.github/actions/*) ;;
      desktopApp/build.gradle.kts) ;;
      desktopApp/src/desktopMain/kotlin/main.kt) ;;
      desktopApp/src/desktopMain/kotlin/org/tasks/analytics/PostHogReporting.kt) ;;
      desktopApp/src/desktopMain/kotlin/org/tasks/di/DesktopModule.kt) ;;
      composeApp/*) ;;  # pre-rename fork paths; residue is checked below
      kmp/src/commonMain/composeResources/values-in) ;;
      kmp/src/commonMain/composeResources/values-iw) ;;
      *) unknown_conflicts+=("$conflict") ;;
    esac
  done <<< "$conflicts"

  if [ "${#unknown_conflicts[@]}" -gt 0 ]; then
    echo "Upstream introduced conflicts outside the guarded desktop-fork patch:"
    printf '  %s\n' "${unknown_conflicts[@]}"
    git merge --abort
    exit 1
  fi

  # Workflow ownership: the fork owns all three workflows in this repo.
  # GITHUB_TOKEN cannot create or update workflow files, so an upstream
  # check.yml change taken automatically would make candidate push and
  # main promotion fail at the API. Upstream workflow changes are ported
  # by hand instead. Upstream's own release/android/bundle workflows and
  # dependency-diff automation must never leak into this fork.
  git rm -r -f --ignore-unmatch .github/workflows
  git checkout "$fork_head" -- .github/workflows
  # Fork-owned automation is restored from the fork head, including every
  # script the release path executes with a write token. Delete first:
  # checkout alone would keep upstream-added files (e.g. a new
  # scripts/test_*.py that candidate tests would then execute).
  git rm -r -f --ignore-unmatch scripts .github/actions
  git checkout "$fork_head" -- \
    .gitattributes \
    .github/dependabot.yml \
    .github/actions \
    WINDOWS_FORK.md \
    scripts
  remove_fork_residue

  # README = fork header + current upstream body, so upstream README
  # updates are never frozen by the fork.
  if [ -f README.md ]; then
    awk '/<!-- fork-header-end -->/{found=1; next} found' README.md > /tmp/readme-body.md
    if [ ! -s /tmp/readme-body.md ]; then cp README.md /tmp/readme-body.md; fi
    cat scripts/fork-readme-header.md /tmp/readme-body.md > README.md
    git add README.md
  fi

  if ! python3 scripts/resolve_upstream_conflicts.py --upstream-ref "refs/tags/upstream-$latest"; then
    git merge --abort 2>/dev/null || true
    exit 1
  fi

  # These upstream aliases are symlinks. On Windows checkouts with core.symlinks=false
  # they become plain files, which Compose rejects as invalid resource directories.
  git rm -f --ignore-unmatch \
    kmp/src/commonMain/composeResources/values-in \
    kmp/src/commonMain/composeResources/values-iw

  remaining="$(git diff --name-only --diff-filter=U)"
  if [ -n "$remaining" ]; then
    echo "Unresolved conflicts remain:"
    echo "$remaining"
    git merge --abort
    exit 1
  fi

  # JDK must agree across the version catalog and Conveyor config; a silent
  # mismatch builds with the wrong toolchain.
  libs_jdk="$(bash scripts/read_jdk_version.sh gradle/libs.versions.toml)"
  conveyor_jdk="$(sed -n 's#.*/stdlib/jdk/\([0-9]*\)/.*#\1#p' desktopApp/conveyor.conf)"
  if [ -z "$conveyor_jdk" ] || [ "$libs_jdk" != "$conveyor_jdk" ]; then
    echo "JDK mismatch: libs.versions.toml=$libs_jdk conveyor.conf=$conveyor_jdk"
    git merge --abort 2>/dev/null || true
    exit 1
  fi

  python3 scripts/verify_windows_fork_patches.py
  # Candidate-tree tests, not just pre-merge tests: this is the tree that
  # ships. No test run may see the write token.
  env -u GH_TOKEN python3 -m unittest discover -s scripts -p 'test_*.py'
  # Upstream code runs here; it must not see the write token.
  env -u GH_TOKEN ./gradlew :desktopApp:desktopTest --console=plain

  printf '%s\n' "$latest" > .github/upstream-version
  git add .github/upstream-version
  if git rev-parse -q --verify MERGE_HEAD >/dev/null; then
    git commit -m "Merge upstream Tasks.org $latest"
  elif ! git diff --cached --quiet; then
    git commit -m "Track upstream Tasks.org $latest"
  fi
  candidate_branch="automation/upstream-$latest"
fi

candidate_sha="$(git rev-parse HEAD)"

# Candidate invariants before anything is pushed. The pushed tree must be
# exactly the verified tree.
if [ -n "$(git status --porcelain)" ]; then
  echo "Candidate working tree is not clean; refusing to push an unverified tree."
  git status --porcelain
  exit 1
fi
if ! git diff --quiet "$base_sha" "$candidate_sha" -- \
    scripts .github/actions .github/workflows .github/dependabot.yml \
    .gitattributes WINDOWS_FORK.md \
    ':(exclude).github/actions/desktop-jar' \
    ':(exclude).github/actions/setup-fastlane' \
    ':(exclude).github/workflows/dependency_diff.yml'; then
  echo "Candidate fork-owned automation differs from the fork head:"
  git diff --name-only "$base_sha" "$candidate_sha" -- \
    scripts .github/actions .github/workflows .github/dependabot.yml \
    .gitattributes WINDOWS_FORK.md \
    ':(exclude).github/actions/desktop-jar' \
    ':(exclude).github/actions/setup-fastlane' \
    ':(exclude).github/workflows/dependency_diff.yml'
  exit 1
fi
workflow_set="$(git ls-files .github/workflows | LC_ALL=C sort)"
expected_workflows="$(printf '%s\n' \
  .github/workflows/check.yml \
  .github/workflows/upstream-auto-release.yml \
  .github/workflows/windows-release.yml | LC_ALL=C sort)"
if [ "$workflow_set" != "$expected_workflows" ]; then
  echo "Candidate workflow set is not the fork-owned set:"
  echo "$workflow_set"
  exit 1
fi
properties_version="$(sed -n 's/^VERSION_NAME=//p' version.properties | tr -d '[:space:]')"
if [ "$properties_version" != "$latest" ]; then
  echo "version.properties VERSION_NAME=$properties_version does not match $latest."
  exit 1
fi
if ! git merge-base --is-ancestor "$actual_tag_sha" "$candidate_sha"; then
  echo "Candidate does not contain upstream tag $latest; refusing to push."
  exit 1
fi
if [ "$(tr -d '[:space:]' < .github/upstream-version)" != "$latest" ]; then
  echo "Candidate version marker does not match $latest; refusing to push."
  exit 1
fi
if [ -n "$(git ls-files -- composeApp)" ]; then
  echo "Candidate still contains composeApp residue; refusing to push."
  git ls-files -- composeApp
  exit 1
fi
unknown_diff=()
while IFS= read -r path; do
  [ -z "$path" ] && continue
  case "$path" in
    .github/*|scripts/*|WINDOWS_FORK.md|README.md|.gitattributes|.gitignore) ;;
    graphics/icon.ico) ;;
    desktopApp/build.gradle.kts|desktopApp/conveyor.conf|desktopApp/build-sqlite-natives.sh) ;;
    desktopApp/src/desktopMain/kotlin/main.kt) ;;
    desktopApp/src/desktopMain/kotlin/org/tasks/analytics/PostHogReporting.kt) ;;
    desktopApp/src/desktopMain/kotlin/org/tasks/di/DesktopModule.kt) ;;
    desktopApp/src/desktopMain/kotlin/org/tasks/billing/GenericSubscriptionProvider.kt) ;;
    desktopApp/src/desktopMain/kotlin/org/tasks/update/*) ;;
    desktopApp/src/desktopTest/kotlin/org/tasks/billing/*) ;;
    desktopApp/src/desktopTest/kotlin/org/tasks/update/*) ;;
    kmp/bin/*|kmp/src/commonMain/composeResources/values-in|kmp/src/commonMain/composeResources/values-iw) ;;
    deps_*.txt) ;;
    *) unknown_diff+=("$path") ;;
  esac
done < <(git diff --name-only "refs/tags/upstream-$latest" "$candidate_sha")
if [ "${#unknown_diff[@]}" -gt 0 ]; then
  echo "Candidate differs from upstream outside the fork allowlist:"
  printf '  %s\n' "${unknown_diff[@]}"
  exit 1
fi

# Push with a lease so a refreshed candidate branch is never silently
# overwritten, and without persisting credentials in .git/config.
if [ "${CANDIDATE_PUSH:-true}" != "true" ]; then
  echo "CANDIDATE_PUSH=false; candidate $candidate_sha left local on $(git branch --show-current)."
  echo "needs_update=true" >> "$GITHUB_OUTPUT"
  echo "candidate_sha=$candidate_sha" >> "$GITHUB_OUTPUT"
  echo "candidate_branch=$candidate_branch" >> "$GITHUB_OUTPUT"
  echo "release_tag=$(release_tag "$latest")" >> "$GITHUB_OUTPUT"
  exit 0
fi
remote_candidate="$(git ls-remote origin "refs/heads/$candidate_branch" | awk '{print $1}')"
push_url="origin"
if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
  push_url="https://x-access-token:${GH_TOKEN}@github.com/${GITHUB_REPOSITORY}.git"
fi
if [ -n "$remote_candidate" ]; then
  git push "$push_url" "HEAD:refs/heads/$candidate_branch" \
    "--force-with-lease=refs/heads/$candidate_branch:$remote_candidate"
else
  git push "$push_url" "HEAD:refs/heads/$candidate_branch"
fi

echo "needs_update=true" >> "$GITHUB_OUTPUT"
echo "candidate_sha=$candidate_sha" >> "$GITHUB_OUTPUT"
echo "candidate_branch=$candidate_branch" >> "$GITHUB_OUTPUT"
echo "release_tag=$(release_tag "$latest")" >> "$GITHUB_OUTPUT"

#!/usr/bin/env bash
# Publish a validated candidate as a desktop release.
#
# State machine, safe to re-run after a failure at any step:
#   draft release (assets uploaded + read back by release ID)
#   -> main CAS promotion -> draft published -> published state read back.
# Draft releases are invisible to the releases/tags endpoint and have no
# git tag yet, so the release is always located through the paginated
# release list and addressed by ID. A published release with different
# assets is never clobbered; a stale draft is deleted and recreated.
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release_manifest.sh
source "$script_dir/release_manifest.sh"

: "${VERSION:?VERSION is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || {
  echo "Invalid VERSION: $VERSION"; exit 1; }
[[ "$GITHUB_REPOSITORY" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
  echo "Invalid GITHUB_REPOSITORY: $GITHUB_REPOSITORY"; exit 1; }
tag="$(release_tag "$VERSION")"
legacy_tag="windows-v$VERSION"
title="Tasks.org Desktop $VERSION"

# Print the release object for $tag (draft or published), or nothing.
# Returns non-zero only when the API call itself fails.
find_release() {
  local all raw
  # Explicit status check: in a condition context set -e is suppressed,
  # and an API failure must never look like "no release exists" (that
  # would create a duplicate draft for the same tag).
  if ! raw="$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" \
      2>/tmp/gh-release.err)"; then
    echo "Release list API failed:" >&2
    cat /tmp/gh-release.err >&2
    return 1
  fi
  all="$(jq -s --arg tag "$tag" --arg legacy "$legacy_tag" \
    '[.[][] | select(.tag_name == $tag or .tag_name == $legacy)]' <<< "$raw")"
  # Prefer the published release; extra drafts with the same tag are
  # deleted by the caller path that recreates stale drafts. More than
  # one published release for a tag is ambiguous and must stop.
  if [ "$(jq '[.[] | select(.draft == false)] | length' <<< "$all")" -gt 1 ]; then
    echo "Multiple published releases exist for $tag; refusing to guess." >&2
    return 1
  fi
  jq '(. as $all | ([$all[] | select(.draft == false)] | first) // ($all[0] // empty))' <<< "$all"
}

release_by_id() {
  gh api "repos/$GITHUB_REPOSITORY/releases/$1"
}

tag_target() {
  local sha type
  sha="$(gh api "repos/$GITHUB_REPOSITORY/git/ref/tags/$tag" --jq '.object.sha' 2>/dev/null)" || return 1
  type="$(gh api "repos/$GITHUB_REPOSITORY/git/ref/tags/$tag" --jq '.object.type')"
  if [ "$type" = "tag" ]; then
    gh api "repos/$GITHUB_REPOSITORY/git/tags/$sha" --jq '.object.sha'
  else
    printf '%s\n' "$sha"
  fi
}

# upload_asset RELEASE_ID RELEASE_JSON FILE
# Replaces a same-named asset (draft/checksum repair only; callers gate).
upload_asset() {
  local release_id="$1" release="$2" file="$3" name existing_id
  name="$(basename "$file")"
  existing_id="$(jq -r --arg name "$name" \
    '.assets[] | select(.name == $name) | .id' <<< "$release")"
  if [ -n "$existing_id" ]; then
    gh api -X DELETE "repos/$GITHUB_REPOSITORY/releases/assets/$existing_id" >/dev/null
  fi
  gh api -X POST \
    "https://uploads.github.com/repos/$GITHUB_REPOSITORY/releases/$release_id/assets?name=$name" \
    -H "Content-Type: application/octet-stream" \
    --input "$file" >/dev/null
}

edit_release() {
  local release_id="$1"; shift
  gh api -X PATCH "repos/$GITHUB_REPOSITORY/releases/$release_id" "$@" >/dev/null
}

# --- normalize-only: repair state of an already-complete release -----------
if [ "${1:-}" = "--normalize-only" ]; then
  if ! release="$(find_release)"; then
    echo "Could not list releases:"; cat /tmp/gh-release.err; exit 1
  fi
  if [ -z "$release" ]; then
    echo "Release $tag does not exist; nothing to normalize."
    exit 1
  fi
  release_id="$(jq -r '.id' <<< "$release")"
  # The release must belong to the version main currently records.
  marker="$(cat .github/upstream-version 2>/dev/null || true)"
  if [ "$marker" != "$VERSION" ]; then
    echo "Version marker is '$marker', not $VERSION; refusing to normalize."
    exit 1
  fi
  actual="$(jq -r '.assets[].name' <<< "$release" | LC_ALL=C sort)"
  expected="$(release_assets "$VERSION" | LC_ALL=C sort)"
  packages="$(release_packages "$VERSION" | LC_ALL=C sort)"
  missing_packages="$(comm -23 <(printf '%s\n' "$packages") <(printf '%s\n' "$actual"))"
  extra="$(comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$actual"))"
  if [ -n "$missing_packages" ] || [ -n "$extra" ]; then
    echo "Release $tag does not match the manifest; refusing to normalize."
    [ -n "$missing_packages" ] && { echo "Missing:"; echo "$missing_packages"; }
    [ -n "$extra" ] && { echo "Extra:"; echo "$extra"; }
    exit 1
  fi
  checksum_dir="$(mktemp -d)"
  trap 'rm -rf "$checksum_dir"' EXIT
  repaired=0
  while IFS= read -r package; do
    digest="$(jq -er --arg name "$package" \
      '.assets[] | select(.name == $name and .state == "uploaded" and .size > 0)
       | .digest | select(startswith("sha256:"))' <<< "$release")" || {
      echo "Asset $package has no usable digest/state; refusing to normalize."
      exit 1
    }
    printf '%s  %s\n' "${digest#sha256:}" "$package" > "$checksum_dir/$package.sha256"
    want="$(sha256sum "$checksum_dir/$package.sha256" | awk '{print $1}')"
    have="$(jq -r --arg name "$package.sha256" \
      '.assets[] | select(.name == $name) | .digest // ""' <<< "$release")"
    if [ "$have" != "sha256:$want" ]; then
      # NOTE: the checksum is regenerated from the asset's own digest. It
      # proves the download is intact, not that the package was correct.
      echo "Repairing checksum for $package from its published digest (integrity only)."
      upload_asset "$release_id" "$release" "$checksum_dir/$package.sha256"
      repaired=$((repaired + 1))
    fi
  done < <(release_packages "$VERSION")
  # Only move "latest" forward, never back to an older version.
  if latest_tag="$(gh api "repos/$GITHUB_REPOSITORY/releases/latest" --jq '.tag_name' 2>/tmp/gh-latest.err)"; then
    :
  elif grep -qi "not found" /tmp/gh-latest.err; then
    latest_tag=""
  else
    echo "Could not read latest release:"; cat /tmp/gh-latest.err; exit 1
  fi
  latest_version="${latest_tag#windows-v}"; latest_version="${latest_version#v}"
  make_latest=false
  if [ -z "$latest_tag" ] || [ "$latest_tag" = "$tag" ] ||
     [ "$(printf '%s\n%s\n' "$latest_version" "$VERSION" | sort -V | tail -1)" = "$VERSION" ]; then
    make_latest=true
  fi
  # One PATCH, make_latest always explicit: un-drafting without it would
  # let the API default move latest backwards to this older version.
  edit_release "$release_id" -f name="$title" -F draft=false \
    -F prerelease=false -f make_latest="$make_latest"
  if [ "$make_latest" = false ]; then
    now_latest="$(gh api "repos/$GITHUB_REPOSITORY/releases/latest" --jq '.tag_name')"
    if [ "$now_latest" != "$latest_tag" ]; then
      echo "Latest release moved from $latest_tag to $now_latest during normalize."
      exit 1
    fi
  fi
  echo "Release $tag normalized ($repaired checksum asset(s) repaired)."
  exit 0
fi

# --- publish a candidate ----------------------------------------------------
: "${EXPECTED_BASE:?EXPECTED_BASE is required}"
: "${EXPECTED_CANDIDATE:?EXPECTED_CANDIDATE is required}"
: "${CANDIDATE_BRANCH:?CANDIDATE_BRANCH is required}"
[[ "$EXPECTED_BASE" =~ ^[0-9a-f]{40}$ ]] || { echo "Invalid EXPECTED_BASE"; exit 1; }
[[ "$EXPECTED_CANDIDATE" =~ ^[0-9a-f]{40}$ ]] || { echo "Invalid EXPECTED_CANDIDATE"; exit 1; }
[ "$CANDIDATE_BRANCH" = "automation/upstream-$VERSION" ] || {
  echo "Unexpected candidate branch: $CANDIDATE_BRANCH"; exit 1; }

candidate="$(git rev-parse HEAD)"
test "$candidate" = "$EXPECTED_CANDIDATE"
git merge-base --is-ancestor "$EXPECTED_BASE" "$candidate"

# Validate the exact asset set before anything becomes visible.
VERSION="$VERSION" bash "$script_dir/verify_desktop_release_artifacts.sh" release-files

git fetch origin main
current_main="$(git rev-parse origin/main)"
if [ "$current_main" != "$EXPECTED_BASE" ] && [ "$current_main" != "$EXPECTED_CANDIDATE" ]; then
  echo "main advanced while the candidate was building ($current_main);"
  echo "candidate is superseded. The next scheduled run rebuilds from new main."
  exit 1
fi

notes="Desktop builds based on the official Tasks.org $VERSION release.

Windows: MSI (x64, auto-updates), MSIX and ZIP (x64 and ARM64; MSIX updates via App Installer).
Linux: DEB (auto-updates), tarball and AppImage (x86_64 and ARM64; AppImage updates via zsync).
macOS packages are not published.

Premium features are unlocked locally in this unofficial fork; this does not create a Tasks.org Cloud subscription.
Verify downloads with the matching .sha256 file: sha256sum --check <file>.sha256"

# 1. Draft release with the exact assets, or complete an existing draft
#    that already points at this candidate. A stale draft (different
#    candidate or foreign assets) is deleted and recreated; a published
#    release is never modified except to refuse.
if ! release="$(find_release)"; then
  echo "Could not list releases:"; cat /tmp/gh-release.err; exit 1
fi
release_id=""
if [ -n "$release" ]; then
  release_id="$(jq -r '.id' <<< "$release")"
  is_draft="$(jq -r '.draft' <<< "$release")"
  target_commitish="$(jq -r '.target_commitish' <<< "$release")"
  extra="$(comm -13 \
    <(release_assets "$VERSION" | LC_ALL=C sort) \
    <(jq -r '.assets[].name' <<< "$release" | LC_ALL=C sort))"
  if [ "$is_draft" = "true" ] &&
     { [ "$target_commitish" != "$EXPECTED_CANDIDATE" ] || [ -n "$extra" ]; }; then
    echo "Deleting stale draft release $tag (target $target_commitish, extra assets: ${extra:-none}); recreating for candidate $EXPECTED_CANDIDATE."
    gh api -X DELETE "repos/$GITHUB_REPOSITORY/releases/$release_id" >/dev/null
    release=""
    release_id=""
  fi
fi
if [ -z "$release" ]; then
  release="$(gh api -X POST "repos/$GITHUB_REPOSITORY/releases" \
    -f tag_name="$tag" -f target_commitish="$EXPECTED_CANDIDATE" \
    -f name="$title" -f body="$notes" -F draft=true)"
  release_id="$(jq -r '.id' <<< "$release")"
  while IFS= read -r asset; do
    upload_asset "$release_id" "$release" "release-files/$asset"
  done < <(release_assets "$VERSION")
else
  is_draft="$(jq -r '.draft' <<< "$release")"
  target_commitish="$(jq -r '.target_commitish' <<< "$release")"
  published_target="$(tag_target || true)"
  if [ "$target_commitish" != "$EXPECTED_CANDIDATE" ] &&
     [ "$published_target" != "$EXPECTED_CANDIDATE" ]; then
    echo "Release $tag already exists but points at ${published_target:-$target_commitish},"
    echo "not candidate $EXPECTED_CANDIDATE; refusing to overwrite it."
    exit 1
  fi
  # Pre-validate everything before changing anything: a refusal must
  # leave a published release untouched, not partially completed.
  extra="$(comm -13 \
    <(release_assets "$VERSION" | LC_ALL=C sort) \
    <(jq -r '.assets[].name' <<< "$release" | LC_ALL=C sort))"
  if [ -n "$extra" ]; then
    echo "Release $tag has assets outside the manifest; refusing to modify it:"
    echo "$extra"
    exit 1
  fi
  to_upload=()
  while IFS= read -r asset; do
    local_digest="$(sha256sum "release-files/$asset" | awk '{print $1}')"
    present="$(jq -r --arg name "$asset" \
      '[.assets[] | select(.name == $name)] | length' <<< "$release")"
    remote_digest="$(jq -r --arg name "$asset" \
      '.assets[] | select(.name == $name) | .digest // ""' <<< "$release")"
    if [ "$remote_digest" != "sha256:$local_digest" ]; then
      # Published releases may be completed (missing asset added, checksum
      # repaired) but an existing package is never replaced, including
      # one whose digest is missing.
      if [ "$is_draft" != "true" ] && [ "$present" -gt 0 ]; then
        case "$asset" in
          *.sha256) ;;
          *)
            echo "Published release $tag asset $asset differs; refusing to clobber."
            exit 1
            ;;
        esac
      fi
      to_upload+=("$asset")
    fi
  done < <(release_assets "$VERSION")
  for asset in "${to_upload[@]}"; do
    upload_asset "$release_id" "$release" "release-files/$asset"
  done
fi

# 2. Read back by ID: exact asset set, digests match the local files.
release="$(release_by_id "$release_id")"
actual="$(jq -r '.assets[].name' <<< "$release" | LC_ALL=C sort)"
expected="$(release_assets "$VERSION" | LC_ALL=C sort)"
if [ "$actual" != "$expected" ]; then
  echo "Release $tag asset set does not match the manifest after upload."
  diff <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") || true
  exit 1
fi
while IFS= read -r asset; do
  local_digest="$(sha256sum "release-files/$asset" | awk '{print $1}')"
  remote_digest="$(jq -er --arg name "$asset" \
    '.assets[] | select(.name == $name and .state == "uploaded" and .size > 0)
     | .digest' <<< "$release")"
  if [ "$remote_digest" != "sha256:$local_digest" ]; then
    echo "Release $tag asset $asset digest mismatch after upload."
    exit 1
  fi
done < <(release_assets "$VERSION")

# 3. Promote main (compare-and-swap by fast-forward), then publish.
push_url="origin"
if [ -n "${GH_TOKEN:-}" ]; then
  push_url="https://x-access-token:${GH_TOKEN}@github.com/${GITHUB_REPOSITORY}.git"
fi
if [ "$current_main" != "$EXPECTED_CANDIDATE" ]; then
  git push "$push_url" "$candidate:refs/heads/main"
fi
edit_release "$release_id" -f name="$title" -f body="$notes" \
  -F draft=false -F prerelease=false -f make_latest=true

# 4. Verify the published state before cleaning anything up.
release="$(release_by_id "$release_id")"
if [ "$(jq -r '.draft' <<< "$release")" != "false" ] ||
   [ "$(jq -r '.prerelease' <<< "$release")" != "false" ] ||
   [ "$(tag_target)" != "$EXPECTED_CANDIDATE" ]; then
  echo "Release $tag did not reach the expected published state."
  exit 1
fi
echo "Published $tag from candidate $EXPECTED_CANDIDATE."

# Remove any other draft carrying the same tag so the next run cannot
# pick the wrong one.
gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" |
  jq -s --arg tag "$tag" --argjson id "$release_id" \
    '.[][] | select(.tag_name == $tag and .draft == true and .id != $id) | .id' |
  while IFS= read -r stale_id; do
    echo "Deleting extra draft release $stale_id for $tag."
    gh api -X DELETE "repos/$GITHUB_REPOSITORY/releases/$stale_id" >/dev/null || true
  done

# Candidate branch cleanup, only if it still points at this candidate.
remote_candidate="$(git ls-remote origin "refs/heads/$CANDIDATE_BRANCH" | awk '{print $1}')"
if [ "$remote_candidate" = "$EXPECTED_CANDIDATE" ]; then
  git push "$push_url" --delete "$CANDIDATE_BRANCH" || \
    echo "Candidate branch was already removed."
fi

# Issue cleanup is housekeeping; never turn a published release into a failed run.
set +e
gh api --paginate "repos/$GITHUB_REPOSITORY/issues?state=open&labels=upstream-update-failure&per_page=100" \
  --jq '.[] | select(.title == "Upstream update needs manual attention") | .number' |
  while IFS= read -r issue; do
    gh issue close "$issue" --repo "$GITHUB_REPOSITORY" \
      --comment "Resolved automatically while publishing desktop release $VERSION."
  done
set -e

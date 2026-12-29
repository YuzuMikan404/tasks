#!/usr/bin/env bash
# A release directory is valid only if it contains exactly the manifest
# asset set for $VERSION, flat, non-empty, with matching checksums.
# Suffix matching previously let wrong-version and extra assets through.
set -euo pipefail

: "${VERSION:?VERSION is required}"
release_dir="${1:-release-files}"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release_manifest.sh
source "$script_dir/release_manifest.sh"

expected="$(release_assets "$VERSION" | LC_ALL=C sort)"
# Count every entry, including symlinks and special files: an extra
# symlink would otherwise be uploaded and poison the draft.
actual="$(
  find "$release_dir" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort
)"
nested="$(find "$release_dir" -mindepth 2 -print -quit)"
if [ -n "$nested" ]; then
  echo "::error::Release assets must be flat; found nested file: $nested"
  exit 1
fi
if [ "$actual" != "$expected" ]; then
  echo "::error::Release asset set does not match the manifest for $VERSION."
  diff <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") || true
  exit 1
fi

while IFS= read -r package; do
  asset="$release_dir/$package"
  if [ ! -s "$asset" ]; then
    echo "::error::Release asset is empty: $package"
    exit 1
  fi
  # The checksum file must name this exact package on its single line;
  # sha256sum --check alone would accept two swapped checksum files.
  checksum_line="$(tr -d '\r' < "$release_dir/$package.sha256")"
  case "$checksum_line" in
    *"  $package") ;;
    *) echo "::error::Checksum file for $package does not name it: $checksum_line"; exit 1 ;;
  esac
  if [ "$(wc -l < "$release_dir/$package.sha256")" -ne 1 ]; then
    echo "::error::Checksum file for $package must contain exactly one line."
    exit 1
  fi
  (cd "$release_dir" && sha256sum --check --quiet "$package.sha256")
done < <(release_packages "$VERSION")

bash "$script_dir/verify_appinstaller_assets.sh" \
  "$release_dir/tasks-org.appinstaller" \
  "$release_dir/tasks-org-arm64.appinstaller"

echo "Release asset set for $VERSION matches the manifest; checksums valid."

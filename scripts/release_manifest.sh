#!/usr/bin/env bash
# Single source of truth for the exact desktop release asset set.
# Sourced by prepare/promote/verify so the three can never drift apart.

# Package version as embedded in Conveyor asset names: 15.16 -> 15.16.0.
release_package_version() {
  local version="$1"
  case "$version" in
    *.*.*) printf '%s\n' "$version" ;;
    *) printf '%s.0\n' "$version" ;;
  esac
}

# The 15 packages of a complete release, one per line, without checksums.
release_packages() {
  local version="$1" pv
  pv="$(release_package_version "$version")"
  printf '%s\n' \
    "tasks-org-windows-x64-$version.msi" \
    "tasks-org-$pv-windows-amd64.zip" \
    "tasks-org-$pv-windows-aarch64.zip" \
    "tasks-org-$pv.x64.msix" \
    "tasks-org-$pv.arm64.msix" \
    "tasks-org.appinstaller" \
    "tasks-org-arm64.appinstaller" \
    "tasksorg-llc-tasks-org_${pv}_amd64.deb" \
    "tasksorg-llc-tasks-org_${pv}_arm64.deb" \
    "tasks-org-$pv-linux-amd64.tar.gz" \
    "tasks-org-$pv-linux-aarch64.tar.gz" \
    "tasks-org-linux-x86_64.AppImage" \
    "tasks-org-linux-x86_64.AppImage.zsync" \
    "tasks-org-linux-aarch64.AppImage" \
    "tasks-org-linux-aarch64.AppImage.zsync"
}

# Packages plus one .sha256 per package: the complete published set.
release_assets() {
  local package
  while IFS= read -r package; do
    printf '%s\n%s.sha256\n' "$package" "$package"
  done < <(release_packages "$1")
}

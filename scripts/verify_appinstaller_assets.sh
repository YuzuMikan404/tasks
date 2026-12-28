#!/usr/bin/env bash
# Verify App Installer manifests by content, not just by file name:
# XML parses, architecture matches the file, MainPackage Uri points at the
# exact MSIX asset of this release, and versions agree.
set -euo pipefail

: "${VERSION:?VERSION is required}"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=release_manifest.sh
source "$script_dir/release_manifest.sh"
pv="$(release_package_version "$VERSION")"

python3 - "$pv" "$@" <<'PY'
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

pv, *files = sys.argv[1:]
expected = {
    "tasks-org.appinstaller": ("x64", f"tasks-org-{pv}.x64.msix"),
    "tasks-org-arm64.appinstaller": ("arm64", f"tasks-org-{pv}.arm64.msix"),
}
names = {Path(f).name for f in files}
if names != set(expected):
    sys.exit(f"::error::Expected exactly {sorted(expected)}, found {sorted(names)}")
for file in files:
    name = Path(file).name
    arch, msix = expected[name]
    root = ET.parse(file).getroot()
    ns = {"ai": "http://schemas.microsoft.com/appx/appinstaller/2018"}
    prefix = "https://github.com/YuzuMikan404/tasks/releases/"
    if not root.get("Uri", "").startswith(prefix) or not root.get("Uri", "").endswith("/" + name):
        sys.exit(f"::error::{name}: AppInstaller Uri does not point at itself")
    if root.get("Version") != f"{pv}.0":
        sys.exit(f"::error::{name}: Version {root.get('Version')} != {pv}.0")
    main = root.find("ai:MainPackage", ns)
    if main is None:
        sys.exit(f"::error::{name}: no MainPackage")
    if main.get("ProcessorArchitecture") != arch:
        sys.exit(f"::error::{name}: architecture {main.get('ProcessorArchitecture')} != {arch}")
    if main.get("Version") != f"{pv}.0":
        sys.exit(f"::error::{name}: MainPackage Version {main.get('Version')} != {pv}.0")
    if not main.get("Name") or not main.get("Publisher"):
        sys.exit(f"::error::{name}: MainPackage Name/Publisher missing")
    if not main.get("Uri", "").startswith(prefix) or not main.get("Uri", "").endswith("/" + msix):
        sys.exit(f"::error::{name}: MainPackage Uri does not point at {msix}")
print("App Installer manifests verified.")
PY

#!/usr/bin/env python3
"""Fail unless every required desktop-fork patch is present in the candidate."""

from pathlib import Path
import sys

from resolve_upstream_conflicts import PATCH_MARKERS


REQUIRED_FILES = (
    "graphics/icon.ico",
    "desktopApp/src/desktopMain/kotlin/org/tasks/billing/GenericSubscriptionProvider.kt",
    "desktopApp/src/desktopMain/kotlin/org/tasks/update/WindowsAutoUpdater.kt",
)

REQUIRED_ABSENT_PATHS = (
    "composeApp",
    "kmp/src/commonMain/composeResources/values-in",
    "kmp/src/commonMain/composeResources/values-iw",
)

REQUIRED_MARKERS = {
    "desktopApp/src/desktopMain/kotlin/org/tasks/billing/GenericSubscriptionProvider.kt": (
        'sku = "desktop_generic"',
        "isTasksSubscription = false",
    ),
    "desktopApp/src/desktopMain/kotlin/org/tasks/update/WindowsAutoUpdater.kt": (
        "YuzuMikan404/tasks/releases/latest",
        '"msiexec.exe"',
        'listOf("pkexec", "dpkg", "-i", update.installer.absolutePath)',
        "downloadVerified(available.installerUrl, installer, expectedHash)",
        'installerAssetName(platform, arch, version)',
    ),
    "settings.gradle.kts": (
        'include(":desktopApp")',
    ),
}


def verify(repo: Path) -> list[str]:
    errors: list[str] = []
    for relative_path, markers in {**PATCH_MARKERS, **REQUIRED_MARKERS}.items():
        path = repo / relative_path
        try:
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeError) as error:
            errors.append(f"cannot read {relative_path}: {error}")
            continue
        for marker in markers:
            if marker not in text:
                errors.append(f"missing marker in {relative_path}: {marker}")
    for relative_path in REQUIRED_FILES:
        if not (repo / relative_path).is_file():
            errors.append(f"missing required file: {relative_path}")
    for relative_path in REQUIRED_ABSENT_PATHS:
        if (repo / relative_path).exists() or (repo / relative_path).is_symlink():
            errors.append(f"stale path must be absent: {relative_path}")
    return errors


def main() -> int:
    repo = Path(__file__).resolve().parent.parent
    errors = verify(repo)
    if errors:
        print("Desktop-fork patch verification failed:", file=sys.stderr)
        for error in errors:
            print(f"- {error}", file=sys.stderr)
        return 1
    print("All desktop-fork patch markers are present.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

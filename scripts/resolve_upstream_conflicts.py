#!/usr/bin/env python3
"""Reapply the small desktop-fork patch on top of an upstream release.

The fork delta is deliberately tiny and explicit. Every managed path must
exist in the upstream tree before anything is checked out: if upstream
renames a module or deletes a managed file again, this fails naming the
missing paths instead of dying inside a bulk ``git checkout`` pathspec
error (the 15.14-15.16 outage) or silently dropping a fork feature.
"""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory


MANAGED_PATHS = (
    "desktopApp/build.gradle.kts",
    "desktopApp/src/desktopMain/kotlin/main.kt",
    "desktopApp/src/desktopMain/kotlin/org/tasks/analytics/PostHogReporting.kt",
    "desktopApp/src/desktopMain/kotlin/org/tasks/di/DesktopModule.kt",
)

PATCH_MARKERS = {
    "desktopApp/build.gradle.kts": (
        'iconFile.set(project.file("../graphics/icon.ico"))',
        'upgradeUuid = "8f7f9a7e-4f73-4cb6-9f3d-37c2b3952f39"',
    ),
    "desktopApp/src/desktopMain/kotlin/main.kt": (
        "LockResult.HELD_BY_OTHER",
        "icon = painterResource(Res.drawable.ic_round_icon)",
        "checkDesktopUpdate(dataDir, platform())",
        "JOptionPane.YES_OPTION",
    ),
    "desktopApp/src/desktopMain/kotlin/org/tasks/analytics/PostHogReporting.kt": (
        "PostHog initialization failed",
        "Failed to close PostHog",
    ),
    "desktopApp/src/desktopMain/kotlin/org/tasks/di/DesktopModule.kt": (
        "single<SubscriptionProvider> { GenericSubscriptionProvider() }",
    ),
}

PATCH_FILE = Path(__file__).with_name("windows-fork.patch")
PATCH_MAIN_PATH = "desktopApp/src/desktopMain/kotlin/main.kt"
APPIMAGE_APPRUN_PATH = ".github/actions/appimage/AppRun"
SQLITE_NATIVES_SCRIPT_PATH = "desktopApp/build-sqlite-natives.sh"
# The Windows ARM64 `file` output spells the architecture both ways across
# versions; the check must accept both. Upstream fixed this in 15.16 with an
# ERE pattern, so accept any aarch64-windows check line naming both spellings
# and only rewrite the old single-spelling form.
SQLITE_ARM64_LINE = re.compile(
    r"^.*aarch64-windows-gnu.*windows_arm64.*sqliteJni\.dll.*$", re.MULTILINE
)
SQLITE_ARM64_CHECK_OLD = (
    'build aarch64-windows-gnu windows windows_arm64 sqliteJni.dll '
    '"PE32+ executable (DLL).*Aarch64"'
)
SQLITE_ARM64_CHECK_FIXED = (
    'build aarch64-windows-gnu windows windows_arm64 sqliteJni.dll '
    '"PE32+ executable.*(DLL).*\\(Aarch64\\|ARM64\\)"'
)


def patch_paths(text: str) -> set[str]:
    paths: set[str] = set()
    for line in text.splitlines():
        if not line.startswith("diff --git a/"):
            continue
        left, separator, right = line.removeprefix("diff --git ").partition(" b/")
        if not separator or not left.startswith("a/"):
            raise ValueError(f"malformed patch header: {line}")
        left_path = left.removeprefix("a/")
        if left_path != right:
            raise ValueError(f"renames are not supported in desktop fork patch: {line}")
        paths.add(left_path)
    return paths


def validate_patch(patch_file: Path = PATCH_FILE) -> None:
    text = patch_file.read_text(encoding="utf-8")
    actual = patch_paths(text)
    expected = set(MANAGED_PATHS)
    if actual != expected:
        missing = sorted(expected - actual)
        extra = sorted(actual - expected)
        details = []
        if missing:
            details.append(f"missing paths: {', '.join(missing)}")
        if extra:
            details.append(f"unexpected paths: {', '.join(extra)}")
        raise ValueError("Desktop fork patch path mismatch (" + "; ".join(details) + ")")


def run_git(*args: str) -> None:
    subprocess.run(("git", *args), check=True)


def git_output(*args: str) -> str:
    result = subprocess.run(
        ("git", *args),
        check=True,
        stdout=subprocess.PIPE,
        text=True,
        encoding="utf-8",
    )
    return result.stdout


def require_upstream_paths(upstream_ref: str) -> None:
    """Fail by name if upstream renamed/deleted anything the fork patches."""
    tree = set(git_output("ls-tree", "-r", "--name-only", upstream_ref).splitlines())
    required = (*MANAGED_PATHS, SQLITE_NATIVES_SCRIPT_PATH, "settings.gradle.kts")
    missing = [path for path in required if path not in tree]
    if missing:
        raise ValueError(
            "Upstream tree is missing fork-managed paths (module renamed or "
            "file deleted upstream; update MANAGED_PATHS and the patch): "
            + ", ".join(missing)
        )
    settings = git_output("show", f"{upstream_ref}:settings.gradle.kts")
    if 'include(":desktopApp")' not in settings:
        raise ValueError(
            "Upstream settings.gradle.kts no longer includes :desktopApp; "
            "the desktop module was renamed again."
        )


def remove_stale_module(upstream_ref: str) -> None:
    """Drop the pre-15.14 composeApp tree from the candidate.

    Upstream deleted that module; fork-modified files under it survive the
    merge as modify/delete conflicts and would silently leave the build.
    Their replacements live under desktopApp (managed patch + fork-only
    files). If upstream ever ships composeApp again, fail instead of
    deleting upstream code.
    """
    upstream_tree = git_output("ls-tree", "-r", "--name-only", upstream_ref)
    if any(path.startswith("composeApp/") for path in upstream_tree.splitlines()):
        raise ValueError(
            "Upstream ships composeApp again; refusing to delete it. "
            "Re-adjudicate the desktop module layout."
        )
    stale = sorted(set(git_output("ls-files", "--", "composeApp").splitlines()))
    if stale:
        print("Removing stale composeApp files: " + ", ".join(stale))
        run_git("rm", "-r", "-f", "--ignore-unmatch", "--", "composeApp")


def merge_ignore_rules(fork_content: str, upstream_content: str) -> str:
    lines = fork_content.splitlines()
    seen = set(lines)
    for line in upstream_content.splitlines():
        if line not in seen:
            lines.append(line)
            seen.add(line)
    return "\n".join(lines) + "\n"


def resolve_gitignore_conflict() -> None:
    if not git_output("ls-files", "-u", "--", ".gitignore").strip():
        return

    fork_content = git_output("show", ":2:.gitignore")
    upstream_content = git_output("show", ":3:.gitignore")
    Path(".gitignore").write_text(
        merge_ignore_rules(fork_content, upstream_content),
        encoding="utf-8",
        newline="\n",
    )
    run_git("add", "--", ".gitignore")


def resolve_appimage_apprun_conflict() -> None:
    if not git_output("ls-files", "-u", "--", APPIMAGE_APPRUN_PATH).strip():
        return

    run_git("checkout", "--theirs", "--", APPIMAGE_APPRUN_PATH)
    run_git("add", "--", APPIMAGE_APPRUN_PATH)
    run_git("update-index", "--chmod=+x", "--", APPIMAGE_APPRUN_PATH)


def fix_sqlite_arm64_check() -> None:
    path = Path(SQLITE_NATIVES_SCRIPT_PATH)
    text = path.read_text(encoding="utf-8")
    lines = SQLITE_ARM64_LINE.findall(text)
    if len(lines) != 1:
        raise ValueError(
            f"Expected exactly one Windows ARM64 SQLite check, found {len(lines)}."
        )
    line = lines[0]
    if "Aarch64" in line and "ARM64" in line:
        return  # Upstream already accepts both spellings; nothing to rewrite.
    if SQLITE_ARM64_CHECK_OLD not in text:
        raise ValueError(f"Unrecognized ARM64 check in SQLite native build script: {line}")
    path.write_text(
        text.replace(SQLITE_ARM64_CHECK_OLD, SQLITE_ARM64_CHECK_FIXED),
        encoding="utf-8",
        newline="\n",
    )
    run_git("add", "--", SQLITE_NATIVES_SCRIPT_PATH)


def resolve_patch_main_conflict() -> None:
    base_content = git_output("show", f":1:{PATCH_MAIN_PATH}")
    upstream_content = git_output("show", f":2:{PATCH_MAIN_PATH}")
    fork_content = git_output("show", f":3:{PATCH_MAIN_PATH}")
    Path(PATCH_MAIN_PATH).write_text(upstream_content, encoding="utf-8", newline="\n")

    with TemporaryDirectory() as directory:
        base_file = Path(directory, "base.kt")
        fork_file = Path(directory, "fork.kt")
        base_file.write_text(base_content, encoding="utf-8", newline="\n")
        fork_file.write_text(fork_content, encoding="utf-8", newline="\n")
        subprocess.run(
            (
                "git",
                "merge-file",
                "--ours",
                PATCH_MAIN_PATH,
                str(base_file),
                str(fork_file),
            ),
            check=True,
        )

    run_git("add", "--", PATCH_MAIN_PATH)


def apply_windows_fork_patch() -> None:
    result = subprocess.run(
        ("git", "apply", "--3way", "--index", PATCH_FILE.as_posix()),
        check=False,
    )
    if result.returncode == 0:
        return

    conflicts = git_output("diff", "--name-only", "--diff-filter=U").splitlines()
    if conflicts != [PATCH_MAIN_PATH]:
        raise subprocess.CalledProcessError(result.returncode, result.args)

    resolve_patch_main_conflict()
    remaining = git_output("diff", "--name-only", "--diff-filter=U").splitlines()
    if remaining:
        raise ValueError(f"Unresolved patch conflicts remain: {', '.join(remaining)}")


def reapply(upstream_ref: str) -> None:
    validate_patch()
    require_upstream_paths(upstream_ref)
    resolve_appimage_apprun_conflict()
    resolve_gitignore_conflict()
    run_git("checkout", upstream_ref, "--", *MANAGED_PATHS)
    apply_windows_fork_patch()
    fix_sqlite_arm64_check()
    remove_stale_module(upstream_ref)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--upstream-ref", required=True)
    args = parser.parse_args(argv)

    try:
        reapply(args.upstream_ref)
    except (OSError, UnicodeError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Could not reapply desktop fork patch: {error}", file=sys.stderr)
        return 1

    print(f"Reapplied desktop fork patch on {args.upstream_ref}.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

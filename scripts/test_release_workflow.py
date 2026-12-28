import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


REPO = Path(__file__).resolve().parent.parent

APPINSTALLER = """<?xml version="1.0" encoding="utf-8"?>
<AppInstaller xmlns="http://schemas.microsoft.com/appx/appinstaller/2018" Version="{pv}.0" Uri="https://github.com/YuzuMikan404/tasks/releases/latest/download/{name}">
    <MainPackage Name="TasksOrg" Publisher="CN=Tasks.org" Version="{pv}.0"
            ProcessorArchitecture="{arch}"
            Uri="https://github.com/YuzuMikan404/tasks/releases/latest/download/{msix}" />
    <UpdateSettings><AutomaticBackgroundTask /></UpdateSettings>
</AppInstaller>
"""


def manifest_packages(version="15.16"):
    pv = version + ".0"
    return (
        f"tasks-org-windows-x64-{version}.msi",
        f"tasks-org-{pv}-windows-amd64.zip",
        f"tasks-org-{pv}-windows-aarch64.zip",
        f"tasks-org-{pv}.x64.msix",
        f"tasks-org-{pv}.arm64.msix",
        "tasks-org.appinstaller",
        "tasks-org-arm64.appinstaller",
        f"tasksorg-llc-tasks-org_{pv}_amd64.deb",
        f"tasksorg-llc-tasks-org_{pv}_arm64.deb",
        f"tasks-org-{pv}-linux-amd64.tar.gz",
        f"tasks-org-{pv}-linux-aarch64.tar.gz",
        "tasks-org-linux-x86_64.AppImage",
        "tasks-org-linux-x86_64.AppImage.zsync",
        "tasks-org-linux-aarch64.AppImage",
        "tasks-org-linux-aarch64.AppImage.zsync",
    )


class ReleaseWorkflowSafetyTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow = (REPO / ".github/workflows/upstream-auto-release.yml").read_text(encoding="utf-8")
        cls.manual_workflow = (REPO / ".github/workflows/windows-release.yml").read_text(encoding="utf-8")
        cls.prepare = (REPO / "scripts/prepare_upstream_release.sh").read_text(encoding="utf-8")
        cls.promote = (REPO / "scripts/promote_windows_release.sh").read_text(encoding="utf-8")
        cls.jdk_action = (REPO / ".github/actions/setup-project-jdk/action.yml").read_text(encoding="utf-8")
        cls.resolve_upstream = (REPO / "scripts/resolve_upstream_release.sh").read_text(encoding="utf-8")
        cls.report = (REPO / "scripts/report_upstream_failure.sh").read_text(encoding="utf-8")
        cls.read_jdk_version = REPO / "scripts/read_jdk_version.sh"

    @staticmethod
    def bash_executable():
        bash = shutil.which("bash")
        if bash:
            return bash
        git_exec_path = subprocess.run(
            ("git", "--exec-path"), check=True, stdout=subprocess.PIPE,
            text=True, encoding="utf-8",
        ).stdout.strip()
        for parent in Path(git_exec_path).parents:
            for relative in ("bin/bash.exe", "usr/bin/bash.exe"):
                candidate = parent / relative
                if candidate.is_file():
                    return str(candidate)
        raise unittest.SkipTest("Bash is required for release script integration tests.")

    @classmethod
    def run_jdk_parser(cls, catalog):
        return subprocess.run(
            (cls.bash_executable(), str(cls.read_jdk_version)),
            input=catalog, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8",
        )

    def run_script(self, script, *args, env=None, cwd=None):
        full_env = os.environ.copy()
        if env:
            full_env.update(env)
        return subprocess.run(
            (self.bash_executable(), str(REPO / "scripts" / script), *args),
            cwd=cwd, env=full_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8",
        )

    # --- structure / rename regression -------------------------------------

    def test_no_stale_composeapp_references_in_automation(self):
        # The 15.14 module rename broke every hardcoded composeApp path.
        # Automation must never reference the old module again.
        paths = [
            ".github/workflows/upstream-auto-release.yml",
            ".github/workflows/windows-release.yml",
            ".github/workflows/check.yml",
            "scripts/update-upstream.ps1",
        ]
        paths += [str(p.relative_to(REPO)) for p in (REPO / ".github/actions").glob("*/action.yml")]
        for relative in paths:
            with self.subTest(path=relative):
                self.assertNotIn("composeApp", (REPO / relative).read_text(encoding="utf-8"))

    def test_publish_requires_the_complete_build_matrix(self):
        for job in ("windows", "windows_bundle", "linux", "appimage"):
            self.assertIn(f"needs.{job}.result == 'success'", self.workflow)
        self.assertNotIn("needs.macos", self.workflow)
        self.assertNotIn("  macos:", self.workflow)
        self.assertIn("verify_desktop_release_artifacts.sh\" release-files", self.promote)

    def test_windows_and_linux_automatic_release_preserves_manual_macos_builds(self):
        for workflow in (self.workflow, self.manual_workflow):
            self.assertIn('find desktopApp/output -type f -name "$APPINSTALLER_PATTERN"', workflow)
            self.assertIn("working-directory: desktopApp", workflow)
            self.assertIn("shared-desktop-jar", workflow)
            self.assertIn("CONVEYOR_AGREE_TO_LICENSE", workflow)
        self.assertIn("unnotarized-mac-zip", self.manual_workflow)
        self.assertNotIn("unnotarized-mac-zip", self.workflow)

    def test_permissions_are_least_privilege_and_credentials_not_persisted(self):
        for workflow in (self.workflow, self.manual_workflow):
            self.assertIn("permissions:\n  contents: read", workflow)
            checkouts = workflow.count("uses: actions/checkout@")
            self.assertEqual(workflow.count("persist-credentials: false"), checkouts)
        # Build jobs must not hold write tokens; only prepare/maintenance/
        # publish/report may write.
        self.assertEqual(self.workflow.count("contents: write"), 4)
        self.assertEqual(self.manual_workflow.count("contents: write"), 1)
        self.assertIn("group: desktop-release", self.workflow)
        self.assertIn("group: desktop-release", self.manual_workflow)

    def test_candidate_is_checked_out_by_sha_not_mutable_branch(self):
        self.assertNotIn("ref: ${{ needs.prepare.outputs.candidate_branch }}", self.workflow)
        self.assertIn("ref: ${{ needs.prepare.outputs.candidate_sha }}", self.workflow)
        self.assertIn("version.properties", self.workflow)

    def test_conveyor_release_builds_require_a_persistent_signing_key(self):
        for workflow, expected_builds in ((self.workflow, 2), (self.manual_workflow, 3)):
            self.assertEqual(
                workflow.count("SIGNING_KEY: ${{ secrets.CONVEYOR_SIGNING_KEY }}"),
                expected_builds,
            )

    def test_conveyor_installation_is_shared_and_cached(self):
        install_action = (REPO / ".github/actions/install-conveyor/action.yml").read_text(encoding="utf-8")
        self.assertIn("desktopApp/conveyor.conf", install_action)
        self.assertNotIn(".github/actions/setup-gradle", install_action)
        # Unused composite actions were deleted instead of maintained.
        self.assertFalse((REPO / ".github/actions/desktop-jar").exists())
        self.assertFalse((REPO / ".github/actions/setup-fastlane").exists())
        setup_gradle = (REPO / ".github/actions/setup-gradle/action.yml").read_text(encoding="utf-8")
        self.assertIn("setup-project-jdk", setup_gradle)
        self.assertNotIn("java-version: '25'", setup_gradle)
        for workflow, expected in ((self.workflow, 2), (self.manual_workflow, 3)):
            self.assertEqual(workflow.count("uses: ./.github/actions/install-conveyor"), expected)
            self.assertEqual(workflow.count("uses: ./.github/actions/save-conveyor-linker-jdk"), expected)

    def test_release_jobs_build_and_share_sqlite_natives(self):
        for workflow in (self.workflow, self.manual_workflow):
            self.assertIn("desktopApp/build-sqlite-natives.sh", workflow)
            self.assertIn(":desktopApp:packageMsi", workflow)
            jar_line = next(line for line in workflow.splitlines() if ":desktopApp:desktopJar" in line)
            self.assertIn("-PsqliteNatives=", jar_line)
            self.assertIn("sqliteJni.dll", workflow)

    def test_desktop_tests_run_on_linux_not_windows(self):
        self.assertIn("env -u GH_TOKEN ./gradlew :desktopApp:desktopTest", self.prepare)
        self.assertIn("run: ./gradlew :desktopApp:desktopTest --console=plain", self.manual_workflow)
        windows_job = self.manual_workflow[
            self.manual_workflow.index("  windows:"):self.manual_workflow.index("  desktop_jar:")
        ]
        self.assertNotIn("desktopTest", windows_job)

    # --- manifest / artifact verification -----------------------------------

    def test_manifest_is_the_single_asset_source(self):
        result = subprocess.run(
            (self.bash_executable(), "-c",
             'source "$1"; release_packages 15.16', "bash",
             str(REPO / "scripts/release_manifest.sh")),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(tuple(result.stdout.splitlines()), manifest_packages())
        for script in ("prepare_upstream_release.sh", "promote_windows_release.sh",
                       "verify_desktop_release_artifacts.sh"):
            self.assertIn("release_manifest.sh",
                          (REPO / "scripts" / script).read_text(encoding="utf-8"))

    def write_release_dir(self, release_dir, version="15.16"):
        pv = version + ".0"
        for name in manifest_packages(version):
            asset = release_dir / name
            if name == "tasks-org.appinstaller":
                asset.write_text(APPINSTALLER.format(
                    pv=pv, name=name, arch="x64", msix=f"tasks-org-{pv}.x64.msix"))
            elif name == "tasks-org-arm64.appinstaller":
                asset.write_text(APPINSTALLER.format(
                    pv=pv, name=name, arch="arm64", msix=f"tasks-org-{pv}.arm64.msix"))
            else:
                asset.write_bytes(name.encode("ascii"))
            checksum = f"{hashlib.sha256(asset.read_bytes()).hexdigest()}  {name}\n"
            (release_dir / f"{name}.sha256").write_text(checksum)

    def test_artifact_verifier_requires_exact_manifest_set(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            release_dir = Path(temp_dir)
            self.write_release_dir(release_dir)
            env = {"VERSION": "15.16"}
            valid = self.run_script("verify_desktop_release_artifacts.sh",
                                    str(release_dir), env=env, cwd=temp_dir)
            self.assertEqual(valid.returncode, 0, valid.stderr)

            # Wrong version must not pass on suffixes.
            wrong = self.run_script("verify_desktop_release_artifacts.sh",
                                    str(release_dir), env={"VERSION": "15.17"})
            self.assertNotEqual(wrong.returncode, 0)

            # Extra asset (e.g. a stray macOS zip) must not pass.
            (release_dir / "tasks-org-15.16.0-mac-amd64.zip").write_bytes(b"mac")
            extra = self.run_script("verify_desktop_release_artifacts.sh",
                                    str(release_dir), env=env)
            self.assertNotEqual(extra.returncode, 0)
            (release_dir / "tasks-org-15.16.0-mac-amd64.zip").unlink()

            # Nested assets must not pass; upload is flat.
            nested = release_dir / "appimage"
            nested.mkdir()
            name = "tasks-org-linux-x86_64.AppImage"
            (release_dir / name).rename(nested / name)
            nested_result = self.run_script("verify_desktop_release_artifacts.sh",
                                            str(release_dir), env=env)
            self.assertNotEqual(nested_result.returncode, 0)
            (nested / name).rename(release_dir / name)
            nested.rmdir()

            # Tampered package must fail its checksum.
            (release_dir / manifest_packages()[0]).write_bytes(b"tampered")
            tampered = self.run_script("verify_desktop_release_artifacts.sh",
                                       str(release_dir), env=env)
            self.assertNotEqual(tampered.returncode, 0)

    def test_appinstaller_validation_reads_content(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            release_dir = Path(temp_dir)
            self.write_release_dir(release_dir)
            env = {"VERSION": "15.16"}
            ok = self.run_script(
                "verify_appinstaller_assets.sh",
                str(release_dir / "tasks-org.appinstaller"),
                str(release_dir / "tasks-org-arm64.appinstaller"), env=env)
            self.assertEqual(ok.returncode, 0, ok.stderr)

            # Swapped architecture content must fail even with right names.
            x64 = release_dir / "tasks-org.appinstaller"
            arm = release_dir / "tasks-org-arm64.appinstaller"
            x64_text, arm_text = x64.read_text(), arm.read_text()
            x64.write_text(arm_text)
            arm.write_text(x64_text)
            swapped = self.run_script(
                "verify_appinstaller_assets.sh", str(x64), str(arm), env=env)
            self.assertNotEqual(swapped.returncode, 0)

    # --- prepare / promote state machines -----------------------------------

    def test_prepare_never_pushes_main_and_uses_lease(self):
        self.assertNotIn("refs/heads/main", self.prepare)
        self.assertIn("--force-with-lease", self.prepare)
        self.assertIn('candidate_branch="automation/upstream-$latest"', self.prepare)

    def test_prepare_fails_closed_on_unknown_conflicts_and_invariants(self):
        self.assertIn("unknown_conflicts", self.prepare)
        self.assertIn("git merge --abort", self.prepare)
        self.assertIn("Candidate does not contain upstream tag", self.prepare)
        self.assertIn("outside the fork allowlist", self.prepare)
        self.assertIn("composeApp residue", self.prepare)
        self.assertIn("JDK mismatch", self.prepare)
        # Candidate-tree tests, not only pre-merge tests.
        self.assertGreaterEqual(self.prepare.count("env -u GH_TOKEN python3 -m unittest discover"), 2)

    def test_prepare_restores_only_fork_owned_automation(self):
        self.assertIn("git checkout \"$fork_head\" -- .github/workflows", self.prepare)
        self.assertIn("Candidate workflow set is not the fork-owned set", self.prepare)
        self.assertIn("fork-readme-header.md", self.prepare)
        self.assertNotIn("git checkout \"$fork_head\" -- .gitattributes .github/actions/setup-project-jdk .github/workflows README.md", self.prepare)

    def test_promote_is_draft_then_promote_then_publish(self):
        draft = self.promote.index("-F draft=true")
        verify = self.promote.index("asset set does not match the manifest after upload")
        push = self.promote.index('"$candidate:refs/heads/main"')
        publish = self.promote.index("-F draft=false", push)
        self.assertLess(draft, verify)
        self.assertLess(verify, push)
        self.assertLess(push, publish)
        self.assertIn("refusing to overwrite it", self.promote)
        self.assertIn("refusing to clobber", self.promote)

    def test_superseded_candidate_fails_visibly(self):
        self.assertIn("candidate is superseded", self.promote)
        stale = self.promote[self.promote.index("candidate is superseded"):]
        self.assertIn("exit 1", stale[:400])

    def test_failure_report_is_one_labelled_issue(self):
        self.assertIn("upstream-update-failure", self.report)
        self.assertIn("--add-assignee", self.report)
        self.assertNotIn("|| true", self.report.split("existing_json")[1].split("\n")[0])
        self.assertIn("keepalive.sh", self.workflow)
        keepalive = (REPO / "scripts/keepalive.sh").read_text(encoding="utf-8")
        self.assertIn("45", keepalive)

    def test_manual_publish_validates_tag_and_never_clobbers(self):
        self.assertIn("does not match upstream-version marker", self.manual_workflow)
        self.assertIn("refusing to overwrite it", self.manual_workflow)
        self.assertNotIn("--clobber", self.manual_workflow)
        self.assertIn("verify_windows_fork_patches.py", self.manual_workflow)

    def test_release_scripts_and_patches_keep_lf_line_endings(self):
        result = subprocess.run(
            ("git", "check-attr", "eol", "--",
             "scripts/windows-fork.patch", "scripts/fetch",
             "scripts/release_manifest.sh", "scripts/keepalive.sh"),
            cwd=REPO, check=True, stdout=subprocess.PIPE, text=True, encoding="utf-8",
        )
        for name in ("windows-fork.patch", "fetch", "release_manifest.sh", "keepalive.sh"):
            self.assertIn(f"scripts/{name}: eol: lf", result.stdout)

    # --- JDK / upstream resolution -------------------------------------------

    def test_build_workflows_use_upstream_jdk_version(self):
        for workflow in (self.workflow, self.manual_workflow):
            self.assertNotIn("java-version: \"25\"", workflow)
            self.assertNotIn("java-version: '25'", workflow)
        self.assertIn("./.github/actions/setup-project-jdk", self.manual_workflow)
        self.assertIn("steps.upstream.outputs.jdk_version", self.workflow)
        self.assertIn("gradle/libs.versions.toml", self.jdk_action)
        self.assertIn("UPSTREAM_TAG_REF_SHA", self.prepare)
        self.assertIn("Refusing to downgrade upstream", self.prepare)

    def test_jdk_parser_reads_versions_section_only(self):
        for catalog, expected in (
            ('[versions]\njdk = "25"\n', "25"),
            ('[versions]\n  jdk = 21 # catalog comment\r\n', "21"),
            ('[libraries]\njdk = "99"\n[versions]\njdk = "25"\n', "25"),
        ):
            with self.subTest(catalog=catalog):
                result = self.run_jdk_parser(catalog)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)
        for catalog in (
            "",
            'jdk = "25"\n',
            '[versions]\njdk = "25"\njdk = "26"\n',
            '[versions]\njdk = "0"\n',
            '[versions]\njdk = "25.0"\n',
            '[versions]\njdk = { version = 25 }\n',
        ):
            with self.subTest(catalog=catalog):
                result = self.run_jdk_parser(catalog)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")

    def test_upstream_resolver_selects_latest_numeric_tag_and_checks_tag_object(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            remote = root / "upstream.git"
            seed = root / "seed"
            work = root / "work"
            output = root / "github-output"
            output.touch()

            def git(cwd, *args):
                return subprocess.run(("git", *args), cwd=cwd, check=True,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                      text=True, encoding="utf-8")

            subprocess.run(("git", "init", "--bare", str(remote)), check=True, capture_output=True)
            subprocess.run(("git", "init", str(seed)), check=True, capture_output=True)
            git(seed, "config", "user.name", "test")
            git(seed, "config", "user.email", "test@example.com")
            (seed / "gradle").mkdir()
            catalog = seed / "gradle/libs.versions.toml"
            catalog.write_text('[versions]\njdk = "21"\n', encoding="utf-8")
            git(seed, "add", ".")
            git(seed, "commit", "-m", "release 15.12")
            git(seed, "tag", "15.12")

            catalog.write_text('[versions]\njdk = "25" # latest toolchain\n', encoding="utf-8")
            git(seed, "add", ".")
            git(seed, "commit", "-m", "release 15.13")
            git(seed, "tag", "-a", "15.13", "-m", "annotated release")
            git(seed, "tag", "15.14-beta01")
            git(seed, "push", str(remote),
                "refs/tags/15.12", "refs/tags/15.13", "refs/tags/15.14-beta01")

            subprocess.run(("git", "init", str(work)), check=True, capture_output=True)
            git(work, "config", "user.name", "test")
            git(work, "config", "user.email", "test@example.com")
            (work / "base.txt").write_text("base\n", encoding="utf-8")
            git(work, "add", ".")
            git(work, "commit", "-m", "base")
            git(work, "remote", "add", "upstream", str(remote))

            env = {"GITHUB_OUTPUT": str(output), "UPSTREAM_REMOTE_URL": str(remote)}
            result = self.run_script("resolve_upstream_release.sh", env=env, cwd=work)
            self.assertEqual(result.returncode, 0, result.stderr)
            outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual(outputs["version"], "15.13")
            self.assertEqual(outputs["jdk_version"], "25")

            # A newer release tag in an unsupported format fails loudly.
            git(seed, "tag", "v15.14")
            git(seed, "push", str(remote), "refs/tags/v15.14")
            failed_output = root / "failed-output"
            failed_output.touch()
            env["GITHUB_OUTPUT"] = str(failed_output)
            result = self.run_script("resolve_upstream_release.sh", env=env, cwd=work)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unsupported format", result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()

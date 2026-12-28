"""Promote state-machine integration test with a fake gh.

The fake deliberately does NOT implement releases/tags/<tag>: draft
releases are invisible there and have no git tag, which is exactly the
defect that made the first publish fail after creating the draft.
"""
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_release_workflow import APPINSTALLER, manifest_packages

REPO = Path(__file__).resolve().parent.parent

FAKE_GH = r'''
import hashlib, json, os, sys
from pathlib import Path
from urllib.parse import urlparse, parse_qs

state_path = Path(os.environ["FAKE_GH_STATE"])
state = json.loads(state_path.read_text()) if state_path.exists() else {"releases": [], "next_id": 1}
args = sys.argv[1:]

def save():
    state_path.write_text(json.dumps(state))

def find(rid):
    return next(r for r in state["releases"] if r["id"] == int(rid))

if args[:2] == ["issue", "close"]:
    sys.exit(0)
assert args[0] == "api", args
args = args[1:]
method = "GET"
fields = {}
jq = None
input_file = None
i = 0
positional = []
while i < len(args):
    a = args[i]
    if a == "--paginate":
        i += 1
    elif a == "-X":
        method = args[i+1]; i += 2
    elif a in ("-f", "-F"):
        k, _, v = args[i+1].partition("=")
        fields[k] = (v == "true") if a == "-F" and v in ("true", "false") else v
        i += 2
    elif a == "--jq":
        jq = args[i+1]; i += 2
    elif a == "--input":
        input_file = args[i+1]; i += 2
    elif a == "-H":
        i += 2
    else:
        positional.append(a); i += 1
endpoint = positional[0]

if "releases/tags/" in endpoint:
    print("gh: Not Found (HTTP 404)", file=sys.stderr); sys.exit(1)
if endpoint.startswith("https://uploads.github.com/"):
    rid = int(urlparse(endpoint).path.split("/")[-2])
    name = parse_qs(urlparse(endpoint).query)["name"][0]
    data = Path(input_file).read_bytes()
    rel = find(rid)
    rel["assets"] = [a for a in rel["assets"] if a["name"] != name]
    rel["assets"].append({
        "id": state["next_id"], "name": name, "state": "uploaded",
        "size": len(data), "digest": "sha256:" + hashlib.sha256(data).hexdigest(),
    })
    state["next_id"] += 1
    save(); print("{}"); sys.exit(0)
parts = endpoint.split("?")[0].split("/")
# repos/OWNER/REPO/...
rest = parts[3:]
if rest == ["releases"] and method == "GET":
    if os.environ.get("FAKE_GH_FAIL_LIST"):
        print("gh: Service Unavailable (HTTP 503)", file=sys.stderr); sys.exit(1)
    print(json.dumps(state["releases"])); sys.exit(0)
if rest == ["releases", "latest"] and method == "GET":
    published = [r for r in state["releases"] if not r["draft"]]
    latest = next((r for r in published if r.get("latest")), None)
    if latest is None:
        print("gh: Not Found (HTTP 404)", file=sys.stderr); sys.exit(1)
    print(latest["tag_name"] if jq == ".tag_name" else json.dumps(latest)); sys.exit(0)
if rest == ["releases"] and method == "POST":
    rel = {
        "id": state["next_id"], "tag_name": fields["tag_name"],
        "target_commitish": fields["target_commitish"],
        "name": fields.get("name"), "body": fields.get("body"),
        "draft": fields.get("draft", False), "prerelease": False, "assets": [],
    }
    state["next_id"] += 1
    state["releases"].append(rel)
    save(); print(json.dumps(rel)); sys.exit(0)
if rest[:1] == ["releases"] and len(rest) == 2 and rest[1].isdigit():
    rel = find(rest[1])
    if method == "DELETE":
        state["releases"].remove(rel); save(); sys.exit(0)
    if method == "PATCH":
        for k in ("name", "body", "draft", "prerelease"):
            if k in fields:
                rel[k] = fields[k]
        if "make_latest" in fields:
            if fields["make_latest"] == "true":
                for other in state["releases"]:
                    other["latest"] = False
                rel["latest"] = True
            elif not rel.get("latest"):
                pass
        elif not rel["draft"]:
            # API default: publishing makes it latest.
            for other in state["releases"]:
                other["latest"] = False
            rel["latest"] = True
        save()
    print(json.dumps(rel)); sys.exit(0)
if rest[:2] == ["releases", "assets"] and method == "DELETE":
    for rel in state["releases"]:
        rel["assets"] = [a for a in rel["assets"] if a["id"] != int(rest[2])]
    save(); sys.exit(0)
if rest[:2] == ["git", "ref"]:
    published = [r for r in state["releases"] if not r["draft"]]
    if not published:
        print("gh: Not Found (HTTP 404)", file=sys.stderr); sys.exit(1)
    print(published[0]["target_commitish"] if jq.endswith(".object.sha") else "commit")
    sys.exit(0)
if rest and rest[0] == "issues":
    print("[]"); sys.exit(0)
print(f"fake gh: unhandled {method} {endpoint}", file=sys.stderr); sys.exit(1)
'''


class PromoteFakeGhTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.root = root
        self.origin = root / "origin.git"
        self.work = root / "work"
        subprocess.run(("git", "init", "--bare", "-q", str(self.origin)), check=True)
        subprocess.run(("git", "init", "-q", "-b", "main", str(self.work)), check=True)
        self.git("config", "user.name", "test")
        self.git("config", "user.email", "test@example.com")
        (self.work / ".github").mkdir()
        (self.work / ".github/upstream-version").write_text("15.16\n")
        self.git("add", ".")
        self.git("commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD").stdout.strip()
        (self.work / "candidate.txt").write_text("candidate\n")
        self.git("add", ".")
        self.git("commit", "-qm", "candidate")
        self.candidate = self.git("rev-parse", "HEAD").stdout.strip()
        self.git("remote", "add", "origin", str(self.origin))
        self.git("push", "-q", "origin", f"{self.base}:refs/heads/main")
        self.git("push", "-q", "origin", "HEAD:refs/heads/automation/upstream-15.16")

        release_dir = self.work / "release-files"
        release_dir.mkdir()
        pv = "15.16.0"
        for name in manifest_packages("15.16"):
            asset = release_dir / name
            if name == "tasks-org.appinstaller":
                asset.write_text(APPINSTALLER.format(
                    pv=pv, name=name, arch="x64", msix=f"tasks-org-{pv}.x64.msix"))
            elif name == "tasks-org-arm64.appinstaller":
                asset.write_text(APPINSTALLER.format(
                    pv=pv, name=name, arch="arm64", msix=f"tasks-org-{pv}.arm64.msix"))
            else:
                asset.write_bytes(name.encode())
            digest = hashlib.sha256(asset.read_bytes()).hexdigest()
            (release_dir / f"{name}.sha256").write_text(f"{digest}  {name}\n")

        bin_dir = root / "bin"
        bin_dir.mkdir()
        fake = bin_dir / "gh"
        fake.write_text("#!/usr/bin/env python3\n" + FAKE_GH)
        fake.chmod(0o755)
        self.state = root / "state.json"
        self.env = os.environ.copy()
        self.env.update({
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "FAKE_GH_STATE": str(self.state),
            "VERSION": "15.16",
            "GITHUB_REPOSITORY": "YuzuMikan404/tasks",
            "EXPECTED_BASE": self.base,
            "EXPECTED_CANDIDATE": self.candidate,
            "CANDIDATE_BRANCH": "automation/upstream-15.16",
        })
        self.env.pop("GH_TOKEN", None)

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args):
        return subprocess.run(
            ("git", *args), cwd=self.work, check=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def promote(self):
        return subprocess.run(
            ("bash", str(REPO / "scripts/promote_windows_release.sh")),
            cwd=self.work, env=self.env,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def releases(self):
        return json.loads(self.state.read_text())["releases"]

    def test_first_publish_draft_readback_and_rerun(self):
        result = self.promote()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        (release,) = self.releases()
        self.assertFalse(release["draft"])
        self.assertEqual(len(release["assets"]), 30)
        main = subprocess.run(
            ("git", "rev-parse", "refs/heads/main"), cwd=self.origin,
            check=True, stdout=subprocess.PIPE, text=True).stdout.strip()
        self.assertEqual(main, self.candidate)
        # Re-run after publish: no clobber, still success.
        result = self.promote()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        (release,) = self.releases()
        self.assertEqual(len(release["assets"]), 30)

    def test_stale_draft_is_recreated(self):
        self.state.write_text(json.dumps({
            "next_id": 100,
            "releases": [{
                "id": 99, "tag_name": "windows-v15.16",
                "target_commitish": "0" * 40, "name": "old", "body": "",
                "draft": True, "prerelease": False,
                "assets": [{"id": 98, "name": "foreign.bin", "state": "uploaded",
                            "size": 3, "digest": "sha256:" + "0" * 64}],
            }],
        }))
        result = self.promote()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        (release,) = self.releases()
        self.assertEqual(release["target_commitish"], self.candidate)
        self.assertFalse(release["draft"])
        self.assertEqual(len(release["assets"]), 30)


    def test_published_incomplete_release_is_completed_not_clobbered(self):
        # Publish once, then remove one asset and corrupt one checksum in
        # the fake state: re-running must add/repair, not refuse forever.
        self.assertEqual(self.promote().returncode, 0)
        state = json.loads(self.state.read_text())
        assets = state["releases"][0]["assets"]
        removed = assets.pop()
        checksum = next(a for a in assets if a["name"].endswith(".sha256"))
        checksum["digest"] = "sha256:" + "0" * 64
        self.state.write_text(json.dumps(state))
        result = self.promote()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        (release,) = self.releases()
        self.assertEqual(len(release["assets"]), 30)
        self.assertIn(removed["name"], [a["name"] for a in release["assets"]])

    def test_published_differing_package_is_refused(self):
        self.assertEqual(self.promote().returncode, 0)
        state = json.loads(self.state.read_text())
        package = next(a for a in state["releases"][0]["assets"]
                       if a["name"].endswith(".msi"))
        package["digest"] = "sha256:" + "1" * 64
        self.state.write_text(json.dumps(state))
        result = self.promote()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to clobber", result.stdout + result.stderr)


    def test_release_list_api_failure_creates_no_duplicate(self):
        self.env["FAKE_GH_FAIL_LIST"] = "1"
        result = self.promote()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.state.exists() and self.releases())

    def test_missing_package_is_added_to_published_release(self):
        self.assertEqual(self.promote().returncode, 0)
        state = json.loads(self.state.read_text())
        assets = state["releases"][0]["assets"]
        removed = next(a for a in assets if a["name"].endswith(".msi"))
        assets.remove(removed)
        self.state.write_text(json.dumps(state))
        result = self.promote()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        (release,) = self.releases()
        self.assertEqual(len(release["assets"]), 30)
        self.assertIn(removed["name"], [a["name"] for a in release["assets"]])

    def test_normalize_does_not_move_latest_backwards(self):
        self.assertEqual(self.promote().returncode, 0)
        state = json.loads(self.state.read_text())
        state["releases"].append({
            "id": 500, "tag_name": "windows-v15.17",
            "target_commitish": self.candidate, "name": "newer", "body": "",
            "draft": False, "prerelease": False, "latest": True, "assets": [],
        })
        state["releases"][0]["latest"] = False
        self.state.write_text(json.dumps(state))
        result = subprocess.run(
            ("bash", str(REPO / "scripts/promote_windows_release.sh"),
             "--normalize-only"),
            cwd=self.work, env=self.env,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        by_tag = {r["tag_name"]: r for r in self.releases()}
        self.assertTrue(by_tag["windows-v15.17"]["latest"])
        self.assertFalse(by_tag["windows-v15.16"].get("latest"))


if __name__ == "__main__":
    unittest.main()

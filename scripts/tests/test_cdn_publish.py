from __future__ import annotations

import contextlib
import hashlib
import http.server
import io
import json
import os
import shutil
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
import urllib.parse
import zipfile
from pathlib import Path
from unittest import mock

from scripts import cdn_publish as cdn

ROOT = Path(__file__).resolve().parents[2]
METACODE_ONLY_FILES = (
    "styles.css",
    "changelog.html",
    "changelog.json",
    "install.sh",
    "install.ps1",
    "install.txt",
    "manifest.json",
    "manifest-0.3.json",
    "legacy/0.2.33/install.sh",
    "legacy/0.2.33/install.ps1",
    "legacy/0.2.33/install.txt",
    "schemas/metacode-artifact-manifest.v1.schema.json",
)

VERSION = "0.18.2"
PREVIOUS = "0.18.1"
CI_PUBLISHED = "2026-12-10"
PUBLISHED_AT = "2026-12-11T09:30:00Z"
COMMIT = "0123456789abcdef0123456789abcdef01234567"
RUN_ID = "4242"
ENV_ID = cdn.ENV_ID
READ_ONLY_GH = {("api",), ("run", "list"), ("run", "download"), ("release", "download")}
GIT_ENV = {
    "GIT_AUTHOR_NAME": "cdn test",
    "GIT_AUTHOR_EMAIL": "cdn-test@example.invalid",
    "GIT_COMMITTER_NAME": "cdn test",
    "GIT_COMMITTER_EMAIL": "cdn-test@example.invalid",
}
INSTALLERS = {"install.sh": b"#!/bin/sh\necho install\n", "install.ps1": b"<#\n.SYNOPSIS\nInstall metacodes.\n#>\nWrite-Output install\n"}
INDEX_HTML = (
    '<p class="eyebrow">METACODES <span data-release="version">0.18.1</span> 已发布</p>\n'
    '<span class="release-tag">v<span data-release="version">0.18.1</span> 正式版</span>\n'
    '<time data-release="date" datetime="2026-12-10">2026.12.10</time> 发布\n'
    '<a class="mirror-link" data-release="link" href="https://github.com/metask-ai/metacodes/releases/tag/0.18.1" target="_blank">x</a>\n'
    '<ul class="changes" data-release-notes="0.18.1"><li>old notes</li></ul>\n'
    "<script>document.querySelectorAll('[data-release=\"version\"]')</script>\n"
)
PREVIOUS_LATEST = f"format=1\nversion={PREVIOUS}\npublished=2026-12-10\n"

FAKE_NPX = r'''
import json, os, shutil, sys
from pathlib import Path

root = Path(os.environ["FAKE_ROOT"])
argv = sys.argv[1:]
with Path(os.environ["FAKE_LOG"]).open("a", encoding="utf-8") as handle:
    handle.write(json.dumps({"tool": "npx", "argv": argv, "cwd": os.getcwd(), "ci": os.environ.get("CI")}) + "\n")
mode = os.environ.get("FAKE_TCB_MODE", "")
tcb = argv[argv.index("tcb") + 1:]
if tcb[:1] == ["hosting"]:
    if mode == "fail-hosting":
        sys.exit(1)
    if mode == "skip-hosting":
        sys.exit(0)
    source, remote = Path(tcb[2]), tcb[3]
    target = root / remote
    target.mkdir(parents=True, exist_ok=True)
    for item in source.iterdir():
        data = item.read_bytes()
        if mode == "corrupt-hosting" and item.name.endswith(".tar.gz"):
            data += b"tampered"
        (target / item.name).write_bytes(data)
    sys.exit(0)
if "app" in tcb and "deploy" in tcb:
    if mode == "fail-app":
        sys.exit(1)
    cwd = Path.cwd()
    for item in cwd.rglob("*"):
        if item.is_file():
            destination = root / "site" / item.relative_to(cwd)
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(item, destination)
    sys.exit(0)
sys.exit(2)
'''

FAKE_GH = r'''
import json, os, shutil, sys
from pathlib import Path

root = Path(os.environ["FAKE_ROOT"]) / "gh"
argv = sys.argv[1:]
with Path(os.environ["FAKE_LOG"]).open("a", encoding="utf-8") as handle:
    handle.write(json.dumps({"tool": "gh", "argv": argv}) + "\n")


def fail(message, code=1):
    print(message, file=sys.stderr)
    sys.exit(code)


def option(name):
    return argv[argv.index(name) + 1] if name in argv else None


if argv[0] == "api":
    path = next(item for item in argv[1:] if item.startswith("repos/"))
    fixture = root / "api" / path.split("?")[0].replace("/", "__")
    if not fixture.is_file():
        fail("gh: Not Found (HTTP 404)")
    sys.stdout.buffer.write(fixture.read_bytes())
    sys.exit(0)
if argv[:2] == ["run", "list"]:
    sys.stdout.buffer.write((root / "runs.json").read_bytes())
    sys.exit(0)
if argv[:2] == ["run", "download"]:
    source = root / "artifacts" / argv[2]
    if not source.is_dir():
        fail("no valid artifacts found to download")
    shutil.copytree(source, Path(option("--dir")), dirs_exist_ok=True)
    sys.exit(0)
if argv[:2] == ["release", "download"]:
    destination = Path(option("--dir"))
    for index, item in enumerate(argv):
        if item == "--pattern":
            source = root / "assets" / argv[index + 1]
            if not source.is_file():
                fail(f"no assets match the file pattern {argv[index + 1]}")
            shutil.copyfile(source, destination / argv[index + 1])
    sys.exit(0)
fail(f"fake gh refuses: {' '.join(argv)}", 99)
'''


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def write_exe(path: Path, source: str) -> None:
    path.write_text(f"#!{sys.executable}\n" + source, encoding="utf-8")
    path.chmod(0o755)


def make_dist(root: Path) -> Path:
    dist = root / "dist"
    dist.mkdir(parents=True)
    entries = []
    for name in cdn.all_release_archives(VERSION):
        payload = f"archive {name}\n".encode("ascii")
        (dist / name).write_bytes(payload)
        digest = sha(payload)
        (dist / (name + ".sha256")).write_bytes(f"{digest}  {name}\n".encode("ascii"))
        entries.append((name, digest))
    text = "".join(f"{digest}  {name}\n" for name, digest in sorted(entries))
    (dist / cdn.sums_name(VERSION)).write_bytes(text.encode("ascii"))
    return dist


def make_site(root: Path) -> Path:
    site = root / "site"
    for name in (*cdn.SITE_FILES, *METACODE_ONLY_FILES):
        path = site / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(f"site file {name}\n".encode("utf-8"))
    (site / ".gitignore").write_text(".release/\n", encoding="utf-8")
    (site / "index.html").write_bytes(INDEX_HTML.encode("utf-8"))
    (site / "metacodes" / "latest.txt").write_bytes(PREVIOUS_LATEST.encode("utf-8"))
    (site / "cloudbaserc.json").write_text(
        json.dumps({"envId": ENV_ID, "app": {
            "serviceName": "metacode", "deployPath": "/metacode", "root": ".release/staging",
            "framework": "custom", "installCommand": "", "buildCommand": "", "outputDir": ".",
        }}),
        encoding="utf-8",
    )
    (site / "changelog.json").write_text(json.dumps([{"version": "0.3.1"}]), encoding="utf-8")
    (site / "install.txt").write_text("format=1\nversion=0.2.33\n", encoding="utf-8")
    git(site, "init", "-q", "-b", "main")
    git(site, "add", "-A")
    git(site, "commit", "-q", "-m", "site")
    return site


def git(repo: Path, *args: str) -> str:
    proc = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, check=True)
    return proc.stdout.decode("utf-8")


class StageTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cdn-stage-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.dist = make_dist(self.tmp)

    def test_stage_is_deterministic_and_round_trips_latest(self) -> None:
        first = cdn.stage_bundle(VERSION, self.dist, INSTALLERS, self.tmp / "one", CI_PUBLISHED)
        second = cdn.stage_bundle(VERSION, self.dist, INSTALLERS, self.tmp / "two", CI_PUBLISHED)
        self.assertEqual(first.version, VERSION)
        for path in sorted((self.tmp / "one").rglob("*")):
            if path.is_file():
                relative = path.relative_to(self.tmp / "one")
                self.assertEqual(path.read_bytes(), (self.tmp / "two" / relative).read_bytes(), str(relative))
        names = sorted(path.name for path in (self.tmp / "one" / f"v{VERSION}").iterdir())
        self.assertEqual(names, sorted(cdn.bundle_files(VERSION)))
        self.assertEqual(len(names), 39)
        latest = (self.tmp / "one" / "metacodes" / "latest.txt").read_text(encoding="utf-8")
        self.assertEqual(cdn.render_latest(VERSION, CI_PUBLISHED, second.digests), latest)

    def test_latest_keeps_the_gz_and_zip_rows_and_adds_an_xz_row_after_them(self) -> None:
        cdn.stage_bundle(VERSION, self.dist, INSTALLERS, self.tmp / "out", CI_PUBLISHED)
        lines = (self.tmp / "out" / "metacodes" / "latest.txt").read_text(encoding="utf-8").splitlines()
        rows = [line.split("\t") for line in lines[3:]]
        url = f"{cdn.DOWNLOADS_BASE}/v{VERSION}"
        self.assertEqual([(key, address) for key, address, _ in rows], [
            ("installer-sh", f"{url}/install.sh"),
            ("installer-ps1", f"{url}/install.ps1"),
            ("aarch64-macos", f"{url}/metacodes-{VERSION}-aarch64-macos.tar.gz"),
            ("x86_64-macos", f"{url}/metacodes-{VERSION}-x86_64-macos.tar.gz"),
            ("aarch64-linux-gnu", f"{url}/metacodes-{VERSION}-aarch64-linux-gnu.tar.gz"),
            ("x86_64-linux-gnu", f"{url}/metacodes-{VERSION}-x86_64-linux-gnu.tar.gz"),
            ("x86_64-windows-gnu", f"{url}/metacodes-{VERSION}-x86_64-windows-gnu.zip"),
            ("aarch64-macos-xz", f"{url}/metacodes-{VERSION}-aarch64-macos.tar.xz"),
            ("x86_64-macos-xz", f"{url}/metacodes-{VERSION}-x86_64-macos.tar.xz"),
            ("aarch64-linux-gnu-xz", f"{url}/metacodes-{VERSION}-aarch64-linux-gnu.tar.xz"),
            ("x86_64-linux-gnu-xz", f"{url}/metacodes-{VERSION}-x86_64-linux-gnu.tar.xz"),
        ])
        for (_, address, digest) in rows:
            self.assertEqual(digest, sha((self.tmp / "out" / f"v{VERSION}" / address.rsplit("/", 1)[1]).read_bytes()))
        self.assertEqual(lines[0], "format=1")
        sums = (self.tmp / "out" / f"v{VERSION}" / cdn.sums_name(VERSION)).read_text(encoding="ascii")
        self.assertIn(f"  metacodes-{VERSION}-x86_64-linux-gnu.tar.xz\n", sums)
        self.assertIn(f"  metacodes-lean-kernel-{VERSION}-x86_64-linux-gnu.tar.xz\n", sums)
        self.assertNotIn("metacodes-lean-kernel-", "\n".join(lines))

    def test_stage_refuses_missing_or_tampered_lean_archive(self) -> None:
        lean_xz = cdn.lean_xz_archive_name(VERSION, "x86_64-linux-gnu")
        for label, mutate in (
            ("missing-lean-xz", lambda dist: (dist / lean_xz).unlink()),
            ("tampered-lean-xz", lambda dist: (dist / lean_xz).write_bytes(b"tampered")),
            ("tampered-lean-sidecar", lambda dist: (dist / (lean_xz + ".sha256")).write_bytes(f"{'0' * 64}  {lean_xz}\n".encode("ascii"))),
        ):
            with self.subTest(label):
                root = self.tmp / label
                dist = make_dist(root)
                mutate(dist)
                with self.assertRaises(cdn.PublishError):
                    cdn.stage_bundle(VERSION, dist, INSTALLERS, root / "out", CI_PUBLISHED)

    def test_stage_refuses_each_bad_input(self) -> None:
        archive = cdn.archive_name(VERSION, "aarch64-macos")
        xz = cdn.xz_archive_name(VERSION, "x86_64-linux-gnu")
        scenarios = {
            "missing-archive": (lambda dist: (dist / archive).unlink(), INSTALLERS),
            "missing-xz": (lambda dist: (dist / xz).unlink(), INSTALLERS),
            "tampered-xz": (lambda dist: (dist / xz).write_bytes(b"tampered"), INSTALLERS),
            "tampered-sidecar": (
                lambda dist: (dist / (archive + ".sha256")).write_bytes(f"{'0' * 64}  {archive}\n".encode("ascii")),
                INSTALLERS,
            ),
            "crlf-installer": (lambda dist: None, {**INSTALLERS, "install.sh": b"#!/bin/sh\r\n"}),
        }
        for label, (break_dist, installers) in scenarios.items():
            with self.subTest(label):
                root = self.tmp / label
                dist = make_dist(root)
                break_dist(dist)
                with self.assertRaises(cdn.PublishError):
                    cdn.stage_bundle(VERSION, dist, installers, root / "out", CI_PUBLISHED)

    def test_version_must_be_bare_stable(self) -> None:
        for text in ("agentcore-v0.18.2", "0.18.2-dev", "0.18.2-dev+0123456789ab", "0.018.2", "0.18", "v0.18.2"):
            with self.subTest(text):
                with self.assertRaises(cdn.PublishError):
                    cdn.validate_version(text)

    def test_banner_markers_change_and_notes_do_not(self) -> None:
        changed = cdn.apply_markers(INDEX_HTML, VERSION, "2026-12-11")
        self.assertIn('data-release="version">0.18.2<', changed)
        self.assertIn('<time data-release="date" datetime="2026-12-11">2026.12.11</time>', changed)
        self.assertIn('href="https://github.com/metask-ai/metacodes/releases/tag/0.18.2"', changed)
        self.assertIn('data-release-notes="0.18.1"', changed)
        self.assertIn("document.querySelectorAll('[data-release=\"version\"]')", changed)
        with self.assertRaises(cdn.PublishError):
            cdn.apply_markers("<p>no markers</p>\n", VERSION, "2026-12-11")

    def test_mask_markers_masks_nested_release_notes_and_not_outside(self) -> None:
        old = (
            '<p>keep</p>\n'
            '<ul class="changes" data-release-notes="0.18.1">\n'
            '  <li>old<ul><li>nested old</li></ul></li>\n'
            '</ul>\n'
            '<script>var x = document.querySelector("[data-release-notes]");</script>\n'
        )
        new = (
            '<p>keep</p>\n'
            '<ul class="changes" data-release-notes="0.18.2">\n'
            '  <li>new<ul><li>a</li></ul><ul><li>b</li></ul></li>\n'
            '</ul>\n'
            '<script>var x = document.querySelector("[data-release-notes]");</script>\n'
        )
        self.assertEqual(cdn.mask_markers(old), cdn.mask_markers(new))
        self.assertNotEqual(cdn.mask_markers(old), cdn.mask_markers(new.replace("<p>keep</p>", "<p>changed</p>")))
        self.assertNotEqual(cdn.mask_markers(old), cdn.mask_markers(new.replace("var x =", "var y =")))
        unclosed_a = '<ul data-release-notes="0.18.1"><li>a</li><p>tail-a</p>'
        unclosed_b = '<ul data-release-notes="0.18.2"><li>b</li><p>tail-b</p>'
        self.assertNotEqual(cdn.mask_markers(unclosed_a), cdn.mask_markers(unclosed_b))


def write_cli_archive(dest: Path, coordinate: str, target: str, abi_revision: int = 26) -> Path:
    stem = f"metacodes-{coordinate}-{target}"
    manifest = json.dumps({"contract": {"binary_abi_revision": abi_revision}}).encode("utf-8")
    suffixes = ["zip"] if target == "x86_64-windows-gnu" else ["tar.gz", "tar.xz"]
    for suffix in suffixes:
        archive = dest / f"{stem}.{suffix}"
        if suffix == "zip":
            with zipfile.ZipFile(archive, "w") as handle:
                handle.writestr(f"{stem}/manifest.json", manifest)
        else:
            with tarfile.open(archive, f"w:{suffix[4:]}") as handle:
                info = tarfile.TarInfo(f"{stem}/manifest.json")
                info.size = len(manifest)
                handle.addfile(info, io.BytesIO(manifest))
        digest = sha(archive.read_bytes())
        (dest / f"{archive.name}.sha256").write_bytes(f"{digest}  {archive.name}\n".encode("ascii"))
    return dest / f"{stem}.{suffixes[0]}"


def eval_workflow_if(expr: str, *, event_name: str, product: str, dry_run: bool) -> bool:
    body = expr.strip()
    if body.startswith("${{") and body.endswith("}}"):
        body = body[3:-2].strip()
    env = {
        "cancelled": lambda: False,
        "needs_release_source_result": "success",
        "needs_build_posix_result": "success",
        "needs_build_windows_result": "success",
        "needs_release_source_outputs_product": product,
        "github_event_name": event_name,
        "inputs_dry_run": dry_run,
    }
    py_expr = (
        body.replace("needs.release-source.result", "needs_release_source_result")
        .replace("needs.build-posix.result", "needs_build_posix_result")
        .replace("needs.build-windows.result", "needs_build_windows_result")
        .replace("needs.release-source.outputs.product", "needs_release_source_outputs_product")
        .replace("github.event_name", "github_event_name")
        .replace("inputs.dry_run", "inputs_dry_run")
        .replace("&&", " and ")
        .replace("||", " or ")
        .replace("!cancelled()", "not cancelled()")
    )
    return bool(eval(py_expr, {"__builtins__": {}}, env))


class WorkflowRehearsalTests(unittest.TestCase):
    def test_release_workflow_never_runs_release_sums_before_verify_dist(self) -> None:
        import yaml

        text = (ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
        workflow = yaml.safe_load(text)
        jobs = workflow["jobs"]
        npm_runs = [step.get("run", "") for step in jobs["npm-stage"]["steps"]]
        self.assertFalse(any("release_sums.py" in run or "cdn_publish.py" in run for run in npm_runs))
        for name, job in jobs.items():
            runs = [step.get("run", "") for step in job.get("steps", [])]
            sums_idx = [i for i, run in enumerate(runs) if 'scripts/release_sums.py "$RUNNER_TEMP/dist"' in run]
            if not sums_idx:
                continue
            verify_idx = [i for i, run in enumerate(runs) if "agentcore_release.py verify-dist" in run]
            self.assertTrue(verify_idx, f"job {name} runs release_sums.py over dist without verify-dist")
            self.assertLess(verify_idx[0], sums_idx[0], f"job {name} runs release_sums.py over dist before verify-dist")
        self.assertGreater(text.index("cdn-rehearsal:"), text.index("agentcore_release.py verify-dist"))

    def test_cdn_rehearsal_job_runs_on_schedule_and_pre_tag_dry_runs_with_readonly_permissions(self) -> None:
        import yaml

        workflow = yaml.safe_load((ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8"))
        job = workflow["jobs"]["cdn-rehearsal"]
        self.assertEqual(job.get("permissions"), {"contents": "read"})
        self.assertFalse(any(step.get("uses", "").startswith("actions/upload-artifact@") for step in job["steps"]))
        rehearse_steps = [step.get("run", "") for step in job["steps"] if "cdn_publish.py rehearse" in step.get("run", "")]
        self.assertEqual(len(rehearse_steps), 1)
        self.assertNotIn("RELEASE_REF", rehearse_steps[0])
        condition = job["if"]
        cases = (
            ("schedule", "all", False, True),
            ("workflow_dispatch", "all", True, True),
            ("workflow_dispatch", "metacodes", True, True),
            ("workflow_dispatch", "agentcore", True, False),
            ("push", "metacodes", False, False),
            ("workflow_dispatch", "metacodes", False, False),
        )
        for event_name, product, dry_run, expected in cases:
            with self.subTest(event=event_name, product=product, dry_run=dry_run):
                self.assertEqual(
                    eval_workflow_if(condition, event_name=event_name, product=product, dry_run=dry_run),
                    expected,
                )


class RehearseTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cdn-rehearse-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        (self.repo / "scripts").mkdir(parents=True)
        for name, data in INSTALLERS.items():
            (self.repo / "scripts" / name).write_bytes(data)
        for rel, body in (
            ("sdk/zig/types.zig", "pub const ABI_REVISION: u32 = 26;\n"),
            ("sdk/metask/agentcore.h", "#define METASK_AGENTCORE_ABI_REVISION 26u\n"),
            ("sdk/rust/src/raw.rs", "pub const METASK_AGENTCORE_ABI_REVISION: u32 = 26;\n"),
            ("sdk/python/src/metacodes/_native.py", "ABI_REVISION = 26\n"),
            ("sdk/node/index.js", "const ABI_REVISION = 26;\n"),
            ("build.zig.zon", '.{\n    .version = "0.18.2-dev",\n}\n'),
        ):
            target = self.repo / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(body, encoding="utf-8")

    def add_non_cli_assets(self, dist: Path, coordinate: str) -> None:
        for name in (
            f"metacodes-{coordinate}-x86_64-linux-gnu-debug.tar.gz",
            f"metacodes-{coordinate}-aarch64-linux-gnu-debug.tar.gz",
            "metask-agentcore-0.19.0-dev+0123456789ab-x86_64-linux-gnu.tar.gz",
            "metacodes-node-0.19.0-dev+0123456789ab-x86_64-linux-gnu.tgz",
            "metacodes-0.19.0.dev0-py3-none-any.whl",
            "metacodes_base-0.19.0-dev+0123456789ab.tar.gz",
        ):
            payload = f"non-cli {name}\n".encode("ascii")
            (dist / name).write_bytes(payload)
            (dist / f"{name}.sha256").write_bytes(f"{sha(payload)}  {name}\n".encode("ascii"))

    def add_lean_archives(self, dist: Path, coordinate: str) -> None:
        from scripts import agentcore_release as acr

        for target in cdn.ARCHIVE_TARGETS:
            is_windows = target == "x86_64-windows-gnu"
            suffix = ".exe" if is_windows else ""
            rel_bin = f"libexec/metacodes/metacodes-lean-kernel{suffix}"
            binary = f"lean-{target}".encode("ascii")
            bin_sha = sha(binary)
            prov = json.dumps({"binary_sha256": bin_sha, "binary_bytes": len(binary)}).encode("utf-8")
            receipt = json.dumps({
                "binary_sha256": bin_sha,
                "artifact_manifest_sha256": sha(prov),
            }).encode("utf-8")
            coord = f"metacodes-lean-kernel-{coordinate}-{target}"
            members = {
                f"{coord}/{rel_bin}": binary,
                f"{coord}/{rel_bin}.provenance.json": prov,
                f"{coord}/{rel_bin}.build-receipt.json": receipt,
            }
            for lic in acr.LEAN_RUNTIME_LICENSES:
                members[f"{coord}/share/licenses/{Path(lic).name}"] = lic.encode("ascii")
            if is_windows:
                name = cdn.lean_archive_name(coordinate, target)
                arc_path = dist / name
                with zipfile.ZipFile(arc_path, "w", zipfile.ZIP_DEFLATED) as arc:
                    for member_name, data in sorted(members.items()):
                        arc.writestr(member_name, data)
                (dist / f"{name}.sha256").write_bytes(f"{cdn.sha256_file(arc_path)}  {name}\n".encode("ascii"))
            else:
                for arc_name, mode in (
                    (cdn.lean_archive_name(coordinate, target), "w:gz"),
                    (cdn.lean_xz_archive_name(coordinate, target), "w:xz"),
                ):
                    arc_path = dist / arc_name
                    with tarfile.open(arc_path, mode) as arc:
                        for member_name, data in sorted(members.items()):
                            info = tarfile.TarInfo(member_name)
                            info.size = len(data)
                            arc.addfile(info, io.BytesIO(data))
                    (dist / f"{arc_name}.sha256").write_bytes(f"{cdn.sha256_file(arc_path)}  {arc_name}\n".encode("ascii"))

    def run_rehearse(self, dist: Path, work: Path) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cdn.main([
                "rehearse",
                "--dist", str(dist),
                "--repo-root", str(self.repo),
                "--work", str(work),
                "--published", CI_PUBLISHED,
            ])
        return code, out.getvalue(), err.getvalue()

    def test_rehearse_handles_dev_archives_mixed_with_agentcore_and_debug_assets(self) -> None:
        dist = self.tmp / "dist-dev"
        dist.mkdir()
        coord = f"{VERSION}-dev+0123456789ab"
        for target in cdn.ARCHIVE_TARGETS:
            write_cli_archive(dist, coord, target)
        self.add_lean_archives(dist, coord)
        self.add_non_cli_assets(dist, coord)
        before_dist = sorted(path.name for path in dist.iterdir())
        work = self.tmp / "work-dev"
        code, out, err = self.run_rehearse(dist, work)
        self.assertEqual(code, 0, err)
        self.assertEqual(out.strip(), str(work / "cdn"))
        self.assertEqual(sorted(path.name for path in dist.iterdir()), before_dist)
        cdn_dist_names = sorted(path.name for path in (work / "cdn-dist").iterdir())
        expected_dist = sorted(
            cdn.all_release_archives(VERSION)
            + [name + ".sha256" for name in cdn.all_release_archives(VERSION)]
            + [cdn.sums_name(VERSION)]
        )
        self.assertEqual(cdn_dist_names, expected_dist)
        latest = cdn.verify_bundle(work / "cdn", VERSION)
        self.assertEqual(latest.version, VERSION)
        self.assertEqual(latest.published, CI_PUBLISHED)

    @unittest.skipIf(os.name == "nt", "the fake gh is a POSIX shebang script")
    def test_rehearse_verifies_release_branch_or_tag_archives_behind_verify_dist(self) -> None:
        (self.repo / "build.zig.zon").write_text(f'.{{\n    .version = "{VERSION}",\n}}\n', encoding="utf-8")
        dist = self.tmp / "dist-release"
        dist.mkdir()
        for target in cdn.ARCHIVE_TARGETS:
            write_cli_archive(dist, VERSION, target, abi_revision=26)
        self.add_lean_archives(dist, VERSION)
        self.add_non_cli_assets(dist, VERSION)
        bindir = self.tmp / "bin"
        bindir.mkdir()
        gh_log = self.tmp / "gh-calls.jsonl"
        gh_log.touch()
        fake_gh = (
            "import json, os, sys\n"
            "argv = sys.argv[1:]\n"
            "with open(os.environ['GH_LOG'], 'a', encoding='utf-8') as f:\n"
            "    f.write(json.dumps(argv) + '\\n')\n"
            "if argv[:2] == ['release', 'list']:\n"
            "    print(json.dumps([{'tagName': '0.18.2', 'isDraft': False}]))\n"
            "    sys.exit(0)\n"
            "sys.exit(1)\n"
        )
        write_exe(bindir / "gh", fake_gh)
        with mock.patch.dict(os.environ, {"PATH": f"{bindir}{os.pathsep}{os.environ.get('PATH', '')}", "GH_LOG": str(gh_log)}):
            work = self.tmp / "work-release"
            code, _, err = self.run_rehearse(dist, work)
            self.assertEqual(code, 0, err)
            calls = [json.loads(line) for line in gh_log.read_text(encoding="utf-8").splitlines() if line]
            self.assertTrue(any(call[:2] == ["release", "list"] for call in calls), calls)
            cdn.verify_bundle(work / "cdn", VERSION)

            write_cli_archive(dist, VERSION, "x86_64-linux-gnu", abi_revision=25)
            bad_work = self.tmp / "work-release-bad"
            code, _, err = self.run_rehearse(dist, bad_work)
            self.assertEqual(code, 1)
            self.assertIn("ABI revision 25", err)
            self.assertFalse((bad_work / "cdn").exists())

    def test_rehearse_refuses_bad_coordinates_mixed_versions_and_tampered_sidecars(self) -> None:
        bad_coord = self.tmp / "dist-rc"
        bad_coord.mkdir()
        for target in cdn.ARCHIVE_TARGETS:
            write_cli_archive(bad_coord, f"{VERSION}-rc.1", target)
        code, _, err = self.run_rehearse(bad_coord, self.tmp / "work-rc")
        self.assertEqual(code, 1)
        self.assertIn("neither a final", err)

        mixed = self.tmp / "dist-mixed"
        mixed.mkdir()
        for idx, target in enumerate(cdn.ARCHIVE_TARGETS):
            coord = f"{VERSION}-dev+{'a' * 12 if idx == 0 else '0123456789ab'}"
            write_cli_archive(mixed, coord, target)
        code, _, err = self.run_rehearse(mixed, self.tmp / "work-mixed")
        self.assertEqual(code, 1)
        self.assertIn("expected one metacodes version", err)

        tampered = self.tmp / "dist-tampered"
        tampered.mkdir()
        coord = f"{VERSION}-dev+0123456789ab"
        for target in cdn.ARCHIVE_TARGETS:
            write_cli_archive(tampered, coord, target)
        first = cdn.archive_name(coord, cdn.ARCHIVE_TARGETS[0])
        (tampered / f"{first}.sha256").write_bytes(f"{'0' * 64}  {first}\n".encode("ascii"))
        code, _, err = self.run_rehearse(tampered, self.tmp / "work-tampered")
        self.assertEqual(code, 1)
        self.assertIn("does not match", err)


@unittest.skipIf(os.name == "nt", "the fake npx and gh are POSIX shebang scripts")
class PublishTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cdn-publish-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.fake_root = self.tmp / "cloud"
        self.bin = self.tmp / "bin"
        self.bin.mkdir(parents=True)
        self.log = self.tmp / "calls.jsonl"
        self.log.touch()
        write_exe(self.bin / "npx", FAKE_NPX)
        write_exe(self.bin / "gh", FAKE_GH)
        env = mock.patch.dict(
            os.environ,
            {
                "PATH": f"{self.bin}{os.pathsep}{os.environ.get('PATH', '')}",
                "FAKE_ROOT": str(self.fake_root),
                "FAKE_LOG": str(self.log),
                "FAKE_TCB_MODE": "",
                **GIT_ENV,
            },
        )
        env.start()
        self.addCleanup(env.stop)
        class _LoopbackHTTPServer(http.server.ThreadingHTTPServer):
            def server_bind(self) -> None:
                socketserver.TCPServer.server_bind(self)
                host, port = self.server_address[:2]
                self.server_name = str(host)
                self.server_port = int(port)

        self.server = _LoopbackHTTPServer(("127.0.0.1", 0), LoopbackHandler)
        self.server.root = self.fake_root
        self.server.fallback = False
        self.server.forced = {}
        self.server.stale = {}
        self.server.old = {}
        self.server.requests = []
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        base = f"http://127.0.0.1:{self.server.server_address[1]}"
        patches = mock.patch.multiple(
            cdn,
            SITE_ORIGIN=f"{base}/site/",
            LIVE_BASE=f"{base}/site/metacodes",
            DOWNLOADS_BASE=f"{base}/downloads/metacodes",
            VERIFY_DELAY_S=0,
        )
        patches.start()
        self.addCleanup(patches.stop)
        self.dist = make_dist(self.tmp)
        self.ci_out = self.tmp / "ci-artifact"
        cdn.stage_bundle(VERSION, self.dist, INSTALLERS, self.ci_out, CI_PUBLISHED)
        self.site = make_site(self.tmp)
        self.origin = self.tmp / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.origin)], check=True, capture_output=True)
        git(self.site, "remote", "add", "origin", str(self.origin))
        git(self.site, "push", "-q", "origin", "main")
        self.seed_fixtures()
        self.seed_live_site()

    def seed_fixtures(self) -> None:
        self.api(f"repos/metask-ai/metacodes/releases/tags/{VERSION}", {
            "tag_name": VERSION, "draft": False, "prerelease": False, "published_at": PUBLISHED_AT,
        })
        self.api(f"repos/metask-ai/metacodes/git/ref/tags/{VERSION}", {"object": {"sha": COMMIT, "type": "commit"}})
        for name, data in INSTALLERS.items():
            self.api(f"repos/metask-ai/metacodes/contents/scripts/{name}", data)
        runs = self.fake_root / "gh" / "runs.json"
        runs.parent.mkdir(parents=True, exist_ok=True)
        runs.write_text(json.dumps([
            {"databaseId": int(RUN_ID), "headSha": COMMIT, "createdAt": "2026-12-10T12:00:00Z"},
        ]), encoding="utf-8")
        shutil.copytree(self.ci_out, self.fake_root / "gh" / "artifacts" / RUN_ID)
        assets = self.fake_root / "gh" / "assets"
        assets.mkdir(parents=True)
        for name in cdn.bundle_files(VERSION)[:-2]:
            shutil.copyfile(self.dist / name, assets / name)

    def api(self, path: str, data: object) -> None:
        target = self.fake_root / "gh" / "api" / path.replace("/", "__")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data if isinstance(data, bytes) else json.dumps(data).encode("utf-8"))

    def seed_live_site(self) -> None:
        live = self.fake_root / "site"
        for name in cdn.SITE_FILES:
            destination = live / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(self.site / name, destination)

    def publish(self, *extra: str) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cdn.main(["publish", VERSION, "--site-repo", str(self.site), *extra])
        return code, out.getvalue(), err.getvalue()

    def calls(self, tool: str) -> list:
        lines = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines() if line]
        return [line for line in lines if line["tool"] == tool]

    def tcb_kinds(self) -> list:
        return ["hosting" if "hosting" in call["argv"] else "app" for call in self.calls("npx")]

    def site_head(self) -> str:
        return git(self.site, "rev-parse", "HEAD").strip()

    def site_clean(self) -> bool:
        return git(self.site, "status", "--porcelain=v1", "--untracked-files=all") == ""

    def merge_site_into_origin(self) -> None:
        git(self.site, "push", "-q", "origin", "HEAD:refs/heads/main")

    def commit_cloudbaserc(self, **app_changes: str) -> None:
        path = self.site / "cloudbaserc.json"
        config = json.loads(path.read_text(encoding="utf-8"))
        config["app"].update(app_changes)
        path.write_text(json.dumps(config), encoding="utf-8")
        git(self.site, "commit", "-qam", "change cloudbaserc")
        git(self.site, "push", "-q", "origin", "HEAD:refs/heads/main")

    def live_latest(self) -> str:
        return (self.fake_root / "site" / "metacodes" / "latest.txt").read_text(encoding="utf-8")

    def test_happy_path_uploads_verifies_flips_and_commits_locally(self) -> None:
        before = self.site_head()
        code, out, err = self.publish()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.tcb_kinds(), ["hosting", "app"])
        self.assertTrue(all(call["ci"] == "true" for call in self.calls("npx")))
        contents = [call for call in self.calls("gh") if "/contents/scripts/" in call["argv"][-1]]
        self.assertEqual(len(contents), 2)
        self.assertTrue(all(call["argv"][-1].endswith(f"?ref={COMMIT}") for call in contents), contents)
        for call in self.calls("gh"):
            kind = ("api",) if call["argv"][0] == "api" else tuple(call["argv"][:2])
            self.assertIn(kind, READ_ONLY_GH, call["argv"])
        downloaded = self.fake_root / "downloads" / "metacodes" / f"v{VERSION}"
        self.assertEqual(sorted(p.name for p in downloaded.iterdir()), sorted(cdn.bundle_files(VERSION)))
        live = self.live_latest()
        self.assertIn(f"version={VERSION}\n", live)
        self.assertIn("published=2026-12-11\n", live)
        self.assertEqual(git(self.site, "rev-parse", "--abbrev-ref", "HEAD").strip(), f"cdn-publish/{VERSION}")
        self.assertNotEqual(self.site_head(), before)
        self.assertEqual(git(self.site, "rev-list", "--count", "HEAD").strip(), "2")
        self.assertTrue(self.site_clean())
        index = (self.site / "index.html").read_text(encoding="utf-8")
        self.assertIn('data-release="version">0.18.2<', index)
        self.assertIn('datetime="2026-12-11">2026.12.11', index)
        self.assertIn('data-release-notes="0.18.1"', index)
        self.assertIn("published 0.18.2", out)
        self.assertIn(f"git -C {self.site.resolve()} push -u origin cdn-publish/{VERSION}", out)
        self.assertIn(f"python3 scripts/cdn_publish.py publish {VERSION} --site-repo {self.site.resolve()}", out)

    def test_rerun_is_idempotent(self) -> None:
        self.assertEqual(self.publish()[0], 0)
        first_head = self.site_head()
        code, out, err = self.publish()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.site_head(), first_head)
        self.assertEqual(git(self.site, "rev-list", "--count", "HEAD").strip(), "2")
        self.assertIn(f"git -C {self.site.resolve()} push -u origin cdn-publish/{VERSION}", out)
        self.assertIn(f"python3 scripts/cdn_publish.py publish {VERSION} --site-repo {self.site.resolve()}", out)
        self.merge_site_into_origin()
        code, out, err = self.publish()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.site_head(), first_head)
        self.assertEqual(git(self.site, "rev-list", "--count", "HEAD").strip(), "2")
        self.assertEqual(self.tcb_kinds(), ["hosting", "app", "hosting", "app", "hosting", "app"])
        self.assertIn(f"version={VERSION}\n", self.live_latest())
        self.assertIn("nothing to commit", out)

    def test_refuses_a_draft_release(self) -> None:
        self.api(f"repos/metask-ai/metacodes/releases/tags/{VERSION}", {
            "tag_name": VERSION, "draft": True, "prerelease": False, "published_at": None,
        })
        before = self.site_head()
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("draft", err)
        self.assertEqual(self.calls("npx"), [])
        self.assertEqual(self.site_head(), before)
        self.assertTrue(self.site_clean())

    def test_refuses_a_version_older_than_the_live_cdn(self) -> None:
        (self.fake_root / "site" / "metacodes" / "latest.txt").write_text(
            "format=1\nversion=0.18.3\npublished=2026-12-12\n", encoding="utf-8"
        )
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("OlderThanLiveCdn", err)
        self.assertEqual(self.calls("npx"), [])

    def test_a_live_cdn_that_moves_ahead_during_upload_stops_before_the_flip(self) -> None:
        live_path = self.fake_root / "site" / "metacodes" / "latest.txt"
        original_upload = cdn.upload_downloads

        def upload_then_advance(version: str, bundle_root: Path, work: Path) -> None:
            original_upload(version, bundle_root, work)
            live_path.write_text("format=1\nversion=0.18.3\npublished=2026-12-12\n", encoding="utf-8")

        before = self.site_head()
        with mock.patch.object(cdn, "upload_downloads", upload_then_advance):
            code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("OlderThanLiveCdn", err)
        self.assertEqual(self.tcb_kinds(), ["hosting"])
        self.assertEqual(self.site_head(), before)
        self.assertTrue(self.site_clean())

    def test_allow_rollback_overrides_the_monotonic_check(self) -> None:
        (self.fake_root / "site" / "metacodes" / "latest.txt").write_text(
            "format=1\nversion=0.18.3\npublished=2026-12-12\n", encoding="utf-8"
        )
        code, _, err = self.publish("--allow-rollback")
        self.assertEqual(code, 0, err)

    def test_refuses_an_archive_that_differs_from_the_published_release(self) -> None:
        name = cdn.archive_name(VERSION, "x86_64-linux-gnu")
        (self.fake_root / "gh" / "assets" / name).write_bytes(b"not the built archive")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn(name, err)
        self.assertEqual(self.calls("npx"), [])

    def test_refuses_an_xz_archive_that_differs_from_the_published_release(self) -> None:
        name = cdn.xz_archive_name(VERSION, "aarch64-macos")
        (self.fake_root / "gh" / "assets" / name).write_bytes(b"not the built archive")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn(name, err)
        self.assertEqual(self.calls("npx"), [])

    def test_refuses_a_sums_file_that_differs_from_the_published_release(self) -> None:
        sums = self.fake_root / "gh" / "assets" / cdn.sums_name(VERSION)
        sums.write_bytes(sums.read_bytes() + b"0" * 64 + b"  extra\n")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("SHA256SUMS", err)
        self.assertEqual(self.calls("npx"), [])

    def test_refuses_an_installer_that_differs_from_the_tag(self) -> None:
        (self.fake_root / "gh" / "api" / "repos__metask-ai__metacodes__contents__scripts__install.sh").write_bytes(
            b"#!/bin/sh\necho something else\n"
        )
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("install.sh", err)
        self.assertEqual(self.calls("npx"), [])

    def test_phase_one_mismatch_leaves_latest_untouched(self) -> None:
        os.environ["FAKE_TCB_MODE"] = "corrupt-hosting"
        before = self.site_head()
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("latest.txt was not changed", err)
        self.assertEqual(self.tcb_kinds(), ["hosting"])
        self.assertEqual(self.live_latest(), PREVIOUS_LATEST)
        self.assertEqual(self.site_head(), before)
        self.assertTrue(self.site_clean())

    def test_phase_one_html_fallback_is_refused(self) -> None:
        os.environ["FAKE_TCB_MODE"] = "skip-hosting"
        self.server.fallback = True
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        first = cdn.bundle_files(VERSION)[0]
        self.assertIn(
            f"{cdn.DOWNLOADS_BASE}/v{VERSION}/{first} answered with an HTML page, not the uploaded file, "
            f"after {cdn.VERIFY_ATTEMPTS} tries; latest.txt was not changed",
            err,
        )
        self.assertEqual(self.tcb_kinds(), ["hosting"])
        self.assertEqual(self.live_latest(), PREVIOUS_LATEST)

    def test_an_installer_that_starts_with_a_powershell_help_block_is_published(self) -> None:
        self.assertEqual(INSTALLERS["install.ps1"][:2], b"<#")
        code, _, err = self.publish()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.tcb_kinds(), ["hosting", "app"])
        self.assertIn(f"version={VERSION}\n", self.live_latest())

    def test_phase_one_waits_for_a_cdn_that_still_serves_an_html_page(self) -> None:
        self.server.stale[f"downloads/metacodes/v{VERSION}/install.ps1"] = cdn.VERIFY_ATTEMPTS - 1
        code, _, err = self.publish()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.server.stale[f"downloads/metacodes/v{VERSION}/install.ps1"], 0)
        self.assertIn(f"version={VERSION}\n", self.live_latest())

    def test_a_site_installer_that_starts_with_a_powershell_help_block_passes_live_verification(self) -> None:
        (self.site / "metacodes" / "install.ps1").write_bytes(INSTALLERS["install.ps1"])
        git(self.site, "commit", "-q", "-am", "site installer with a help block")
        git(self.site, "push", "-q", "origin", "main")
        self.seed_live_site()
        code, _, err = self.publish()
        self.assertEqual(code, 0, err)
        self.assertEqual((self.fake_root / "site" / "metacodes" / "install.ps1").read_bytes()[:2], b"<#")
        self.assertIn(f"version={VERSION}\n", self.live_latest())

    def test_a_site_installer_that_serves_its_old_bytes_twice_passes_on_the_third_try(self) -> None:
        original_deploy = cdn.deploy_site

        def deploy_then_serve_old_bytes(site: Path) -> None:
            original_deploy(site)
            self.server.requests.clear()
            self.server.old["site/metacodes/install.sh"] = [2, b"#!/bin/sh\necho the previous installer\n"]

        with mock.patch.object(cdn, "deploy_site", deploy_then_serve_old_bytes):
            code, _, err = self.publish()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.server.old["site/metacodes/install.sh"][0], 0)
        installer_gets = [path for path in self.server.requests if urllib.parse.urlsplit(path).path.endswith("/site/metacodes/install.sh")]
        self.assertEqual(len(installer_gets), 3, installer_gets)
        for path in installer_gets:
            self.assertRegex(urllib.parse.urlsplit(path).query, r"^t=[0-9]+$")

    def test_live_installers_are_fetched_past_the_cache(self) -> None:
        code, _, err = self.publish()
        self.assertEqual(code, 0, err)
        for name in cdn.INSTALLERS:
            gets = [path for path in self.server.requests if urllib.parse.urlsplit(path).path == f"/site/metacodes/{name}"]
            self.assertTrue(gets, name)
            for path in gets:
                self.assertRegex(urllib.parse.urlsplit(path).query, r"^t=[0-9]+$", path)

    def test_a_live_installer_that_stays_an_html_page_fails_live_verification(self) -> None:
        original_deploy = cdn.deploy_site

        def deploy_then_serve_a_page(site: Path) -> None:
            original_deploy(site)
            self.server.stale["site/metacodes/install.ps1"] = cdn.VERIFY_ATTEMPTS

        with mock.patch.object(cdn, "deploy_site", deploy_then_serve_a_page):
            code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn(
            f"deployed, but live verification failed after {cdn.VERIFY_ATTEMPTS} tries: "
            f"{cdn.LIVE_BASE}/install.ps1 answered with an HTML page, not the site checkout's metacodes/install.ps1",
            err,
        )
        self.assertEqual(self.server.stale["site/metacodes/install.ps1"], 0)

    def test_dirty_site_is_refused_before_anything_is_uploaded(self) -> None:
        (self.site / "scratch.txt").write_text("left over\n", encoding="utf-8")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("not clean", err)
        self.assertEqual(self.calls("npx"), [])
        branches = git(self.site, "branch", "--format=%(refname:short)").split()
        self.assertNotIn(f"cdn-publish/{VERSION}", branches)

    def test_dry_run_runs_no_tool_and_changes_nothing(self) -> None:
        before = self.site_head()
        code, out, err = self.publish("--dry-run")
        self.assertEqual(code, 0, err)
        self.assertEqual(self.calls("npx"), [])
        self.assertEqual(self.site_head(), before)
        self.assertIn("would run:", out)
        self.assertIn("hosting", out)

    def test_failed_site_deploy_then_rerun_completes_without_a_second_commit(self) -> None:
        os.environ["FAKE_TCB_MODE"] = "fail-app"
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertEqual(self.tcb_kinds(), ["hosting", "app"])
        self.assertEqual(self.live_latest(), PREVIOUS_LATEST)
        self.assertEqual(git(self.site, "rev-parse", "--abbrev-ref", "HEAD").strip(), f"cdn-publish/{VERSION}")
        head = self.site_head()
        os.environ["FAKE_TCB_MODE"] = ""
        code, out, err = self.publish()
        self.assertEqual(code, 0, err)
        self.assertEqual(self.site_head(), head)
        self.assertEqual(git(self.site, "rev-list", "--count", "HEAD").strip(), "2")
        self.assertIn(f"version={VERSION}\n", self.live_latest())
        self.assertIn(f"git -C {self.site.resolve()} push -u origin cdn-publish/{VERSION}", out)

    def test_refuses_cdn_publish_branch_that_does_not_match_expected_rerun_commit(self) -> None:
        self.assertEqual(self.publish()[0], 0)
        valid_head = self.site_head()

        git(self.site, "checkout", "-q", "--detach", valid_head)
        self.log.write_text("", encoding="utf-8")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("origin/main", err)
        self.assertEqual(self.calls("npx"), [])

        git(self.site, "checkout", "-q", "-b", "cdn-publish/0.18.1", valid_head)
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("origin/main", err)
        self.assertEqual(self.calls("npx"), [])

        git(self.site, "checkout", "-q", f"cdn-publish/{VERSION}")
        (self.site / "index.html").write_text(
            (self.site / "index.html").read_text(encoding="utf-8").replace("old notes", "edited notes"),
            encoding="utf-8",
        )
        git(self.site, "commit", "-q", "--amend", "--no-edit", "--", "index.html")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("origin/main", err)
        self.assertEqual(self.calls("npx"), [])

        git(self.site, "reset", "-q", "--hard", valid_head)
        (self.site / "favicon.svg").write_text("<svg>extra</svg>\n", encoding="utf-8")
        git(self.site, "commit", "-q", "--amend", "--no-edit", "--", "favicon.svg")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("origin/main", err)
        self.assertEqual(self.calls("npx"), [])

        git(self.site, "reset", "-q", "--hard", valid_head)
        (self.site / "extra.txt").write_text("second commit\n", encoding="utf-8")
        git(self.site, "add", "extra.txt")
        git(self.site, "commit", "-qm", "second commit")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("origin/main", err)
        self.assertEqual(self.calls("npx"), [])

        git(self.site, "reset", "-q", "--hard", valid_head)
        other = self.tmp / "other-advance"
        git(self.tmp, "clone", "-q", str(self.origin), str(other))
        (other / "ahead.txt").write_text("ahead\n", encoding="utf-8")
        git(other, "add", "-A")
        git(other, "commit", "-qm", "ahead")
        git(other, "push", "-q", "origin", "HEAD:refs/heads/main")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("origin/main", err)
        self.assertEqual(self.calls("npx"), [])

    def test_a_failed_site_commit_rolls_the_site_back(self) -> None:
        hook = self.site / ".git" / "hooks" / "pre-commit"
        hook.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
        hook.chmod(0o755)
        before = self.site_head()
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertEqual(self.tcb_kinds(), ["hosting"])
        self.assertEqual(self.site_head(), before)
        self.assertEqual(git(self.site, "rev-parse", "--abbrev-ref", "HEAD").strip(), "main")
        self.assertTrue(self.site_clean())
        self.assertEqual(self.live_latest(), PREVIOUS_LATEST)
        branches = git(self.site, "branch", "--format=%(refname:short)").split()
        self.assertNotIn(f"cdn-publish/{VERSION}", branches)

    def test_publish_requires_an_explicit_site_repo(self) -> None:
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as caught:
            cdn.main(["publish", VERSION])
        self.assertEqual(caught.exception.code, 2)
        self.assertEqual(self.calls("npx"), [])

    def test_site_behind_origin_is_refused_before_any_upload(self) -> None:
        other = self.tmp / "other"
        git(self.tmp, "clone", "-q", str(self.origin), str(other))
        (other / "ahead.txt").write_text("ahead\n", encoding="utf-8")
        git(other, "add", "-A")
        git(other, "commit", "-qm", "ahead")
        git(other, "push", "-q", "origin", "HEAD:refs/heads/main")
        before = self.site_head()
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("origin/main", err)
        self.assertEqual(self.calls("npx"), [])
        self.assertEqual(self.site_head(), before)

    def test_site_diverged_from_origin_is_refused(self) -> None:
        (self.site / "local.txt").write_text("local only\n", encoding="utf-8")
        git(self.site, "add", "-A")
        git(self.site, "commit", "-qm", "local only")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("origin/main", err)
        self.assertEqual(self.calls("npx"), [])

    def test_live_drift_outside_the_markers_is_refused_unless_allowed(self) -> None:
        (self.fake_root / "site" / "metacodes" / "install.sh").write_bytes(b"#!/bin/sh\necho someone else\n")
        before = self.site_head()
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("metacodes/install.sh", err)
        self.assertEqual(self.calls("npx"), [])
        self.assertEqual(self.site_head(), before)
        code, _, err = self.publish("--allow-site-drift")
        self.assertEqual(code, 0, err)

    def test_live_homepage_markers_and_release_notes_may_differ_from_the_checkout(self) -> None:
        live_index = self.fake_root / "site" / "index.html"
        text = live_index.read_text(encoding="utf-8")
        text = text.replace('data-release="version">0.18.1<', 'data-release="version">0.17.0<')
        text = text.replace('datetime="2026-12-10">2026.12.10', 'datetime="2026-01-01">2026.01.01')
        text = text.replace("releases/tag/0.18.1", "releases/tag/0.17.0")
        live_index.write_text(text, encoding="utf-8")
        new_notes = (
            '<ul class="changes" data-release-notes="0.18.2">\n'
            '  <li><strong>修复</strong><ul><li>item one</li></ul></li>\n'
            '  <li><strong>新增</strong><ul><li>item two</li></ul></li>\n'
            '</ul>'
        )
        updated = INDEX_HTML.replace(
            '<ul class="changes" data-release-notes="0.18.1"><li>old notes</li></ul>',
            new_notes,
        )
        (self.site / "index.html").write_text(updated, encoding="utf-8")
        git(self.site, "commit", "-qam", "write release notes summary")
        git(self.site, "push", "-q", "origin", "HEAD:refs/heads/main")
        code, _, err = self.publish()
        self.assertEqual(code, 0, err)
        self.assertIn(new_notes, live_index.read_text(encoding="utf-8"))

    def test_metacode_files_and_root_installers_are_never_staged_or_compared(self) -> None:
        self.assertEqual(
            set(cdn.SITE_FILES),
            {"index.html", "favicon.svg", "metacodes/install.sh", "metacodes/install.ps1", "metacodes/latest.txt"},
        )
        live = self.fake_root / "site"
        untouched = {
            "install.sh": b"#!/bin/sh\necho live metacodes root sh\n",
            "install.ps1": b"Write-Output live-metacodes-root-ps1\n",
            "install.txt": b"format=1\nversion=0.2.33\n",
            "manifest.json": b'{"version":"0.2.33"}\n',
            "legacy/0.2.33/install.sh": b"#!/bin/sh\necho live legacy\n",
        }
        for rel, payload in untouched.items():
            target = live / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(payload)
        code, _, err = self.publish()
        self.assertEqual(code, 0, err)
        staging = self.site / ".release" / "staging"
        staged = {path.relative_to(staging).as_posix() for path in staging.rglob("*") if path.is_file()}
        self.assertEqual(staged, set(cdn.SITE_FILES))
        for name in METACODE_ONLY_FILES:
            self.assertNotIn(name, staged)
        for rel, payload in untouched.items():
            self.assertEqual((live / rel).read_bytes(), payload, rel)

    def test_cloudbaserc_root_must_be_the_staging_path(self) -> None:
        self.commit_cloudbaserc(root=".release/other")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("cloudbaserc", err)
        self.assertEqual(self.calls("npx"), [])

    def test_cloudbaserc_output_dir_must_be_the_root(self) -> None:
        self.commit_cloudbaserc(outputDir="dist")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("cloudbaserc", err)
        self.assertEqual(self.calls("npx"), [])

    def test_cloudbaserc_install_command_must_be_empty(self) -> None:
        self.commit_cloudbaserc(installCommand="npm ci")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("cloudbaserc", err)
        self.assertEqual(self.calls("npx"), [])

    def test_bootstrap_covers_only_a_missing_live_latest(self) -> None:
        (self.fake_root / "site" / "metacodes" / "latest.txt").unlink()
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("--bootstrap", err)
        self.assertEqual(self.calls("npx"), [])
        code, _, err = self.publish("--bootstrap")
        self.assertEqual(code, 0, err)

    def test_bootstrap_accepts_an_html_fallback_for_the_live_latest(self) -> None:
        (self.fake_root / "site" / "metacodes" / "latest.txt").unlink()
        self.server.fallback = True
        code, _, err = self.publish("--bootstrap")
        self.assertEqual(code, 0, err)

    def test_bootstrap_does_not_accept_a_server_error(self) -> None:
        self.server.forced = {"site/metacodes/latest.txt": 503}
        code, _, err = self.publish("--bootstrap")
        self.assertEqual(code, 1)
        self.assertIn("503", err)
        self.assertEqual(self.calls("npx"), [])

    def test_existing_site_branch_is_refused(self) -> None:
        git(self.site, "branch", f"cdn-publish/{VERSION}")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("already exists", err)
        self.assertEqual(self.calls("npx"), [])

    def test_from_release_rebuilds_the_bundle_when_the_artifact_is_gone(self) -> None:
        (self.fake_root / "gh" / "runs.json").write_text("[]", encoding="utf-8")
        code, _, err = self.publish()
        self.assertEqual(code, 1)
        self.assertIn("--from-release", err)
        code, _, err = self.publish("--from-release")
        self.assertEqual(code, 0, err)
        self.assertIn(f"version={VERSION}\n", self.live_latest())


class LoopbackHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        relative = urllib.parse.urlsplit(self.path).path.lstrip("/")
        if relative == "" or relative.endswith("/"):
            relative += "index.html"
        target = self.server.root / relative
        self.server.requests.append(self.path)
        if relative in self.server.forced:
            status, body = self.server.forced[relative], b"unavailable"
        elif self.server.stale.get(relative, 0) > 0:
            self.server.stale[relative] -= 1
            status, body = 200, b"<!DOCTYPE html><html>tcb-spa-fallback</html>"
        elif self.server.old.get(relative, [0])[0] > 0:
            self.server.old[relative][0] -= 1
            status, body = 200, self.server.old[relative][1]
        elif target.is_file():
            status, body = 200, target.read_bytes()
        elif self.server.fallback:
            status, body = 200, b"<!DOCTYPE html><html>tcb-spa-fallback</html>"
        else:
            status, body = 404, b"not found"
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:
        return


if __name__ == "__main__":
    unittest.main()

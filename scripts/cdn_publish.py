#!/usr/bin/env python3
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from html.parser import HTMLParser
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple
from urllib.parse import urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agentcore_contract as contract  # noqa: E402
from release_common import CutError  # noqa: E402

REPO = "metask-ai/metacodes"
WORKFLOW = "release.yml"
ARTIFACT_PREFIX = "metacodes-cdn-"
SITE_SLUG = "shuzuan-org/metacode-site"
SITE_ORIGIN = "https://metacode.metask-ai.com/"
LIVE_BASE = SITE_ORIGIN + "metacodes"
DOWNLOADS_BASE = "https://downloads.metask-ai.com/metacodes"
RELEASES_PAGE = "https://github.com/metask-ai/metacodes/releases"
ENV_ID = "nb-8gxr19r48910bc34"
TCB_PACKAGE = "@cloudbase/cli@3.8.3"
SITE_SERVICE = "metacode"
SITE_DEPLOY_PATH = "/metacode"
ARCHIVE_TARGETS = ("aarch64-macos", "x86_64-macos", "aarch64-linux-gnu", "x86_64-linux-gnu", "x86_64-windows-gnu")
XZ_TARGETS = tuple(target for target in ARCHIVE_TARGETS if target != "x86_64-windows-gnu")
INSTALLERS = ("install.sh", "install.ps1")
SITE_FILES = (
    "index.html",
    "favicon.svg",
    "metacodes/install.sh",
    "metacodes/install.ps1",
    "metacodes/latest.txt",
)
VERIFY_ATTEMPTS = 3
VERIFY_DELAY_S = 5
STABLE = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
DATE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
SHA256 = re.compile(r"[0-9a-f]{64}")
VERSION_MARK = re.compile(r'(data-release="version">)[^<]*(<)')
DATE_MARK = re.compile(r'(<time data-release="date" datetime=")[^"]*(">)[^<]*(</time>)')
LINK_MARK = re.compile(r'(data-release="link" href=")[^"]*(")')
SITE_VERSION_MARK = re.compile(r'data-release="version">([0-9]+\.[0-9]+\.[0-9]+)<')
LOOPBACK_HOSTS = ("127.0.0.1", "localhost", "::1")


class PublishError(Exception):
    pass


class GhError(PublishError):
    pass


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def require_file(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise PublishError(f"{label} is missing or is not a regular file: {path}")


def read_text(path: Path) -> str:
    try:
        return path.read_bytes().decode("utf-8")
    except UnicodeDecodeError as error:
        raise PublishError(f"{path} is not UTF-8: {error}") from None


def validate_version(text: str) -> str:
    if not STABLE.fullmatch(text):
        raise PublishError(
            f"not a bare stable version X.Y.Z: {text!r} (agentcore-v*, -dev and leading zeros are refused)"
        )
    return text


def parse_semver(text: str) -> Tuple[int, int, int]:
    major, minor, patch = (int(part) for part in text.split("."))
    return major, minor, patch


def archive_slots() -> List[Tuple[str, str]]:
    return [(target, "zip" if target == "x86_64-windows-gnu" else "tar.gz") for target in ARCHIVE_TARGETS] + [
        (target, "tar.xz") for target in XZ_TARGETS
    ]


def lean_archive_slots() -> List[Tuple[str, str]]:
    return archive_slots()


def slot_name(version: str, slot: Tuple[str, str]) -> str:
    target, suffix = slot
    return f"metacodes-{version}-{target}.{suffix}"


def lean_slot_name(version: str, slot: Tuple[str, str]) -> str:
    target, suffix = slot
    return f"metacodes-lean-kernel-{version}-{target}.{suffix}"


def archive_name(version: str, target: str) -> str:
    return slot_name(version, (target, "zip" if target == "x86_64-windows-gnu" else "tar.gz"))


def xz_archive_name(version: str, target: str) -> str:
    return slot_name(version, (target, "tar.xz"))


def lean_archive_name(version: str, target: str) -> str:
    return lean_slot_name(version, (target, "zip" if target == "x86_64-windows-gnu" else "tar.gz"))


def lean_xz_archive_name(version: str, target: str) -> str:
    return lean_slot_name(version, (target, "tar.xz"))


def release_archives(version: str) -> List[str]:
    return [slot_name(version, slot) for slot in archive_slots()]


def lean_release_archives(version: str) -> List[str]:
    return [lean_slot_name(version, slot) for slot in lean_archive_slots()]


def all_release_archives(version: str) -> List[str]:
    return release_archives(version) + lean_release_archives(version)


def sums_name(version: str) -> str:
    return f"metacodes-{version}-SHA256SUMS"


def latest_files(version: str) -> List[Tuple[str, str]]:
    return (
        [("installer-sh", "install.sh"), ("installer-ps1", "install.ps1")]
        + [(target, archive_name(version, target)) for target in ARCHIVE_TARGETS]
        + [(f"{target}-xz", xz_archive_name(version, target)) for target in XZ_TARGETS]
    )


def bundle_files(version: str) -> List[str]:
    archives = all_release_archives(version)
    return archives + [name + ".sha256" for name in archives] + [sums_name(version), *INSTALLERS]


@dataclass(frozen=True)
class Latest:
    version: str
    published: str
    digests: Dict[str, str]


def render_latest(version: str, published: str, digests: Dict[str, str]) -> str:
    lines = ["format=1", f"version={version}", f"published={published}"]
    for key, name in latest_files(version):
        lines.append(f"{key}\t{DOWNLOADS_BASE}/v{version}/{name}\t{digests[name]}")
    return "\n".join(lines) + "\n"


def parse_latest(text: str) -> Latest:
    if "\r" in text or not text.endswith("\n"):
        raise PublishError("latest.txt must be LF text ending in a newline")
    lines = text[:-1].split("\n")
    if len(lines) < 3 or lines[0] != "format=1":
        raise PublishError("latest.txt does not start with format=1")
    if not lines[1].startswith("version="):
        raise PublishError("latest.txt has no version= line in the second line")
    version = lines[1][len("version="):]
    if not STABLE.fullmatch(version):
        raise PublishError(f"latest.txt names a version that is not stable: {version!r}")
    if not lines[2].startswith("published="):
        raise PublishError("latest.txt has no published= line in the third line")
    published = lines[2][len("published="):]
    if not DATE.fullmatch(published):
        raise PublishError(f"latest.txt published date is not YYYY-MM-DD: {published!r}")
    expected = latest_files(version)
    if len(lines) != 3 + len(expected):
        raise PublishError(f"latest.txt must list exactly {len(expected)} files, found {len(lines) - 3}")
    digests: Dict[str, str] = {}
    for line, (key, name) in zip(lines[3:], expected):
        fields = line.split("\t")
        url = f"{DOWNLOADS_BASE}/v{version}/{name}"
        if len(fields) != 3 or fields[0] != key or fields[1] != url or not SHA256.fullmatch(fields[2]):
            raise PublishError(f"latest.txt entry {key} is not the expected {name} row")
        digests[name] = fields[2]
    return Latest(version, published, digests)


def live_version_of(text: str) -> str:
    lines = text.split("\n")
    if not lines or lines[0] != "format=1":
        raise PublishError("the live latest.txt is not a format=1 manifest")
    found = [line[len("version="):] for line in lines if line.startswith("version=")]
    if len(found) != 1 or not STABLE.fullmatch(found[0]):
        raise PublishError("the live latest.txt does not name exactly one stable version")
    return found[0]


def verify_bundle(bundle_root: Path, version: str) -> Latest:
    vdir = bundle_root / f"v{version}"
    if vdir.is_symlink() or not vdir.is_dir():
        raise PublishError(f"{vdir} is missing or is not a directory")
    names = sorted(path.name for path in vdir.iterdir())
    expected = sorted(bundle_files(version))
    if names != expected:
        extra = sorted(set(names) - set(expected))
        missing = sorted(set(expected) - set(names))
        raise PublishError(f"v{version}/ must hold exactly the {len(expected)} release files (extra {extra}, missing {missing})")
    for name in names:
        require_file(vdir / name, f"v{version}/{name}")
    latest_path = bundle_root / "metacodes" / "latest.txt"
    require_file(latest_path, "metacodes/latest.txt")
    latest = parse_latest(read_text(latest_path))
    if latest.version != version:
        raise PublishError(f"latest.txt names {latest.version}, not {version}")
    sums = read_text(vdir / sums_name(version)).split("\n")
    for name in all_release_archives(version):
        digest = sha256_file(vdir / name)
        if name in latest.digests and latest.digests[name] != digest:
            raise PublishError(f"latest.txt digest for {name} differs from the archive")
        if (vdir / (name + ".sha256")).read_bytes() != f"{digest}  {name}\n".encode("ascii"):
            raise PublishError(f"{name}.sha256 does not match the archive")
        if f"{digest}  {name}" not in sums:
            raise PublishError(f"{sums_name(version)} does not list {name} with its digest")
    for name in INSTALLERS:
        if latest.digests[name] != sha256_file(vdir / name):
            raise PublishError(f"latest.txt digest for {name} differs from the file")
    return latest


def stage_bundle(version: str, dist: Path, installers: Dict[str, bytes], out: Path, published: str) -> Latest:
    validate_version(version)
    if not DATE.fullmatch(published):
        raise PublishError(f"published date is not YYYY-MM-DD: {published!r}")
    if not dist.is_dir() or dist.is_symlink():
        raise PublishError(f"dist is not a directory: {dist}")
    if out.exists() or out.is_symlink():
        raise PublishError(f"{out} already exists; stage into a new directory")
    digests: Dict[str, str] = {}
    for name in all_release_archives(version):
        require_file(dist / name, name)
        require_file(dist / (name + ".sha256"), name + ".sha256")
        digest = sha256_file(dist / name)
        if (dist / (name + ".sha256")).read_bytes() != f"{digest}  {name}\n".encode("ascii"):
            raise PublishError(f"{name}.sha256 does not match the archive")
        digests[name] = digest
    require_file(dist / sums_name(version), sums_name(version))
    sums = (dist / sums_name(version)).read_bytes()
    listed = sums.decode("ascii", errors="replace").split("\n")
    for name, digest in digests.items():
        if f"{digest}  {name}" not in listed:
            raise PublishError(f"{sums_name(version)} does not list {name} with its digest")
    for name in INSTALLERS:
        data = installers.get(name)
        if data is None or b"\r" in data:
            raise PublishError(f"{name} is missing or has CRLF line endings")
        digests[name] = sha256_bytes(data)
    vdir = out / f"v{version}"
    vdir.mkdir(parents=True)
    for name in all_release_archives(version):
        shutil.copyfile(dist / name, vdir / name)
        (vdir / (name + ".sha256")).write_bytes((dist / (name + ".sha256")).read_bytes())
    (vdir / sums_name(version)).write_bytes(sums)
    for name in INSTALLERS:
        (vdir / name).write_bytes(installers[name])
    latest_path = out / "metacodes" / "latest.txt"
    latest_path.parent.mkdir(parents=True)
    latest_path.write_bytes(render_latest(version, published, digests).encode("utf-8"))
    return verify_bundle(out, version)


def apply_markers(text: str, version: str, published: str) -> str:
    if not (VERSION_MARK.search(text) and DATE_MARK.search(text) and LINK_MARK.search(text)):
        raise PublishError("index.html lacks a data-release version, date or link marker")
    stamp = published.replace("-", ".")
    text = VERSION_MARK.sub(lambda match: match.group(1) + version + match.group(2), text)
    text = DATE_MARK.sub(lambda match: match.group(1) + published + match.group(2) + stamp + match.group(3), text)
    return LINK_MARK.sub(lambda match: match.group(1) + f"{RELEASES_PAGE}/tag/{version}" + match.group(2), text)


def fetch(url: str, dest: Optional[Path] = None) -> bytes:
    argv = ["curl", "-q", "-fsSL", "--retry", "3", "--connect-timeout", "30", "--max-time", "900"]
    if urlparse(url).hostname in LOOPBACK_HOSTS:
        argv += ["--noproxy", "*"]
    if dest is not None:
        argv += ["-o", str(dest)]
    proc = subprocess.run(argv + [url], capture_output=True, check=False)
    if proc.returncode != 0:
        raise PublishError(f"GET {url} failed (curl exit {proc.returncode})")
    return proc.stdout


def gh(*args: str) -> bytes:
    proc = subprocess.run(["gh", *args], capture_output=True, check=False)
    if proc.returncode != 0:
        detail = proc.stderr.decode("utf-8", errors="replace").strip() or f"exit {proc.returncode}"
        raise GhError(f"gh {' '.join(args[:2])} failed: {detail}")
    return proc.stdout


def gh_api_json(path: str) -> dict:
    return json.loads(gh("api", path).decode("utf-8"))


def github_release(version: str) -> dict:
    try:
        data = gh_api_json(f"repos/{REPO}/releases/tags/{version}")
    except GhError as error:
        if "HTTP 404" in str(error):
            raise PublishError(f"no GitHub Release for tag {version} in {REPO}; release.yml must draft it first") from None
        raise
    if data.get("draft"):
        raise PublishError(f"GitHub Release {version} is still a draft: publish the GitHub draft release first, then rerun")
    if data.get("prerelease"):
        raise PublishError(f"GitHub Release {version} is a prerelease; only stable releases reach the CDN")
    if data.get("tag_name") != version:
        raise PublishError(f"GitHub Release tag_name is {data.get('tag_name')!r}, not {version!r}")
    published_at = data.get("published_at") or ""
    if not re.match(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T", published_at):
        raise PublishError(f"GitHub Release {version} has no published_at date")
    return {"published": published_at[:10]}


def tag_commit(version: str) -> str:
    obj = gh_api_json(f"repos/{REPO}/git/ref/tags/{version}")["object"]
    sha, kind = obj["sha"], obj["type"]
    for _ in range(5):
        if kind != "tag":
            break
        obj = gh_api_json(f"repos/{REPO}/git/tags/{sha}")["object"]
        sha, kind = obj["sha"], obj["type"]
    if kind != "commit" or not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise PublishError(f"tag {version} does not peel to a commit")
    return sha


def fetch_status(url: str) -> Tuple[int, bytes]:
    argv = ["curl", "-q", "-sSL", "--retry", "3", "--connect-timeout", "30", "--max-time", "900", "-w", "\n%{http_code}"]
    if urlparse(url).hostname in LOOPBACK_HOSTS:
        argv += ["--noproxy", "*"]
    proc = subprocess.run(argv + [url], capture_output=True, check=False)
    if proc.returncode != 0:
        raise PublishError(f"GET {url} failed (curl exit {proc.returncode})")
    body, _, code = proc.stdout.rpartition(b"\n")
    if not code.isdigit():
        raise PublishError(f"GET {url} returned no HTTP status")
    return int(code), body


def live_version(bootstrap: bool) -> Optional[str]:
    url = f"{LIVE_BASE}/latest.txt?t={int(time.time())}"
    status, body = fetch_status(url)
    fallback = body.lstrip()[:1] == b"<"
    if status == 200 and not fallback:
        return live_version_of(body.decode("utf-8", errors="replace"))
    if status == 404 or (status == 200 and fallback):
        if bootstrap:
            return None
        raise PublishError(f"the live CDN latest.txt is missing or an HTML fallback page ({url}); pass --bootstrap for a first publish")
    raise PublishError(f"cannot read the live CDN latest.txt: HTTP {status} from {url}")


def check_monotonic(version: str, live: Optional[str], allow_rollback: bool) -> None:
    if live is None:
        return
    if parse_semver(version) < parse_semver(live) and not allow_rollback:
        raise PublishError(
            f"OlderThanLiveCdn: the live CDN already names {live}, newer than {version}; "
            "pass --allow-rollback to publish an older version"
        )


def release_assets(version: str, commit: str, work: Path) -> Tuple[Path, Dict[str, bytes]]:
    names = all_release_archives(version)
    names += [name + ".sha256" for name in names] + [sums_name(version)]
    dest = work / "release"
    dest.mkdir()
    patterns: List[str] = []
    for name in names:
        patterns += ["--pattern", name]
    gh("release", "download", version, "-R", REPO, "--dir", str(dest), *patterns)
    for name in names:
        require_file(dest / name, f"GitHub Release asset {name}")
    installers = {
        name: gh("api", "-H", "Accept: application/vnd.github.raw", f"repos/{REPO}/contents/scripts/{name}?ref={commit}")
        for name in INSTALLERS
    }
    return dest, installers


def ci_bundle(version: str, commit: str, work: Path) -> Path:
    runs = json.loads(
        gh("run", "list", "-R", REPO, "--workflow", WORKFLOW, "--limit", "100", "--json", "databaseId,headSha,createdAt")
        .decode("utf-8")
    )
    matching = sorted(
        (run for run in runs if run.get("headSha") == commit),
        key=lambda run: run.get("createdAt") or "",
        reverse=True,
    )
    for index, run in enumerate(matching):
        dest = work / f"ci-{index}"
        dest.mkdir()
        try:
            gh("run", "download", str(run["databaseId"]), "-R", REPO, "--name", ARTIFACT_PREFIX + version, "--dir", str(dest))
        except GhError:
            continue
        return dest
    raise PublishError(
        f"no release.yml run for {commit} holds the {ARTIFACT_PREFIX}{version} artifact "
        "(artifacts expire after 90 days); rerun with --from-release"
    )


def check_against_release(version: str, bundle_root: Path, release_dir: Path, installers: Dict[str, bytes]) -> None:
    vdir = bundle_root / f"v{version}"
    if sha256_file(vdir / sums_name(version)) != sha256_file(release_dir / sums_name(version)):
        raise PublishError(f"{sums_name(version)} differs between the CI bundle and the published GitHub Release")
    for name in all_release_archives(version):
        bundle_digest = sha256_file(vdir / name)
        release_digest = sha256_file(release_dir / name)
        if bundle_digest != release_digest:
            raise PublishError(f"{name}: CI bundle sha256 {bundle_digest} differs from the published release {release_digest}")
        if (release_dir / (name + ".sha256")).read_bytes() != (vdir / (name + ".sha256")).read_bytes():
            raise PublishError(f"{name}.sha256 differs between the CI bundle and the published GitHub Release")
    for name in INSTALLERS:
        if sha256_bytes(installers[name]) != sha256_file(vdir / name):
            raise PublishError(f"{name} differs between the CI bundle and scripts/{name} at tag {version}")


def finalize_latest(version: str, published: str, bundle_root: Path) -> str:
    digests = {name: sha256_file(bundle_root / f"v{version}" / name) for _, name in latest_files(version)}
    text = render_latest(version, published, digests)
    (bundle_root / "metacodes").mkdir(exist_ok=True)
    (bundle_root / "metacodes" / "latest.txt").write_bytes(text.encode("utf-8"))
    verify_bundle(bundle_root, version)
    return text


def git(repo: Path, *args: str) -> str:
    proc = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, check=False)
    if proc.returncode != 0:
        detail = proc.stderr.decode("utf-8", errors="replace").strip()
        raise PublishError(f"git {' '.join(args)} failed in {repo}: {detail}")
    return proc.stdout.decode("utf-8", errors="replace")


def git_probe(repo: Path, *args: str) -> Tuple[int, str]:
    proc = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, check=False)
    return proc.returncode, proc.stdout.decode("utf-8", errors="replace")


def git_bytes(repo: Path, *args: str) -> Tuple[int, bytes]:
    proc = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, check=False)
    return proc.returncode, proc.stdout


@dataclass(frozen=True)
class SitePlan:
    root: Path
    branch: str
    changed: bool
    resumed_branch: bool
    index_text: str
    latest_text: str


def fetch_origin(site: Path) -> None:
    proc = subprocess.run(["git", "-C", str(site), "fetch", "--quiet", "origin"], capture_output=True, check=False)
    if proc.returncode != 0:
        raise PublishError("cannot fetch origin for the site checkout: " + proc.stderr.decode("utf-8", errors="replace").strip())


class ReleaseNotesSpanFinder(HTMLParser):
    def __init__(self, text: str) -> None:
        super().__init__(convert_charrefs=False)
        self.text = text
        self.line_offsets: List[int] = []
        offset = 0
        for line in text.splitlines(keepends=True):
            self.line_offsets.append(offset)
            offset += len(line)
        self.spans: List[Tuple[int, int]] = []
        self.active_tag: Optional[str] = None
        self.active_start = 0
        self.depth = 0

    def _offset(self) -> int:
        line, col = self.getpos()
        if line - 1 < len(self.line_offsets):
            return self.line_offsets[line - 1] + col
        return len(self.text)

    def handle_starttag(self, tag: str, attrs: List[Tuple[str, Optional[str]]]) -> None:
        if self.active_tag is None:
            if any(name == "data-release-notes" for name, _ in attrs):
                self.active_tag = tag
                self.active_start = self._offset()
                self.depth = 1
        elif tag == self.active_tag:
            self.depth += 1

    def handle_startendtag(self, tag: str, attrs: List[Tuple[str, Optional[str]]]) -> None:
        if self.active_tag is None and any(name == "data-release-notes" for name, _ in attrs):
            start = self._offset()
            raw = self.get_starttag_text() or ""
            self.spans.append((start, start + len(raw)))

    def handle_endtag(self, tag: str) -> None:
        if self.active_tag is not None and tag == self.active_tag:
            self.depth -= 1
            if self.depth == 0:
                end = self.text.find(">", self._offset())
                if end != -1:
                    self.spans.append((self.active_start, end + 1))
                self.active_tag = None


def mask_release_notes(text: str) -> str:
    finder = ReleaseNotesSpanFinder(text)
    finder.feed(text)
    finder.close()
    if not finder.spans:
        return text
    parts: List[str] = []
    cursor = 0
    for start, end in finder.spans:
        parts.append(text[cursor:start])
        parts.append("<data-release-notes/>")
        cursor = end
    parts.append(text[cursor:])
    return "".join(parts)


def mask_markers(text: str) -> str:
    text = mask_release_notes(text)
    text = VERSION_MARK.sub(lambda match: match.group(1) + "?" + match.group(2), text)
    text = DATE_MARK.sub(lambda match: match.group(1) + "?" + match.group(2) + "?" + match.group(3), text)
    return LINK_MARK.sub(lambda match: match.group(1) + "?" + match.group(2), text)


def is_expected_publish_commit(
    site: Path,
    head: str,
    origin_main: str,
    branch: str,
    version: str,
    published: str,
    latest_text: str,
) -> bool:
    rc, ref = git_probe(site, "symbolic-ref", "-q", "HEAD")
    if rc != 0 or ref.strip() != f"refs/heads/{branch}":
        return False
    rc, parents_out = git_probe(site, "rev-list", "--parents", "-n", "1", "HEAD")
    if rc != 0 or parents_out.strip().split() != [head, origin_main]:
        return False
    rc, diff_out = git_bytes(site, "diff", "--name-only", "-z", origin_main, head)
    if rc != 0:
        return False
    changed_paths = [item.decode("utf-8", errors="surrogateescape") for item in diff_out.split(b"\x00") if item]
    if not changed_paths or not set(changed_paths) <= {"metacodes/latest.txt", "index.html"}:
        return False
    rc, base_index_bytes = git_bytes(site, "show", f"{origin_main}:index.html")
    if rc != 0:
        return False
    try:
        expected_index = apply_markers(base_index_bytes.decode("utf-8"), version, published).encode("utf-8")
    except (UnicodeDecodeError, PublishError):
        return False
    index_path = site / "index.html"
    latest_path = site / "metacodes" / "latest.txt"
    if index_path.is_symlink() or not index_path.is_file() or latest_path.is_symlink() or not latest_path.is_file():
        return False
    return index_path.read_bytes() == expected_index and latest_path.read_bytes() == latest_text.encode("utf-8")


def live_drift(site: Path) -> List[str]:
    drift: List[str] = []
    for name in SITE_FILES:
        if name == "metacodes/latest.txt":
            continue
        try:
            status, live = fetch_status(f"{SITE_ORIGIN}{name}?t={int(time.time())}")
        except PublishError as error:
            drift.append(f"{name} ({error})")
            continue
        if status != 200:
            drift.append(f"{name} (HTTP {status})")
            continue
        if name == "index.html":
            same = mask_markers(read_text(site / name)) == mask_markers(live.decode("utf-8", errors="replace"))
        else:
            same = (site / name).read_bytes() == live
        if not same:
            drift.append(name)
    return drift


def plan_site(site: Path, version: str, published: str, latest_text: str, allow_drift: bool) -> SitePlan:
    if not site.is_dir():
        raise PublishError(f"site repository not found: {site}")
    rc, top = git_probe(site, "rev-parse", "--show-toplevel")
    if rc != 0 or Path(top.strip()).resolve() != site:
        raise PublishError(f"{site} is not the top of a git checkout")
    status = git(site, "status", "--porcelain=v1", "--untracked-files=all")
    if status.strip():
        raise PublishError(
            "the site checkout is not clean; commit or stash these changes first:\n"
            + "\n".join(status.splitlines()[:10])
        )
    fetch_origin(site)
    head = git(site, "rev-parse", "HEAD").strip()
    rc, origin_main = git_probe(site, "rev-parse", "--verify", "-q", "refs/remotes/origin/main")
    origin_main = origin_main.strip()
    branch = f"cdn-publish/{version}"
    resumed_branch = False
    if rc != 0 or head != origin_main:
        if rc == 0 and is_expected_publish_commit(site, head, origin_main, branch, version, published, latest_text):
            resumed_branch = True
        else:
            raise PublishError(
                f"the site checkout is at {head[:12]} but origin/main is at {origin_main[:12] or 'nothing'}; "
                f"publish only from origin/main or an unmodified {branch} commit on top of origin/main. Update it first: "
                f"git -C {site} checkout main && git -C {site} pull --ff-only "
                "(if another cdn-publish branch is waiting for its PR, push and merge it first), then rerun"
            )
    for name in SITE_FILES:
        require_file(site / name, f"site file {name}")
    rc, _ = git_probe(site, "check-ignore", "-q", ".release/staging/index.html")
    if rc != 0:
        raise PublishError(".release/ must be git-ignored in the site checkout (the staging copy is not committed)")
    config = json.loads(read_text(site / "cloudbaserc.json"))
    app = config.get("app", {})
    if config.get("envId") != ENV_ID or app.get("serviceName") != SITE_SERVICE or app.get("deployPath") != SITE_DEPLOY_PATH:
        raise PublishError(f"cloudbaserc.json is not the metacode app at {SITE_DEPLOY_PATH} in {ENV_ID}")
    if app.get("root") != ".release/staging" or app.get("outputDir") != "." or app.get("installCommand") != "" or app.get("buildCommand") != "":
        raise PublishError("cloudbaserc.json app must have root .release/staging, outputDir ., and empty installCommand and buildCommand")
    drift = live_drift(site)
    if drift:
        if not allow_drift:
            raise PublishError(
                "the live site differs from the checkout in " + ", ".join(drift)
                + "; deploying would overwrite those files. Bring the checkout up to the live site, or pass --allow-site-drift to deploy anyway"
            )
        print("warning: deploying over live differences in " + ", ".join(drift), file=sys.stderr)
    index = read_text(site / "index.html")
    new_index = apply_markers(index, version, published)
    current_latest = read_text(site / "metacodes" / "latest.txt")
    changed = new_index != index or latest_text != current_latest
    if changed:
        rc, _ = git_probe(site, "rev-parse", "--verify", "-q", f"refs/heads/{branch}")
        if rc == 0:
            raise PublishError(f"branch {branch} already exists in {site}; check it out, delete it or rename it, then rerun")
        for variable in ("GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"):
            rc, _ = git_probe(site, "var", variable)
            if rc != 0:
                raise PublishError("git has no author identity in the site checkout; set user.name and user.email")
    return SitePlan(site, branch, changed, resumed_branch, new_index, latest_text)


def apply_site(plan: SitePlan, version: str) -> str:
    if not plan.changed:
        return git(plan.root, "rev-parse", "HEAD").strip()
    previous = git(plan.root, "rev-parse", "--abbrev-ref", "HEAD").strip()
    if previous == "HEAD":
        previous = git(plan.root, "rev-parse", "HEAD").strip()
    git(plan.root, "checkout", "-b", plan.branch)
    try:
        (plan.root / "metacodes" / "latest.txt").write_bytes(plan.latest_text.encode("utf-8"))
        (plan.root / "index.html").write_bytes(plan.index_text.encode("utf-8"))
        git(plan.root, "add", "--", "metacodes/latest.txt", "index.html")
        git(plan.root, "commit", "-m", f"metacodes {version}: point latest.txt and the homepage at the CDN release")
    except (PublishError, OSError):
        git_probe(plan.root, "reset", "-q", "--", "metacodes/latest.txt", "index.html")
        git_probe(plan.root, "checkout", "--", "metacodes/latest.txt", "index.html")
        git_probe(plan.root, "checkout", previous)
        git_probe(plan.root, "branch", "-D", plan.branch)
        raise
    return git(plan.root, "rev-parse", "HEAD").strip()


def stage_site(site: Path, staging: Path) -> None:
    release_dir = site / ".release"
    if release_dir.is_symlink() or staging.is_symlink():
        raise PublishError(f"{release_dir} and {staging} must not be links")
    release_dir.mkdir(exist_ok=True)
    if staging.exists():
        shutil.rmtree(staging)
    for name in SITE_FILES:
        destination = staging / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(site / name, destination)
    page = SITE_VERSION_MARK.search(read_text(staging / "index.html"))
    latest_lines = read_text(staging / "metacodes" / "latest.txt").splitlines()
    if page is None or f"version={page.group(1)}" not in latest_lines:
        raise PublishError("homepage and metacodes/latest.txt versions must match")


def deploy_site(site: Path) -> None:
    stage_site(site, site / ".release" / "staging")
    run_tcb(
        ["--config-file", str(site / "cloudbaserc.json"), "app", "deploy", "--cwd", ".", "--force", "--yes", "--json"],
        site / ".release" / "staging",
        "CloudBase app deploy",
    )


def tcb_argv(tcb_args: Sequence[str]) -> List[str]:
    return ["npx", "-y", "-p", TCB_PACKAGE, "tcb", *tcb_args]


def run_tcb(tcb_args: Sequence[str], cwd: Path, label: str) -> None:
    proc = subprocess.run(tcb_argv(tcb_args), cwd=str(cwd), env={**os.environ, "CI": "true"}, check=False)
    if proc.returncode != 0:
        raise PublishError(f"{label} failed (exit {proc.returncode}); see the output above")


def upload_downloads(version: str, bundle_root: Path, work: Path) -> None:
    vdir = bundle_root / f"v{version}"
    run_tcb(
        ["hosting", "deploy", str(vdir), f"downloads/metacodes/v{version}", "--env-id", ENV_ID, "--verify", "--json"],
        work,
        "CloudBase hosting upload",
    )
    fetched = work / "fetched"
    fetched.mkdir()
    for name in bundle_files(version):
        check_uploaded(f"{DOWNLOADS_BASE}/v{version}/{name}", fetched / name, sha256_file(vdir / name))


def check_uploaded(url: str, target: Path, expected: str) -> None:
    failure = f"{url} was not checked"
    for attempt in range(VERIFY_ATTEMPTS):
        if attempt:
            time.sleep(VERIFY_DELAY_S)
        try:
            fetch(url, dest=target)
        except PublishError as error:
            failure = f"phase 1 check failed: {error}"
            continue
        if sha256_file(target) == expected:
            return
        with target.open("rb") as handle:
            html = handle.read(1) == b"<"
        failure = f"{url} answered with an HTML page, not the uploaded file" if html else f"{url} serves different bytes than the bundle"
    raise PublishError(f"{failure}, after {VERIFY_ATTEMPTS} tries; latest.txt was not changed")


def verify_site(version: str, latest_text: str, site: Path) -> None:
    failure: Optional[PublishError] = None
    for attempt in range(VERIFY_ATTEMPTS):
        if attempt:
            time.sleep(VERIFY_DELAY_S)
        try:
            live = fetch(f"{LIVE_BASE}/latest.txt?version={version}&t={int(time.time())}").decode("utf-8", errors="replace")
            if live != latest_text:
                raise PublishError("the live metacodes/latest.txt differs from the staged file")
            index = fetch(f"{SITE_ORIGIN}?t={int(time.time())}").decode("utf-8", errors="replace")
            if f'data-release="version">{version}<' not in index:
                raise PublishError(f"the live homepage does not show {version}")
            for name in INSTALLERS:
                url = f"{LIVE_BASE}/{name}"
                body = fetch(f"{url}?t={int(time.time())}")
                if body != (site / "metacodes" / name).read_bytes():
                    served = "answered with an HTML page" if body[:1] == b"<" else "serves different bytes"
                    raise PublishError(f"{url} {served}, not the site checkout's metacodes/{name}")
            return
        except PublishError as error:
            failure = error
    raise PublishError(f"deployed, but live verification failed after {VERIFY_ATTEMPTS} tries: {failure}")


def print_plan(version: str, live: Optional[str], bundle_root: Path, plan: SitePlan, site: Path) -> None:
    print(f"plan: publish {version}; live CDN latest.txt {live or '(none)'} -> {version}")
    vdir = bundle_root / f"v{version}"
    for name in bundle_files(version):
        path = vdir / name
        print(f"  v{version}/{name}  {path.stat().st_size} bytes  sha256 {sha256_file(path)}")
    latest_path = bundle_root / "metacodes" / "latest.txt"
    print(f"  metacodes/latest.txt  {latest_path.stat().st_size} bytes  sha256 {sha256_file(latest_path)}")
    print("would run:")
    print("  " + shlex.join(tcb_argv(["hosting", "deploy", str(vdir), f"downloads/metacodes/v{version}", "--env-id", ENV_ID, "--verify", "--json"])))
    print("  " + shlex.join(tcb_argv(["--config-file", str(site / "cloudbaserc.json"), "app", "deploy", "--cwd", ".", "--force", "--yes", "--json"])) + "  (from .release/staging)")
    if plan.changed:
        print(f"site: would commit metacodes/latest.txt and index.html on new branch {plan.branch} in {site} (not pushed)")
    elif plan.resumed_branch:
        print(f"site: would reuse existing commit on branch {plan.branch} in {site} (no new commit)")
    else:
        print(f"site: already names {version}; no commit")


def publish(args: argparse.Namespace) -> int:
    version = validate_version(args.version)
    site = Path(args.site_repo).expanduser().resolve()
    release = github_release(version)
    commit = tag_commit(version)
    live = live_version(args.bootstrap)
    check_monotonic(version, live, args.allow_rollback)
    with tempfile.TemporaryDirectory(prefix=f"cdn-publish-{version}-") as scratch:
        work = Path(scratch)
        release_dir, installers = release_assets(version, commit, work)
        if args.from_release:
            bundle_root = work / "bundle"
            stage_bundle(version, release_dir, installers, bundle_root, release["published"])
        else:
            bundle_root = ci_bundle(version, commit, work)
            verify_bundle(bundle_root, version)
        check_against_release(version, bundle_root, release_dir, installers)
        latest_text = finalize_latest(version, release["published"], bundle_root)
        plan = plan_site(site, version, release["published"], latest_text, args.allow_site_drift)
        if args.dry_run:
            print_plan(version, live, bundle_root, plan, site)
            return 0
        upload_downloads(version, bundle_root, work)
        check_monotonic(version, live_version(args.bootstrap), args.allow_rollback)
        commit_sha = apply_site(plan, version)
        deploy_site(site)
        verify_site(version, latest_text, site)
    print(f"published {version}: {DOWNLOADS_BASE}/v{version} verified; {LIVE_BASE}/latest.txt names {version}")
    if plan.changed or plan.resumed_branch:
        if plan.changed:
            print(f"site: committed {commit_sha} on branch {plan.branch} in {site} (not pushed)")
        else:
            print(f"site: kept existing commit {commit_sha} on branch {plan.branch} in {site} (not pushed)")
        print("next, by a person:")
        print(f"  1. git -C {site} push -u origin {plan.branch}")
        print(f"  2. gh pr create -R {SITE_SLUG} --head {plan.branch} --fill")
        print(f"  3. write the Chinese 本次更新 summary for {version} in index.html (the ul with data-release-notes) before merging")
        print(f"  4. after the site PR merges, pull main and run publish {version} again to put the summary live: git -C {site} checkout main && git -C {site} pull --ff-only && python3 scripts/cdn_publish.py publish {version} --site-repo {site}")
    else:
        print(f"site: already names {version}; nothing to commit")
    return 0


def stage(args: argparse.Namespace) -> int:
    installers = {}
    for name in INSTALLERS:
        path = args.repo_root / "scripts" / name
        require_file(path, f"scripts/{name}")
        installers[name] = path.read_bytes()
    published = args.published or datetime.now(timezone.utc).strftime("%Y-%m-%d")
    stage_bundle(args.version, args.dist, installers, args.out, published)
    print(args.out)
    return 0


def find_cli_archives(dist: Path) -> Tuple[str, Dict[Tuple[str, str], Path]]:
    if not dist.is_dir() or dist.is_symlink():
        raise PublishError(f"dist is not a directory: {dist}")
    found: Dict[Tuple[str, str], Tuple[str, Path]] = {}
    entries = sorted(dist.iterdir())
    for slot in archive_slots():
        target, suffix = slot
        pattern = re.compile(rf"^metacodes-(?P<version>[0-9][0-9A-Za-z.+-]*)-{re.escape(target)}\.{re.escape(suffix)}$")
        matches = [(match.group("version"), path) for path in entries for match in [pattern.match(path.name)] if match]
        if not matches:
            raise PublishError(f"no metacodes .{suffix} archive for {target} in {dist}")
        if len(matches) > 1:
            raise PublishError(f"multiple metacodes .{suffix} archives for {target}: {', '.join(path.name for _, path in matches)}")
        found[slot] = matches[0]
    versions = sorted({version for version, _ in found.values()})
    if len(versions) != 1:
        raise PublishError(f"expected one metacodes version in {dist}, found {versions}")
    return versions[0], {slot: path for slot, (_, path) in found.items()}


def find_lean_archives(dist: Path, expected_version: str) -> Dict[Tuple[str, str], Path]:
    if not dist.is_dir() or dist.is_symlink():
        raise PublishError(f"dist is not a directory: {dist}")
    found: Dict[Tuple[str, str], Path] = {}
    entries = sorted(dist.iterdir())
    for slot in lean_archive_slots():
        target, suffix = slot
        name = lean_slot_name(expected_version, slot)
        matches = [path for path in entries if path.name == name]
        if not matches:
            raise PublishError(f"no Lean kernel .{suffix} archive for {target} in {dist}")
        found[slot] = matches[0]
    return found


def run_script(script: Path, *args: str, label: str) -> None:
    proc = subprocess.run([sys.executable, str(script), *args], capture_output=True, check=False)
    if proc.returncode != 0:
        detail = (
            proc.stderr.decode("utf-8", errors="replace").strip()
            or proc.stdout.decode("utf-8", errors="replace").strip()
            or f"exit {proc.returncode}"
        )
        raise PublishError(f"{label} failed: {detail}")


def rehearse_bundle(dist: Path, repo_root: Path, work: Path, published: Optional[str] = None) -> Latest:
    if work.exists() or work.is_symlink():
        raise PublishError(f"{work} already exists; rehearse into a new directory")
    coordinate, archives = find_cli_archives(dist)
    try:
        base, development = contract.base_of_built(coordinate)
    except CutError as error:
        raise PublishError(str(error)) from None
    validate_version(base)
    digests: Dict[Tuple[str, str], str] = {}
    for slot, src_archive in archives.items():
        src_sidecar = dist / (src_archive.name + ".sha256")
        require_file(src_archive, src_archive.name)
        require_file(src_sidecar, src_sidecar.name)
        digest = sha256_file(src_archive)
        if src_sidecar.read_bytes() != f"{digest}  {src_archive.name}\n".encode("ascii"):
            raise PublishError(f"{src_sidecar.name} does not match {src_archive.name}")
        digests[slot] = digest
    lean_archives = find_lean_archives(dist, coordinate)
    lean_digests: Dict[Tuple[str, str], str] = {}
    for slot, src_archive in lean_archives.items():
        src_sidecar = dist / (src_archive.name + ".sha256")
        require_file(src_archive, src_archive.name)
        require_file(src_sidecar, src_sidecar.name)
        digest = sha256_file(src_archive)
        if src_sidecar.read_bytes() != f"{digest}  {src_archive.name}\n".encode("ascii"):
            raise PublishError(f"{src_sidecar.name} does not match {src_archive.name}")
        lean_digests[slot] = digest
    installers: Dict[str, bytes] = {}
    for name in INSTALLERS:
        path = repo_root / "scripts" / name
        require_file(path, f"scripts/{name}")
        installers[name] = path.read_bytes()
    cdn_dist = work / "cdn-dist"
    cdn_dist.mkdir(parents=True)
    for slot, src_archive in archives.items():
        dest_name = slot_name(base, slot) if development else src_archive.name
        shutil.copyfile(src_archive, cdn_dist / dest_name)
        if development:
            (cdn_dist / (dest_name + ".sha256")).write_bytes(f"{digests[slot]}  {dest_name}\n".encode("ascii"))
        else:
            shutil.copyfile(dist / (src_archive.name + ".sha256"), cdn_dist / (dest_name + ".sha256"))
    for slot, src_archive in lean_archives.items():
        dest_name = lean_slot_name(base, slot) if development else src_archive.name
        shutil.copyfile(src_archive, cdn_dist / dest_name)
        if development:
            (cdn_dist / (dest_name + ".sha256")).write_bytes(f"{lean_digests[slot]}  {dest_name}\n".encode("ascii"))
        else:
            shutil.copyfile(dist / (src_archive.name + ".sha256"), cdn_dist / (dest_name + ".sha256"))
    scripts_dir = Path(__file__).resolve().parent
    if not development:
        published_dir = work / "published"
        run_script(
            scripts_dir / "agentcore_release.py",
            "--repo-root", str(repo_root),
            "fetch-published-sums",
            "--out", str(published_dir),
            "--skip", base,
            label="fetch-published-sums",
        )
        run_script(
            scripts_dir / "agentcore_release.py",
            "--repo-root", str(repo_root),
            "verify-dist",
            "--product", "metacodes",
            "--dist", str(cdn_dist),
            "--published-sums", str(published_dir),
            label="verify-dist",
        )
    run_script(scripts_dir / "release_sums.py", str(cdn_dist), base, label="release_sums")
    date = published or datetime.now(timezone.utc).strftime("%Y-%m-%d")
    return stage_bundle(base, cdn_dist, installers, work / "cdn", date)


def rehearse(args: argparse.Namespace) -> int:
    rehearse_bundle(args.dist, args.repo_root, args.work, args.published)
    print(args.work / "cdn")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="cdn_publish.py")
    commands = parser.add_subparsers(dest="command", required=True)
    staged = commands.add_parser("stage")
    staged.add_argument("--version", required=True)
    staged.add_argument("--dist", required=True, type=Path)
    staged.add_argument("--repo-root", required=True, type=Path)
    staged.add_argument("--out", required=True, type=Path)
    staged.add_argument("--published")
    rehearsed = commands.add_parser("rehearse")
    rehearsed.add_argument("--dist", required=True, type=Path)
    rehearsed.add_argument("--repo-root", required=True, type=Path)
    rehearsed.add_argument("--work", required=True, type=Path)
    rehearsed.add_argument("--published")
    publishing = commands.add_parser("publish")
    publishing.add_argument("version")
    publishing.add_argument("--dry-run", action="store_true")
    publishing.add_argument("--allow-rollback", action="store_true")
    publishing.add_argument("--bootstrap", action="store_true")
    publishing.add_argument("--from-release", action="store_true")
    publishing.add_argument("--site-repo", required=True, metavar="SITE_REPO", help="a checkout of shuzuan-org/metacode-site")
    publishing.add_argument("--allow-site-drift", action="store_true")
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        if args.command == "stage":
            return stage(args)
        if args.command == "rehearse":
            return rehearse(args)
        return publish(args)
    except (PublishError, OSError) as error:
        print(f"cdn publish: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

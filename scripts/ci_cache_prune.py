from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
import re
import sys
from typing import Callable, Dict, Iterable, List, Optional, Sequence, TextIO, Tuple
import urllib.error
import urllib.parse
import urllib.request

ZIG_WARM_CACHE_KEY_RE = re.compile(
    r"^(?P<line>zig-[0-9]+(?:\.[0-9]+)*-[A-Za-z0-9._-]+)-run-(?P<run_id>[0-9]+)-(?P<attempt>[0-9]+)\Z"
)
REPOSITORY_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\Z")
API_VERSION = "2022-11-28"
DEFAULT_API_BASE = "https://api.github.com"
PAGE_SIZE = 100
MAX_PAGES = 20
HTTP_TIMEOUT_SECONDS = 30
LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})


@dataclass(frozen=True)
class CacheEntry:
    cache_id: int
    key: str
    ref: str
    size_in_bytes: int
    line: str
    run_id: int
    attempt: int


@dataclass(frozen=True)
class PrunePlan:
    matched_lines: int
    eligible_lines: int
    superseded: Tuple[CacheEntry, ...]


def validate_repository(repository: str) -> str:
    if not REPOSITORY_RE.fullmatch(repository):
        raise ValueError(f"invalid repository: {repository!r}")
    owner, name = repository.split("/", 1)
    if owner in (".", "..") or name in (".", ".."):
        raise ValueError(f"invalid repository: {repository!r}")
    return repository


def validate_api_base(api_base: str) -> str:
    parsed = urllib.parse.urlsplit(api_base)
    if not parsed.netloc:
        raise ValueError(f"invalid api_base: {api_base!r}")
    if parsed.scheme == "https":
        return api_base.rstrip("/")
    if parsed.scheme == "http" and (parsed.hostname or "").lower() in LOOPBACK_HOSTS:
        return api_base.rstrip("/")
    raise ValueError(f"unsupported api_base scheme: {api_base!r}")


def format_http_error(exc: Exception) -> str:
    if not isinstance(exc, urllib.error.HTTPError):
        return str(exc)
    detail = ""
    try:
        raw = exc.read(512)
        if raw:
            text = raw.decode("utf-8", errors="replace").strip()
            try:
                body = json.loads(text)
            except ValueError:
                detail = text
            else:
                if isinstance(body, dict) and isinstance(body.get("message"), str):
                    detail = body["message"]
                else:
                    detail = text
    except Exception:
        detail = ""
    finally:
        exc.close()
    return f"{exc}: {detail}" if detail else str(exc)


def parse_zig_warm_cache(raw: dict) -> Optional[CacheEntry]:
    cache_id = raw.get("id")
    key = raw.get("key")
    ref = raw.get("ref")
    size = raw.get("size_in_bytes", 0)
    if isinstance(cache_id, bool) or not isinstance(cache_id, int) or cache_id <= 0:
        return None
    if not isinstance(key, str) or not isinstance(ref, str):
        return None
    if isinstance(size, bool) or not isinstance(size, int) or size < 0:
        size = 0
    match = ZIG_WARM_CACHE_KEY_RE.fullmatch(key)
    if match is None:
        return None
    return CacheEntry(
        cache_id=cache_id,
        key=key,
        ref=ref,
        size_in_bytes=size,
        line=match.group("line"),
        run_id=int(match.group("run_id")),
        attempt=int(match.group("attempt")),
    )


def plan_prune(raw_caches: Iterable[dict], current_run_id: int, target_ref: str) -> PrunePlan:
    by_line: Dict[str, List[CacheEntry]] = {}
    seen_ids = set()
    for raw in raw_caches:
        if not isinstance(raw, dict):
            continue
        entry = parse_zig_warm_cache(raw)
        if entry is None or entry.ref != target_ref or entry.cache_id in seen_ids:
            continue
        seen_ids.add(entry.cache_id)
        by_line.setdefault(entry.line, []).append(entry)

    eligible_lines = 0
    superseded: List[CacheEntry] = []
    for line in sorted(by_line):
        entries = by_line[line]
        current_entries = [entry for entry in entries if entry.run_id == current_run_id]
        if not current_entries:
            continue
        eligible_lines += 1
        keep_attempt = max(entry.attempt for entry in current_entries)
        for entry in entries:
            if entry.run_id < current_run_id or (
                entry.run_id == current_run_id and entry.attempt < keep_attempt
            ):
                superseded.append(entry)

    superseded.sort(key=lambda entry: (entry.line, entry.run_id, entry.attempt, entry.cache_id))
    return PrunePlan(
        matched_lines=len(by_line),
        eligible_lines=eligible_lines,
        superseded=tuple(superseded),
    )


class GitHubCacheApi:
    def __init__(
        self,
        repository: str,
        token: str,
        api_base: str = DEFAULT_API_BASE,
        page_size: int = PAGE_SIZE,
        max_pages: int = MAX_PAGES,
    ) -> None:
        self.repository = validate_repository(repository)
        if not token:
            raise ValueError("missing GitHub token")
        self.token = token
        self.api_base = validate_api_base(api_base)
        self.page_size = page_size
        self.max_pages = max_pages

    def _headers(self) -> Dict[str, str]:
        return {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {self.token}",
            "X-GitHub-Api-Version": API_VERSION,
            "User-Agent": "metacodes-ci-cache-prune",
        }

    def list_caches(self, ref: str) -> List[dict]:
        found: List[dict] = []
        encoded_ref = urllib.parse.quote(ref, safe="")
        for page in range(1, self.max_pages + 1):
            url = (
                f"{self.api_base}/repos/{self.repository}/actions/caches"
                f"?per_page={self.page_size}&page={page}&ref={encoded_ref}"
                "&sort=created_at&direction=desc"
            )
            request = urllib.request.Request(url, headers=self._headers(), method="GET")
            with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT_SECONDS) as response:
                payload = json.loads(response.read().decode("utf-8"))
            if not isinstance(payload, dict):
                raise ValueError("unexpected actions/caches response object")
            batch = payload.get("actions_caches", [])
            if not isinstance(batch, list):
                raise ValueError("unexpected actions_caches payload")
            found.extend(batch)
            total_count = payload.get("total_count")
            if isinstance(total_count, int) and not isinstance(total_count, bool) and len(found) >= total_count:
                return found
            if len(batch) < self.page_size:
                return found
        raise RuntimeError(f"actions/caches pagination exceeded {self.max_pages} pages")

    def delete_cache(self, cache_id: int) -> bool:
        url = f"{self.api_base}/repos/{self.repository}/actions/caches/{cache_id}"
        request = urllib.request.Request(url, headers=self._headers(), method="DELETE")
        try:
            with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT_SECONDS):
                return True
        except urllib.error.HTTPError as error:
            if error.code == 404:
                error.close()
                return False
            raise


def execute_prune(
    list_caches: Callable[[str], List[dict]],
    delete_cache: Callable[[int], bool],
    *,
    current_run_id: int,
    target_ref: str,
    dry_run: bool,
    out: Optional[TextIO] = None,
    err: Optional[TextIO] = None,
) -> int:
    stdout = sys.stdout if out is None else out
    stderr = sys.stderr if err is None else err
    try:
        raw_caches = list_caches(target_ref)
    except Exception as exc:
        stderr.write(f"cache prune list failed: {format_http_error(exc)}\n")
        return 1

    plan = plan_prune(raw_caches, current_run_id, target_ref)
    deleted = 0
    reclaimed = 0
    failures = 0

    for entry in plan.superseded:
        if dry_run:
            stdout.write(f"would delete {entry.key} (id={entry.cache_id}, {entry.size_in_bytes} B)\n")
            deleted += 1
            reclaimed += entry.size_in_bytes
            continue
        try:
            removed = delete_cache(entry.cache_id)
        except Exception as exc:
            stderr.write(f"cache prune delete failed for {entry.key} (id={entry.cache_id}): {format_http_error(exc)}\n")
            failures += 1
            continue
        if removed:
            stdout.write(f"deleted {entry.key} (id={entry.cache_id}, {entry.size_in_bytes} B)\n")
            deleted += 1
            reclaimed += entry.size_in_bytes
        else:
            stdout.write(f"already absent {entry.key} (id={entry.cache_id})\n")

    verb = "would reclaim" if dry_run else "reclaimed"
    stdout.write(
        f"warm cache prune: run={current_run_id} ref={target_ref} "
        f"matched_lines={plan.matched_lines} eligible_lines={plan.eligible_lines} "
        f"targets={len(plan.superseded)} deleted={deleted} failures={failures} "
        f"{verb}={reclaimed / (1024 * 1024):.1f} MiB\n"
    )
    return 1 if failures else 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Delete superseded Zig warm-cache entries after a main warm run saves fresh entries."
    )
    parser.add_argument("--repository", required=True)
    parser.add_argument("--run-id", required=True, type=int)
    parser.add_argument("--ref", default="refs/heads/main")
    parser.add_argument("--api-base", default=None)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--best-effort", action="store_true")
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    if args.run_id <= 0:
        sys.stderr.write("run-id must be positive\n")
        return 0 if args.best_effort else 1
    if not args.ref:
        sys.stderr.write("ref must not be empty\n")
        return 0 if args.best_effort else 1
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    api_base = args.api_base or os.environ.get("GITHUB_API_URL") or DEFAULT_API_BASE
    try:
        api = GitHubCacheApi(args.repository, token, api_base=api_base)
    except ValueError as exc:
        sys.stderr.write(f"cache prune setup failed: {exc}\n")
        return 0 if args.best_effort else 1
    rc = execute_prune(
        api.list_caches,
        api.delete_cache,
        current_run_id=args.run_id,
        target_ref=args.ref,
        dry_run=args.dry_run,
    )
    return 0 if args.best_effort else rc


if __name__ == "__main__":
    raise SystemExit(main())

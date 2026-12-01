from __future__ import annotations

import json
import re
import threading
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor
from typing import Any, Dict, Iterable, List
from urllib.request import Request, urlopen

from bench.harbor.command import HARNESSES

NPM_REGISTRY = "https://registry.npmjs.org/"
NPM_ABBREVIATED = "application/vnd.npm.install-v1+json"
RELEASE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
LISTED = 30
FRESH_SECONDS = 3600
FETCH_TIMEOUT = 20


def npm_versions(package: str) -> List[str]:
    request = Request(NPM_REGISTRY + urllib.parse.quote(package, safe="@"),
                      headers={"Accept": NPM_ABBREVIATED, "User-Agent": "metacodes-bench"})
    with urlopen(request, timeout=FETCH_TIMEOUT) as response:
        return list(json.load(response).get("versions") or {})


def newest_releases(versions: Iterable[str], limit: int = LISTED) -> List[str]:
    releases = {v for v in versions if RELEASE.fullmatch(v)}
    return sorted(releases, key=lambda v: tuple(int(part) for part in v.split(".")), reverse=True)[:limit]


class HarnessVersions:
    def __init__(self):
        self.lock = threading.Lock()
        self.cached: Dict[str, tuple] = {}

    def listing(self) -> Dict[str, Any]:
        with ThreadPoolExecutor(max_workers=len(HARNESSES)) as pool:
            found = dict(zip(HARNESSES, pool.map(self.harness, HARNESSES)))
        return {"harnesses": found}

    def harness(self, name: str) -> Dict[str, Any]:
        with self.lock:
            cached = self.cached.get(name)
        if cached and time.monotonic() - cached[0] < FRESH_SECONDS:
            return cached[1]
        try:
            versions = newest_releases(v for package in HARNESSES[name]["npm_packages"] for v in npm_versions(package))
        except Exception as exc:
            return {"versions": [], "latest": None, "error": f"读取 npm 版本失败（{type(exc).__name__}），请手动填写"}
        entry = {"versions": versions, "latest": versions[0] if versions else None}
        with self.lock:
            self.cached[name] = (time.monotonic(), entry)
        return entry

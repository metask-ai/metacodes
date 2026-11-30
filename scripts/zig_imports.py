#!/usr/bin/env python3
from __future__ import annotations

import posixpath
import re
from collections import deque
from dataclasses import dataclass, field
from typing import Callable, Dict, FrozenSet, Iterable, List, Optional, Sequence, Set, Tuple

BUILTIN_MODULES = frozenset({"std", "builtin"})
GENERATED_MODULES = frozenset({"build_info", "project_harness_build_options"})
BUILD = "build.zig"
NAMED_MODULES = {
    "metacodes-internal": "src/internal.zig",
    "metacodes-core": "src/lib.zig",
    "platform": "packages/base/src/platform/platform.zig",
    "code_runtime": "packages/base/src/code/runtime.zig",
    "hl": "lib/highlight-zig/src/lib.zig",
    "bench_assets": "scripts/bench_assets.zig",
    "metask_agentcore_types": "sdk/zig/types.zig",
    "metask_agentcore_protocol": "sdk/zig/protocol.zig",
}
MAX_HOPS = 64

LEXEME = re.compile(r'\\\\[^\n]*|"(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)*\'|//[^\n]*')
CHAIN = r'((?:\s*\.\s*[A-Za-z_]\w*)*)'
BUILTIN_CALL = re.compile(r'@(import|embedFile)\(\s*"((?:[^"\\\n]|\\.)*)"\s*\)' + CHAIN)
NAMESPACE_TOKEN = re.compile(
    r'"(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)*\''
    r'|\bpub\s+const\s+([A-Za-z_]\w*)\s*=\s*(?:(struct)\s*\{|@import\(\s*"((?:[^"\\\n]|\\.)*)"\s*\)' + CHAIN + r'\s*;)'
    r'|[{}]'
)
TEST_DECL = re.compile(r'(?:^|[;{}])\s*test\b\s*(?:"(?:[^"\\\n]|\\.)*"|[A-Za-z_]\w*)?\s*\{', re.M)
OPAQUE_EMBED = re.compile(r'@embedFile\((?!\s*"(?:[^"\\\n]|\\.)*"\s*\))')
NAME = re.compile(r'[A-Za-z_]\w*')


def code_of(text: str) -> str:
    return LEXEME.sub(lambda match: match.group() if match.group()[0] in "\"'" else "", text)


def names_of(chain: str) -> Tuple[str, ...]:
    return tuple(NAME.findall(chain))


@dataclass(frozen=True)
class Namespace:
    imports: Dict[Tuple[str, ...], Tuple[str, Tuple[str, ...]]]
    structs: FrozenSet[Tuple[str, ...]]


def namespace_of(code: str) -> Namespace:
    imports: Dict[Tuple[str, ...], Tuple[str, Tuple[str, ...]]] = {}
    structs: Set[Tuple[str, ...]] = set()
    stack: List[Optional[str]] = []
    for match in NAMESPACE_TOKEN.finditer(code):
        token = match.group()
        if token == "{":
            stack.append(None)
        elif token == "}":
            if stack:
                stack.pop()
        elif match.group(1):
            named = None not in stack
            key = tuple(stack) + (match.group(1),) if named else ()
            if match.group(2):
                if named:
                    structs.add(key)
                stack.append(match.group(1) if named else None)
            elif named:
                imports[key] = (match.group(3), names_of(match.group(4) or ""))
    return Namespace(imports, frozenset(structs))


def test_count(code: str) -> int:
    return len(TEST_DECL.findall(code))


def module_namespace(root: str, path: str) -> str:
    relative = posixpath.relpath(path, posixpath.dirname(root))
    return relative[:-len(".zig")].replace("/", ".")


@dataclass
class Graph:
    files: FrozenSet[str]
    edges: Dict[str, Set[str]] = field(default_factory=dict)
    local: Dict[str, Set[str]] = field(default_factory=dict)
    embeds: Dict[str, Set[str]] = field(default_factory=dict)
    tests: Dict[str, int] = field(default_factory=dict)
    errors: List[str] = field(default_factory=list)

    def dependents(self) -> Dict[str, Set[str]]:
        reverse: Dict[str, Set[str]] = {}
        for source, targets in self.edges.items():
            for target in targets:
                reverse.setdefault(target, set()).add(source)
        return reverse

    def reverse_closure(self, changed: Iterable[str]) -> Set[str]:
        reverse = self.dependents()
        found = set(changed)
        queue = deque(found)
        while queue:
            for source in reverse.get(queue.popleft(), ()):
                if source not in found:
                    found.add(source)
                    queue.append(source)
        return found

    def module_files(self, root: str) -> Set[str]:
        found = {root}
        queue = deque(found)
        while queue:
            for target in self.local.get(queue.popleft(), ()):
                if target not in found:
                    found.add(target)
                    queue.append(target)
        return found

    def embedded(self) -> Set[str]:
        return {target for targets in self.embeds.values() for target in targets}


def build_graph(read: Callable[[str], str], paths: Sequence[str], modules: Dict[str, str]) -> Graph:
    graph = Graph(files=frozenset(paths))
    codes: Dict[str, str] = {}
    namespaces: Dict[str, Namespace] = {}
    roots = frozenset(modules.values())

    def code(path: str) -> str:
        if path not in codes:
            codes[path] = code_of(read(path))
        return codes[path]

    def namespace(path: str) -> Namespace:
        if path not in namespaces:
            namespaces[path] = namespace_of(code(path))
        return namespaces[path]

    def target_file(importer: str, target: str) -> Optional[str]:
        if target.endswith(".zig"):
            return posixpath.normpath(posixpath.join(posixpath.dirname(importer), target))
        return modules.get(target)

    def through(start: str, names: Tuple[str, ...]) -> List[str]:
        reached: List[str] = []
        current = start
        for _ in range(MAX_HOPS):
            if current not in graph.files:
                raise LookupError(f"{current} is not a known source file")
            decls = namespace(current)
            hop = None
            for length in range(1, len(names) + 1):
                key = names[:length]
                if key in decls.imports:
                    hop = length, decls.imports[key]
                    break
                if key not in decls.structs:
                    break
            if hop is None:
                return reached + [current]
            length, (target, chain) = hop
            following = target_file(current, target)
            if following is None:
                raise LookupError(f"{current} re-exports the unknown module {target!r}")
            if current not in roots:
                reached.append(current)
            current, names = following, chain + names[length:]
        raise LookupError(f"re-exports from {start} do not end after {MAX_HOPS} hops")

    for path in paths:
        edges: Set[str] = set()
        local: Set[str] = set()
        embeds: Set[str] = set()
        try:
            text = code(path)
            graph.tests[path] = test_count(text)
            if OPAQUE_EMBED.search(text):
                raise LookupError(f"{path} embeds a file whose path is not a string literal")
            for kind, target, chain in BUILTIN_CALL.findall(text):
                if kind == "embedFile":
                    embedded = posixpath.normpath(posixpath.join(posixpath.dirname(path), target))
                    edges.add(embedded)
                    embeds.add(embedded)
                elif target.endswith(".zig"):
                    found = target_file(path, target)
                    if found not in graph.files:
                        raise LookupError(f"{path} imports {target}, which is not a known source file")
                    edges.add(found)
                    local.add(found)
                elif target in BUILTIN_MODULES:
                    continue
                elif target in GENERATED_MODULES:
                    edges.add(BUILD)
                elif target in modules:
                    edges.update(through(modules[target], names_of(chain)))
                else:
                    raise LookupError(f"{path} imports the unknown module {target!r}")
        except (LookupError, OSError, UnicodeDecodeError, RuntimeError) as exc:
            graph.errors.append(str(exc))
        graph.edges[path] = edges
        graph.local[path] = local
        graph.embeds[path] = embeds
    return graph

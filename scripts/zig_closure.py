#!/usr/bin/env python3
from __future__ import annotations

import bisect
import posixpath
import re
from dataclasses import dataclass, field
from typing import Callable, Dict, FrozenSet, Iterable, List, Optional, Set, Tuple

TOKEN = re.compile(
    r'(?P<skip>//[^\n]*|\\\\[^\n]*|\s+)'
    r'|(?P<string>"(?:[^"\\\n]|\\.)*")'
    r"|(?P<char>'(?:[^'\\\n]|\\.)*')"
    r'|(?P<builtin>@[A-Za-z_]\w*)'
    r'|(?P<quoted>@"(?:[^"\\\n]|\\.)*")'
    r'|(?P<ident>[A-Za-z_]\w*)'
    r'|(?P<number>\d(?:\w|\.(?=\d))*)'
    r'|(?P<punct>.)',
    re.S,
)
NO_FILES = ("std", "builtin")
BUILD_OUTPUT = "zig-out/"
BUILT_BINARY = re.compile(r"zig-out/bin/([A-Za-z0-9_.-]+?)(?:\.exe)?$")
Token = Tuple[str, str]


@dataclass(frozen=True)
class Ref:
    spec: str
    chain: Tuple[str, ...]


@dataclass
class Namespace:
    members: Dict[str, object] = field(default_factory=dict)


OPAQUE = "opaque"


@dataclass
class Parsed:
    uses: List[Ref]
    exports: List[Ref]
    table: Namespace
    strings: List[str]
    embeds: List[str]
    tests: int = 0
    declared: List[Ref] = field(default_factory=list)
    nested_tests: int = 0


def tokenize(text: str) -> List[Token]:
    return [(match.lastgroup, match.group()) for match in TOKEN.finditer(text) if match.lastgroup != "skip"]


def _member_chain(tokens: List[Token], index: int) -> Tuple[Tuple[str, ...], int]:
    names = []
    while index + 1 < len(tokens) and tokens[index][1] == "." and tokens[index + 1][0] in ("ident", "quoted"):
        names.append(tokens[index + 1][1])
        index += 2
    return tuple(names), index


def _string_argument(tokens: List[Token], index: int, builtin: str) -> Optional[str]:
    if (tokens[index][1] == builtin and index + 3 < len(tokens) and tokens[index + 1][1] == "("
            and tokens[index + 2][0] == "string" and tokens[index + 3][1] == ")"):
        return tokens[index + 2][1][1:-1]
    return None


def _reference(tokens: List[Token], index: int, aliases: Dict[str, Ref]) -> Tuple[Optional[Ref], int]:
    if index >= len(tokens):
        return None, index
    spec = _string_argument(tokens, index, "@import")
    if spec is not None:
        chain, end = _member_chain(tokens, index + 4)
        return Ref(spec, chain), end
    kind, text = tokens[index]
    member = index > 0 and tokens[index - 1][1] == "." and not (index > 1 and tokens[index - 2][1] == ".")
    if kind == "ident" and text in aliases and not member:
        chain, end = _member_chain(tokens, index + 1)
        base = aliases[text]
        return Ref(base.spec, base.chain + chain), end
    return None, index


def _declared_aliases(tokens: List[Token]) -> Tuple[Dict[str, Ref], List[Ref]]:
    values = [(tokens[index + 1][1], index + 3) for index in range(len(tokens) - 2)
              if tokens[index][1] == "const" and tokens[index + 1][0] in ("ident", "quoted") and tokens[index + 2][1] == "="]
    targets: Dict[str, Set[Ref]] = {}
    known: Dict[str, Ref] = {}
    while True:
        for name, value in values:
            target, end = _reference(tokens, value, known)
            if target is not None and end < len(tokens) and tokens[end][1] == ";":
                targets.setdefault(name, set()).add(target)
        unique = {name: next(iter(found)) for name, found in targets.items() if len(found) == 1}
        if unique == known:
            break
        known = unique
    ambiguous = [target for found in targets.values() if len(found) > 1 for target in sorted(found, key=repr)]
    return known, ambiguous


def parse(text: str) -> Parsed:
    tokens = tokenize(text)
    aliases, ambiguous = _declared_aliases(tokens)
    parsed = Parsed(uses=[], exports=[], table=Namespace(), strings=[], embeds=[], declared=ambiguous)
    scopes: List[Optional[Namespace]] = [parsed.table]
    opening: Optional[Namespace] = None
    index = 0
    while index < len(tokens):
        kind, text_ = tokens[index]
        if kind == "string":
            parsed.strings.append(text_[1:-1])
        if kind == "ident" and text_ == "test":
            parsed.tests += 1
            if len(scopes) > 1:
                parsed.nested_tests += 1
        if text_ == "{":
            scopes.append(opening)
            opening = None
            index += 1
            continue
        if text_ == "}":
            if len(scopes) > 1:
                scopes.pop()
            index += 1
            continue
        embed = _string_argument(tokens, index, "@embedFile")
        if embed is not None:
            parsed.embeds.append(embed)
        if (text_ == "const" and index + 2 < len(tokens) and tokens[index + 1][0] in ("ident", "quoted")
                and tokens[index + 2][1] == "="):
            name, value, scope = tokens[index + 1][1], index + 3, scopes[-1]
            target, end = _reference(tokens, value, aliases)
            if target is not None and end < len(tokens) and tokens[end][1] == ";":
                aliases[name] = target
                if index > 0 and tokens[index - 1][1] == "pub":
                    parsed.exports.append(target)
                if scope is not None:
                    scope.members[name] = target
                index = end + 1
                continue
            is_namespace = value + 1 < len(tokens) and tokens[value][1] == "struct" and tokens[value + 1][1] == "{"
            if scope is not None:
                scope.members[name] = Namespace() if is_namespace else OPAQUE
                if is_namespace:
                    opening = scope.members[name]
            index = value + 1 if is_namespace else value
            continue
        target, end = _reference(tokens, index, aliases)
        if target is not None:
            parsed.uses.append(target)
            index = end
            continue
        index += 1
    return parsed


@dataclass(frozen=True)
class Closure:
    files: FrozenSet[str]
    unknown: Tuple[str, ...] = ()


@dataclass(frozen=True)
class Roots:
    modules: Dict[str, Optional[str]]
    binaries: Dict[str, str]
    environment: Dict[str, str]
    test_prefixes: Tuple[str, ...]


class Graph:
    def __init__(self, files: Dict[str, str], read: Callable[[str], str], roots: Roots,
                 parsed: Optional[Dict[str, Parsed]] = None):
        self._files = files
        self._sorted = sorted(files)
        self._read = read
        self._roots = roots
        self._parsed = {} if parsed is None else parsed
        self._edges: Dict[str, Tuple[FrozenSet[str], FrozenSet[str], Tuple[str, ...]]] = {}

    def _parse(self, path: str) -> Parsed:
        key = self._files[path]
        if key not in self._parsed:
            self._parsed[key] = parse(self._read(path))
        return self._parsed[key]

    def _locate(self, spec: str, origin: str) -> Tuple[Optional[str], Optional[str]]:
        if spec in NO_FILES:
            return None, None
        if spec in self._roots.modules:
            return self._roots.modules[spec], None
        if "/" in spec or "." in spec:
            return posixpath.normpath(posixpath.join(posixpath.dirname(origin), spec)), None
        return None, f"{origin}: no root for module {spec!r}"

    def _resolve(self, ref: Ref, origin: str, touched: Set[str], expanded: Set[str], unknown: List[str]) -> None:
        path, problem = self._locate(ref.spec, origin)
        if problem:
            unknown.append(problem)
        if path is None:
            return
        if path not in self._files:
            unknown.append(f"{origin}: {path} is not in the tree")
            return
        touched.add(path)
        if not path.endswith(".zig"):
            return
        table = self._parse(path).table
        node = table
        for position, name in enumerate(ref.chain):
            member = node.members.get(name)
            if isinstance(member, Ref):
                self._resolve(Ref(member.spec, member.chain + ref.chain[position + 1:]), path,
                              touched, expanded, unknown)
                return
            if not isinstance(member, Namespace):
                expanded.add(path)
                return
            node = member
        if node is table:
            expanded.add(path)
        else:
            self._resolve_namespace(node, path, touched, expanded, unknown)

    def _resolve_namespace(self, namespace: Namespace, path: str, touched: Set[str], expanded: Set[str],
                           unknown: List[str]) -> None:
        for member in namespace.members.values():
            if isinstance(member, Namespace):
                self._resolve_namespace(member, path, touched, expanded, unknown)
            elif isinstance(member, Ref):
                self._resolve(member, path, touched, expanded, unknown)
            else:
                expanded.add(path)

    def _under(self, directory: str) -> List[str]:
        found = []
        for path in self._sorted[bisect.bisect_left(self._sorted, directory):]:
            if not path.startswith(directory):
                break
            found.append(path)
        return found

    def _runtime_inputs(self, value: str, origin: str, touched: Set[str], expanded: Set[str],
                        unknown: List[str]) -> None:
        if value in self._roots.environment:
            expanded.add(self._roots.environment[value])
            return
        built = BUILT_BINARY.search(value)
        if built:
            binary = self._roots.binaries.get(built.group(1))
            if binary is None:
                unknown.append(f"{origin}: runs {value}, which no binary root maps")
            else:
                expanded.add(binary)
            return
        if BUILD_OUTPUT in value:
            unknown.append(f"{origin}: reads {value} from the build output")
        elif value in self._files:
            touched.add(value)
        elif "/" in value and not value.startswith("/"):
            touched.update(self._under(value.rstrip("/") + "/"))

    def _file_edges(self, path: str) -> Tuple[FrozenSet[str], FrozenSet[str], Tuple[str, ...]]:
        if path in self._edges:
            return self._edges[path]
        touched: Set[str] = {path}
        expanded: Set[str] = set()
        unknown: List[str] = []
        if path not in self._files:
            unknown.append(f"{path} is not in the tree")
        elif path.endswith(".zig"):
            parsed = self._parse(path)
            for ref in parsed.uses + parsed.exports + parsed.declared:
                self._resolve(ref, path, touched, expanded, unknown)
            for embed in parsed.embeds:
                self._resolve(Ref(embed, ()), path, touched, expanded, unknown)
            if path.startswith(self._roots.test_prefixes):
                for value in parsed.strings:
                    self._runtime_inputs(value, path, touched, expanded, unknown)
        expanded.discard(path)
        self._edges[path] = (frozenset(touched), frozenset(expanded), tuple(unknown))
        return self._edges[path]

    def tests(self, path: str) -> int:
        return self._parse(path).tests if path in self._files and path.endswith(".zig") else 0

    def module_files(self, root: str) -> FrozenSet[str]:
        found = {root}
        pending = [root]
        while pending:
            path = pending.pop()
            parsed = self._parse(path)
            for ref in parsed.uses + parsed.exports + parsed.declared:
                if ref.spec.endswith(".zig"):
                    target = posixpath.normpath(posixpath.join(posixpath.dirname(path), ref.spec))
                    if target in self._files and target not in found:
                        found.add(target)
                        pending.append(target)
        return frozenset(found)

    def nested_tests(self, path: str) -> int:
        return self._parse(path).nested_tests if path in self._files and path.endswith(".zig") else 0

    def eager_files(self, root: str) -> FrozenSet[str]:
        tokens = tokenize(self._read(root))
        table = self._parse(root).table
        base = posixpath.dirname(root)
        found: Set[str] = set()

        def add(spec: str) -> None:
            if spec.endswith(".zig"):
                found.add(posixpath.normpath(posixpath.join(base, spec)))

        index = 0
        while index < len(tokens):
            if tokens[index][1] != "test":
                index += 1
                continue
            start = index + 1
            while start < len(tokens) and tokens[start][1] != "{":
                start += 1
            depth, index = 0, start
            while index < len(tokens):
                text = tokens[index][1]
                if text == "{":
                    depth += 1
                elif text == "}":
                    depth -= 1
                    if depth == 0:
                        break
                elif (text == "_" and index + 2 < len(tokens) and tokens[index + 1][1] == "="):
                    value = index + 3 if tokens[index + 2][1] == "&" else index + 2
                    spec = _string_argument(tokens, value, "@import") if value < len(tokens) else None
                    if spec is not None and value + 4 < len(tokens) and tokens[value + 4][1] == ";":
                        add(spec)
                elif text == "refAllDecls" and index + 1 < len(tokens) and tokens[index + 1][1] == "(":
                    names: List[str] = []
                    cursor = index + 2
                    if tokens[cursor][1] != "@This":
                        while cursor < len(tokens) and tokens[cursor][0] in ("ident", "quoted"):
                            names.append(tokens[cursor][1])
                            if tokens[cursor + 1][1] != ".":
                                break
                            cursor += 2
                    node: object = table
                    for name in names:
                        node = node.members.get(name) if isinstance(node, Namespace) else None
                    if isinstance(node, Namespace):
                        for member in node.members.values():
                            if isinstance(member, Ref):
                                add(member.spec)
                index += 1
        return frozenset(found & set(self._files))

    def closure(self, start: str) -> Closure:
        files: Set[str] = set()
        unknown: List[str] = []
        seen: Set[str] = set()
        pending = [start]
        while pending:
            path = pending.pop()
            if path in seen:
                continue
            seen.add(path)
            touched, expanded, problems = self._file_edges(path)
            files.update(touched)
            unknown.extend(problems)
            pending.extend(expanded - seen)
        return Closure(frozenset(files), tuple(dict.fromkeys(unknown)))


def inventory(root: str, text: str) -> Tuple[str, ...]:
    base = posixpath.dirname(root)
    return tuple(posixpath.normpath(posixpath.join(base, ref.spec)) for ref in parse(text).uses
                 if ref.spec.endswith(".zig") and not ref.chain)


def inventory_only(text: str) -> bool:
    tokens = tokenize(text)
    index = 0
    while index < len(tokens):
        if (tokens[index][1] == "_" and index + 6 < len(tokens) and tokens[index + 1][1] == "="
                and _string_argument(tokens, index + 2, "@import") is not None and tokens[index + 6][1] == ";"):
            index += 7
        elif tokens[index][1] in ("test", "comptime", "{", "}"):
            index += 1
        else:
            return False
    return True


def reaching(closures: Dict[str, Closure], changed: Iterable[str]) -> FrozenSet[str]:
    changed_set = frozenset(changed)
    return frozenset(test for test, found in closures.items() if found.unknown or found.files & changed_set)

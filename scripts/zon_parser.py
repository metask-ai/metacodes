from __future__ import annotations

import json
import re
from typing import Dict, List

ZON_TOKENS = re.compile(r'//[^\n]*|\s+|\.\{|\}|,|\.[A-Za-z_]\w*\s*=|"(?:[^"\\\n]|\\.)*"|-?\d+|(.)')


def parse_zon(text: str):
    """The subset of ZON layers.zon and layer_baseline.zon use: structs become
    dicts, tuples lists, strings and integers themselves."""
    tokens = []
    for match in ZON_TOKENS.finditer(text):
        if match.group(1) is not None:
            raise ValueError(f"unexpected {match.group(1)!r} in ZON at offset {match.start()}")
        token = match.group()
        if not (token.isspace() or token.startswith("//")):
            tokens.append(token)
    value, end = _zon_value(tokens, 0)
    if end != len(tokens):
        raise ValueError("trailing tokens after the ZON value")
    return value


def _zon_value(tokens: List[str], index: int):
    token = tokens[index]
    if token.startswith('"'):
        return json.loads(token), index + 1
    if token.lstrip("-").isdigit():
        return int(token), index + 1
    if token != ".{":
        raise ValueError(f"unexpected {token!r} in ZON")
    index += 1
    fields: Dict[str, object] = {}
    items: List[object] = []
    while tokens[index] != "}":
        if tokens[index].endswith("="):
            name = tokens[index][1:-1].strip()
            fields[name], index = _zon_value(tokens, index + 1)
        else:
            item, index = _zon_value(tokens, index)
            items.append(item)
        if tokens[index] == ",":
            index += 1
        elif tokens[index] != "}":
            raise ValueError(f"expected ',' or '}}' in ZON, found {tokens[index]!r}")
    if fields and items:
        raise ValueError("a ZON value mixes fields and items")
    return (fields if fields else items), index + 1

"""Shared token boundaries and unambiguous wildcard encoding."""

import re
from collections.abc import Iterable

# Match the whitespace, comma and equals delimiters in lib/matcher/match_tokens.mpl.
TOKEN = re.compile(r"[^\x09-\x0d ,=\x85\xa0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+")
WILDCARD = None
Token = str | None
Part = tuple[str, bool]  # rendered text, is dynamic


def tokenize(body: str) -> list[str]:
    return TOKEN.findall(body)


def render(parts: Iterable[Part]) -> tuple[str, list[Token]]:
    """Label observed tokens directly from the render spans, not by searching values."""
    chunks = []
    dynamic = []
    for text, is_dynamic in parts:
        chunks.append(text)
        dynamic.extend([is_dynamic] * len(text))
    body = "".join(chunks)
    pattern = [
        WILDCARD if any(dynamic[m.start():m.end()]) else m.group()
        for m in TOKEN.finditer(body)
    ]
    return body, pattern

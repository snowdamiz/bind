"""Standalone fixed-depth Drain reference for the mined-condition baseline.

This is not the Mesh loader miner. It takes only arriving strings, never truth
labels or CallSite data. The paper's parameters are fixed before scoring.
"""

import ipaddress
import re
from dataclasses import dataclass, field

from .tokens import Token, WILDCARD, tokenize

NUMBER = re.compile(r"[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?")
UUID = re.compile(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}")
HEX = re.compile(r"(?:0[xX])?[a-fA-F0-9]+")
MONTH = r"(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)"
CLOCK = r"(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]"
DATE = r"[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])"
ISO = re.compile(rf"{DATE}(?:[Tt ]{CLOCK}(?:\.[0-9]+)?(?:[Zz]|[+-][0-9]{{2}}:?[0-9]{{2}})?)?")
SYSLOG = re.compile(rf"{MONTH} [0-9]{{1,2}} {CLOCK}")
APACHE = re.compile(rf"\[?[0-9]{{1,2}}/{MONTH}/[0-9]{{4}}:{CLOCK} [+-][0-9]{{4}}\]?")


def scalar(token: str) -> bool:
    if any(pattern.fullmatch(token) for pattern in (NUMBER, UUID, HEX, ISO)):
        return True
    try:
        ipaddress.ip_address(token)
    except ValueError:
        return False
    return True


def mask_tokens(tokens: list[str]) -> list[Token]:
    """Mask recognized classes before routing; keep one wildcard per token."""
    result: list[Token] = []
    i = 0
    while i < len(tokens):
        span = 0
        for width, patterns in ((3, (SYSLOG,)), (2, (APACHE, ISO))):
            if i + width <= len(tokens) and any(
                p.fullmatch(" ".join(tokens[i:i + width])) for p in patterns
            ):
                span = width
                break
        if span:
            result.extend([WILDCARD] * span)
            i += span
        else:
            result.append(WILDCARD if scalar(tokens[i]) else tokens[i])
            i += 1
    return result


@dataclass
class Cluster:
    id: int
    tokens: list[Token]


@dataclass
class Node:
    children: dict[Token, "Node"] = field(default_factory=dict)
    clusters: list[Cluster] = field(default_factory=list)


class Drain:
    def __init__(self, *, depth: int = 4, max_children: int = 100, similarity: float = 0.4, mask: bool = True):
        if depth < 2 or max_children < 1 or not 0 <= similarity <= 1:
            raise ValueError("invalid Drain parameters")
        self.prefix_depth = depth - 2
        self.max_children = max_children
        self.similarity = similarity
        self.mask = mask
        self.roots: dict[int, Node] = {}
        self.clusters: list[Cluster] = []

    @staticmethod
    def route_token(token: Token) -> Token:
        # Paper: tokens containing a digit route down the wildcard edge even
        # if preprocessing did not recognize their full lexical class.
        return WILDCARD if token is None or any("0" <= c <= "9" for c in token) else token

    def search(self, tokens: list[Token]) -> Node | None:
        node = self.roots.get(len(tokens))
        for token in tokens[:self.prefix_depth]:
            if node is None:
                break
            node = node.children.get(self.route_token(token), node.children.get(WILDCARD))
        return node

    def insert_leaf(self, tokens: list[Token]) -> Node:
        node = self.roots.setdefault(len(tokens), Node())
        for token in tokens[:self.prefix_depth]:
            key = self.route_token(token)
            if key not in node.children:
                # Reserve one child for wildcard overflow.
                if key is not WILDCARD and len(node.children) >= self.max_children - (WILDCARD not in node.children):
                    key = WILDCARD
            node = node.children.setdefault(key, Node())
        return node

    def add(self, body: str) -> Cluster:
        raw = tokenize(body)
        tokens = mask_tokens(raw) if self.mask else raw
        def rank(cluster: Cluster) -> tuple[float, int, int]:
            constants = sum(a is not WILDCARD and a == b for a, b in zip(cluster.tokens, tokens))
            similarity = constants / len(tokens) if tokens else 1.0
            return similarity, cluster.tokens.count(WILDCARD), -cluster.id

        leaf = self.search(tokens)
        best = max(leaf.clusters, key=rank, default=None) if leaf is not None else None
        if best is None or rank(best)[0] < self.similarity:
            best = Cluster(len(self.clusters), list(tokens))
            self.insert_leaf(tokens).clusters.append(best)
            self.clusters.append(best)
        else:
            best.tokens = [a if a == b else WILDCARD for a, b in zip(best.tokens, tokens)]
        return best


def predict(records: list[dict], **options) -> list[dict]:
    """Assign online, then export the final template for each assigned line."""
    miner = Drain(**options)
    assignments = [(row["id"], miner.add(row["body"])) for row in records]
    return [{"id": line, "group": cluster.id, "tokens": cluster.tokens} for line, cluster in assignments]

"""Minimal stdlib-only ClickHouse HTTP helper for T0.3.8 storage spike witness scripts."""

from __future__ import annotations

import json
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

UINT32_MAX = (1 << 32) - 1


def assert_valid_project_id(project_id: int) -> int:
    """Assert PostgreSQL bigint project_id is within positive UInt32-compatible range."""
    if not isinstance(project_id, int) or isinstance(project_id, bool):
        raise ValueError(f"project_id must be int, got {type(project_id).__name__}")
    if project_id < 1 or project_id > UINT32_MAX:
        raise ValueError(
            f"project_id {project_id} out of positive UInt32 range [1, {UINT32_MAX}]"
        )
    return project_id


class ClickHouseError(RuntimeError):
    def __init__(self, status: int, body: str, sql: str):
        self.status = status
        self.body = body
        self.sql = sql
        super().__init__(f"ClickHouse HTTP {status}: {body.strip()}")


class CHClient:
    def __init__(self, url: str, user: str = "default", password: str = "", timeout: float = 60.0):
        self.url = url.rstrip("/") + "/"
        self.user = user
        self.password = password
        self.timeout = timeout

    def raw(
        self,
        sql: str,
        *,
        params: dict[str, Any] | None = None,
        user: str | None = None,
        password: str | None = None,
        headers: dict[str, str] | None = None,
        timeout: float | None = None,
    ) -> tuple[int, str, dict[str, str]]:
        p = {k: str(v) for k, v in (params or {}).items()}
        full_url = self.url + ("?" + urllib.parse.urlencode(p) if p else "")
        req = urllib.request.Request(full_url, data=sql.encode("utf-8"), method="POST")
        req.add_header("X-ClickHouse-User", user if user is not None else self.user)
        pw = password if password is not None else self.password
        if pw:
            req.add_header("X-ClickHouse-Key", pw)
        if headers:
            for k, v in headers.items():
                req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=timeout or self.timeout) as resp:
                return resp.status, resp.read().decode("utf-8", errors="replace"), dict(resp.headers)
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", errors="replace"), dict(e.headers)

    def execute(
        self,
        sql: str,
        *,
        params: dict[str, Any] | None = None,
        user: str | None = None,
        password: str | None = None,
        headers: dict[str, str] | None = None,
    ) -> str:
        status, body, _ = self.raw(sql, params=params, user=user, password=password, headers=headers)
        if status != 200:
            raise ClickHouseError(status, body, sql)
        return body.strip()

    def query_json(
        self,
        sql: str,
        *,
        params: dict[str, Any] | None = None,
        user: str | None = None,
        password: str | None = None,
    ) -> dict[str, Any]:
        out = self.execute(f"{sql.rstrip(';')} FORMAT JSON", params=params, user=user, password=password)
        return json.loads(out)

    def expect_error(
        self,
        sql: str,
        *,
        contains: str | tuple[str, ...],
        params: dict[str, Any] | None = None,
        user: str | None = None,
        password: str | None = None,
    ) -> tuple[int, str]:
        status, body, _ = self.raw(sql, params=params, user=user, password=password)
        if status == 200:
            raise AssertionError(
                f"Expected ClickHouse error containing {contains!r}, but got HTTP 200: {body[:300]!r}\nSQL: {sql}"
            )
        needles = (contains,) if isinstance(contains, str) else contains
        if not any(n.lower() in body.lower() for n in needles):
            raise AssertionError(
                f"Expected error containing any of {needles!r}, got HTTP {status}: {body[:400]!r}\nSQL: {sql}"
            )
        return status, body.strip()

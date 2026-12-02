"""Minimal stdlib-only ClickHouse HTTP helper for T0.3.8 storage spike witness scripts."""

from __future__ import annotations

from contextlib import contextmanager
from datetime import date, datetime, timezone
from uuid import uuid4
import json
import os
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Iterator

UINT32_MAX = (1 << 32) - 1


def fixture_anchor_date() -> date:
    """Use the runner's recorded UTC fixture date, or today's UTC date standalone."""
    value = os.environ.get("BIND_STORAGE_ANCHOR_DATE")
    if value is None:
        return datetime.now(timezone.utc).date()
    anchor = date.fromisoformat(value)
    if value != anchor.isoformat():
        raise ValueError("BIND_STORAGE_ANCHOR_DATE must be YYYY-MM-DD")
    return anchor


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
    def __init__(
        self,
        url: str,
        user: str | None = None,
        password: str | None = None,
        timeout: float = 60.0,
    ):
        self.url = url.rstrip("/") + "/"
        self.user = user if user is not None else os.environ.get("CLICKHOUSE_USER", "default")
        self.password = password if password is not None else os.environ.get("CLICKHOUSE_PASSWORD", "")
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
        eff_user = user if user is not None else self.user
        req.add_header("X-ClickHouse-User", eff_user)
        if password is not None:
            pw = password
        elif user is None or user == self.user:
            pw = self.password
        else:
            pw = ""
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
        query_id = f"bind-storage-{uuid4().hex}"
        query = f"{sql.rstrip(';')} FORMAT JSON"
        request_params = {**(params or {}), "query_id": query_id, "wait_end_of_query": 1}
        status, body, headers = self.raw(query, params=request_params, user=user, password=password)
        response_headers = {k.lower(): v for k, v in headers.items()}
        if response_headers.get("x-clickhouse-query-id") != query_id:
            raise RuntimeError(f"Uncorrelated ClickHouse response for {query_id} (HTTP {status})")
        if status != 200 or response_headers.get("x-clickhouse-exception-code", "0") != "0":
            raise ClickHouseError(status, body, query)
        result = json.loads(body)
        result["query_id"] = query_id
        return result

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

    @contextmanager
    def ephemeral_admin(self, username: str = "bind_admin_test") -> Iterator[str]:
        """Provision a temporary SQL user with `bind_admin_role` for admin reads on row-policy tables."""
        self.execute(f"DROP USER IF EXISTS {username}")
        self.execute(f"CREATE USER {username} IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
        try:
            yield username
        finally:
            self.execute(f"DROP USER IF EXISTS {username}")

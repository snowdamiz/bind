"""Bounded read-only GitHub API child; no gh, proxy, redirect, decompression or JSON parser."""
import http.client
import os
import re
import ssl
import sys
import time
from urllib.parse import quote, urlencode

HOST = "api.github.com"
REPO = "snowdamiz/bind"
BRANCH = "diagnostic/t213-lexer-laws-r4-fe6a241-d1366108"
BODY = 1024 * 1024
CONTROL = 64 * 1024
CHUNK = 4096
SECONDS = 25
ID = r"[1-9][0-9]{0,19}"


class Refusal(Exception):
    pass


def require(ok, code):
    if not ok:
        raise Refusal(code)


def valid_endpoint(label, endpoint, run_id):
    if not re.fullmatch(ID, run_id):
        return False
    root = "repos/" + REPO + "/actions/"
    exact = {
        "run": root + "runs/" + run_id,
        "workflow": root + "workflows/mesh-toolchain.yml",
        "branch-ref": "repos/" + REPO + "/git/ref/heads/" + quote(BRANCH, safe="/"),
        "jobs": root + "runs/" + run_id + "/attempts/1/jobs?per_page=100",
        "artifacts": root + "runs/" + run_id + "/artifacts?per_page=100",
    }
    if label in exact:
        return endpoint == exact[label]
    if label == "one-shot":
        query = urlencode({"branch": BRANCH, "event": "workflow_dispatch", "per_page": 100})
        return bool(re.fullmatch(re.escape(root + "workflows/") + ID + re.escape("/runs?" + query), endpoint))
    if label == "toolchain-artifact":
        return bool(re.fullmatch(re.escape(root + "artifacts/") + ID, endpoint))
    return False


class BoundedWire:
    """Unbuffered wire; bound status/header/chunk-line/trailer bytes independently."""
    def __init__(self, raw, sock, deadline):
        self.raw, self.sock, self.deadline = raw, sock, deadline
        self.control = 0

    def _read(self, count):
        remaining = self.deadline - time.monotonic()
        require(remaining > 0, "api-deadline")
        self.sock.settimeout(min(5, remaining))
        data = self.raw.read(count)
        require(isinstance(data, bytes) and len(data) <= count, "api-read-contract")
        return data

    def read(self, count=-1):
        require(0 <= count <= CHUNK, "api-unbounded-read")
        result = bytearray()
        while len(result) < count:
            part = self._read(count - len(result))
            if not part:
                break
            result.extend(part)
        return bytes(result)

    def readline(self, limit=-1):
        require(limit > 0, "api-unbounded-line")
        result = bytearray()
        while len(result) < limit:
            require(self.control < CONTROL, "api-framing-limit")
            part = self._read(1)
            require(bool(part), "api-truncated-framing")
            self.control += 1
            result.extend(part)
            if part == b"\n":
                require(result.endswith(b"\r\n"), "api-invalid-framing")
                return bytes(result)
        raise Refusal("api-line-limit")

    def flush(self):
        self.raw.flush()

    def close(self):
        self.raw.close()


class BoundedResponse(http.client.HTTPResponse):
    def __init__(self, sock, *, deadline, **kwargs):
        super().__init__(sock, **kwargs)
        # Superclass has not read anything. Replace its buffered makefile
        # before begin(), so no application-level body prefetch occurs.
        self.fp.close()
        self.fp = BoundedWire(sock.makefile("rb", buffering=0), sock, deadline)


def one_header(headers, name):
    values = headers.get_all(name, [])
    require(len(values) <= 1, "api-duplicate-header")
    return values[0].strip() if values else None


def stream_body(response, cap=BODY):
    require(response.status == 200 and response.version == 11, "api-status")
    encoding = one_header(response.headers, "Content-Encoding")
    require(encoding is None or encoding.lower() == "identity", "api-content-encoding")
    kind = one_header(response.headers, "Content-Type")
    require(kind is not None and kind.split(";", 1)[0].strip().lower() in
            ("application/json", "application/vnd.github+json"), "api-content-type")
    transfer = one_header(response.headers, "Transfer-Encoding")
    length = one_header(response.headers, "Content-Length")
    if transfer is not None:
        require(transfer.lower() == "chunked" and length is None and response.chunked, "api-transfer")
        expected = None
    else:
        require(length is not None and re.fullmatch(r"[0-9]{1,20}", length) is not None
                and not response.chunked, "api-length")
        expected = int(length)
        require(expected <= cap and response.length == expected, "api-body-limit")
    out = bytearray()
    while True:
        allowance = cap - len(out)
        # One sentinel detects overflow before append. No body is published
        # or parsed on refusal, and no larger read is requested.
        count = min(CHUNK, allowance + 1)
        part = response.read(count)
        require(isinstance(part, bytes) and len(part) <= count, "api-read-contract")
        if not part:
            break
        require(len(part) <= allowance, "api-body-limit")
        out.extend(part)
    require(expected is None or len(out) == expected, "api-truncated-body")
    return bytes(out)


def fetch(label, endpoint, run_id, token):
    require(valid_endpoint(label, endpoint, run_id), "api-endpoint")
    # RFC 6750 bearer token grammar, not a provider-specific prefix or format.
    require(1 <= len(token) <= 4096 and
            re.fullmatch(r"[A-Za-z0-9._~+/-]+=*", token) is not None, "api-token")
    deadline = time.monotonic() + SECONDS
    conn = http.client.HTTPSConnection(HOST, 443, timeout=5, context=ssl.create_default_context())
    conn.response_class = lambda sock, **kwargs: BoundedResponse(sock, deadline=deadline, **kwargs)
    try:
        conn.request("GET", "/" + endpoint, headers={
            "Authorization": "Bearer " + token,
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "bind-t213-exact-diagnostic",
            "Accept-Encoding": "identity",
            "Connection": "close",
        })
        with conn.getresponse() as response:
            return stream_body(response)
    finally:
        conn.close()


def main():
    try:
        require(len(sys.argv) == 4, "api-argv")
        token = os.environ.pop("T213_API_TOKEN", "")
        raw = fetch(*sys.argv[1:], token)
        sys.stdout.buffer.write(raw)
        sys.stdout.buffer.flush()
        return 0
    except Refusal as exc:
        print(str(exc) if re.fullmatch(r"api-[a-z-]{1,40}", str(exc)) else "api-refused", file=sys.stderr)
        return 1
    except Exception:
        print("api-transport-refused", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

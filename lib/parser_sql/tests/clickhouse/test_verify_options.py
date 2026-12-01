"""Focused checks for the correctness harness's bounded HTTP options."""
import contextlib
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify


class QueryOptionsTests(unittest.TestCase):
    def test_hosted_timeout_is_applied_to_server_and_client(self):
        with patch.object(verify, "build_opener") as opener:
            response = opener.return_value.open.return_value
            response.read.return_value = b"ok"
            self.assertEqual(verify.query("http://127.0.0.1:8123", "SELECT 1",
                                         {"param_x": "value"}, query_timeout=60), "ok")
            request = opener.return_value.open.call_args.args[0]
            options = parse_qs(urlsplit(request.full_url).query)
            self.assertEqual(options, {"readonly": ["1"], "max_execution_time": ["60"],
                                       "max_threads": ["2"], "param_x": ["value"]})
            self.assertEqual(opener.return_value.open.call_args.kwargs["timeout"], 75)

    def test_default_local_deadlines_unchanged(self):
        with patch.object(verify, "build_opener") as opener:
            response = opener.return_value.open.return_value
            response.read.return_value = b"ok"
            verify.query("http://127.0.0.1:8123", "SELECT 1")
            request = opener.return_value.open.call_args.args[0]
            self.assertEqual(parse_qs(urlsplit(request.full_url).query)["max_execution_time"], ["15"])
            self.assertEqual(opener.return_value.open.call_args.kwargs["timeout"], 30)

    def test_invalid_cli_limits_fail_before_connecting(self):
        for flag, value in (("--workers", "0"), ("--workers", "9"),
                            ("--query-timeout", "0"), ("--query-timeout", "121")):
            with patch.object(sys, "argv", ["verify.py", "--url", "http://127.0.0.1", flag, value]), \
                    patch.object(verify, "query") as query, contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    verify.main()
                self.assertEqual(failure.exception.code, 2)
                query.assert_not_called()


if __name__ == "__main__":
    unittest.main()

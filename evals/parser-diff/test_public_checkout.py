"""Source trust controls for consuming the shared public core."""

from copy import deepcopy
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from public_checkout import (
    CHECKOUT_ENV, CORE, PublicCheckoutError, PIN_PATH, load_public_core,
    read_pin, root_from_suites, verify_checkout, verify_runtime_source,
    verify_suite_paths, _verified_file,
)


class PublicCheckoutTests(unittest.TestCase):
    def test_exact_git_sources_and_module_identity(self):
        root, pin, sources = verify_checkout()
        self.assertEqual(pin, read_pin())
        load_public_core()
        for name in CORE:
            self.assertEqual(Path(sys.modules[name].__file__), sources[name][0])
            self.assertEqual(sources[name][0], root / "spec/differential" / f"{name}.py")

    def test_fail_closed_without_absolute_checkout_and_on_wrong_pin(self):
        for value in ("", "relative", str(PIN_PATH)):
            with self.subTest(value=value), patch.dict(os.environ, {CHECKOUT_ENV: value}):
                with self.assertRaises(PublicCheckoutError):
                    verify_checkout()
        real_pin = read_pin()
        for key in ("revision", "trees", "core_blobs"):
            pin = deepcopy(real_pin)
            if key == "revision":
                pin[key] = "0" * 40
            else:
                pin[key][next(iter(pin[key]))] = "0" * 40
            with self.subTest(key=key), patch("public_checkout.read_pin", return_value=pin):
                with self.assertRaises(PublicCheckoutError):
                    verify_checkout()

    def test_verified_file_does_not_accept_tampering_missing_or_symlink(self):
        _, pin, sources = verify_checkout()
        name = CORE[0]
        data = sources[name][1]
        blob = pin["core_blobs"][name]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            path = root / "core.py"
            with self.assertRaises(PublicCheckoutError):
                _verified_file(root, "core.py", blob)
            path.write_bytes(data)
            self.assertEqual(_verified_file(root, "core.py", blob)[1], data)
            path.write_bytes(data + b"\n")
            with self.assertRaises(PublicCheckoutError):
                _verified_file(root, "core.py", blob)
            path.unlink()
            target = root / "original.py"
            target.write_bytes(data)
            path.symlink_to(target)
            with self.assertRaises(PublicCheckoutError):
                _verified_file(root, "core.py", blob)

    def test_exact_suite_root_and_alternate_path_rejected(self):
        root, _, _ = verify_checkout()
        directory = root / "spec/vectors/suites"
        self.assertEqual(root_from_suites(directory), root)
        paths = verify_suite_paths([directory])
        self.assertEqual(verify_suite_paths([paths[0]]), [paths[0]])
        with tempfile.TemporaryDirectory() as temp:
            other = Path(temp).resolve()
            alternate = other / paths[0].name
            alternate.write_bytes(paths[0].read_bytes())
            with self.assertRaises(PublicCheckoutError):
                verify_suite_paths([alternate])
            with patch.dict(os.environ, {CHECKOUT_ENV: str(other)}):
                with self.assertRaises(PublicCheckoutError):
                    root_from_suites(directory)

    def test_runtime_source_identity(self):
        verify_runtime_source()

    def test_shadow_modules_never_execute_and_cached_ambiguity_is_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            for name in CORE:
                (Path(temp) / (name + ".py")).write_text("raise RuntimeError('wrong core')\n")
            env = dict(os.environ, PYTHONPATH=temp)
            directory = str(PIN_PATH.parent)
            prefix = f"import sys; sys.path.insert(0,{directory!r}); "
            accept = subprocess.run(
                [sys.executable, "-B", "-c", prefix +
                 "from public_checkout import load_public_core; load_public_core()"],
                capture_output=True, text=True, env=env,
            )
            self.assertEqual(accept.returncode, 0, accept.stderr)
            reject = subprocess.run(
                [sys.executable, "-B", "-c", prefix +
                 "import types; sys.modules['canonical']=types.ModuleType('canonical'); "
                 "from public_checkout import load_public_core; load_public_core()"],
                capture_output=True, text=True, env=env,
            )
            self.assertNotEqual(reject.returncode, 0)
            self.assertIn("ambiguous preloaded public core module", reject.stderr)

    def test_ci_ref_requires_publication_ready_pin(self):
        command = [sys.executable, "-B", str(PIN_PATH.with_name("public_checkout.py")), "--ci-ref"]
        result = subprocess.run(command, capture_output=True, text=True)
        pin = read_pin()
        if pin["publication_ready"]:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), pin["revision"])
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unpublished staging pin", result.stderr)


if __name__ == "__main__":
    unittest.main()

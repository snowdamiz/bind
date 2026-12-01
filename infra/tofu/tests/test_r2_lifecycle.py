"""Regression tests for the offline lifecycle acceptance check."""

from copy import deepcopy
import unittest

from check_r2_lifecycle import ROLES, verify_lifecycle


def response(*rules):
    return {"success": True, "result": {"rules": list(rules)}}


ABORT = {
    "id": "Default multipart cleanup",
    "enabled": True,
    "conditions": {"prefix": ""},
    "abortMultipartUploadsTransition": {"condition": {"type": "Age", "maxAge": 604800}},
}


class LifecycleTests(unittest.TestCase):
    def test_default_abort_is_not_object_expiry(self):
        for role in ROLES:
            with self.subTest(role=role):
                verify_lifecycle(role, response(ABORT))
        verify_lifecycle("segments", response())

    def test_reject_expiration_even_if_disabled_or_prefix_scoped(self):
        for role in ROLES:
            for enabled in (True, False):
                for condition in (
                    {"type": "Age", "maxAge": 604800},
                    {"type": "Date", "date": "2027-01-01T00:00:00Z"},
                ):
                    with self.subTest(role=role, enabled=enabled, condition=condition):
                        rule = {
                            "id": "Expiry",
                            "enabled": enabled,
                            "conditions": {"prefix": "unloaded/"},
                            "deleteObjectsTransition": {"condition": condition},
                        }
                        with self.assertRaisesRegex(ValueError, "Object expiration"):
                            verify_lifecycle(role, response(ABORT, rule))

    def test_backups_and_exports_require_default_abort(self):
        for role in ("backups", "exports"):
            with self.subTest(role=role):
                with self.assertRaisesRegex(ValueError, "Missing enabled"):
                    verify_lifecycle(role, response())
        for field, value in (("enabled", False), ("conditions", {"prefix": "partial/"})):
            rule = deepcopy(ABORT)
            rule[field] = value
            with self.assertRaisesRegex(ValueError, "Unexpected multipart"):
                verify_lifecycle("backups", response(rule))

    def test_fail_closed_on_failed_or_malformed_api_response(self):
        for bad in (
            None, {}, {"success": False}, {"success": True, "result": {}},
            {"success": True, "result": {"rules": None}}, response({}), response(None),
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                verify_lifecycle("segments", bad)

    def test_unreviewed_storage_class_transition_rejected(self):
        rule = deepcopy(ABORT)
        rule["storageClassTransitions"] = [{"storageClass": "InfrequentAccess"}]
        with self.assertRaisesRegex(ValueError, "Unexpected storage"):
            verify_lifecycle("segments", response(rule))


if __name__ == "__main__":
    unittest.main()

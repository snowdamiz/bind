"""Check saved Cloudflare lifecycle GET responses; never contact an account.

The operator must confirm the account, bucket names and US jurisdiction while
collecting the three responses. The response itself does not prove identity.
"""

import argparse
import json
from pathlib import Path

ROLES = ("segments", "backups", "exports")


def verify_lifecycle(role, response):
    if role not in ROLES:
        raise ValueError("Unknown bucket role")
    if not isinstance(response, dict) or response.get("success") is not True:
        raise ValueError("Lifecycle API did not report success")
    result = response.get("result")
    if not isinstance(result, dict) or not isinstance(result.get("rules"), list):
        raise ValueError("Missing lifecycle rules array")
    default_abort = False
    rule_ids = set()
    allowed_fields = {
        "id", "enabled", "conditions", "deleteObjectsTransition",
        "storageClassTransitions", "abortMultipartUploadsTransition",
    }
    for rule in result["rules"]:
        if (
            not isinstance(rule, dict)
            or type(rule.get("enabled")) is not bool
            or not isinstance(rule.get("id"), str)
            or not rule["id"].strip()
            or rule["id"] in rule_ids
            or not isinstance(rule.get("conditions"), dict)
            or set(rule) - allowed_fields
        ):
            raise ValueError("Malformed lifecycle rule")
        rule_ids.add(rule["id"])
        # Staging's initial policy permits no object expiry, even disabled
        # expiration rules (which could be re-enabled). Never mistake the
        # distinct incomplete multipart upload action for object expiry.
        if rule.get("deleteObjectsTransition") is not None:
            raise ValueError("Object expiration is not permitted")
        if "storageClassTransitions" in rule and rule["storageClassTransitions"] != []:
            raise ValueError("Unexpected storage class transition")
        abort = rule.get("abortMultipartUploadsTransition")
        if not isinstance(abort, dict) or set(abort) != {"condition"}:
            raise ValueError("Malformed multipart upload abort rule")
        condition = abort["condition"]
        if (
            not isinstance(condition, dict)
            or set(condition) != {"type", "maxAge"}
            or condition["type"] != "Age"
            or type(condition["maxAge"]) is not int
            or condition["maxAge"] != 604800
            or rule["conditions"] != {"prefix": ""}
            or not rule["enabled"]
            or default_abort
        ):
            raise ValueError("Unexpected multipart upload abort policy")
        default_abort = True
    # An empty segments lifecycle is safe. The backup/export buckets should
    # retain the default cleanup of incomplete uploads.
    if role != "segments" and not default_abort:
        raise ValueError("Missing enabled seven-day incomplete upload abort")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for role in ROLES:
        parser.add_argument(f"--{role}", required=True, type=Path)
    args = parser.parse_args()
    for role in ROLES:
        try:
            verify_lifecycle(role, json.loads(getattr(args, role).read_text(encoding="utf-8")))
        except (OSError, ValueError) as exc:
            # Do not emit unredacted API bodies or local paths.
            parser.exit(1, f"{role}: lifecycle verification failed ({type(exc).__name__})\n")
        print(f"{role}: lifecycle rules verified")


if __name__ == "__main__":
    main()

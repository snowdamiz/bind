"""Validate Clevis list metadata against an explicitly pinned Tang advertisement."""
import json
import re
import sys


def valid(listing, url, thumbprint):
    # clevis luks list prints one slot per line: <slot>: tang <JSON>.
    # Reject unknown/multiple bindings rather than trusting a substring match.
    rows = [line for line in listing.splitlines() if line.strip()]
    if len(rows) != 1:
        return False
    match = re.fullmatch(r"\s*\d+:\s+tang\s+'?({.*?})'?\s*", rows[0])
    if not match:
        return False
    try:
        policy = json.loads(match[1])
    except ValueError:
        return False
    return policy.get("url") == url and policy.get("thp") == thumbprint


if __name__ == "__main__":
    data = json.load(sys.stdin)
    if not valid(data["listing"], data["url"], data["thp"]):
        sys.exit("Tang binding does not match the approved peer and thumbprint")

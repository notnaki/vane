#!/usr/bin/env python3
"""Fail unless every listed XCTest finished: check-native-tests.py INVENTORY LOG"""
from pathlib import Path
import re
import sys

IDENTIFIER = re.compile(r"[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)+/[^\s/]+")
COMPLETED = re.compile(r"Test Case '-\[([^ ]+) ([^ ]+)\]' (passed|skipped|failed) \(")
# SwiftPM merges the test bundle's stderr into list output.
BOOTSTRAP_DIAGNOSTIC = "Native test host bootstrap: beforeAppKit=true, configured=true"
# Required coverage: a missing or renamed test fails instead of silently disappearing.
REQUIRED = "VaneTests.ExtensionUserAgentTests/testServiceWorkerNavigatorIdentityAcrossSelections"


def check(inventory, log):
    tests = {line.strip() for line in inventory.splitlines()} - {"", BOOTSTRAP_DIAGNOSTIC}
    malformed = sorted(test for test in tests if not IDENTIFIER.fullmatch(test))
    if malformed:
        raise ValueError(f"malformed test inventory: {malformed[:3]}")
    if REQUIRED not in tests:
        raise ValueError("required worker identity probe missing from inventory")
    if re.search(r"^\*\*\* Signal [0-9]+: Backtracing", log, re.MULTILINE):
        raise ValueError("fatal Swift signal during native tests")
    statuses = {line for line in log.splitlines() if line.startswith("Native suite primary status=")}
    if statuses != {"Native suite primary status=0; cleanup status=0"}:
        raise ValueError("native primary and cleanup did not both succeed")
    results = [(f"{match[1]}/{match[2]}", match[3]) for match in COMPLETED.finditer(log)]
    failed = sorted(test for test, result in results if result == "failed")
    if failed:
        raise ValueError("native tests failed: " + ", ".join(failed[:10]))
    missing = sorted(tests - {test for test, _ in results})
    if missing:
        raise ValueError(f"{len(missing)} tests did not finish: " + ", ".join(missing[:10]))
    return len(tests)


if __name__ == "__main__":
    try:
        count = check(*(Path(path).read_text() for path in sys.argv[1:3]))
    except (ValueError, TypeError, OSError) as error:
        sys.exit(f"native test error: {error}")
    print(f"PASS: all {count} tests completed; primary and cleanup succeeded")

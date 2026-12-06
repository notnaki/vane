#!/usr/bin/env python3
"""Pure checks that native-test cleanup can only ever touch an owned, isolated profile."""
import copy
import hashlib
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
import uuid

spec = importlib.util.spec_from_file_location("native_fixture_runner", Path(__file__).with_name("run-native-tests.py"))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class ManifestTests(unittest.TestCase):
    def setUp(self):
        self.token = "a" * 32
        self.profile = str(uuid.uuid4())
        self.directory = "/tmp/vane-search-tests-owned"
        raw = bytearray(hashlib.sha256(("Vane.WebsiteData.v1\0" + self.directory + "\0" + self.profile).encode()).digest()[:16])
        raw[:4] = b"VANE"
        raw[6] = (raw[6] & 15) | 128
        raw[8] = (raw[8] & 63) | 128
        self.record = {"schema": 1, "token": self.token,
                       "host": {"pid": 123, "start": 456, "path": "/tmp/Tests.xctest/Contents/MacOS/Tests",
                                "processName": "Tests", "bundleIdentifier": "owned.tests", "testBundlePath": "/tmp/Tests.xctest"},
                       "profiles": [{"profileID": self.profile, "dataDirectory": self.directory, "storeID": str(uuid.UUID(bytes=bytes(raw)))}]}

    def test_accepts_only_recomputed_owned_identifier(self):
        self.assertEqual(runner.validate_record(self.record, self.token), self.record)
        changed = copy.deepcopy(self.record)
        changed["profiles"][0]["storeID"] = str(uuid.uuid4())
        with self.assertRaises(ValueError): runner.validate_record(changed, self.token)

    def test_refuses_default_incognito_and_nonisolated_paths(self):
        for profile in ("00000000-0000-0000-0000-000056616e65", "00000000-0000-0000-0000-000000000001"):
            changed = copy.deepcopy(self.record)
            changed["profiles"][0]["profileID"] = profile
            with self.assertRaises(ValueError): runner.validate_record(changed, self.token)
        for path in ("/", "relative", "/tmp/a/../b", ""):
            changed = copy.deepcopy(self.record)
            changed["profiles"][0]["dataDirectory"] = path
            with self.assertRaises(ValueError): runner.validate_record(changed, self.token)

    def test_refuses_wrong_contract_or_missing_host_identity(self):
        for key, value in (("token", "b" * 32), ("schema", 2), ("host", {})):
            changed = copy.deepcopy(self.record)
            changed[key] = value
            with self.assertRaises(ValueError): runner.validate_record(changed, self.token)

    def test_private_manifest_rejects_symlink_and_permissive_file(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            target = root / "target"
            target.write_text("{}")
            os.chmod(target, 0o600)
            link = root / "link"
            link.symlink_to(target)
            with self.assertRaises(ValueError): runner.read_private_json(link)
            os.chmod(target, 0o644)
            with self.assertRaises(ValueError): runner.read_private_json(target)


if __name__ == "__main__": unittest.main()

#!/usr/bin/env python3
"""Run the production channel policy without AppKit or browser/profile state."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="vane-channel-tests-") as directory:
    binary = Path(directory) / "channel-tests"
    subprocess.run(["swiftc", "-package-name", "vane", str(root / "Sources/VaneUpdater/UpdateVersion.swift"),
                    str(root / "Sources/VaneUpdater/UpdateChannel.swift"),
                    str(root / "Tests/UpdateChannel/main.swift"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)

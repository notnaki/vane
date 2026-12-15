#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d "${TMPDIR:-/tmp}/vane-updater-relaunch-build.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
xcrun swiftc -package-name vane Sources/VaneUpdater/UpdateInstaller.swift Sources/VaneUpdater/UpdateRelaunch.swift Tests/UpdaterRelaunch/main.swift -o "$WORK/check"
"$WORK/check"

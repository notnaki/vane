#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
swiftc -swift-version 6 -parse-as-library -module-name vane -package-name vane Sources/Vane/CloudAI.swift Sources/VaneAI/CloudAIRequests.swift Sources/Vane/AIKeys.swift Sources/Vane/KeychainReplace.swift Tests/CloudAIHarness.swift -o "$fixture/cloud-ai-check"
"$fixture/cloud-ai-check" "$@"

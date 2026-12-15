#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
swiftc -swift-version 6 -parse-as-library -module-name vane -package-name vane Sources/Vane/CloudAI.swift Sources/VaneAI/CloudAIRequests.swift Sources/Vane/AIConnections.swift Sources/VaneAI/ChatGPTOAuth.swift Sources/VaneAI/BrowserAI.swift Tests/BrowserAIRoutingHarness.swift -o "$fixture/check"
"$fixture/check"

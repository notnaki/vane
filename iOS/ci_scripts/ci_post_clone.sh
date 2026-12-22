#!/bin/bash
# Xcode Cloud runs this after cloning, before it builds the workflow's scheme.
# In the "Mac CI" workflow this script is the whole Mac check; the scheme is empty.
set -euo pipefail
# Xcode Cloud sets an HTTP proxy; the updater tests talk to servers on this machine.
export NO_PROXY=localhost,127.0.0.1 no_proxy=localhost,127.0.0.1
cd "$CI_PRIMARY_REPOSITORY_PATH"

if [ "$CI_WORKFLOW" != 'Mac CI' ]; then
  brew install xcodegen
  cd iOS && xcodegen
  exit 0
fi

# Docs- and iOS-only PRs skip the Mac checks, as on GitHub. Any doubt runs them.
if [ -n "${CI_PULL_REQUEST_TARGET_COMMIT:-}" ]; then
  scope=$(python3 scripts/ci-change-scope.py --base "$CI_PULL_REQUEST_TARGET_COMMIT" \
    --head "$CI_PULL_REQUEST_SOURCE_COMMIT") || scope=app_required=true
  if [ "$scope" = app_required=false ]; then echo 'No Mac checks needed.'; exit 0; fi
fi

swift --version
swift build -c debug --build-tests --disable-index-store
./make-app.sh debug --skip-app-build
scripts/ci-mac-tests.sh "$(mktemp -d)"

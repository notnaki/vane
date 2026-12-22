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

# Docs- and iOS-only changes skip the Mac checks, as on GitHub. Any doubt runs them.
base="${CI_PULL_REQUEST_TARGET_COMMIT:-}" head="${CI_PULL_REQUEST_SOURCE_COMMIT:-}"
# main only takes squash merges, so one push is one commit.
if [ "${CI_BRANCH:-}" = main ]; then base='HEAD^' head=HEAD; fi
if [ -n "$base" ]; then
  scope=$(python3 scripts/ci-change-scope.py --base "$base" --head "$head") || scope=app_required=true
  if [ "$scope" = app_required=false ]; then echo 'No Mac checks needed.'; exit 0; fi
fi

swift --version
# The log page stops at about 2,000 lines, so leave out build progress.
swift build -c debug --build-tests --disable-index-store | awk '!/^\[/ { print; fflush() }'
./make-app.sh debug --skip-app-build

# If the machine dies mid-test, the last of these lines says where.
logs=$(mktemp -d)
while sleep 20; do
  echo "[$(date +%T)] free memory $(memory_pressure | awk '/free percentage/ { print $NF }'), disk $(df -h . | awk 'END { print $4 }'):" \
    "$(tail -n 1 "$logs/vane-swift-tests.log" 2>/dev/null | cut -c1-200)"
done &
trap 'kill %1' EXIT
scripts/ci-mac-tests.sh "$logs"

#!/bin/bash
# Every Mac check after the debug build and bundle: ci-mac-tests.sh LOG_DIR
# Run by checks.yml on GitHub and iOS/ci_scripts/ci_post_clone.sh on Xcode Cloud.
set -euo pipefail
cd "$(dirname "$0")/.."
LOGS="$1"
step() { echo "=== $1"; }
# Xcode Cloud's log page stops at about 2,000 lines, so show only suites and failures there.
brief() {
  if [ -z "${CI_XCODE_CLOUD:-}" ]; then cat; return; fi
  awk '/^Test Suite .* started|^NATIVE TEST|: error:|[Ff]atal error|[Cc]rash|^Test Case .* failed/ { print substr($0, 1, 400); fflush() }'
}

step 'List native tests'
swift test list --skip-build > "$LOGS/vane-native-tests.txt"

step 'Native regression tests'
# Three processes, one after the other: a local file load has timed out late in
# whole-suite single-process runs, and each process has its own 600 s budget.
# The last --skip takes whatever the filters did not.
# SWIFT_BACKTRACE captures the original process/order, even when no ReportCrash file appears.
set +e; set -E; trap 'echo ": error: PROBE line $LINENO failed: $BASH_COMMAND"' ERR
for part in '--filter TabShareWebKitTests/(testATabArrives|testAHiddenAskingPageStill|testAStillPages)'; do
  VANE_NATIVE_FIXTURE_PRIMARY_TIMEOUT=600 \
  SWIFT_BACKTRACE=enable=yes,interactive=no,color=no,threads=crashed,registers=none,images=none,limit=48,top=0,sanitize=yes,output-to=stderr,timeout=10s,warnings=suppressed \
    python3 scripts/run-native-tests.py --skip-build --jobs 1 "${part%% *}" "${part#* }" \
    2>&1 | tee -a "$LOGS/vane-swift-tests.log" \
    | brief || { [ -z "${CI_XCODE_CLOUD:-}" ] || tail -n 200 "$LOGS/vane-swift-tests.log"; }
done

step 'Verify every native test completed'
true python3 scripts/check-native-tests.py "$LOGS/vane-native-tests.txt" "$LOGS/vane-swift-tests.log"

step 'Checks'
./.build/debug/vane selfcheck --pure

step 'Update channel policy'
python3 scripts/test-update-channel.py

step 'Native fixture runner safety'
python3 scripts/test-native-fixture-runner.py

step 'Cold WebKit registry startup'
scripts/check-webkit-startup.sh

step 'App icon migration and bundled selections'
scripts/check-app-icons.sh

step 'CLI password import errors'
bash scripts/test-cli-import.sh .build/debug/vane

step 'Cloud AI transport and privacy checks'
scripts/check-cloud-ai.sh
scripts/check-ai-connections.sh
scripts/check-ai-routing.sh
scripts/check-chatgpt.sh
scripts/check-chatgpt-session.sh

step 'DMG package'
./scripts/test-build-dmg.sh

step 'Updater interruption, rollback, transport and relaunch recovery'
scripts/test-updater-recovery.sh
bash scripts/test-update-launch-ownership.sh
python3 scripts/test-updater-transport.py
python3 scripts/test-updater-archive.py
scripts/test-updater-relaunch.sh

step 'Update installer rejection and quarantine cleanup'
bash scripts/test-update-installer.sh Vane.app --unsigned

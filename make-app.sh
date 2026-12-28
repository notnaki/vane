#!/bin/bash
# Build Vane.app — a double-clickable bundle. The binary links only system frameworks
# (AppKit + WebKit), with a signed XPC service for installing updates outside the sandbox.
set -euo pipefail
cd "$(dirname "$0")"

CONF="${1:-release}"
APP="Vane.app"
BIN=".build/$CONF/vane"
SKIP_APP_BUILD=false
case "${2:-}" in
  "") ;;
  --skip-app-build)
    [ "$CONF" = debug ] || { echo '--skip-app-build is only supported for debug CI assembly' >&2; exit 1; }
    SKIP_APP_BUILD=true ;;
  *) echo "Unknown packaging option: $2" >&2; exit 1 ;;
esac

# Restricted iCloud grants are opt-in build inputs. Never attach invented grants
# to the ordinary ad-hoc app: CloudKit can terminate such a process on first use.
ENT="$(pwd)/Vane.entitlements"
ICLOUD_BUILD_INPUTS=""
if [ -n "${VANE_ICLOUD_PROFILE:-}" ]; then
  [ -n "${SIGN_ID:-}" ] && [ "$SIGN_ID" != - ] \
    || { echo 'iCloud provisioning requires a real SIGN_ID' >&2; exit 1; }
  [ -n "${VANE_ICLOUD_CONTAINER:-}" ] \
    || { echo 'VANE_ICLOUD_CONTAINER must name the assigned CloudKit container' >&2; exit 1; }
  [ -f "$VANE_ICLOUD_PROFILE" ] \
    || { echo 'VANE_ICLOUD_PROFILE does not exist' >&2; exit 1; }
  ICLOUD_BUILD_INPUTS="$(mktemp -d)"
  trap 'rm -rf "$ICLOUD_BUILD_INPUTS"' EXIT
  security cms -D -i "$VANE_ICLOUD_PROFILE" -o "$ICLOUD_BUILD_INPUTS/profile.plist"
  python3 scripts/icloud-entitlements.py "$ICLOUD_BUILD_INPUTS/profile.plist" "$ENT" \
    "$ICLOUD_BUILD_INPUTS/Vane.entitlements" "$VANE_ICLOUD_CONTAINER" "$SIGN_ID"
  ENT="$ICLOUD_BUILD_INPUTS/Vane.entitlements"
elif [ -n "${VANE_ICLOUD_CONTAINER:-}" ]; then
  echo 'VANE_ICLOUD_CONTAINER requires VANE_ICLOUD_PROFILE' >&2; exit 1
fi

VERSION="${VANE_VERSION:-}"
[ -z "$VERSION" ] && VERSION="$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)"
case "$VERSION" in [0-9]*) ;; *) VERSION="0.1.0" ;; esac
BUILD="${VANE_BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
COMMIT="${VANE_COMMIT:-$(git rev-parse --short HEAD 2>/dev/null || true)}"

# Local and prerelease bundles must never ask to take over the user's browser.
DEFAULT_BROWSER_PROMPT=false
if [ "$CONF" = release ] && [ -n "${SIGN_ID:-}" ] && [ "${SIGN_ID:-}" != - ] \
   && [[ "$VERSION" != *-* ]]; then
  DEFAULT_BROWSER_PROMPT=true
fi

echo ">> building ($CONF)..."
# CI already built with its chosen SwiftPM engine. Re-entering the default
# engine here can compile again and replace .build/debug with different products.
if [ "$SKIP_APP_BUILD" = false ]; then swift build -c "$CONF" >/dev/null; fi
[ -x "$BIN" ] || { echo "no binary at $BIN"; exit 1; }

# Only shared debug CI assembly may reuse helper products. A trusted fingerprint
# covers the compiler/SDK; content hashes cover sources, flags and this policy.
# Release and ordinary local builds always compile, even if a CI stamp exists.
build_helper() {
  local output="$1"; shift
  local stamp="$output.inputs.sha256" key="" input
  if [ "$SKIP_APP_BUILD" = true ] && [ -n "${VANE_CI_TOOLCHAIN_KEY:-}" ]; then
    key=$({
      printf '%s\0' "$VANE_CI_TOOLCHAIN_KEY" "$@"
      shasum -a 256 make-app.sh
      for input in "$@"; do
        if [ -f "$input" ]; then shasum -a 256 "$input"; fi
      done
    } | shasum -a 256 | cut -d ' ' -f 1)
    if [ -f "$output" ] && [ -x "$output" ] && [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$key" ]; then
      echo ">> reusing $(basename "$output") (matching inputs/toolchain)"
      return
    fi
  fi
  rm -f "$stamp"
  xcrun swiftc "$@" -o "$output"
  if [ -n "$key" ]; then printf '%s\n' "$key" > "$stamp"; fi
}

echo ">> building update installer..."
INSTALLER_BIN=".build/$CONF/VaneUpdateInstaller"
build_helper "$INSTALLER_BIN" -O -package-name vane Sources/VaneUpdater/BundleReplacement.swift Sources/VaneUpdater/UpdateVersion.swift Sources/VaneUpdater/UpdateInstaller.swift \
  Sources/UpdateInstaller/UpdateInstallation.swift Sources/UpdateInstaller/InstallerService.swift Sources/UpdateInstaller/InstallerRelaunch.swift Sources/VaneUpdater/UpdateRelaunch.swift \
  Sources/UpdateInstaller/main.swift

echo ">> building icon persistence service..."
ICON_SERVICE_BIN=".build/$CONF/VaneIconService"
build_helper "$ICON_SERVICE_BIN" -swift-version 6 -O -package-name vane Sources/Vane/AppIconPersistence.swift Sources/IconService/main.swift

echo ">> building site web app host and installer..."
WEBAPP_HOST_BIN=".build/$CONF/VaneWebApp"
build_helper "$WEBAPP_HOST_BIN" -swift-version 6 -O -package-name vane Sources/VaneCore/WebApps.swift Sources/VaneCore/FileName.swift \
  Sources/VaneCore/DownloadAnswer.swift \
  Sources/Vane/SearchMenuWebView.swift Sources/Vane/UploadPanel.swift Sources/VaneWebApp/main.swift
WEBAPP_INSTALLER_BIN=".build/$CONF/VaneWebAppInstaller"
build_helper "$WEBAPP_INSTALLER_BIN" -O -package-name vane Sources/VaneCore/WebApps.swift Sources/VaneCore/FileName.swift \
  Sources/Vane/AppIconPersistence.swift Sources/VaneMenu/WebAppInstalling.swift Sources/WebAppInstaller/main.swift

# The vane command-line client is SwiftPM's own `vane-cli` product, built above with the app.
CLI_BIN=".build/$CONF/vane-cli"
[ -x "$CLI_BIN" ] || { echo "FAIL: $CLI_BIN is missing; run swift build -c $CONF"; exit 1; }

echo ">> compiling app icon..."
ICONOUT="$(mktemp -d)"
# Committed renders keep builds working on hosts without the Icon Composer compiler.
# Refresh all sources with scripts/compile-app-icons.sh; see AppIcons/README.md.
if [ -f AppIcons/Prebuilt/Assets.car ] && [ -f AppIcons/Prebuilt/AppIcon.icns ]; then
  cp AppIcons/Prebuilt/AppIcon.icns AppIcons/Prebuilt/Assets.car "$ICONOUT/"
  echo ">> using pre-rendered Icon Composer assets (AppIcons/Prebuilt/)"
elif scripts/compile-app-icons.sh "$ICONOUT" >/dev/null 2>&1 \
     && [ -f "$ICONOUT/AppIcon.icns" ]; then
  echo ">> rendered all app-icon finishes (Icon Composer)"
else
  echo "  WARN: no icon assets; the bundle will use the generic app icon"
fi

echo ">> assembling ${APP}..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
if [ -n "$ICLOUD_BUILD_INPUTS" ]; then
  cp "$VANE_ICLOUD_PROFILE" "$APP/Contents/embedded.provisionprofile"
fi
cp "$BIN" "$APP/Contents/MacOS/Vane"
# The agent CLI (docs/CLI.md). Unsandboxed, like any tool run from a terminal.
CLI="$APP/Contents/Helpers/vane"
mkdir -p "$APP/Contents/Helpers"
cp "$CLI_BIN" "$CLI"
cp -R ".build/$CONF/Vane_vane.bundle" "$APP/Contents/Resources/"
INSTALLER="$APP/Contents/XPCServices/io.github.notnaki.vane.UpdateInstaller.xpc"
mkdir -p "$INSTALLER/Contents/MacOS"
cp installer/UpdateInstaller-Info.plist "$INSTALLER/Contents/Info.plist"
cp "$INSTALLER_BIN" "$INSTALLER/Contents/MacOS/VaneUpdateInstaller"
ICON_SERVICE="$APP/Contents/XPCServices/io.github.notnaki.vane.IconService.xpc"
mkdir -p "$ICON_SERVICE/Contents/MacOS"
cp installer/IconService-Info.plist "$ICON_SERVICE/Contents/Info.plist"
cp "$ICON_SERVICE_BIN" "$ICON_SERVICE/Contents/MacOS/VaneIconService"
# Site web apps (Add to Dock): the template the installer copies to ~/Applications, and the
# unsandboxed installer itself. WebApp.entitlements rides in the installer, which signs each
# copy with it. See docs/superpowers/specs/2026-12-15-site-web-apps-design.md.
WEBAPP_HOST="$APP/Contents/Library/WebAppHost.app"
mkdir -p "$WEBAPP_HOST/Contents/MacOS" "$WEBAPP_HOST/Contents/Resources"
cp installer/WebAppHost-Info.plist "$WEBAPP_HOST/Contents/Info.plist"
cp "$WEBAPP_HOST_BIN" "$WEBAPP_HOST/Contents/MacOS/VaneWebApp"
WEBAPP_INSTALLER="$APP/Contents/XPCServices/io.github.notnaki.vane.WebAppInstaller.xpc"
mkdir -p "$WEBAPP_INSTALLER/Contents/MacOS" "$WEBAPP_INSTALLER/Contents/Resources"
cp installer/WebAppInstaller-Info.plist "$WEBAPP_INSTALLER/Contents/Info.plist"
cp installer/WebApp.entitlements "$WEBAPP_INSTALLER/Contents/Resources/"
cp "$WEBAPP_INSTALLER_BIN" "$WEBAPP_INSTALLER/Contents/MacOS/VaneWebAppInstaller"
# The Icon Composer output. Assets.car carries the Tahoe icon the system shapes itself
# (read via CFBundleIconName); the .icns is the compatibility plate. The .icns alone would
# make Tahoe draw a second squircle under an already-rounded bitmap, so both ship.
# The car holds the standard icon and all material variants — what Settings ▸ Icon's
# app-icon picker reads by name. Nothing extra goes in the Info.plist for that: macOS has no
# alternate-icon API (setAlternateIconName is UIKit's), so actool's partial plist adds only
# the CFBundleIconFile/CFBundleIconName pair already written below, and Vane switches the
# icon by assigning NSApp.applicationIconImage. See AppIcon.swift.
if [ -f "$ICONOUT/AppIcon.icns" ]; then cp "$ICONOUT/AppIcon.icns" "$APP/Contents/Resources/"; fi
if [ -f "$ICONOUT/Assets.car" ];   then cp "$ICONOUT/Assets.car"   "$APP/Contents/Resources/"; fi

# Shortcuts, Siri and Spotlight find App Intents only through Metadata.appintents, which
# Xcode makes and SwiftPM does not. Same two steps as Xcode: the compiler extracts the
# intents' constant values (a typecheck of Intents.swift against the module, a few seconds),
# then appintentsmetadataprocessor turns them into the bundle. Xcode-only tool: a release
# without it would ship intents nobody can see, so only non-release builds may skip it.
echo ">> extracting App Intents metadata..."
if TOOLCHAIN_SWIFTC="$(xcrun --find swiftc 2>/dev/null)" \
   && xcrun --find appintentsmetadataprocessor >/dev/null 2>&1 \
   && XCODE_BUILD="$(xcodebuild -version 2>/dev/null | awk '/Build version/ {print $3}')" \
   && [ -n "$XCODE_BUILD" ]; then
  INTENTS="$(mktemp -d)"
  TOOLCHAIN="$(dirname "$(dirname "$(dirname "$TOOLCHAIN_SWIFTC")")")"
  SDK="$(xcrun --sdk macosx --show-sdk-path)"
  TRIPLE="$(uname -m)-apple-macos26.0"   # Package.swift's platform, as is --deployment-target
  # The C target's module, which SwiftPM would otherwise map for the compiler.
  mkdir -p "$INTENTS/bridge"
  printf 'module ExtensionResourceBridge {\n  umbrella header "%s"\n  export *\n}\n' \
    "$(pwd)/Sources/ExtensionResourceBridge/include/ExtensionResourceBridge.h" > "$INTENTS/bridge/module.modulemap"
  # Xcode's list (SWIFT_EMIT_CONST_VALUE_PROTOCOLS) for the protocols Intents.swift adopts.
  echo '["AppIntent", "AppEntity", "EntityQuery", "AppShortcutsProvider"]' > "$INTENTS/protocols.json"
  DEFINES=(-D SWIFT_PACKAGE); [ "$CONF" = debug ] && DEFINES+=(-D DEBUG)
  OTHER_SOURCES=()
  while IFS= read -r source; do OTHER_SOURCES+=("$source"); done \
    < <(find "$(pwd)/Sources/Vane" -name '*.swift' ! -name Intents.swift | sort)
  xcrun swiftc -frontend -typecheck -package-name vane -primary-file "$(pwd)/Sources/Vane/Intents.swift" "${OTHER_SOURCES[@]}" \
    -module-name vane -target "$TRIPLE" -sdk "$SDK" -swift-version 6 "${DEFINES[@]}" -I "$INTENTS/bridge" -I "$(pwd)/.build/$CONF" -I "$(pwd)/.build/$CONF/Modules" \
    -emit-const-values-path "$INTENTS/Intents.swiftconstvalues" -const-gather-protocols-file "$INTENTS/protocols.json"
  echo "$(pwd)/Sources/Vane/Intents.swift" > "$INTENTS/sources.txt"
  echo "$INTENTS/Intents.swiftconstvalues" > "$INTENTS/constvalues.txt"
  xcrun appintentsmetadataprocessor --output "$APP/Contents/Resources" --toolchain-dir "$TOOLCHAIN" \
    --module-name vane --sdk-root "$SDK" --xcode-version "$XCODE_BUILD" --platform-family macOS \
    --deployment-target 26.0 --target-triple "$TRIPLE" --source-file-list "$INTENTS/sources.txt" \
    --swift-const-vals-list "$INTENTS/constvalues.txt" --force
  rm -rf "$INTENTS"
  grep -q '"SwitchSpaceIntent"' "$APP/Contents/Resources/Metadata.appintents/extract.actionsdata" \
    || { echo "FAIL: Metadata.appintents is missing Vane's intents"; exit 1; }
elif [ "$CONF" = release ]; then
  echo "FAIL: App Intents metadata needs Xcode (appintentsmetadataprocessor)"; exit 1
else
  echo "  WARN: no Xcode toolchain; Shortcuts will not see Vane's actions in this build"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <!-- Without it dates and text matching follow the system's language inside an English app. -->
  <key>CFBundleDevelopmentRegion</key>  <string>en</string>
  <key>CFBundleName</key>               <string>Vane</string>
  <key>CFBundleDisplayName</key>        <string>Vane</string>
  <key>CFBundleExecutable</key>         <string>Vane</string>
  <key>CFBundleIconFile</key>           <string>AppIcon</string>
  <key>CFBundleIconName</key>           <string>AppIcon</string>
  <key>CFBundleIdentifier</key>         <string>io.github.notnaki.vane</string>
  <key>CFBundlePackageType</key>        <string>APPL</string>
  <key>CFBundleShortVersionString</key> <string>$VERSION</string>
  <key>CFBundleVersion</key>            <string>$BUILD</string>
  <key>VaneGitCommit</key>              <string>$COMMIT</string>
  <key>VaneDefaultBrowserPromptEnabled</key> <$DEFAULT_BROWSER_PROMPT/>
  <!-- The Manage Spaces card drag uses this private type, and it has to be declared. SwiftUI
       builds a drop's item providers from the pasteboard types it can resolve, and an
       undeclared identifier resolves to nothing ("Failed to instantiate a content type"),
       so the card's onDrop gets a provider with no types and the reorder never runs.
       SpaceCardDragging.swift defines the same identifier; a test keeps the two in step. -->
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key>          <string>app.vane.space-card</string>
      <key>UTTypeDescription</key>         <string>Vane space card</string>
      <key>UTTypeConformsTo</key>          <array><string>public.data</string></array>
    </dict>
  </array>
  <key>LSMinimumSystemVersion</key>     <string>26.0</string>
  <key>NSHighResolutionCapable</key>    <true/>
  <key>NSPrincipalClass</key>           <string>NSApplication</string>
  <key>LSApplicationCategoryType</key>  <string>public.app-category.productivity</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>          <string>Web site URL</string>
      <key>CFBundleTypeRole</key>         <string>Viewer</string>
      <key>CFBundleURLSchemes</key>       <array><string>http</string><string>https</string></array>
    </dict>
  </array>
  <!-- Handoff: a page open on another device continues here. -->
  <key>NSUserActivityTypes</key>        <array><string>NSUserActivityTypeBrowsingWeb</string></array>
  <!-- Finder ▸ Open With ▸ Vane. Every type here is one WebKit already draws, so claiming
       it costs no code of ours; Files.swift keeps the same list. Alternate rank throughout:
       Vane offers to open a PDF, it does not take it away from Preview. -->
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>         <string>PDF Document</string>
      <key>CFBundleTypeRole</key>         <string>Viewer</string>
      <key>LSHandlerRank</key>            <string>Alternate</string>
      <key>LSItemContentTypes</key>       <array><string>com.adobe.pdf</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key>         <string>HTML Document</string>
      <key>CFBundleTypeRole</key>         <string>Viewer</string>
      <key>LSHandlerRank</key>            <string>Alternate</string>
      <key>LSItemContentTypes</key>       <array><string>public.html</string><string>public.xhtml</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key>         <string>Image</string>
      <key>CFBundleTypeRole</key>         <string>Viewer</string>
      <key>LSHandlerRank</key>            <string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.png</string>
        <string>public.jpeg</string>
        <string>public.svg-image</string>
        <string>com.compuserve.gif</string>
        <string>org.webmproject.webp</string>
      </array>
    </dict>
  </array>
  <!-- Plain http to a hostname is refused by ATS without this, so HTTPS-only's "Load
       Insecurely" and any page with HTTPS-only off would fail with -1022. Web content only:
       Vane's own URLSession traffic keeps ATS, except the captive-portal check
       (CaptivePortal.probe), which has to be plain http. -->
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsArbitraryLoadsInWebContent</key> <true/>
    <key>NSExceptionDomains</key> <dict><key>captive.apple.com</key> <dict><key>NSExceptionAllowsInsecureHTTPLoads</key> <true/></dict></dict></dict>
  <key>NSCameraUsageDescription</key>     <string>Websites you visit can ask to use your camera.</string>
  <key>NSMicrophoneUsageDescription</key> <string>Websites you visit can ask to use your microphone.</string>
  <key>NSSpeechRecognitionUsageDescription</key> <string>Websites you visit can ask to use speech recognition, which uses your microphone.</string>
  <key>NSLocationUsageDescription</key> <string>Websites you visit can ask for your location.</string>
  <key>NSLocationWhenInUseUsageDescription</key> <string>Websites you visit can ask for your location.</string>
  <key>NSBluetoothAlwaysUsageDescription</key> <string>Websites you visit can ask to connect to Bluetooth devices.</string>
</dict>
</plist>
PLIST

# The entitlements carry com.apple.security.app-sandbox, so signing is no longer cosmetic:
# an unsigned bundle is an *unsandboxed* bundle, and it would write to a different data
# directory than the sandboxed one. Fail loudly rather than shipping the wrong app.
if [ -n "${SIGN_ID:-}" ]; then
  # Sign inside out. The installer intentionally has no App Sandbox entitlement;
  # signing it with the browser's entitlements would reproduce update quarantine.
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$INSTALLER"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$ICON_SERVICE"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$WEBAPP_INSTALLER"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$CLI"
  codesign --force --options runtime --timestamp --entitlements installer/WebApp.entitlements \
    --sign "$SIGN_ID" "$WEBAPP_HOST"
  codesign --force --options runtime --timestamp --entitlements "$ENT" \
    --sign "$SIGN_ID" "$APP"
  echo "OK: signed with Developer ID ($SIGN_ID)"
else
  codesign --force --sign - "$INSTALLER"
  codesign --force --sign - "$ICON_SERVICE"
  codesign --force --sign - "$WEBAPP_INSTALLER"
  codesign --force --sign - "$CLI"
  codesign --force --entitlements installer/WebApp.entitlements --sign - "$WEBAPP_HOST"
  codesign --force --entitlements "$ENT" --sign - "$APP"
  echo "OK: signed (ad-hoc)"
fi

# Cheap proof the sandbox actually made it into the signature. codesign prints an
# "Executable=..." banner before the plist, so this greps rather than parses.
ENTS="$(codesign -d --entitlements - --xml "$APP" 2>&1)"
echo "$ENTS" | grep -q "com.apple.security.app-sandbox" \
  || { echo "FAIL: com.apple.security.app-sandbox is not in the signature"; exit 1; }
# Recovery and cleanup belong to XPC too. Never silently reintroduce broad browser writes.
echo "$ENTS" | grep -q "temporary-exception.files.absolute-path.read-only" \
  || { echo "FAIL: read-only /Applications inspection is missing"; exit 1; }
echo "$ENTS" | grep -q "temporary-exception.files.home-relative-path.read-only" \
  || { echo "FAIL: read-only user Applications inspection is missing"; exit 1; }
if echo "$ENTS" | grep -Eq 'temporary-exception.files.(absolute-path|home-relative-path).read-write'; then
  echo "FAIL: browser has broad application-folder write access"; exit 1
fi
# Other browsers' data is read only through a folder the user allowed for that import
# (ImportAccess.swift), never through a standing exception.
if echo "$ENTS" | grep -Eq '<string>/Library/(Application Support|Safari)'; then
  echo "FAIL: entitlements grant standing read access to another browser's data"; exit 1
fi

codesign --verify --deep --strict "$APP"
INSTALLER_ENTS="$(codesign -d --entitlements - --xml "$INSTALLER" 2>&1)"
if echo "$INSTALLER_ENTS" | grep -q "com.apple.security.app-sandbox"; then
  echo "FAIL: update installer must run outside the browser sandbox"; exit 1
fi

WEBAPP_INSTALLER_ENTS="$(codesign -d --entitlements - --xml "$WEBAPP_INSTALLER" 2>&1)"
if echo "$WEBAPP_INSTALLER_ENTS" | grep -q "com.apple.security.app-sandbox"; then
  echo "FAIL: web app installer must run outside the browser sandbox (or its apps are quarantined)"; exit 1
fi

ICON_SERVICE_ENTS="$(codesign -d --entitlements - --xml "$ICON_SERVICE" 2>&1)"
if echo "$ICON_SERVICE_ENTS" | grep -q "com.apple.security.app-sandbox"; then
  echo "FAIL: icon persistence service must run outside the browser sandbox"; exit 1
fi

# Deliberately no `lsregister -f`: it force-registers whatever bundle was just built under
# the shared bundle id, so a build in a worktree would take over the user's http/https
# default and run against their real container. Launch Services registers the bundle the
# first time it is launched with `open`, which is how anyone actually runs it.
echo "OK: built $APP (sandboxed) — open with: open $APP"

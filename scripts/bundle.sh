#!/bin/bash
# Builds dist/Roomtone.app from the SwiftPM executable `RoomtoneApp`.
#
#   scripts/bundle.sh [--release] [--sign <identity>] [--scratch-path <dir>] [--no-build] [--output <dir>]
#                     [--version <v>]
#
# - --output <dir> writes <dir>/Roomtone.app (and its entitlements file) instead of dist/.
# - Default signing is ad-hoc (`codesign -s -`). Pass --sign "<identity>" to use a real identity
#   (e.g. a Developer ID); nothing else ever picks one from the keychain.
# - Hardened runtime is on, with two entitlements: audio input, and (S04) disable-library-validation, which a
#   VST3 host needs because plug-ins are third-party code signed by other teams and loaded into the process.
# - The VST3 scan/probe helper `rtvst3scan` (S04) is built too and copied to Contents/MacOS next to the app
#   executable (where RTHost looks for it), signed with the same options.
# - RTCurves' SwiftPM resource bundle is copied to Contents/Resources (code signing forbids it at the
#   .app root, where the generated accessor looks; RTCurvesResources finds it in Contents/Resources).
# - App Intents (T36): SwiftPM has no App Intents metadata step, so the build asks the compiler for
#   `.swiftconstvalues` and Xcode's `appintentsmetadataprocessor` writes Contents/Resources/Metadata.appintents
#   (what makes the Shortcuts actions appear). Without Xcode the step warns and the app is built without it.
# - App icon (T63): Resources/AppIcon.icns (made by scripts/make-icon.swift) → Contents/Resources, CFBundleIconFile.
# - Uninstallers (T62): scripts/uninstall.sh → Contents/Resources/uninstall.sh and Driver/uninstall.sh →
#   Contents/Resources/uninstall-driver.sh (each only if present), for a terminal uninstall from the app bundle.
# - Widgets (W1): the executable `RoomtoneWidgets` becomes Contents/PlugIns/RoomtoneWidgets.appex, with its own
#   Info.plist, App Intents metadata (the widgets' buttons need it) and entitlements: sandboxed, which macOS requires
#   of widgets, plus access to the one folder it shares with the app (Sources/RTWidgets/WidgetStore.swift).
# - Check the result with scripts/verify-bundle.sh [--launch].
# - Version: CFBundleShortVersionString = --version, else the latest git tag (or 0.1.0), CFBundleVersion = commit count,
#   plus the short commit hash in RTGitCommit.
#
# Installs nothing, needs no sudo, never launches the app.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG=debug
IDENTITY="-"
SCRATCH="$ROOT/.build-bundle"
BUILD=1
DIST_OVERRIDE=
VERSION_OVERRIDE=
while [[ $# -gt 0 ]]; do
    case "$1" in
        --release) CONFIG=release; shift ;;
        --sign) IDENTITY="${2:?--sign needs an identity}"; shift 2 ;;
        --scratch-path) SCRATCH="${2:?}"; shift 2 ;;
        --no-build) BUILD=0; shift ;;
        --output) DIST_OVERRIDE="${2:?--output needs a directory}"; shift 2 ;;
        --version) VERSION_OVERRIDE="${2:?}"; shift 2 ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 64 ;;
    esac
done

APP_NAME=Roomtone
BUNDLE_ID=com.roomtone.app
DIST="${DIST_OVERRIDE:-$ROOT/dist}"
mkdir -p "$DIST"
DIST="$(cd "$DIST" && pwd)"
APP="$DIST/$APP_NAME.app"

# App Intents metadata needs compile-time constant values from the compiler (same protocol list Xcode uses).
INTENTS_TOOL="$(xcrun --find appintentsmetadataprocessor 2>/dev/null || true)"
INTENTS_FLAGS=()
if [[ -n "$INTENTS_TOOL" ]]; then
    INTENTS_PROTOCOLS="$SCRATCH/appintents-const-protocols.json"
    mkdir -p "$SCRATCH"
    echo '["AppIntent","EntityQuery","AppEntity","TransientEntity","AppEnum","AppShortcutProviding","AppShortcutsProvider","AnyResolverProviding","AppIntentsPackage","DynamicOptionsProvider","_IntentValueRepresentable","_AssistantIntentsProvider","_GenerativeFunctionExtractable","IntentValueQuery","Resolver"]' > "$INTENTS_PROTOCOLS"
    INTENTS_FLAGS=(-Xswiftc -emit-const-values -Xswiftc -Xfrontend -Xswiftc -const-gather-protocols-file -Xswiftc -Xfrontend -Xswiftc "$INTENTS_PROTOCOLS")
fi
if [[ $BUILD == 1 ]]; then
    swift build --package-path "$ROOT" --scratch-path "$SCRATCH" -c "$CONFIG" --product RoomtoneApp ${INTENTS_FLAGS[@]+"${INTENTS_FLAGS[@]}"}
    swift build --package-path "$ROOT" --scratch-path "$SCRATCH" -c "$CONFIG" --product RoomtoneWidgets ${INTENTS_FLAGS[@]+"${INTENTS_FLAGS[@]}"}
    swift build --package-path "$ROOT" --scratch-path "$SCRATCH" -c "$CONFIG" --product rtvst3scan
fi
BIN_DIR="$(swift build --package-path "$ROOT" --scratch-path "$SCRATCH" -c "$CONFIG" --show-bin-path)"
EXE="$BIN_DIR/RoomtoneApp"
[[ -x "$EXE" ]] || { echo "missing executable $EXE (build first)" >&2; exit 1; }
WIDGETS_EXE="$BIN_DIR/RoomtoneWidgets"
[[ -x "$WIDGETS_EXE" ]] || { echo "missing executable $WIDGETS_EXE (build first)" >&2; exit 1; }

cd "$ROOT"
TAG="$(git describe --tags --abbrev=0 2>/dev/null || true)"
SHORT_VERSION="${TAG#v}"; [[ -n "$SHORT_VERSION" ]] || SHORT_VERSION="0.1.0"
[[ -z "$VERSION_OVERRIDE" ]] || SHORT_VERSION="$VERSION_OVERRIDE"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [[ -n "$(git status --porcelain 2>/dev/null)" ]]; then COMMIT="$COMMIT-dirty"; fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$EXE" "$APP/Contents/MacOS/$APP_NAME"
APPEX="$APP/Contents/PlugIns/RoomtoneWidgets.appex"
mkdir -p "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
cp "$WIDGETS_EXE" "$APPEX/Contents/MacOS/RoomtoneWidgets"
# VST3 scan/probe helper (S04). Without it the app still runs; VST3 effects are then refused with a reason.
VST3_HELPER="$BIN_DIR/rtvst3scan"
if [[ -x "$VST3_HELPER" ]]; then
    cp "$VST3_HELPER" "$APP/Contents/MacOS/rtvst3scan"
    # The vendored Steinberg VST 3 SDK is MIT: its notice ships with the binaries that contain it (LICENSES.md).
    mkdir -p "$APP/Contents/Resources/Licenses/VST3SDK"
    cp "$ROOT/Sources/RTVST3Shim/vst3sdk/LICENSE.txt" "$APP/Contents/Resources/Licenses/VST3SDK/LICENSE.txt"
else
    echo "warning: $VST3_HELPER missing (built with --no-build before S04?); VST3 hosting will be unavailable in this bundle" >&2
fi

# SwiftPM resource bundles (RTCurves' target CSVs + attribution).
shopt -s nullglob
for b in "$BIN_DIR"/*.bundle; do
    cp -R "$b" "$APP/Contents/Resources/"
done
shopt -u nullglob
[[ -d "$APP/Contents/Resources/Roomtone_RTCurves.bundle" ]] || { echo "RTCurves resource bundle missing" >&2; exit 1; }

# App icon (T63; regenerate with scripts/make-icon.swift) and the driver uninstaller (T62).
[[ -f "$ROOT/Resources/AppIcon.icns" ]] || { echo "missing Resources/AppIcon.icns (see scripts/make-icon.swift)" >&2; exit 1; }
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# scripts/uninstall.sh looks for the driver uninstaller next to itself as uninstall-driver.sh inside the bundle.
if [[ -f "$ROOT/scripts/uninstall.sh" ]]; then
    cp "$ROOT/scripts/uninstall.sh" "$APP/Contents/Resources/uninstall.sh"
    chmod 755 "$APP/Contents/Resources/uninstall.sh"
fi
if [[ -f "$ROOT/Driver/uninstall.sh" ]]; then
    cp "$ROOT/Driver/uninstall.sh" "$APP/Contents/Resources/uninstall-driver.sh"
    chmod 755 "$APP/Contents/Resources/uninstall-driver.sh"
fi

# App Intents metadata (T36). Two passes, as Xcode does for a statically linked package: the library where the
# intents live first, then the executable's module, which merges the library's actions via --static-metadata-file-list.
# Never fatal: a missing tool or missing const values only means the Shortcuts actions won't show up (and the
# widgets' buttons do nothing).
#   intents_metadata <library module> <executable module> <executable> <bundle id> <Resources dir> <an intent to expect>
intents_metadata() {
    local kit="$1" main="$2" exe="$3" bundle_id="$4" resources="$5" expected="$6"
    [[ -n "$INTENTS_TOOL" ]] || { echo "warning: appintentsmetadataprocessor not found (needs Xcode); Shortcuts actions will not appear" >&2; return 0; }
    local work="$SCRATCH/appintents-$CONFIG-$main" sdk xcv arch triple toolchain
    sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)" || return 1
    xcv="$(xcodebuild -version 2>/dev/null | awk '/Build version/ {print $3}')"
    [[ -n "$xcv" ]] || return 1
    toolchain="$(cd "$(dirname "$INTENTS_TOOL")/../.." && pwd)"
    arch="$(uname -m)"; triple="$arch-apple-macos14.4"
    rm -rf "$work"; mkdir -p "$work/kit" "$work/app"
    local mod
    for mod in "$kit" "$main"; do
        find "$ROOT/Sources/$mod" -name '*.swift' | sort > "$work/$mod.sources"
        find "$BIN_DIR/$mod.build" -name '*.swiftconstvalues' 2>/dev/null | sort > "$work/$mod.constvals"
        [[ -s "$work/$mod.constvals" ]] || { echo "warning: no .swiftconstvalues for $mod (built without them? rebuild without --no-build)" >&2; return 1; }
    done
    local common=(--toolchain-dir "$toolchain" --sdk-root "$sdk" --xcode-version "$xcv" --platform-family macOS
                  --deployment-target 14.4 --bundle-identifier "$bundle_id" --target-triple "$triple" --binary-file "$exe"
                  --compile-time-extraction --deployment-aware-processing --no-app-shortcuts-localization --force)
    "$INTENTS_TOOL" --output "$work/kit" --module-name "$kit" --source-file-list "$work/$kit.sources" \
        --swift-const-vals-list "$work/$kit.constvals" "${common[@]}" >"$work/kit.log" 2>&1 || { cat "$work/kit.log" >&2; return 1; }
    [[ -f "$work/kit/Metadata.appintents/extract.actionsdata" ]] || { cat "$work/kit.log" >&2; return 1; }
    echo "$work/kit/Metadata.appintents/extract.actionsdata" > "$work/static.list"
    "$INTENTS_TOOL" --output "$resources" --module-name "$main" --source-file-list "$work/$main.sources" \
        --swift-const-vals-list "$work/$main.constvals" --static-metadata-file-list "$work/static.list" \
        "${common[@]}" >"$work/app.log" 2>&1 || { cat "$work/app.log" >&2; return 1; }
    grep -q "\"$expected\"" "$resources/Metadata.appintents/extract.actionsdata" 2>/dev/null \
        || { cat "$work/app.log" >&2; return 1; }
    echo "App Intents metadata: $resources/Metadata.appintents"
}
if ! intents_metadata RTAppKit RoomtoneApp "$EXE" "$BUNDLE_ID" "$APP/Contents/Resources" ToggleCorrectionIntent; then
    echo "warning: App Intents metadata step failed; continuing without it (Shortcuts actions will not appear)" >&2
    rm -rf "$APP/Contents/Resources/Metadata.appintents"
fi
if ! intents_metadata RTWidgets RoomtoneWidgets "$WIDGETS_EXE" "$BUNDLE_ID.widgets" "$APPEX/Contents/Resources" WidgetSetCorrectionIntent; then
    echo "warning: App Intents metadata step failed for the widgets; their buttons will not work" >&2
    rm -rf "$APPEX/Contents/Resources/Metadata.appintents"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$SHORT_VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>RTGitCommit</key><string>$COMMIT</string>
    <key>LSMinimumSystemVersion</key><string>14.4</string>
    <key>LSUIElement</key><true/>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Roomtone records your measurement microphone while it plays test sweeps, to calibrate your speakers.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Roomtone processes the sound your Mac plays so it can apply your speaker and headphone correction. Audio never leaves your Mac and is not recorded.</string>
    <key>NSHumanReadableCopyright</key><string>Roomtone. AutoEq data is fetched on demand and belongs to its measurers.</string>
</dict>
</plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"
cat > "$APPEX/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleExecutable</key><string>RoomtoneWidgets</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID.widgets</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>RoomtoneWidgets</string>
    <key>CFBundlePackageType</key><string>XPC!</string>
    <key>CFBundleShortVersionString</key><string>$SHORT_VERSION</string>
    <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key><string>14.4</string>
    <key>NSExtension</key>
    <dict>
        <key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string>
    </dict>
</dict>
</plist>
PLIST

ENTITLEMENTS="$DIST/Roomtone.entitlements"
cat > "$ENTITLEMENTS" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.audio-input</key><true/>
    <key>com.apple.security.cs.disable-library-validation</key><true/>
</dict>
</plist>
ENT

WIDGETS_ENTITLEMENTS="$DIST/RoomtoneWidgets.entitlements"
cat > "$WIDGETS_ENTITLEMENTS" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key><true/>
    <key>com.apple.security.temporary-exception.files.home-relative-path.read-write</key>
    <array><string>/Library/Application Support/Roomtone/Widget/</string></array>
</dict>
</plist>
ENT

plutil -lint "$APP/Contents/Info.plist" "$APPEX/Contents/Info.plist" "$ENTITLEMENTS" "$WIDGETS_ENTITLEMENTS" >/dev/null

SIGN_ARGS=(--force --options runtime --sign "$IDENTITY")
if [[ "$IDENTITY" != "-" ]]; then SIGN_ARGS+=(--timestamp); fi
# The resource bundle holds no code; it is sealed as part of the app's resources. Nested code first.
if [[ -f "$APP/Contents/MacOS/rtvst3scan" ]]; then
    codesign "${SIGN_ARGS[@]}" --entitlements "$ENTITLEMENTS" --identifier "$BUNDLE_ID.rtvst3scan" "$APP/Contents/MacOS/rtvst3scan"
fi
codesign "${SIGN_ARGS[@]}" --entitlements "$WIDGETS_ENTITLEMENTS" "$APPEX"
codesign "${SIGN_ARGS[@]}" --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --strict --deep --verbose=2 "$APP"

echo "Built $APP ($CONFIG, version $SHORT_VERSION ($BUILD_NUMBER), $COMMIT, signed: $([[ $IDENTITY == "-" ]] && echo ad-hoc || echo "$IDENTITY"))"

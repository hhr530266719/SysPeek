#!/bin/bash
#
# Builds SysPeek in release mode and assembles a proper macOS .app bundle.
#
# The bundle exists for two reasons: `LSUIElement` keeps SysPeek out of the Dock
# and the app switcher (it is a menu bar tool, not an app you switch to), and a
# stable bundle identifier gives macOS a consistent identity for permissions and
# preferences.
#
# Usage: scripts/build-app.sh [--debug] [--universal] [--run]
#
# --universal builds a fat binary covering both arm64 and x86_64, which is what
# you want when the artifact is going to another machine whose architecture you
# have not checked.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIGURATION="release"
RUN_AFTER=0
UNIVERSAL=0
for argument in "$@"; do
    case "$argument" in
        --debug) CONFIGURATION="debug" ;;
        --universal) UNIVERSAL=1 ;;
        --run) RUN_AFTER=1 ;;
        *) echo "unknown option: $argument" >&2; exit 2 ;;
    esac
done

# Bash 3.2 (which is what /bin/bash still is on macOS) errors on `"${arr[@]}"`
# when the array is empty under `set -u`, hence the awkward expansion below.
ARCH_ARGS=()
if [ "$UNIVERSAL" = "1" ]; then
    ARCH_ARGS=(--arch arm64 --arch x86_64)
fi

APP_NAME="SysPeek"
VERSION_FILE="$ROOT/Sources/SysPeekCore/Version.swift"
VERSION="$(sed -n 's/^.*static let string = "\([^"]*\)".*$/\1/p' "$VERSION_FILE" | head -n 1)"
if [ -z "$VERSION" ]; then
    echo "!! cannot read version from $VERSION_FILE" >&2
    exit 1
fi
BUNDLE_ID="com.syspeek.app"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"

echo "==> building ($CONFIGURATION${UNIVERSAL:+, universal})"
swift build -c "$CONFIGURATION" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --product SysPeekApp
swift build -c "$CONFIGURATION" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --product syspeek

BIN_DIR="$(swift build -c "$CONFIGURATION" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)"
APP_BINARY="$BIN_DIR/SysPeekApp"
CLI_BINARY="$BIN_DIR/syspeek"

[ -x "$APP_BINARY" ] || { echo "app binary missing at $APP_BINARY" >&2; exit 1; }
[ -x "$CLI_BINARY" ] || { echo "cli binary missing at $CLI_BINARY" >&2; exit 1; }

if [ "$UNIVERSAL" = "1" ]; then
    echo "==> architectures: $(lipo -archs "$APP_BINARY")"
fi

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin"

cp "$APP_BINARY" "$APP/Contents/MacOS/SysPeekApp"
cp "$CLI_BINARY" "$APP/Contents/Resources/bin/syspeek"

ICON="$ROOT/Assets/AppIcon.icns"
if [ -f "$ICON" ]; then
    cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
fi

# Replace the CLI copy instead of overwriting it in place. The kernel caches
# code-signing state per vnode, so `cp` on top of an existing signed binary can
# leave a stale signature behind and the next launch dies with
# "SIGKILL (Code Signature Invalid) / Taskgated Invalid Signature".
rm -f "$DIST/syspeek"
cp "$CLI_BINARY" "$DIST/syspeek"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>
    <string>SysPeekApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
</dict>
</plist>
PLIST

# Ad-hoc signatures, innermost first. `--deep` is deliberately not used: Apple
# documents it as being for verification rather than signing, and it hides
# ordering problems instead of surfacing them.
echo "==> signing (ad-hoc)"
codesign --force --sign - "$APP/Contents/Resources/bin/syspeek" >/dev/null 2>&1 || true
codesign --force --sign - "$APP/Contents/MacOS/SysPeekApp" >/dev/null 2>&1 || true
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
codesign --force --sign - "$DIST/syspeek" >/dev/null 2>&1 || true

# Fail loudly here rather than shipping a binary that taskgated kills on launch.
for target in "$DIST/syspeek" "$APP"; do
    if ! codesign --verify --strict "$target" >/dev/null 2>&1; then
        echo "!! 签名校验失败，启动会被系统 SIGKILL: $target" >&2
        exit 1
    fi
done

echo "==> done"
echo "    app: $APP"
echo "    cli: $DIST/syspeek"

if [ "$RUN_AFTER" = "1" ]; then
    echo "==> launching"
    open "$APP"
fi

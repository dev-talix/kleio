#!/bin/bash
# Package Kleio with the existing signing identity and preserve replaced apps.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$REPO_ROOT"

INSTALL=false
PREWARM=false
for option in "$@"; do
    case "$option" in
        --install) INSTALL=true ;;
        --prewarm) PREWARM=true ;;
        *) echo "Usage: $0 [--install] [--prewarm]" >&2; exit 1 ;;
    esac
done

DEFAULT_MARKETING_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
MARKETING_VERSION="${KLEIO_VERSION:-$DEFAULT_MARKETING_VERSION}"
if [[ ! "$MARKETING_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "KLEIO_VERSION must contain two or three numeric components." >&2
    exit 1
fi

SOURCE_REVISION="$(git rev-parse --short=12 HEAD 2>/dev/null || true)"
SOURCE_REVISION="${SOURCE_REVISION:-unknown}"
SOURCE_TREE_STATE="clean"
BUILD_SUFFIX=""
if [ -n "$(git status --porcelain 2>/dev/null || true)" ]; then
    SOURCE_TREE_STATE="modified"
    BUILD_SUFFIX=".1"
fi
DEFAULT_BUILD_VERSION="$(git rev-list --count HEAD 2>/dev/null || true)"
DEFAULT_BUILD_VERSION="${DEFAULT_BUILD_VERSION:-1}${BUILD_SUFFIX}"
BUILD_VERSION="${KLEIO_BUILD_VERSION:-$DEFAULT_BUILD_VERSION}"
if [[ ! "$BUILD_VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    echo "KLEIO_BUILD_VERSION must contain one to three numeric components." >&2
    exit 1
fi

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
APP="build/Kleio.app"
PACKAGE_STAGE=""
PACKAGE_BACKUP=""
PACKAGE_SWAPPED=false
WARM_DIR=""
INSTALL_STAGE=""
INSTALL_BACKUP=""
INSTALL_SWAPPED=false

restore_previous_apps() {
    if [ -n "${INSTALL_BACKUP:-}" ]; then
        local name
        for name in Scribe Kleio; do
            if [ -e "$INSTALL_BACKUP/$name.app" ] && [ ! -e "/Applications/$name.app" ]; then
                mv "$INSTALL_BACKUP/$name.app" "/Applications/$name.app" || true
            fi
        done
        echo "Installation failed. Previous apps are preserved in $INSTALL_BACKUP or /Applications." >&2
    fi
}

cleanup() {
    local result=$?
    if [ "$result" -ne 0 ]; then
        if ! $PACKAGE_SWAPPED && [ -n "${PACKAGE_BACKUP:-}" ] && [ -e "$PACKAGE_BACKUP/Kleio.app" ] && [ ! -e "$APP" ]; then
            mv "$PACKAGE_BACKUP/Kleio.app" "$APP" || true
            rmdir "$PACKAGE_BACKUP" 2>/dev/null || true
        fi
        if ! $INSTALL_SWAPPED; then
            restore_previous_apps
        fi
    fi
    if [ -n "${WARM_DIR:-}" ] && [ -d "$WARM_DIR" ]; then
        case "$WARM_DIR" in
            "$TMP_BASE"/kleio-warm.*) /bin/rm -rf -- "$WARM_DIR" ;;
        esac
    fi
    if [ -n "${PACKAGE_STAGE:-}" ] && [ -d "$PACKAGE_STAGE" ]; then
        case "$PACKAGE_STAGE" in
            build/.kleio-package.*) /bin/rm -rf -- "$PACKAGE_STAGE" ;;
        esac
    fi
    if [ -n "${INSTALL_STAGE:-}" ] && [ -d "$INSTALL_STAGE" ]; then
        case "$INSTALL_STAGE" in
            /Applications/.kleio-install.*) /bin/rm -rf -- "$INSTALL_STAGE" ;;
        esac
    fi
}
trap cleanup EXIT

swift build -c release --arch arm64 --disable-automatic-resolution --product Kleio
BUILD_BIN_DIR="$(swift build -c release --arch arm64 --disable-automatic-resolution --show-bin-path)"
mkdir -p build/app-backups
PACKAGE_STAGE="$(mktemp -d build/.kleio-package.XXXXXX)"
STAGED_APP="$PACKAGE_STAGE/Kleio.app"
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources"
cp "$BUILD_BIN_DIR/Kleio" "$STAGED_APP/Contents/MacOS/Kleio"
cp Resources/Info.plist "$STAGED_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $MARKETING_VERSION" "$STAGED_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_VERSION" "$STAGED_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :KleioSourceRevision $SOURCE_REVISION" "$STAGED_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :KleioSourceTreeState $SOURCE_TREE_STATE" "$STAGED_APP/Contents/Info.plist"

if [ ! -f Resources/AppIcon.icns ] || \
   [ Resources/KleioIcon.png -nt Resources/AppIcon.icns ] || \
   [ scripts/generate-icon.swift -nt Resources/AppIcon.icns ] || \
   [ scripts/make-icon.sh -nt Resources/AppIcon.icns ]; then
    ./scripts/make-icon.sh
fi
cp Resources/AppIcon.icns "$STAGED_APP/Contents/Resources/AppIcon.icns"
for resource in "$BUILD_BIN_DIR"/*.bundle; do
    [ -d "$resource" ] || continue
    ditto "$resource" "$STAGED_APP/Contents/Resources/$(basename "$resource")"
done

# Keep the identifier stable so existing permissions and preferences survive.
SIGN_ID="Talix Dev Signing"
AVAILABLE_IDENTITIES="$(security find-identity -v -p codesigning)"
EXPECTED_SIGNER=""
if [ -n "${KLEIO_RELEASE_IDENTITY:-}" ]; then
    # Set by scripts/release.sh: Developer ID, hardened runtime, and a secure timestamp for notarization.
    [ "$SOURCE_TREE_STATE" = "clean" ] || { echo "Release builds need a clean checkout." >&2; exit 1; }
    MATCHED_IDENTITIES="$(KLEIO_MATCH_ID="$KLEIO_RELEASE_IDENTITY" awk '
        /^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-Fa-f]{40}[[:space:]]+"/ {
            id = ENVIRON["KLEIO_MATCH_ID"]
            hash = toupper($2)
            line = $0
            sub(/^[^"]*"/, "", line)
            sub(/".*$/, "", line)
            name = line
            if (hash == toupper(id) || name == id) {
                if (!seen[hash]++) {
                    print hash "\t" name
                }
            }
        }
    ' <<< "$AVAILABLE_IDENTITIES")"
    MATCH_COUNT="$(printf '%s\n' "$MATCHED_IDENTITIES" | sed '/^$/d' | wc -l | tr -d ' ')"
    if [ "$MATCH_COUNT" -eq 0 ]; then
        echo "Signing identity $KLEIO_RELEASE_IDENTITY is unavailable." >&2
        exit 1
    elif [ "$MATCH_COUNT" -gt 1 ]; then
        echo "Signing identity $KLEIO_RELEASE_IDENTITY matches multiple certificates; specify its 40-character SHA-1 hash." >&2
        exit 1
    fi
    RELEASE_SIGN_HASH="${MATCHED_IDENTITIES%%$'\t'*}"
    EXPECTED_SIGNER="${MATCHED_IDENTITIES#*$'\t'}"
    codesign --force --sign "$RELEASE_SIGN_HASH" --identifier app.talix.scribe \
        --options runtime --timestamp --entitlements Resources/Kleio.entitlements "$STAGED_APP"
elif /usr/bin/grep -Fq "\"$SIGN_ID\"" <<< "$AVAILABLE_IDENTITIES"; then
    codesign --force --sign "$SIGN_ID" --identifier app.talix.scribe \
        --options runtime --entitlements Resources/Kleio.entitlements "$STAGED_APP"
    EXPECTED_SIGNER="$SIGN_ID"
else
    echo "Signing identity unavailable; creating a development build."
    codesign --force --sign - --identifier app.talix.scribe \
        -r='designated => identifier "app.talix.scribe"' "$STAGED_APP"
fi
codesign --verify --deep --strict "$STAGED_APP"
if [ -n "${KLEIO_RELEASE_IDENTITY:-}" ]; then
    KLEIO_EXPECTED_SIGNING_IDENTITY="$EXPECTED_SIGNER" ./scripts/verify-app.sh --strict "$STAGED_APP"
else
    KLEIO_EXPECTED_SIGNING_IDENTITY="$EXPECTED_SIGNER" ./scripts/verify-app.sh "$STAGED_APP"
fi

if $PREWARM; then
    WARM_DIR="$(mktemp -d "$TMP_BASE/kleio-warm.XXXXXX")"
    WARM_AIFF="$WARM_DIR/warm.aiff"
    if say -o "$WARM_AIFF" "A local transcription test." && \
       "$STAGED_APP/Contents/MacOS/Kleio" --transcribe "$WARM_AIFF"; then
        echo "Model cache warmed."
    else
        echo "Model pre-warm failed; the application remains available."
    fi
    /bin/rm -rf -- "$WARM_DIR"
    WARM_DIR=""
fi

if [ -e "$APP" ]; then
    PACKAGE_BACKUP="$(mktemp -d build/app-backups/package.XXXXXX)"
    mv "$APP" "$PACKAGE_BACKUP/Kleio.app"
fi
if ! mv "$STAGED_APP" "$APP"; then
    if [ -n "$PACKAGE_BACKUP" ] && [ -e "$PACKAGE_BACKUP/Kleio.app" ] && [ ! -e "$APP" ]; then
        mv "$PACKAGE_BACKUP/Kleio.app" "$APP" || true
        rmdir "$PACKAGE_BACKUP" 2>/dev/null || true
    fi
    echo "Failed to move staged app into $APP." >&2
    exit 1
fi
PACKAGE_SWAPPED=true
rmdir "$PACKAGE_STAGE"
PACKAGE_STAGE=""
echo "Built $APP ($MARKETING_VERSION, build $BUILD_VERSION, $SOURCE_REVISION $SOURCE_TREE_STATE)"

if $INSTALL; then
    for name in Scribe Kleio; do
        if [ -e "/Applications/$name.app" ]; then
            identifier="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "/Applications/$name.app/Contents/Info.plist")"
            if [ "$identifier" != "app.talix.scribe" ]; then
                echo "Refusing to replace unrelated /Applications/$name.app." >&2
                exit 1
            fi
        fi
    done
    INSTALL_STAGE="$(mktemp -d /Applications/.kleio-install.XXXXXX)"
    ditto "$APP" "$INSTALL_STAGE/Kleio.app"
    codesign --verify --deep --strict "$INSTALL_STAGE/Kleio.app"

    # Normal termination lets the application finalize media or refuse to quit.
    swift - <<'SWIFT'
import AppKit
let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "app.talix.scribe")
for app in apps {
    guard app.terminate() else {
        fputs("Kleio could not quit. Finish the current recording before installing.\n", stderr)
        exit(1)
    }
}
let deadline = Date().addingTimeInterval(20)
while apps.contains(where: { !$0.isTerminated }) && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
}
if apps.contains(where: { !$0.isTerminated }) {
    fputs("Kleio is still saving or has refused to quit. Installation stopped.\n", stderr)
    exit(1)
}
SWIFT

    INSTALL_BACKUP="$(mktemp -d "$(pwd)/build/app-backups/install.XXXXXX")"
    for name in Scribe Kleio; do
        if [ -e "/Applications/$name.app" ]; then
            mv "/Applications/$name.app" "$INSTALL_BACKUP/$name.app"
        fi
    done
    mv "$INSTALL_STAGE/Kleio.app" /Applications/Kleio.app
    INSTALL_SWAPPED=true
    rmdir "$INSTALL_STAGE"
    INSTALL_STAGE=""
    open /Applications/Kleio.app
    echo "Installed /Applications/Kleio.app. Previous apps: $INSTALL_BACKUP"
fi

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$LSREGISTER" -u "$(pwd)/$APP" >/dev/null 2>&1 || true

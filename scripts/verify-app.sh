#!/bin/bash
# Verify a packaged Kleio app after relocating it away from the checkout.
set -euo pipefail

STRICT=false
APP_ARG=""
for arg in "$@"; do
    case "$arg" in
        --strict) STRICT=true ;;
        -*)
            echo "Usage: $0 [--strict] /path/to/Kleio.app" >&2
            exit 1
            ;;
        *)
            if [ -n "$APP_ARG" ]; then
                echo "Usage: $0 [--strict] /path/to/Kleio.app" >&2
                exit 1
            fi
            APP_ARG="$arg"
            ;;
    esac
done

if [ -z "$APP_ARG" ] || [ ! -d "$APP_ARG" ]; then
    echo "Usage: $0 [--strict] /path/to/Kleio.app" >&2
    exit 1
fi

APP="$(cd "$APP_ARG" && pwd -P)"
PLIST="$APP/Contents/Info.plist"
EXECUTABLE="$APP/Contents/MacOS/Kleio"

fail() {
    echo "Package verification failed: $*" >&2
    exit 1
}

read_plist_key() {
    local key="$1"
    /usr/libexec/PlistBuddy -c "Print :$key" "$PLIST" 2>/dev/null \
        || fail "Info.plist is missing $key"
}

[ -f "$PLIST" ] || fail "Contents/Info.plist is missing"
[ -x "$EXECUTABLE" ] || fail "Contents/MacOS/Kleio is missing or is not executable"
[ -f "$APP/Contents/Resources/AppIcon.icns" ] || fail "AppIcon.icns is missing"
plutil -lint "$PLIST" >/dev/null || fail "Info.plist is invalid"

BUNDLE_ID="$(read_plist_key CFBundleIdentifier)"
VERSION="$(read_plist_key CFBundleShortVersionString)"
BUILD_VERSION="$(read_plist_key CFBundleVersion)"
SOURCE_REVISION="$(read_plist_key KleioSourceRevision)"
SOURCE_TREE_STATE="$(read_plist_key KleioSourceTreeState)"

[ "$BUNDLE_ID" = "app.talix.scribe" ] || fail "unexpected bundle identifier $BUNDLE_ID"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail "invalid marketing version $VERSION"
[[ "$BUILD_VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || fail "invalid build version $BUILD_VERSION"
[[ "$SOURCE_REVISION" =~ ^[0-9a-f]{12}$|^unknown$ ]] || fail "invalid source revision $SOURCE_REVISION"
[[ "$SOURCE_TREE_STATE" =~ ^(clean|modified)$ ]] || fail "invalid source tree state $SOURCE_TREE_STATE"

codesign --verify --deep --strict "$APP" || fail "code signature is invalid"
SIGNATURE_DETAILS="$(codesign -dv --verbose=4 "$APP" 2>&1)" \
    || fail "failed to inspect code signature details"
IS_RELEASE_SIGNED=false
if /usr/bin/grep -Eq '^Authority=Developer ID Application: ' <<< "$SIGNATURE_DETAILS"; then
    IS_RELEASE_SIGNED=true
fi
if [ -n "${KLEIO_EXPECTED_SIGNING_IDENTITY:-}" ]; then
    /usr/bin/grep -Fxq "Authority=$KLEIO_EXPECTED_SIGNING_IDENTITY" <<< "$SIGNATURE_DETAILS" \
        || fail "expected signing identity $KLEIO_EXPECTED_SIGNING_IDENTITY was not used"
fi
if /usr/bin/grep -Eq '^Authority=' <<< "$SIGNATURE_DETAILS"; then
    /usr/bin/grep -Eq '^CodeDirectory .*flags=.*\(runtime\)' <<< "$SIGNATURE_DETAILS" \
        || fail "hardened runtime is not enabled for signed build"
    ENTITLEMENTS="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null || true)"
    /usr/bin/grep -Fq '<key>com.apple.security.device.audio-input</key>' <<< "$ENTITLEMENTS" \
        || fail "audio-input entitlement is missing from hardened-runtime signature"
    /usr/bin/grep -Fq '<key>com.apple.security.personal-information.calendars</key>' <<< "$ENTITLEMENTS" \
        || fail "calendars entitlement is missing from hardened-runtime signature"
fi

ARCHITECTURES="$(lipo -archs "$EXECUTABLE")" \
    || fail "failed to inspect executable architectures"
case " $ARCHITECTURES " in
    *" arm64 "*) ;;
    *) fail "arm64 executable slice is missing" ;;
esac

REFERENCED_BUNDLES="$(strings "$EXECUTABLE" | /usr/bin/grep -E '^[A-Za-z0-9][A-Za-z0-9._+-]*\.bundle$' | sort -u || true)"
[ -n "$REFERENCED_BUNDLES" ] || fail "the executable has no SwiftPM resource bundle references"
while IFS= read -r bundle_name; do
    [ -n "$bundle_name" ] || continue
    [ -d "$APP/Contents/Resources/$bundle_name" ] || fail "$bundle_name is missing from Contents/Resources"
done <<< "$REFERENCED_BUNDLES"

# SwiftPM writes resource bundles flat or, on newer toolchains, under Contents/Resources.
HUB_BUNDLE="$APP/Contents/Resources/swift-transformers_Hub.bundle"
if [ -d "$HUB_BUNDLE/Contents/Resources" ]; then
    HUB_BUNDLE="$HUB_BUNDLE/Contents/Resources"
fi
[ -f "$HUB_BUNDLE/gpt2_tokenizer_config.json" ] || fail "Hub fallback tokenizer configuration is missing"
[ -f "$HUB_BUNDLE/t5_tokenizer_config.json" ] || fail "Hub fallback tokenizer configuration is incomplete"

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
VERIFY_ROOT="$(mktemp -d "$TMP_BASE/kleio-package-verify.XXXXXX")"
cleanup_verify_root() {
    if [ -n "${VERIFY_ROOT:-}" ]; then
        case "$VERIFY_ROOT" in
            "$TMP_BASE"/kleio-package-verify.*) /bin/rm -rf -- "$VERIFY_ROOT" ;;
        esac
    fi
}
trap cleanup_verify_root EXIT

RELOCATED_APP="$VERIFY_ROOT/Relocated/Kleio.app"
mkdir -p "$(dirname "$RELOCATED_APP")"
ditto "$APP" "$RELOCATED_APP"
codesign --verify --deep --strict "$RELOCATED_APP" || fail "signature did not survive relocation"

# Run the real executable before any model, preferences, or library is opened.
"$RELOCATED_APP/Contents/MacOS/Kleio" --package-self-check \
    || fail "relocated executable self-check failed"

if strings "$EXECUTABLE" \
    | /usr/bin/grep -E '^/.*\.build/.*/swift-transformers_Hub\.bundle$' >/dev/null; then
    if $STRICT || $IS_RELEASE_SIGNED; then
        fail "Hub's generated GPT-2/T5 fallback still refers to its build checkout."
    fi
    echo "Warning: Hub's generated GPT-2/T5 fallback still refers to its build checkout." >&2
fi

echo "Verified relocated Kleio.app $VERSION ($BUILD_VERSION), $SOURCE_REVISION $SOURCE_TREE_STATE"

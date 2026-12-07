#!/bin/bash
# Build a Developer ID signed, notarized, and stapled Kleio.dmg for public download.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$REPO_ROOT"

PROFILE="${KLEIO_NOTARY_PROFILE:-kleio-notary}"

fail() {
    echo "Release failed: $*" >&2
    exit 1
}

DMG_ROOT=""
cleanup_release() {
    if [ -n "${DMG_ROOT:-}" ] && [ -d "$DMG_ROOT" ]; then
        case "$DMG_ROOT" in
            build/release/*/dmg-root) /bin/rm -rf -- "$DMG_ROOT" ;;
        esac
    fi
}
trap cleanup_release EXIT

[ -z "$(git status --porcelain)" ] || fail "commit or stash changes first. Releases are built from a clean checkout."
if [ -z "${KLEIO_BUILD_VERSION:-}" ]; then
    if [ "$(git rev-parse --is-shallow-repository 2>/dev/null || echo false)" = "true" ]; then
        fail "shallow git clone cannot derive build version from commit count. Run 'git fetch --unshallow' or set KLEIO_BUILD_VERSION."
    fi
fi

AVAILABLE_IDENTITIES="$(security find-identity -v -p codesigning)"
if [ -n "${KLEIO_SIGN_IDENTITY:-}" ]; then
    MATCHED_IDENTITIES="$(KLEIO_MATCH_ID="$KLEIO_SIGN_IDENTITY" awk '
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
        fail "signing identity '$KLEIO_SIGN_IDENTITY' is not available in the keychain."
    elif [ "$MATCH_COUNT" -gt 1 ]; then
        fail "signing identity '$KLEIO_SIGN_IDENTITY' matches multiple certificates. Set KLEIO_SIGN_IDENTITY to a 40-character SHA-1 hash."
    fi
    SIGN_HASH="${MATCHED_IDENTITIES%%$'\t'*}"
else
    DEV_ID_CANDIDATES="$(awk '
        /^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-Fa-f]{40}[[:space:]]+"Developer ID Application: / {
            hash = toupper($2)
            line = $0
            sub(/^[^"]*"/, "", line)
            sub(/".*$/, "", line)
            if (!seen[hash]++) {
                print hash "\t" line
            }
        }
    ' <<< "$AVAILABLE_IDENTITIES")"
    CANDIDATE_COUNT="$(printf '%s\n' "$DEV_ID_CANDIDATES" | sed '/^$/d' | wc -l | tr -d ' ')"
    if [ "$CANDIDATE_COUNT" -eq 0 ]; then
        fail "no Developer ID Application certificate with a private key is in the keychain."
    elif [ "$CANDIDATE_COUNT" -gt 1 ]; then
        {
            echo "Release failed: multiple Developer ID Application certificates found. Set KLEIO_SIGN_IDENTITY to the SHA-1 hash or exact name to use:"
            while IFS=$'\t' read -r hash name; do
                [ -n "$hash" ] || continue
                echo "  $hash  \"$name\""
            done <<< "$DEV_ID_CANDIDATES"
        } >&2
        exit 1
    fi
    SIGN_HASH="${DEV_ID_CANDIDATES%%$'\t'*}"
fi

xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 \
    || fail "notary profile $PROFILE is missing or rejected. See docs/releasing.md."

KLEIO_RELEASE_IDENTITY="$SIGN_HASH" ./scripts/make-app.sh
APP="build/Kleio.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
OUT="build/release/Kleio-$VERSION-$BUILD_VERSION"
[ ! -e "$OUT" ] || fail "$OUT already exists. Bump the version or move the old release aside."
mkdir -p "$OUT"

# Waits for Apple's verdict and keeps the logs next to the release when submission fails or is rejected.
notarize() {
    local file="$1"
    local base
    base="$(basename "$file")"
    local result="$OUT/notary-$base.json"
    local stderr_log="$OUT/notary-$base.stderr.log"
    local detail_log="$OUT/notary-$base-log.json"
    local submit_exit=0

    if ! xcrun notarytool submit "$file" --keychain-profile "$PROFILE" --wait --output-format json > "$result" 2> "$stderr_log"; then
        submit_exit=$?
    fi

    if [ ! -s "$result" ] \
        || ! awk 'NF { ok = ($0 ~ /^[[:space:]]*\{/); exit } END { exit (ok ? 0 : 1) }' "$result" \
        || ! plutil -p "$result" >/dev/null 2>&1; then
        local err_excerpt=""
        if [ -s "$stderr_log" ]; then
            err_excerpt="$(head -n 20 "$stderr_log")"
        fi
        fail "notarytool submit for $base failed (exit $submit_exit) and did not return valid JSON. Output: $result, stderr: $stderr_log${err_excerpt:+ ($err_excerpt)}"
    fi

    local status id
    status="$(plutil -extract status raw "$result" 2>/dev/null || true)"
    if [ -z "$status" ]; then
        fail "notarytool submit for $base exited with status $submit_exit and returned JSON without a status field. Output: $result, stderr: $stderr_log"
    fi

    if [ "$status" != "Accepted" ] || [ "$submit_exit" -ne 0 ]; then
        id="$(plutil -extract id raw "$result" 2>/dev/null || true)"
        if [ -n "$id" ]; then
            xcrun notarytool log "$id" --keychain-profile "$PROFILE" "$detail_log" 2>> "$stderr_log" || true
        fi
        local log_note=""
        if [ -s "$detail_log" ]; then
            log_note=", notary log: $detail_log"
        fi
        fail "notarization of $base failed (exit $submit_exit, status: $status). Details: $result, stderr: $stderr_log$log_note"
    fi

    if [ ! -s "$stderr_log" ]; then
        rm -f "$stderr_log"
    fi
}

# Staple the app first so it opens offline after it's copied out of the disk image.
ditto -c -k --keepParent "$APP" "$OUT/Kleio-app.zip"
notarize "$OUT/Kleio-app.zip"
rm -f "$OUT/Kleio-app.zip"
xcrun stapler staple "$APP"

DMG_ROOT="$OUT/dmg-root"
mkdir -p "$DMG_ROOT"
ditto "$APP" "$DMG_ROOT/Kleio.app"
ln -s /Applications "$DMG_ROOT/Applications"
hdiutil create -volname Kleio -srcfolder "$DMG_ROOT" -format UDZO -o "$OUT/Kleio.dmg" >/dev/null
/bin/rm -rf -- "$DMG_ROOT"
DMG_ROOT=""
codesign --sign "$SIGN_HASH" --timestamp --force "$OUT/Kleio.dmg"
codesign --verify --verbose=2 "$OUT/Kleio.dmg"
notarize "$OUT/Kleio.dmg"
xcrun stapler staple "$OUT/Kleio.dmg"

# Gatekeeper's own checks, as a downloaded copy would see them.
spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$OUT/Kleio.dmg"
xcrun stapler validate "$APP"
xcrun stapler validate "$OUT/Kleio.dmg"
(cd "$OUT" && shasum -a 256 Kleio.dmg > Kleio.dmg.sha256)

echo "Release ready: $OUT/Kleio.dmg ($VERSION, build $BUILD_VERSION)"
echo "Publish it with:"
echo "  gh release create v$VERSION $OUT/Kleio.dmg $OUT/Kleio.dmg.sha256 --title \"Kleio $VERSION\" --generate-notes"

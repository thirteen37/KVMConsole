#!/usr/bin/env bash
# Builds the iPad and iPhone app and uploads it to TestFlight.
#
# Signs in with the Apple account in Xcode > Settings > Apple Accounts, or with an App
# Store Connect API key if ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH are all set. Using
# Xcode's account, run it in Terminal on the Mac itself: macOS may ask to use the signing key.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

APP_NAME="${APP_NAME:-KVMConsole}"
SCHEME="${SCHEME:-KVMConsoleiPad}"
CONFIGURATION="${CONFIGURATION:-Release}"
APPLE_TEAM_ID="${APPLE_TEAM_ID:-9URLHJ84PY}"
PROJECT_FILE="${PROJECT_FILE:-KVMConsole.xcodeproj}"
EXPORT_OPTIONS="${EXPORT_OPTIONS:-ExportOptions-AppStore.plist}"
BUILD_ROOT="${BUILD_ROOT:-build/testflight}"
ARCHIVE_PATH="${ARCHIVE_PATH:-$BUILD_ROOT/$APP_NAME.xcarchive}"
EXPORT_PATH="${EXPORT_PATH:-$BUILD_ROOT/export}"

# Build number: dotted YYYYMMDD.HHMMSS (flat 14-digit form exceeds Apple's
# 2^32-1 per-component limit). CI injects this; defaults to "now" for local runs.
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d.%H%M%S)}"

# Optional App Store Connect API key (cloud signing + upload).
ASC_KEY_ID="${ASC_KEY_ID:-}"
ASC_ISSUER_ID="${ASC_ISSUER_ID:-}"
ASC_KEY_PATH="${ASC_KEY_PATH:-}"

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "error: missing required command: $1" >&2
    exit 1
  fi
}

log() {
  printf '\n==> %s\n' "$1"
}

require_command xcodegen
require_command xcodebuild

AUTH_ARGS=()
if [[ -n "$ASC_KEY_ID$ASC_ISSUER_ID$ASC_KEY_PATH" ]]; then
  if [[ -z "$ASC_KEY_ID" || -z "$ASC_ISSUER_ID" || -z "$ASC_KEY_PATH" ]]; then
    echo "error: set all of ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH, or none to use Xcode's account" >&2
    exit 1
  fi
  if [[ ! -f "$ASC_KEY_PATH" ]]; then
    echo "error: App Store Connect API key not found: $ASC_KEY_PATH" >&2
    exit 1
  fi
  AUTH_ARGS=(
    -authenticationKeyPath "$ASC_KEY_PATH"
    -authenticationKeyID "$ASC_KEY_ID"
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
  )
fi

if [[ ! -f "$EXPORT_OPTIONS" ]]; then
  echo "error: export options plist not found: $EXPORT_OPTIONS" >&2
  exit 1
fi

log "Generating Xcode project"
xcodegen generate

rm -rf "$BUILD_ROOT"
mkdir -p "$BUILD_ROOT"

EFFECTIVE_EXPORT_OPTIONS="$BUILD_ROOT/ExportOptions-AppStore.plist"
cp "$EXPORT_OPTIONS" "$EFFECTIVE_EXPORT_OPTIONS"
/usr/libexec/PlistBuddy -c "Set :teamID $APPLE_TEAM_ID" "$EFFECTIVE_EXPORT_OPTIONS"

# Archive unsigned and let the export sign with the cloud-managed distribution
# certificate. Signing the archive made Xcode mint a new Apple Development
# certificate on every fresh CI runner until the account hit Apple's limit.
log "Archiving $SCHEME (build $BUILD_NUMBER)"
xcodebuild archive \
  -project "$PROJECT_FILE" \
  -scheme "$SCHEME" \
  -configuration "$CONFIGURATION" \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE_PATH" \
  CODE_SIGNING_ALLOWED=NO \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER"

# An unsigned archive records no team, and Xcode's Organizer refuses it without one.
ARCHIVE_PLIST="$ARCHIVE_PATH/Info.plist"
/usr/libexec/PlistBuddy -c "Set :ApplicationProperties:Team $APPLE_TEAM_ID" "$ARCHIVE_PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :ApplicationProperties:Team string $APPLE_TEAM_ID" "$ARCHIVE_PLIST"

if [[ ${#AUTH_ARGS[@]} -gt 0 ]]; then
  log "Signing and uploading to TestFlight with the App Store Connect API key"
else
  log "Signing and uploading to TestFlight with Xcode's account"
  echo "If macOS asks to use your signing key, enter your Mac password and choose Always Allow."
fi
# The odd expansion: macOS's bash 3.2 calls an empty array unbound.
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$EFFECTIVE_EXPORT_OPTIONS" \
  -allowProvisioningUpdates \
  ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"}

printf '\nTestFlight upload complete:\n  build %s of %s\n' "$BUILD_NUMBER" "$SCHEME"

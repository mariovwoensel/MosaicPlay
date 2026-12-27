#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "${MOSAICPLAY_SMOKE_BUILD:-0}" == "1" ]]; then
  echo "ERROR: Refusing to package a release with MOSAICPLAY_SMOKE_BUILD=1." >&2
  exit 1
fi
APP_PATH="$ROOT_DIR/MosaicPlay.app"
VERSIONS_DIR="$ROOT_DIR/versions"
SPARKLE_BIN="$ROOT_DIR/Vendor/Sparkle/bin"
KEYCHAIN_ACCOUNT="mosaicplay"
GITHUB_REPO="mariovwoensel/MosaicPlay"

# Non-blocking check for newer official Sparkle releases before building/packaging
check_sparkle_update() {
  local pinned latest
  pinned="$(sed -n 's/^SPARKLE_VER="\([^"]*\)"/\1/p' "$ROOT_DIR/scripts/setup_sparkle.sh" | head -n 1)"
  [[ -z "$pinned" ]] && return 0
  latest="$(/usr/bin/curl -fsSL --max-time 3 -H "User-Agent: MosaicPlay-Release-Check" \
    "https://api.github.com/repos/sparkle-project/Sparkle/releases/latest" 2>/dev/null \
    | /usr/bin/python3 -c 'import json, sys
try:
    tag = json.load(sys.stdin).get("tag_name", "").lstrip("v")
    print(tag)
except Exception:
    pass' 2>/dev/null || true)"
  if [[ -n "$latest" ]]; then
    if [[ "$latest" != "$pinned" ]]; then
      echo "NOTE: Sparkle ${latest} is available (currently using ${pinned}): https://github.com/sparkle-project/Sparkle/releases/latest"
    else
      echo "Sparkle ${pinned} is up to date."
    fi
  fi
}
check_sparkle_update

BUILD_STAGE_DIR=""
if [[ "${1:-}" == "--build" ]]; then
  shift
  BUILD_STAGE_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mosaicplay-release-app.XXXXXX")"
  APP_PATH="$BUILD_STAGE_DIR/MosaicPlay.app"
  if (( $# > 0 )); then
    "$ROOT_DIR/scripts/build.sh" --out "$APP_PATH" "$1"
  else
    "$ROOT_DIR/scripts/build.sh" --out "$APP_PATH"
  fi
fi

if [[ ! -d "$APP_PATH" || ! -f "$APP_PATH/Contents/Info.plist" ]]; then
  echo "ERROR: MosaicPlay.app not found. Run ./scripts/release.sh --build <version> (or ./scripts/build.sh first)." >&2
  exit 1
fi

echo "1/4 Verifying MosaicPlay.app code signature and bundled notices..."
/usr/bin/codesign --verify --deep --strict "$APP_PATH"
if [[ ! -f "$APP_PATH/Contents/Resources/Sparkle-LICENSE.txt" ]]; then
  echo "ERROR: Missing Sparkle-LICENSE.txt inside $APP_PATH/Contents/Resources" >&2
  exit 1
fi

APP_VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP_PATH/Contents/Info.plist")"
VERSION_PATTERN='^[0-9]+([.][0-9]+)*$'
if [[ ! "$APP_VERSION" =~ $VERSION_PATTERN ]]; then
  echo "ERROR: Invalid CFBundleShortVersionString '$APP_VERSION'. Expected numeric format like 13.14." >&2
  exit 1
fi

TAG="${APP_VERSION}"
RELEASES_ROOT="$ROOT_DIR/releases"
RELEASE_DIR="$RELEASES_ROOT/${APP_VERSION}"
ZIP_NAME="MosaicPlay-${APP_VERSION}.zip"

mkdir -p "$RELEASES_ROOT"
STAGING_DIR="$(/usr/bin/mktemp -d "$RELEASES_ROOT/.staging.XXXXXX")"
BACKUP_DIR=""
RESTORE_FAILED=0
cleanup() {
  rm -rf "$STAGING_DIR"
  if [[ -n "$BUILD_STAGE_DIR" && -d "$BUILD_STAGE_DIR" ]]; then
    LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if [[ -x "$LSREG" && -d "$BUILD_STAGE_DIR/MosaicPlay.app" ]]; then
      "$LSREG" -u "$BUILD_STAGE_DIR/MosaicPlay.app" >/dev/null 2>&1 || true
    fi
    rm -rf "$BUILD_STAGE_DIR"
  fi
  if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
    if [[ -e "$BACKUP_DIR/prev" ]]; then
      if [[ ! -e "$RELEASE_DIR" ]] && (( RESTORE_FAILED == 0 )); then
        if mv "$BACKUP_DIR/prev" "$RELEASE_DIR" 2>/dev/null; then
          rm -rf "$BACKUP_DIR"
        else
          echo "ERROR: Previous release backup preserved at: $BACKUP_DIR/prev" >&2
        fi
      fi
    else
      rm -rf "$BACKUP_DIR"
    fi
  fi
}
trap cleanup EXIT
STAGED_ZIP="$STAGING_DIR/$ZIP_NAME"

echo "2/4 Archiving MosaicPlay.app v${APP_VERSION} with Apple ditto..."
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$STAGED_ZIP"

echo "3/4 Generating Ed25519-signed appcast.xml for GitHub Release ${TAG}..."
"$SPARKLE_BIN/generate_appcast" \
  --account "$KEYCHAIN_ACCOUNT" \
  --maximum-deltas 0 \
  --download-url-prefix "https://github.com/${GITHUB_REPO}/releases/download/${TAG}/" \
  --link "https://github.com/${GITHUB_REPO}" \
  "$STAGING_DIR"

echo "4/4 Cryptographically verifying Ed25519 signature against ${ZIP_NAME}..."
ED_SIG="$(/usr/bin/python3 - "$STAGING_DIR/appcast.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
tree = ET.parse(sys.argv[1])
root = tree.getroot()
ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
enc = root.find(".//item/enclosure")
sig = enc.attrib.get("{http://www.andymatuschak.org/xml-namespaces/sparkle}edSignature", "") if enc is not None else ""
print(sig)
PY
)"
if [[ -z "$ED_SIG" ]]; then
  echo "ERROR: Could not extract sparkle:edSignature from appcast.xml" >&2
  exit 1
fi

"$SPARKLE_BIN/sign_update" --account "$KEYCHAIN_ACCOUNT" --verify "$STAGED_ZIP" "$ED_SIG"

# Also archive a version-named .zip in versions/ (Launch Services ignores .zip archives)
mkdir -p "$VERSIONS_DIR"
ARCHIVE_ZIP="$VERSIONS_DIR/MosaicPlay ${APP_VERSION}.zip"
if [[ ! -f "$ARCHIVE_ZIP" ]]; then
  ARCHIVE_TMP="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mosaicplay-archive.XXXXXX")"
  cp -R "$APP_PATH" "$ARCHIVE_TMP/MosaicPlay ${APP_VERSION}.app"
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$ARCHIVE_TMP/MosaicPlay ${APP_VERSION}.app" "$ARCHIVE_ZIP"
  rm -rf "$ARCHIVE_TMP"
fi

# Publish staged release only after all signature and integrity checks succeed (with recoverable backup on double failure)
if [[ -e "$RELEASE_DIR" ]]; then
  BACKUP_DIR="$(/usr/bin/mktemp -d "$RELEASES_ROOT/.backup.XXXXXX")"
  mv "$RELEASE_DIR" "$BACKUP_DIR/prev"
fi
if mv "$STAGING_DIR" "$RELEASE_DIR"; then
  if [[ -f "$RELEASE_DIR/$ZIP_NAME" && -f "$RELEASE_DIR/appcast.xml" ]]; then
    if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
      rm -rf "$BACKUP_DIR"
      BACKUP_DIR=""
    fi
  else
    echo "ERROR: Published release files missing after move." >&2
    if [[ -n "$BACKUP_DIR" && -e "$BACKUP_DIR/prev" ]]; then
      echo "Previous release backup is preserved at: $BACKUP_DIR/prev" >&2
    fi
    RESTORE_FAILED=1
    exit 1
  fi
else
  echo "ERROR: Failed to publish staged release into $RELEASE_DIR" >&2
  if [[ -n "$BACKUP_DIR" && -e "$BACKUP_DIR/prev" ]]; then
    if mv "$BACKUP_DIR/prev" "$RELEASE_DIR"; then
      rm -rf "$BACKUP_DIR"
      BACKUP_DIR=""
      echo "Restored previous release at $RELEASE_DIR." >&2
    else
      RESTORE_FAILED=1
      echo "ERROR: Could not restore previous release automatically." >&2
      echo "Previous release backup is preserved at: $BACKUP_DIR/prev" >&2
    fi
  fi
  exit 1
fi
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"

echo ""
echo "Release ${TAG} is ready and Ed25519-verified!"
echo "Folder: $RELEASE_DIR"
echo "Upload these 2 files to GitHub Release tag '${TAG}' at:"
echo "  https://github.com/${GITHUB_REPO}/releases/new?tag=${TAG}&title=MosaicPlay%20${APP_VERSION}"
echo "  1) $ZIP_PATH"
echo "  2) $RELEASE_DIR/appcast.xml"

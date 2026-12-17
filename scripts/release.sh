#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="$ROOT_DIR/MosaicPlay.app"
SPARKLE_BIN="$ROOT_DIR/Vendor/Sparkle/bin"
KEYCHAIN_ACCOUNT="mosaicplay"
GITHUB_REPO="mariovwoensel/MosaicPlay"

if [[ "${1:-}" == "--build" ]]; then
  shift
  if (( $# > 0 )); then
    "$ROOT_DIR/scripts/build.sh" "$1"
  else
    "$ROOT_DIR/scripts/build.sh"
  fi
fi

if [[ ! -d "$APP_PATH" || ! -f "$APP_PATH/Contents/Info.plist" ]]; then
  echo "ERROR: MosaicPlay.app not found. Build it first with ./scripts/build.sh" >&2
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
  echo "ERROR: Invalid CFBundleShortVersionString '$APP_VERSION'. Expected numeric format like 13.4." >&2
  exit 1
fi

TAG="${APP_VERSION}"
RELEASES_ROOT="$ROOT_DIR/releases"
RELEASE_DIR="$RELEASES_ROOT/${APP_VERSION}"
ZIP_NAME="MosaicPlay-${APP_VERSION}.zip"

mkdir -p "$RELEASES_ROOT"
STAGING_DIR="$(/usr/bin/mktemp -d "$RELEASES_ROOT/.staging.XXXXXX")"
BACKUP_DIR=""
cleanup() {
  rm -rf "$STAGING_DIR"
  if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
    if [[ -e "$BACKUP_DIR/prev" && ! -e "$RELEASE_DIR" ]]; then
      mv "$BACKUP_DIR/prev" "$RELEASE_DIR" || true
    fi
    rm -rf "$BACKUP_DIR"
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
  --full-release-notes-url "https://github.com/${GITHUB_REPO}/releases/tag/${TAG}" \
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

# Publish staged release only after all signature and integrity checks succeed (with rollback on swap failure)
if [[ -e "$RELEASE_DIR" ]]; then
  BACKUP_DIR="$(/usr/bin/mktemp -d "$RELEASES_ROOT/.backup.XXXXXX")"
  mv "$RELEASE_DIR" "$BACKUP_DIR/prev"
fi
if ! mv "$STAGING_DIR" "$RELEASE_DIR"; then
  if [[ -n "$BACKUP_DIR" && -e "$BACKUP_DIR/prev" ]]; then
    mv "$BACKUP_DIR/prev" "$RELEASE_DIR" || true
  fi
  echo "ERROR: Failed to publish staged release into $RELEASE_DIR" >&2
  exit 1
fi
if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
  rm -rf "$BACKUP_DIR"
  BACKUP_DIR=""
fi
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"

echo ""
echo "Release ${TAG} is ready and Ed25519-verified!"
echo "Folder: $RELEASE_DIR"
echo "Upload these 2 files to GitHub Release tag '${TAG}' at:"
echo "  https://github.com/${GITHUB_REPO}/releases/new?tag=${TAG}&title=MosaicPlay%20${APP_VERSION}"
echo "  1) $ZIP_PATH"
echo "  2) $RELEASE_DIR/appcast.xml"

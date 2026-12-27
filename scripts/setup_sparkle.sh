#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SPARKLE_VER="2.11.1"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VER}/Sparkle-${SPARKLE_VER}.tar.xz"
SPARKLE_SHA256="d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98"
DEST_DIR="$ROOT_DIR/Vendor/Sparkle"
INSTALLED_PLIST="$DEST_DIR/Sparkle.framework/Versions/B/Resources/Info.plist"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

if [[ -f "$INSTALLED_PLIST" ]]; then
  INSTALLED_VER="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$INSTALLED_PLIST" 2>/dev/null || echo "")"
  if [[ "$INSTALLED_VER" == "$SPARKLE_VER" ]]; then
    if [[ -d "$DEST_DIR/Sparkle Test App.app" ]]; then
      [[ -x "$LSREG" ]] && "$LSREG" -u "$DEST_DIR/Sparkle Test App.app" >/dev/null 2>&1 || true
      rm -rf "$DEST_DIR/Sparkle Test App.app"
    fi
    echo "Sparkle.framework ${SPARKLE_VER} is already installed at $DEST_DIR"
    exit 0
  fi
  echo "Upgrading Sparkle ${INSTALLED_VER:-unknown} -> ${SPARKLE_VER}..."
fi

TMP_DIR="$(mktemp -d -t sparkle.XXXXXX)"
TMP_ARCHIVE="$TMP_DIR/Sparkle-${SPARKLE_VER}.tar.xz"
STAGE_DIR="$TMP_DIR/stage"
BACKUP_DIR=""
cleanup() {
  rm -rf "$TMP_DIR"
  if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
    if [[ ! -d "$DEST_DIR" && -d "$BACKUP_DIR/Sparkle" ]]; then
      mv "$BACKUP_DIR/Sparkle" "$DEST_DIR" 2>/dev/null || true
    fi
    rm -rf "$BACKUP_DIR"
  fi
}
trap cleanup EXIT

echo "1/3 Downloading Sparkle ${SPARKLE_VER}..."
/usr/bin/curl -fL --retry 2 -o "$TMP_ARCHIVE" "$SPARKLE_URL"

echo "2/3 Verifying SHA-256 checksum..."
echo "${SPARKLE_SHA256}  ${TMP_ARCHIVE}" | /usr/bin/shasum -a 256 -c -

echo "3/3 Extracting to Vendor/Sparkle..."
mkdir -p "$STAGE_DIR" "$(dirname "$DEST_DIR")"
/usr/bin/tar -xJf "$TMP_ARCHIVE" -C "$STAGE_DIR"

# Remove unused Sparkle demo app so macOS Spotlight / Launch Services never indexes it
rm -rf "$STAGE_DIR/Sparkle Test App.app"

if [[ -d "$DEST_DIR" ]]; then
  if [[ -d "$DEST_DIR/Sparkle Test App.app" && -x "$LSREG" ]]; then
    "$LSREG" -u "$DEST_DIR/Sparkle Test App.app" >/dev/null 2>&1 || true
  fi
  BACKUP_DIR="$(mktemp -d "$(dirname "$DEST_DIR")/.Sparkle.backup.XXXXXX")"
  mv "$DEST_DIR" "$BACKUP_DIR/Sparkle"
fi

mv "$STAGE_DIR" "$DEST_DIR"
if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
  rm -rf "$BACKUP_DIR"
  BACKUP_DIR=""
fi

echo "Done! Sparkle ${SPARKLE_VER} is ready. You can now run ./scripts/build.sh"

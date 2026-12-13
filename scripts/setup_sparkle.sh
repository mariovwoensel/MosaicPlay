#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SPARKLE_VER="2.10.1"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VER}/Sparkle-${SPARKLE_VER}.tar.xz"
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
DEST_DIR="$ROOT_DIR/Vendor/Sparkle"

if [[ -d "$DEST_DIR/Sparkle.framework" ]]; then
  echo "Sparkle.framework is already installed at $DEST_DIR"
  exit 0
fi

TMP_DIR="$(mktemp -d -t sparkle.XXXXXX)"
TMP_ARCHIVE="$TMP_DIR/Sparkle-${SPARKLE_VER}.tar.xz"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "1/3 Downloading Sparkle ${SPARKLE_VER}..."
/usr/bin/curl -fL --retry 2 -o "$TMP_ARCHIVE" "$SPARKLE_URL"

echo "2/3 Verifying SHA-256 checksum..."
echo "${SPARKLE_SHA256}  ${TMP_ARCHIVE}" | /usr/bin/shasum -a 256 -c -

echo "3/3 Extracting to Vendor/Sparkle..."
mkdir -p "$DEST_DIR"
/usr/bin/tar -xJf "$TMP_ARCHIVE" -C "$DEST_DIR"

echo "Done! Sparkle ${SPARKLE_VER} is ready. You can now run ./scripts/build.sh"

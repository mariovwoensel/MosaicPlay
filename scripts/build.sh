#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="$ROOT_DIR/MosaicPlay.app"
SKIP_ARCHIVE=0
APP_VERSION=""
while (( $# > 0 )); do
  case "$1" in
    --out)
      shift
      if (( $# == 0 )); then
        echo "ERROR: --out requires a destination .app path." >&2
        exit 1
      fi
      APP_PATH="$1"
      SKIP_ARCHIVE=1
      shift
      ;;
    *)
      if [[ -z "$APP_VERSION" ]]; then
        APP_VERSION="$1"
      else
        echo "ERROR: Unexpected argument '$1'." >&2
        exit 1
      fi
      shift
      ;;
  esac
done
APP_VERSION="${APP_VERSION:-13.13}"
VERSION_PATTERN='^[0-9]+([.][0-9]+)*$'
if [[ ! "$APP_VERSION" =~ $VERSION_PATTERN ]]; then
  echo "ERROR: Invalid APP_VERSION '$APP_VERSION'. Expected numeric format like 13.13." >&2
  exit 1
fi
VERSIONS_DIR="$ROOT_DIR/versions"
BUILD_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mosaicplay-build.XXXXXX")"
STAGE_APP="$BUILD_DIR/MosaicPlay.app"
SOURCES_DIR="$ROOT_DIR/Sources"
SPARKLE_DIR="$ROOT_DIR/Vendor/Sparkle"
SPARKLE_FW="$SPARKLE_DIR/Sparkle.framework"
ICON_GEN="$ROOT_DIR/scripts/generate_icon.js"
ICON_SRC="$ROOT_DIR/icons/MosaicPlay 4.png"
MODCACHE="${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/mosaicplay-swift-modcache-$(/usr/bin/id -u)}"

SPARKLE_FEED_URL="https://github.com/mariovwoensel/MosaicPlay/releases/latest/download/appcast.xml"
SPARKLE_PUBLIC_ED_KEY="z3c1hPeez91O2kLMY7I8emkZns43MwW4VI/AnnO05yg="

if [[ ! -d "$SPARKLE_FW" ]]; then
  echo "ERROR: Sparkle.framework not found at $SPARKLE_FW" >&2
  echo "Run ./scripts/setup_sparkle.sh first to download and verify Sparkle." >&2
  exit 1
fi

BACKUP_DIR=""
RESTORE_FAILED=0
cleanup() {
  rm -rf "$BUILD_DIR"
  if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
    if [[ -e "$BACKUP_DIR/MosaicPlay.app" ]]; then
      if [[ ! -e "$APP_PATH" ]] && (( RESTORE_FAILED == 0 )); then
        if mv "$BACKUP_DIR/MosaicPlay.app" "$APP_PATH" 2>/dev/null; then
          rm -rf "$BACKUP_DIR"
        else
          echo "ERROR: Previous MosaicPlay.app backup preserved at: $BACKUP_DIR/MosaicPlay.app" >&2
        fi
      fi
    else
      rm -rf "$BACKUP_DIR"
    fi
  fi
}
trap cleanup EXIT
mkdir -p "$BUILD_DIR" "$MODCACHE"

echo "1/5 Generating Retina AppIcon.icns from $(basename "$ICON_SRC")..."
/usr/bin/osascript -l JavaScript "$ICON_GEN" "$BUILD_DIR/AppIcon.icns" "$ICON_SRC" >/dev/null

echo "2/5 Compiling native Apple Silicon Swift + SwiftUI binary (arm64, v${APP_VERSION})..."
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources" "$STAGE_APP/Contents/Frameworks"

SWIFT_SOURCES=(
  "$SOURCES_DIR/Models.swift"
  "$SOURCES_DIR/SwiftUIComponents.swift"
  "$SOURCES_DIR/MoveToApplications.swift"
  "$SOURCES_DIR/FFmpegSupport.swift"
  "$SOURCES_DIR/DividerView.swift"
  "$SOURCES_DIR/VideoTileView.swift"
  "$SOURCES_DIR/MosaicWorkspaceController.swift"
  "$SOURCES_DIR/MosaicAppDelegate.swift"
  "$SOURCES_DIR/main.swift"
)
EXTRA_SWIFT_FLAGS=()
if [[ "${MOSAICPLAY_SMOKE_BUILD:-0}" == "1" ]]; then
  EXTRA_SWIFT_FLAGS+=("-DSMOKE_TEST")
  SWIFT_SOURCES+=("$SOURCES_DIR/SmokeTests.swift")
fi

TMPDIR="${TMPDIR:-/tmp}" CLANG_MODULE_CACHE_PATH="$MODCACHE" /usr/bin/swiftc \
  -O \
  -whole-module-optimization \
  -target arm64-apple-macosx14.0 \
  -module-cache-path "$MODCACHE" \
  "${EXTRA_SWIFT_FLAGS[@]}" \
  -F "$SPARKLE_DIR" \
  -framework AppKit \
  -framework SwiftUI \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework ImageIO \
  -framework IOKit \
  -framework QuartzCore \
  -framework UniformTypeIdentifiers \
  -framework Sparkle \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -o "$STAGE_APP/Contents/MacOS/MosaicPlay" \
  "${SWIFT_SOURCES[@]}"

chmod 755 "$STAGE_APP/Contents/MacOS/MosaicPlay"

echo "3/5 Embedding Sparkle.framework (thinned to Apple Silicon arm64-only)..."
EMBED_FW="$STAGE_APP/Contents/Frameworks/Sparkle.framework"
/usr/bin/ditto "$SPARKLE_FW" "$EMBED_FW"

# Strip build-only headers/modules from embedded copy to keep bundle compact
rm -rf "$EMBED_FW/Headers" "$EMBED_FW/PrivateHeaders" "$EMBED_FW/Modules" \
       "$EMBED_FW/Versions/B/Headers" "$EMBED_FW/Versions/B/PrivateHeaders" "$EMBED_FW/Versions/B/Modules"

# Patch embedded Sparkle English prompt phrasing: "available—you have" -> "available, you have"
SPARKLE_STRINGS="$EMBED_FW/Versions/B/Resources/Base.lproj/Sparkle.strings"
if [[ -f "$SPARKLE_STRINGS" ]]; then
  /usr/bin/python3 - "$SPARKLE_STRINGS" <<'PY'
import plistlib, sys
path = sys.argv[1]
with open(path, "rb") as f:
    data = plistlib.load(f)
patched = 0
for k, v in list(data.items()):
    if isinstance(v, str) and "available\u2014you have" in v:
        data[k] = v.replace("available\u2014you have", "available, you have")
        patched += 1
if patched == 0:
    raise SystemExit("ERROR: Expected Sparkle prompt string not found in Base.lproj/Sparkle.strings")
with open(path, "wb") as f:
    plistlib.dump(data, f, fmt=plistlib.FMT_BINARY)
PY
fi

# Thin every universal binary inside Sparkle.framework to arm64-only
for bin in \
  "$EMBED_FW/Versions/B/Sparkle" \
  "$EMBED_FW/Versions/B/Autoupdate" \
  "$EMBED_FW/Versions/B/Updater.app/Contents/MacOS/Updater" \
  "$EMBED_FW/Versions/B/XPCServices/Downloader.xpc/Contents/MacOS/Downloader" \
  "$EMBED_FW/Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer"; do
  if /usr/bin/lipo -info "$bin" 2>/dev/null | grep -q "Non-fat"; then
    continue
  fi
  /usr/bin/lipo -thin arm64 "$bin" -output "${bin}.arm64"
  mv "${bin}.arm64" "$bin"
  chmod 755 "$bin"
done

echo "4/5 Installing AppIcon.icns, alternate AppIcon PNGs, Sparkle LICENSE, and Info.plist (Version ${APP_VERSION})..."
cp "$BUILD_DIR/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
/usr/bin/sips -s dpiWidth 72 -s dpiHeight 72 -z 1024 1024 "$ROOT_DIR/icons/MosaicPlay 4.png" --out "$STAGE_APP/Contents/Resources/AppIcon-graphite-blue.png" >/dev/null
/usr/bin/sips -s dpiWidth 72 -s dpiHeight 72 -z 1024 1024 "$ROOT_DIR/icons/MosaicPlay 5.png" --out "$STAGE_APP/Contents/Resources/AppIcon-blue-indigo-coral.png" >/dev/null
/usr/bin/sips -s dpiWidth 72 -s dpiHeight 72 -z 1024 1024 "$ROOT_DIR/icons/MosaicPlay 6.png" --out "$STAGE_APP/Contents/Resources/AppIcon-ocean-sky.png" >/dev/null
/usr/bin/sips -s dpiWidth 72 -s dpiHeight 72 -z 1024 1024 "$ROOT_DIR/icons/MosaicPlay 7.png" --out "$STAGE_APP/Contents/Resources/AppIcon-sunset-cinema.png" >/dev/null
/usr/bin/sips -s dpiWidth 72 -s dpiHeight 72 -z 1024 1024 "$ROOT_DIR/icons/MosaicPlay 8.png" --out "$STAGE_APP/Contents/Resources/AppIcon-nordic-aurora.png" >/dev/null
if [[ ! -f "$SPARKLE_DIR/LICENSE" ]]; then
  echo "ERROR: Sparkle LICENSE not found at $SPARKLE_DIR/LICENSE" >&2
  exit 1
fi
cp "$SPARKLE_DIR/LICENSE" "$STAGE_APP/Contents/Resources/Sparkle-LICENSE.txt"

cat << PLIST > "$STAGE_APP/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>MosaicPlay</string>
	<key>CFBundleDocumentTypes</key>
	<array>
		<dict>
			<key>CFBundleTypeName</key>
			<string>Video Files</string>
			<key>CFBundleTypeRole</key>
			<string>Viewer</string>
			<key>LSHandlerRank</key>
			<string>Alternate</string>
			<key>LSItemContentTypes</key>
			<array>
				<string>public.mpeg-4</string>
				<string>com.apple.quicktime-movie</string>
				<string>public.movie</string>
				<string>public.avi</string>
				<string>public.mpeg</string>
				<string>public.mpeg-2-transport-stream</string>
				<string>org.matroska.mkv</string>
				<string>org.webmproject.webm</string>
				<string>com.microsoft.windows-media-wmv</string>
				<string>com.microsoft.advanced-systems-format</string>
				<string>com.adobe.flash.video</string>
				<string>com.mosaicplay.vob</string>
				<string>com.mosaicplay.divx</string>
				<string>public.folder</string>
			</array>
		</dict>
		<dict>
			<key>CFBundleTypeName</key>
			<string>Photo Files</string>
			<key>CFBundleTypeRole</key>
			<string>Viewer</string>
			<key>LSHandlerRank</key>
			<string>Alternate</string>
			<key>LSItemContentTypes</key>
			<array>
				<string>public.jpeg</string>
				<string>public.png</string>
				<string>public.heic</string>
				<string>public.heif</string>
				<string>org.webmproject.webp</string>
				<string>public.tiff</string>
				<string>com.microsoft.bmp</string>
			</array>
		</dict>
	</array>
	<key>CFBundleExecutable</key>
	<string>MosaicPlay</string>
	<key>UTImportedTypeDeclarations</key>
	<array>
		<dict>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.movie</string>
			</array>
			<key>UTTypeDescription</key>
			<string>Matroska Video</string>
			<key>UTTypeIdentifier</key>
			<string>org.matroska.mkv</string>
			<key>UTTypeTagSpecification</key>
			<dict>
				<key>public.filename-extension</key>
				<array>
					<string>mkv</string>
				</array>
				<key>public.mime-type</key>
				<array>
					<string>video/x-matroska</string>
				</array>
			</dict>
		</dict>
		<dict>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.movie</string>
			</array>
			<key>UTTypeDescription</key>
			<string>DVD Video Object</string>
			<key>UTTypeIdentifier</key>
			<string>com.mosaicplay.vob</string>
			<key>UTTypeTagSpecification</key>
			<dict>
				<key>public.filename-extension</key>
				<array>
					<string>vob</string>
				</array>
			</dict>
		</dict>
		<dict>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.movie</string>
			</array>
			<key>UTTypeDescription</key>
			<string>DivX Video</string>
			<key>UTTypeIdentifier</key>
			<string>com.mosaicplay.divx</string>
			<key>UTTypeTagSpecification</key>
			<dict>
				<key>public.filename-extension</key>
				<array>
					<string>divx</string>
				</array>
			</dict>
		</dict>
		<dict>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.movie</string>
			</array>
			<key>UTTypeDescription</key>
			<string>Advanced Systems Format Video</string>
			<key>UTTypeIdentifier</key>
			<string>com.microsoft.advanced-systems-format</string>
			<key>UTTypeTagSpecification</key>
			<dict>
				<key>public.filename-extension</key>
				<array>
					<string>asf</string>
				</array>
			</dict>
		</dict>
	</array>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>com.mosaicplay.app</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>MosaicPlay</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${APP_VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${APP_VERSION}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.video</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
	<key>SUAllowsAutomaticUpdates</key>
	<false/>
	<key>SUAutomaticallyUpdate</key>
	<false/>
	<key>SUEnableAutomaticChecks</key>
	<false/>
	<key>SUEnableSystemProfiling</key>
	<false/>
	<key>SUFeedURL</key>
	<string>${SPARKLE_FEED_URL}</string>
	<key>SUPublicEDKey</key>
	<string>${SPARKLE_PUBLIC_ED_KEY}</string>
	<key>SUVerifyUpdateBeforeExtraction</key>
	<true/>
</dict>
</plist>
PLIST

/usr/bin/plutil -lint "$STAGE_APP/Contents/Info.plist"

echo "5/5 Signing Sparkle.framework and MosaicPlay.app inside-out (ad-hoc, arm64)..."
/usr/bin/codesign --force --sign - "$EMBED_FW/Versions/B/XPCServices/Downloader.xpc"
/usr/bin/codesign --force --sign - "$EMBED_FW/Versions/B/XPCServices/Installer.xpc"
/usr/bin/codesign --force --sign - "$EMBED_FW/Versions/B/Autoupdate"
/usr/bin/codesign --force --sign - "$EMBED_FW/Versions/B/Updater.app"
/usr/bin/codesign --force --sign - "$EMBED_FW"
/usr/bin/codesign --force --sign - "$STAGE_APP"
/usr/bin/codesign --verify --deep --strict "$STAGE_APP"

# Only archive previous unedited MosaicPlay.app (as .zip so macOS Launch Services ignores it) when building into default root path
if (( SKIP_ARCHIVE == 0 )) && [[ -d "$APP_PATH" && -f "$APP_PATH/Contents/Info.plist" ]]; then
  CURRENT_VER="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP_PATH/Contents/Info.plist" 2>/dev/null || echo "")"
  if [[ "$CURRENT_VER" =~ $VERSION_PATTERN && "$CURRENT_VER" != "$APP_VERSION" ]]; then
    ARCHIVE_ZIP="$VERSIONS_DIR/MosaicPlay ${CURRENT_VER}.zip"
    mkdir -p "$VERSIONS_DIR"
    if [[ ! -f "$ARCHIVE_ZIP" && ! -d "$VERSIONS_DIR/MosaicPlay ${CURRENT_VER}.app" ]]; then
      echo "Archiving current v${CURRENT_VER} -> $ARCHIVE_ZIP"
      ARCHIVE_TMP="$BUILD_DIR/MosaicPlay ${CURRENT_VER}.app"
      cp -R "$APP_PATH" "$ARCHIVE_TMP"
      /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$ARCHIVE_TMP" "$ARCHIVE_ZIP"
      rm -rf "$ARCHIVE_TMP"
    fi
  fi
fi

if [[ -e "$APP_PATH" ]]; then
  BACKUP_DIR="$(/usr/bin/mktemp -d "$ROOT_DIR/.MosaicPlay.backup.XXXXXX")"
  mv "$APP_PATH" "$BACKUP_DIR/MosaicPlay.app"
fi
if mv "$STAGE_APP" "$APP_PATH"; then
  if [[ -d "$APP_PATH" && -x "$APP_PATH/Contents/MacOS/MosaicPlay" ]]; then
    if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
      rm -rf "$BACKUP_DIR"
      BACKUP_DIR=""
    fi
    LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if [[ -x "$LSREG" ]]; then
      "$LSREG" -u "$APP_PATH" >/dev/null 2>&1 || true
    fi
  else
    echo "ERROR: Built MosaicPlay.app missing after move." >&2
    if [[ -n "$BACKUP_DIR" && -e "$BACKUP_DIR/MosaicPlay.app" ]]; then
      echo "Previous app backup is preserved at: $BACKUP_DIR/MosaicPlay.app" >&2
    fi
    RESTORE_FAILED=1
    exit 1
  fi
else
  echo "ERROR: Failed to move built app into $APP_PATH" >&2
  if [[ -n "$BACKUP_DIR" && -e "$BACKUP_DIR/MosaicPlay.app" ]]; then
    if mv "$BACKUP_DIR/MosaicPlay.app" "$APP_PATH"; then
      rm -rf "$BACKUP_DIR"
      BACKUP_DIR=""
      echo "Restored previous MosaicPlay.app successfully." >&2
    else
      RESTORE_FAILED=1
      echo "ERROR: Could not restore previous MosaicPlay.app automatically." >&2
      echo "Previous app backup is preserved at: $BACKUP_DIR/MosaicPlay.app" >&2
    fi
  fi
  exit 1
fi
echo "Done! Built: $APP_PATH (Version ${APP_VERSION}, Native Swift + SwiftUI + Sparkle 2, Apple Silicon arm64-only)"

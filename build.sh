#!/bin/bash
# Builds Shrink.app and installs it.
#
#   ./build.sh            into ~/Applications, for you
#   ./build.sh --system   into /Applications, for every user of this Mac
#   ./build.sh <folder>   into <folder>
#
# ~/Applications needs no admin rights, and an app compiled locally never gets
# the com.apple.quarantine flag that makes Gatekeeper block downloaded apps —
# which is why this runs on a machine where HandBrake.app cannot be installed.
set -euo pipefail

cd "$(dirname "$0")"

# shellcheck source=release.conf
source ./release.conf

APP_NAME="Shrink"
case "${1:-}" in
  --system) DEST=/Applications ;;
  -*) echo "Unknown option $1. Use --system, or name a folder to install into." >&2; exit 2 ;;
  *) DEST="${1:-$HOME/Applications}" ;;
esac
DEST="${DEST%/}"
APP="$DEST/$APP_NAME.app"

# Checked before compiling rather than failing at the end. No sudo: an app
# installed as root could never replace itself with an update.
if [ -d "$DEST" ] && [ ! -w "$DEST" ]; then
  if [ "$DEST" = /Applications ]; then
    echo "Installing into /Applications needs an administrator account, and this one isn't." >&2
    echo "Run ./build.sh without --system to install into ~/Applications, which needs none." >&2
  else
    echo "Can't install into $DEST: this account can't write to it." >&2
  fi
  exit 1
fi

# Releases are git tags (v1.2.0). CI passes the tag in; a local build reports
# the latest tag it contains, so it is only offered releases made after it.
# `|| true` matters: with no tag yet, git describe fails, and under pipefail
# that failure would end the script silently.
VERSION="${SHRINK_VERSION:-$({ git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true; } | sed 's/^v//')}"
VERSION="${VERSION:-0.0.0}"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

# "-" is an ad-hoc signature, fine for running on this Mac. The release
# workflow passes a Developer ID identity so the build can be notarised.
SIGN_IDENTITY="${SHRINK_SIGN_IDENTITY:--}"

# A copy updates the way it was made: a signed release downloads the next
# signed release, and a copy built here builds the next release here too.
if [ "$SIGN_IDENTITY" = "-" ]; then UPDATE_METHOD=source; else UPDATE_METHOD=release; fi

echo "==> Building release binary"
swift build -c release

# A running instance keeps its old executable mapped in memory, so replacing
# the bundle on disk changes nothing until the app is restarted. Quitting here
# stops a stale window from quietly serving up the previous build.
RUNNING_PID="$(pgrep -x "$APP_NAME" || true)"
if [ -n "$RUNNING_PID" ] && ps -o comm= -p "$RUNNING_PID" | grep -q "^$APP/"; then
  echo "==> Quitting running $APP_NAME"
  osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do
    pgrep -x "$APP_NAME" >/dev/null || break
    sleep 0.25
  done
  pgrep -x "$APP_NAME" >/dev/null && echo "    (still running — close it by hand)" || true
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/release/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"

if [ -f "Resources/AppIcon.icns" ]; then
  cp "Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  ICON_ENTRY="<key>CFBundleIconFile</key><string>AppIcon</string>"
else
  ICON_ENTRY=""
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>ShrinkUpdateRepository</key><string>$REPOSITORY</string>
  <key>ShrinkUpdateTeamID</key><string>$TEAM_ID</string>
  <key>ShrinkUpdateMethod</key><string>$UPDATE_METHOD</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <!-- Alternate rank: offered in Open With and accepted on the Dock icon,
         but never taken over as the default app for these files. -->
    <dict>
      <key>CFBundleTypeName</key><string>Video</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.movie</string>
        <string>org.matroska.mkv</string>
        <string>org.webmproject.webm</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>PDF Document</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>com.adobe.pdf</string></array>
    </dict>
  </array>
  $ICON_ENTRY
</dict>
</plist>
PLIST

# arm64 refuses to run unsigned code, and signing the assembled bundle keeps
# the signature covering the final Info.plist.
if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "==> Signing (ad-hoc)"
  codesign --force --sign - "$APP" >/dev/null 2>&1
else
  # Notarisation requires the hardened runtime and a secure timestamp.
  echo "==> Signing as $SIGN_IDENTITY"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
fi

# With several copies around, Finder, Launchpad and `open -a` pick one, and it
# can be an old one: an early build dragged to /Applications, say. So when
# installing for use, list the others. A dist or update scratch folder holds a
# copy nobody opens, so it skips this.
case "$DEST" in
  */Applications)
    INSTALLED="$(cd "$DEST" && pwd -P)/$APP_NAME.app"
    OTHERS="$(mdfind "kMDItemFSName == '$APP_NAME.app' || kMDItemCFBundleIdentifier == '$BUNDLE_ID'" 2>/dev/null \
      | grep -vxF "$INSTALLED" || true)"
    if [ -n "$OTHERS" ]; then
      echo "==> Other copies of $APP_NAME are on this Mac, and Finder or Launchpad may open one of them instead:"
      while IFS= read -r copy; do
        version="$(plutil -extract CFBundleShortVersionString raw -o - "$copy/Contents/Info.plist" 2>/dev/null || echo "unknown version")"
        echo "    $copy ($version)"
      done <<< "$OTHERS"
      echo "    Move the ones you don't need to the Trash."
    fi
    ;;
esac

echo "==> Done: $APP ($VERSION, build $BUILD_NUMBER)"
echo "    Launch it with: open \"$APP\""

#!/bin/zsh

set -euo pipefail

script_directory="${0:A:h}"
volume_name="PABar Test"

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: create-test-dmg.sh <source.zip> [output.dmg]" >&2
  exit 2
fi

source_zip="$1"
output_dmg="${2:-${source_zip:r}.dmg}"

if [[ ! -f "$source_zip" ]]; then
  echo "Missing source ZIP: $source_zip" >&2
  exit 1
fi

if [[ -e "$output_dmg" ]]; then
  echo "Refusing to overwrite existing output: $output_dmg" >&2
  exit 1
fi

work_directory="$(mktemp -d -t pabar-dmg)"
staging_directory="$work_directory/staging"
read_write_dmg="$work_directory/PABar-read-write.dmg"
mounted_device=""

cleanup() {
  if [[ -n "$mounted_device" ]]; then
    hdiutil detach "$mounted_device" -quiet 2>/dev/null || true
  fi

  case "$work_directory" in
    /var/folders/*/T/pabar-dmg.*|/tmp/pabar-dmg.*)
      rm -rf -- "$work_directory"
      ;;
  esac
}
trap cleanup EXIT

mkdir -p "$staging_directory/.background"
ditto -x -k "$source_zip" "$staging_directory"

if [[ ! -d "$staging_directory/PABar.app" ]]; then
  echo "The source ZIP does not contain PABar.app" >&2
  exit 1
fi

ln -s /Applications "$staging_directory/Applications"
xcrun swift \
  "$script_directory/render-dmg-background.swift" \
  "$staging_directory/.background/background.png" \
  1
xcrun swift \
  "$script_directory/render-dmg-background.swift" \
  "$staging_directory/.background/background@2x.png" \
  2
tiffutil -cathidpicheck \
  "$staging_directory/.background/background.png" \
  "$staging_directory/.background/background@2x.png" \
  -out "$staging_directory/.background/background.tiff" \
  >/dev/null
rm -- \
  "$staging_directory/.background/background.png" \
  "$staging_directory/.background/background@2x.png"

hdiutil create \
  -srcfolder "$staging_directory" \
  -volname "$volume_name" \
  -fs HFS+ \
  -format UDRW \
  -ov \
  "$read_write_dmg" \
  -quiet

attach_output="$(hdiutil attach "$read_write_dmg" -readwrite -noverify -noautoopen)"
mounted_device="$(print -r -- "$attach_output" | awk '/Apple_HFS/ { print $1; exit }')"
mount_path="$(print -r -- "$attach_output" | awk -F '\t' '/\/Volumes\// { print $NF; exit }')"

if [[ -z "$mounted_device" || -z "$mount_path" ]]; then
  echo "Unable to identify the mounted disk" >&2
  exit 1
fi

mounted_volume_name="${mount_path:t}"
osascript - "$mounted_volume_name" <<'APPLESCRIPT'
on run arguments
  set mountedVolumeName to item 1 of arguments
  tell application "Finder"
    tell disk mountedVolumeName
      open
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set pathbar visible of container window to false
      set bounds of container window to {200, 120, 860, 540}

      set viewOptions to icon view options of container window
      set arrangement of viewOptions to not arranged
      set icon size of viewOptions to 104
      set text size of viewOptions to 13
      set label position of viewOptions to bottom
      set background picture of viewOptions to file ".background:background.tiff"

      set position of item "PABar.app" of container window to {170, 220}
      set position of item "Applications" of container window to {490, 220}
      set extension hidden of item "PABar.app" to true

      update without registering applications
      delay 2
      close
    end tell
  end tell
end run
APPLESCRIPT

sync
hdiutil detach "$mounted_device" -quiet
mounted_device=""

hdiutil convert \
  "$read_write_dmg" \
  -format UDZO \
  -imagekey zlib-level=9 \
  -o "$output_dmg" \
  -quiet

echo "$output_dmg"

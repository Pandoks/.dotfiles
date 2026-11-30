#!/bin/sh

set -eu

script_directory="$(CDPATH='' cd "$(dirname "$0")" && pwd -P)"
source_directory="$script_directory/../../ghostty/neovim-app"
applications_directory="$HOME/Applications"
app_path="$applications_directory/Ghostty Neovim.app"
icon_path="/Applications/Ghostty.app/Contents/Resources/Ghostty.icns"
stamp_path="$app_path/Contents/Resources/source.sha256"

set -- "$source_directory/Info.plist" "$source_directory/main.swift"
if [ -f "$icon_path" ]; then
  set -- "$@" "$icon_path"
fi

stamp_output="$(shasum -a 256 "$@")"
desired_stamp="$(printf '%s\n' "$stamp_output" | awk '{print $1}')"

if [ ! -L "$app_path" ] \
  && [ -d "$app_path" ] \
  && [ -f "$stamp_path" ] \
  && [ "$(cat "$stamp_path")" = "$desired_stamp" ] \
  && /usr/bin/codesign --verify --strict "$app_path" > /dev/null 2>&1; then
  exit 0
fi

mkdir -p "$applications_directory"
staging_directory="$(mktemp -d "$applications_directory/.ghostty-neovim.XXXXXX")"
swapped=0
cleanup() {
  if [ "$swapped" = 0 ] \
    && [ ! -e "$app_path" ] \
    && [ ! -L "$app_path" ] \
    && { [ -e "$staging_directory/previous.app" ] || [ -L "$staging_directory/previous.app" ]; }; then
    mv "$staging_directory/previous.app" "$app_path" || true
  fi
  rm -rf "$staging_directory"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

staged_app="$staging_directory/Ghostty Neovim.app"
contents_directory="$staged_app/Contents"
mkdir -p "$contents_directory/MacOS" "$contents_directory/Resources"

install -m 0644 "$source_directory/Info.plist" "$contents_directory/Info.plist"
if [ -f "$icon_path" ]; then
  install -m 0644 "$icon_path" "$contents_directory/Resources/Ghostty.icns"
fi
printf '%s\n' "$desired_stamp" > "$contents_directory/Resources/source.sha256"

/usr/bin/swiftc -swift-version 6 \
  "$source_directory/main.swift" \
  -framework AppKit \
  -o "$contents_directory/MacOS/GhosttyNeovim"

/usr/bin/codesign --force --sign - "$staged_app"

replaced_existing=0
if [ -e "$app_path" ] || [ -L "$app_path" ]; then
  mv "$app_path" "$staging_directory/previous.app"
  replaced_existing=1
fi
mv "$staged_app" "$app_path"
swapped=1

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -f "$app_path"

if [ "$replaced_existing" = 1 ]; then
  # Ad-hoc rebuilds change the CDHash, so reset TCC to avoid silent -1743 denials.
  /usr/bin/tccutil reset AppleEvents local.pandoks.GhosttyNeovim > /dev/null 2>&1 || true
fi

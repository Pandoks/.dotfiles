#!/bin/sh

set -eu

source_directory="$(CDPATH='' cd -P -- "$(dirname "$0")" && cd ../../ghostty/neovim-app && pwd -P)"
applications_directory="$HOME/Applications"
app_path="$applications_directory/Ghostty Neovim.app"
icon_path="/Applications/Ghostty.app/Contents/Resources/Ghostty.icns"
stamp_path="$app_path/Contents/Resources/source.sha256"

set -- "$source_directory/Info.plist" "$source_directory/main.swift"
[ -f "$icon_path" ] && set -- "$@" "$icon_path"
stamp_output="$(shasum -a 256 "$@")"
desired_stamp="$(printf '%s\n' "$stamp_output" | awk '{print $1}')"

if [ ! -L "$app_path" ] \
  && [ -f "$stamp_path" ] \
  && [ "$(cat "$stamp_path")" = "$desired_stamp" ]; then
  exit 0
fi

mkdir -p "$applications_directory"
staging_directory="$(mktemp -d "$applications_directory/.ghostty-neovim.XXXXXX")"
trap 'rm -rf "$staging_directory"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

staged_app="$staging_directory/Ghostty Neovim.app"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources"
install -m 0644 "$source_directory/Info.plist" "$staged_app/Contents/Info.plist"
[ -f "$icon_path" ] && install -m 0644 "$icon_path" "$staged_app/Contents/Resources/Ghostty.icns"
printf '%s\n' "$desired_stamp" > "$staged_app/Contents/Resources/source.sha256"

/usr/bin/swiftc -swift-version 6 "$source_directory/main.swift" \
  -framework AppKit -o "$staged_app/Contents/MacOS/GhosttyNeovim"
/usr/bin/codesign --force --sign - "$staged_app"

rm -rf "$app_path"
mv "$staged_app" "$app_path"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -f "$app_path"

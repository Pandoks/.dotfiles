#!/bin/sh

set -eu

if yay --version > /dev/null 2>&1 || paru --version > /dev/null 2>&1; then
  exit 0
fi

mise bootstrap packages apply --yes pacman:base-devel
temporary_directory="$(mktemp -d)"
trap 'rm -rf "$temporary_directory"' EXIT HUP INT TERM

git clone --depth 1 https://aur.archlinux.org/yay-bin.git "$temporary_directory"
cd "$temporary_directory"
makepkg -si --needed --noconfirm

#!/usr/bin/env bash
set -euo pipefail

local_app_data=${LOCALAPPDATA:-$HOME/AppData/Local}
if command -v cygpath >/dev/null 2>&1; then
  local_app_data=$(cygpath -u "$local_app_data")
fi
tools="$local_app_data/anvil-build-tools"
version=0.17.1
directory="$tools/zig-x86_64-windows-$version"
archive="$tools/zig-$version.zip"
url="https://ziglang.org/download/$version/zig-x86_64-windows-$version.zip"
sha256=b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e

if [ -x "$directory/zig.exe" ]; then
  printf '%s\n' "$directory"
  exit 0
fi

mkdir -p "$tools"
curl --fail --location --retry 3 --output "$archive" "$url"
printf '%s  %s\n' "$sha256" "$archive" | sha256sum --check - >&2
rm -rf "$directory"
unzip -q "$archive" -d "$tools"
"$directory/zig.exe" version >&2
printf '%s\n' "$directory"

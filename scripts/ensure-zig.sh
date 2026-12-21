#!/usr/bin/env bash
set -euo pipefail

version=0.17.0
if [[ $(uname -s) == Linux ]]; then
  tools="${XDG_CACHE_HOME:-$HOME/.cache}/anvil-build-tools"
  name="zig-x86_64-linux-$version"
  extension=tar.xz
  binary=zig
  sha256=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026
else
  local_app_data=${LOCALAPPDATA:-$HOME/AppData/Local}
  if command -v cygpath >/dev/null 2>&1; then
    local_app_data=$(cygpath -u "$local_app_data")
  fi
  tools="$local_app_data/anvil-build-tools"
  name="zig-x86_64-windows-$version"
  extension=zip
  binary=zig.exe
  sha256=b5663f69581dcf391293fbf16c06cb80d81d806545ce618b4d0bab7f0eb8c428
fi
directory="$tools/$name"
archive="$tools/$name.$extension"
url="https://ziglang.org/download/$version/$name.$extension"

if [[ -x "$directory/$binary" && -s "$directory/$binary" ]]; then
  printf '%s\n' "$directory"
  exit 0
fi

mkdir -p "$tools"
curl --fail --location --retry 3 --output "$archive" "$url"
printf '%s  %s\n' "$sha256" "$archive" | sha256sum --check - >&2
rm -rf "$directory"
if [[ $extension == zip ]]; then
  unzip -q "$archive" -d "$tools"
else
  tar -xJf "$archive" -C "$tools"
fi
"$directory/$binary" version >&2
printf '%s\n' "$directory"

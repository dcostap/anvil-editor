#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -sm) != 'Linux x86_64' ]]; then
  echo 'The Machine release build requires Linux x86_64.' >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
zig_dir=$(bash scripts/ensure-zig.sh)
meson subprojects download ghostty
# Ghostty reads the Git tags of the current folder. From here it would read Anvil's release tag and stop.
(cd subprojects/ghostty && "$zig_dir/zig" build --cache-dir "$work/zig-cache" --prefix "$work/vt" \
  -Demit-lib-vt=true -Dsimd=false -Doptimize=ReleaseFast -Dcpu=baseline -j4)

build="$work/build"
meson setup "$build" --prefix=/usr --buildtype=release -Dmachine_only=true \
  -Duse_system_lua=true -Dghostty_prefix="$work/vt"
version=$(meson introspect "$build" --projectinfo | python3 -c 'import json, sys; print(json.load(sys.stdin)["version"])')
if [[ -n ${RELEASE_TAG:-} ]]; then
  if [[ $RELEASE_TAG != "v$version" ]]; then
    echo "Release tag $RELEASE_TAG does not match Machine version $version." >&2
    exit 1
  fi
fi
meson compile -C "$build" -j 4
meson test -C "$build" --no-rebuild linux-machine --print-errorlogs
meson install -C "$build" --no-rebuild --strip --skip-subprojects --quiet --destdir "$work/stage"

# Test the actual archive away from the build tree and its data symlink.
archive=anvil-machine-linux-x86_64.tar.gz
mkdir -p "$work/stage/usr/share/doc/anvil"
cp -r LICENSE licenses docs/development/machines.md "$work/stage/usr/share/doc/anvil/"
tar -czf "$work/$archive" -C "$work/stage/usr" \
  bin/anvil lib/anvil/libghostty-vt.so.1 share/anvil share/doc/anvil
mkdir "$work/unpacked"
tar -xzf "$work/$archive" -C "$work/unpacked"
python3 tests/fixtures/linux_machine.py "$work/unpacked/bin/anvil"
# Keep the headless archive independent of the desktop and its GTK dependencies.
package=anvil-linux-amd64.deb
mkdir -p "$work/desktop/DEBIAN"
mv "$work/unpacked" "$work/desktop/usr"
install -Dm755 scripts/anvil-share.py "$work/desktop/usr/bin/anvil-share"
install -Dm644 resources/anvil-sharing.desktop "$work/desktop/usr/share/applications/io.github.dcostap.Anvil.desktop"
install -Dm644 resources/icons/logo.png "$work/desktop/usr/share/icons/hicolor/1024x1024/apps/anvil.png"
sed "s/@VERSION@/$version/" resources/linux/machine-control.in > "$work/desktop/DEBIAN/control"
dpkg-deb --root-owner-group --build "$work/desktop" "$work/$package"
dpkg-deb -x "$work/$package" "$work/installed"
GDK_BACKEND=x11 xvfb-run -a /usr/bin/python3 -B tests/fixtures/linux_sharing.py "$work/installed/usr/bin/anvil-share"
mkdir -p dist
mv "$work/$package" "dist/$package"
mv "$work/$archive" "dist/$archive"
echo "Linux Machine is ready: dist/$archive"

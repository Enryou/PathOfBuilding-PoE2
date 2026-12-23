#!/usr/bin/env bash
# Assembles a portable PoBrowser2 archive from this checkout plus the native parts and Node.
# Usage: web/pkg/stage.sh <linux|windows> <native-dir> <node-dir> <out-dir> <version>
#   native-dir  linux: luajit, lua-utf8.so, LICENSE-*.txt (build-native-linux.sh)
#               windows: luajit.exe, LICENSE-LuaJIT.txt (built with msvcbuild in CI)
#   node-dir    fetch-node.sh output
# Writes <out-dir>/PoBrowser2-<version>-<os>-x64.tar.gz (linux) or .zip (windows).
# Takes tracked and new not-ignored files, so web/.state, web/.cache and other ignored files never get in.
set -euo pipefail
os=$1 native=$(cd "$2" && pwd) node=$(cd "$3" && pwd) version=$5
out=$(mkdir -p "$4" && cd "$4" && pwd)
repo=$(cd "$(dirname "$0")/../.." && pwd)
name="PoBrowser2-$version-$os-x64"
dest="$out/$name"
rm -rf "$dest"
mkdir -p "$dest/bin" "$dest/licenses"

case "$os" in
	# Linux needs only the Lua libraries from runtime/; the rest is upstream's Windows app.
	linux) paths=(src runtime/lua web manifest.xml LICENSE.md) ;;
	windows) paths=(src runtime web manifest.xml LICENSE.md) ;;
	*) echo "usage: $0 <linux|windows> <native-dir> <node-dir> <out-dir> <version>" >&2; exit 2 ;;
esac
(cd "$repo" && git ls-files -z --cached --others --exclude-standard -- "${paths[@]}" | tar --null -T - -cf -) | tar -xf - -C "$dest"

if [ "$os" = linux ]; then
	cp "$repo/web/pkg/start.sh" "$dest/start.sh"
	chmod 755 "$dest/start.sh"
	cp "$node/node" "$native/luajit" "$native/lua-utf8.so" "$dest/bin/"
	chmod 755 "$dest/bin/node" "$dest/bin/luajit"
else
	sed 's/\r*$/\r/' "$repo/web/pkg/start.cmd" >"$dest/start.cmd" # cmd.exe wants CRLF
	cp "$node/node.exe" "$dest/bin/"
	# Next to runtime/lua51.dll, lua-utf8.dll and zlib1.dll, which it loads from its own folder.
	cp "$native/luajit.exe" "$dest/runtime/"
fi
cp "$node/LICENSE-node.txt" "$native"/LICENSE-*.txt "$dest/licenses/"

for bad in web/.state web/.cache src/first.run; do
	[ ! -e "$dest/$bad" ] || { echo "$bad must not be in the archive" >&2; exit 1; }
done

rm -f "$out/$name.tar.gz" "$out/$name.zip"
if [ "$os" = linux ]; then
	tar -C "$out" --owner=0 --group=0 --numeric-owner -czf "$out/$name.tar.gz" "$name"
	echo "$out/$name.tar.gz"
else
	(cd "$out" && zip -qr -X "$name.zip" "$name")
	echo "$out/$name.zip"
fi

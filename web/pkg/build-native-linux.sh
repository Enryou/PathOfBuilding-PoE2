#!/usr/bin/env bash
# Builds the Linux native parts of the portable archive: luajit and lua-utf8.so, plus their licences.
# Run inside quay.io/pypa/manylinux_2_28_x86_64 (glibc 2.28) so the binaries run on most distributions.
# Usage: web/pkg/build-native-linux.sh <out-dir>
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/versions.env"
out=$(mkdir -p "$1" && cd "$1" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fetch() { # <dir> <url> <commit>
	git init -q "$1"
	git -C "$1" fetch -q --depth 1 "$2" "$3"
	git -C "$1" checkout -q FETCH_HEAD
}
fetch "$work/LuaJIT" https://github.com/LuaJIT/LuaJIT.git "$LUAJIT_COMMIT"
fetch "$work/luautf8" https://github.com/starwing/luautf8.git "$LUAUTF8_COMMIT"

# LuaJIT's Makefile derives the release number from the commit timestamp (needs the git checkout above).
relver=$(git -C "$work/LuaJIT" show -s --format=%ct)
[ "$relver" = "$LUAJIT_RELVER" ] || { echo "LuaJIT commit timestamp $relver != $LUAJIT_RELVER" >&2; exit 1; }

# Default build: luajit is linked statically and exports the Lua API (-Wl,-E), which lua-utf8.so binds to.
make -C "$work/LuaJIT" -j"$(nproc)" amalg >/dev/null
gcc -O2 -fPIC -shared -I "$work/LuaJIT/src" "$work/luautf8/lutf8lib.c" -o "$work/lua-utf8.so"

cp "$work/LuaJIT/src/luajit" "$work/lua-utf8.so" "$out/"
cp "$work/LuaJIT/COPYRIGHT" "$out/LICENSE-LuaJIT.txt"
cp "$work/luautf8/LICENSE" "$out/LICENSE-luautf8.txt"

# Checks: the right version, the module loads, and nothing needs a glibc newer than 2.28.
"$out/luajit" -v | grep -q "LuaJIT 2.1.$LUAJIT_RELVER"
LUA_CPATH="$out/?.so" "$out/luajit" -e 'assert(require("lua-utf8").len("é") == 1)'
newest=$(objdump -T "$out/luajit" "$out/lua-utf8.so" | grep -o 'GLIBC_[0-9.]*' | sort -Vu | tail -1)
printf '%s\n' "$newest" GLIBC_2.28 | sort -V -C || { echo "needs $newest, newer than GLIBC_2.28" >&2; exit 1; }
echo "built: $("$out/luajit" -v), lua-utf8.so (luautf8 $LUAUTF8_COMMIT), newest symbol $newest"

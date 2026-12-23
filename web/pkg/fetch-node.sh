#!/usr/bin/env bash
# Downloads the official Node.js binary pinned in versions.env, checks its SHA-256 and extracts the
# executable and its LICENSE.
# Usage: web/pkg/fetch-node.sh <linux|windows> <out-dir>
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/versions.env"
os=$1
out=$(mkdir -p "$2" && cd "$2" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

case "$os" in
	linux) name="node-$NODE_VERSION-linux-x64" file="$name.tar.xz" sum=$NODE_SHA256_LINUX ;;
	windows) name="node-$NODE_VERSION-win-x64" file="$name.zip" sum=$NODE_SHA256_WINDOWS ;;
	*) echo "usage: $0 <linux|windows> <out-dir>" >&2; exit 2 ;;
esac
curl -fsSL --proto '=https' --tlsv1.2 -o "$work/$file" "https://nodejs.org/dist/$NODE_VERSION/$file"
echo "$sum  $work/$file" | sha256sum -c - >/dev/null

if [ "$os" = linux ]; then
	tar -xJf "$work/$file" -C "$work" "$name/bin/node" "$name/LICENSE"
	cp "$work/$name/bin/node" "$out/node"
else
	unzip -q "$work/$file" "$name/node.exe" "$name/LICENSE" -d "$work"
	cp "$work/$name/node.exe" "$out/node.exe"
fi
cp "$work/$name/LICENSE" "$out/LICENSE-node.txt"
echo "node $NODE_VERSION ($os) verified"

#!/bin/sh
# PoBrowser2 portable launcher (Linux): starts the server with the bundled node, luajit and lua-utf8,
# and opens the page in your browser. Your builds and sign-in are kept in web/.state next to this file.
DIR=$(cd "$(dirname "$0")" && pwd)
export POB_LUAJIT="$DIR/bin/luajit"
export LUA_CPATH="$DIR/bin/?.so;;"
: "${POB_WEB_OPEN:=1}"
export POB_WEB_OPEN
exec "$DIR/bin/node" "$DIR/web/server/server.js" "$@"

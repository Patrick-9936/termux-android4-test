#!/usr/bin/env bash
# Push and run device-smoke-test.sh inside the Termux prefix as the app UID.
# Invoked as `run-as com.termux sh ...` on API 17, where /system/bin/sh is an
# old mksh that does not support `set -o pipefail`; keep this script POSIX-sh
# compatible. The heavy lifting happens in the prefix bash it execs below.
set -eu
export PREFIX=/data/data/com.termux/files/usr
export HOME=/data/data/com.termux/files/home
export PATH="$PREFIX/bin:$PATH"
export LD_LIBRARY_PATH="$PREFIX/lib"
if [ -f "$PREFIX/lib/libandroid-compat.so" ]; then
  export LD_PRELOAD="$PREFIX/lib/libandroid-compat.so:$PREFIX/lib/libtermux-exec-ld-preload.so"
else
  export LD_PRELOAD="$PREFIX/lib/libtermux-exec-ld-preload.so"
fi
export TMPDIR="$PREFIX/tmp"
export TERM="${TERM:-xterm-256color}"
export LANG="${LANG:-C.UTF-8}"
mkdir -p "$TMPDIR" "$HOME" 2>/dev/null || true
cd "$HOME" || exit 1
exec "$PREFIX/bin/bash" /data/local/tmp/termux-device-smoke.sh "$@"

#!/usr/bin/env bash
# Push and run device-smoke-test.sh inside the Termux prefix as the app UID.
set -euo pipefail
export PREFIX=/data/data/com.termux/files/usr
export HOME=/data/data/com.termux/files/home
export PATH="$PREFIX/bin:$PATH"
export LD_LIBRARY_PATH="$PREFIX/lib"
export LD_PRELOAD="$PREFIX/lib/libandroid-compat.so:$PREFIX/lib/libtermux-exec-ld-preload.so"
export TMPDIR="$PREFIX/tmp"
export TERM="${TERM:-xterm-256color}"
export LANG="${LANG:-C.UTF-8}"
mkdir -p "$TMPDIR" "$HOME" 2>/dev/null || true
cd "$HOME" || exit 1
exec "$PREFIX/bin/bash" /data/local/tmp/termux-device-smoke.sh "$@"

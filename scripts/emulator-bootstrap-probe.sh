#!/system/bin/sh
# Runs as the Termux app UID (API 17 /system/bin/sh, mksh). Checks which
# environment TermuxTask needs to launch prefix binaries when the API 17
# linker ignores DT_RUNPATH.
P=/data/data/com.termux/files/usr
echo "PROBE_START"
echo -n "LS_SUPPORT: "; ls -l "$P/lib/libandroid-support.so" 2>&1
echo -n "LS_COMPAT: "; ls -l "$P/lib/libandroid-compat.so" 2>&1
echo -n "LS_TERMUX_EXEC: "; ls -l "$P/lib/libtermux-exec-ld-preload.so" 2>&1
echo "PLAIN:"
"$P/bin/sh" -c 'echo SH_PLAIN_OK' 2>&1
echo "LIBPATH:"
LD_LIBRARY_PATH="$P/lib" "$P/bin/sh" -c 'echo SH_LIBPATH_OK' 2>&1
echo "COMPAT:"
LD_LIBRARY_PATH="$P/lib" LD_PRELOAD="$P/lib/libandroid-compat.so" "$P/bin/sh" -c 'echo SH_COMPAT_OK' 2>&1
echo "BOTH:"
LD_LIBRARY_PATH="$P/lib" LD_PRELOAD="$P/lib/libandroid-compat.so:$P/lib/libtermux-exec-ld-preload.so" "$P/bin/sh" -c 'echo SH_BOTH_OK' 2>&1
echo "BASH_LIBPATH:"
LD_LIBRARY_PATH="$P/lib" "$P/bin/bash" -c 'echo BASH_LIBPATH_OK' 2>&1
echo "BASH_BOTH:"
LD_LIBRARY_PATH="$P/lib" LD_PRELOAD="$P/lib/libandroid-compat.so:$P/lib/libtermux-exec-ld-preload.so" "$P/bin/bash" -c 'echo BASH_BOTH_OK' 2>&1
echo "DPKG_LIBPATH:"
LD_LIBRARY_PATH="$P/lib" "$P/bin/dpkg" --version 2>&1
echo "DPKG_BOTH:"
LD_LIBRARY_PATH="$P/lib" LD_PRELOAD="$P/lib/libandroid-compat.so:$P/lib/libtermux-exec-ld-preload.so" "$P/bin/dpkg" --version 2>&1
echo "PROBE_END"

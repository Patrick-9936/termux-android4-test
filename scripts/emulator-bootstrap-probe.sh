#!/system/bin/sh
# Runs as the Termux app UID (API 17 /system/bin/sh, mksh). Checks which
# environment TermuxTask needs to launch prefix binaries when the API 17
# linker ignores DT_RUNPATH, and isolates preload interactions (timeout/sleep).
P=/data/data/com.termux/files/usr
L="$P/lib"
C="$L/libandroid-compat.so"
T="$L/libtermux-exec-ld-preload.so"
# For clean bootstrap verification without compat preload, fall back to termux-exec.
[ -f "$C" ] || C="$T"

run() {
  label="$1"; shift
  echo "=== $label ==="
  "$@" 2>&1
  echo "RC=$?"
}

t_sleep_plain() { LD_LIBRARY_PATH="$L" "$P/bin/sleep" 1; }
t_sleep_compat() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C" "$P/bin/sleep" 1; }
t_sleep_texec() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$T" "$P/bin/sleep" 1; }
t_sleep_both() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/sleep" 1; }
t_timeout_plain() { LD_LIBRARY_PATH="$L" "$P/bin/timeout" 2 /system/bin/sh -c 'echo TIMEOUT_PLAIN_OK'; }
t_timeout_compat() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C" "$P/bin/timeout" 2 /system/bin/sh -c 'echo TIMEOUT_COMPAT_OK'; }
t_timeout_texec() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$T" "$P/bin/timeout" 2 /system/bin/sh -c 'echo TIMEOUT_TEXEC_OK'; }
t_timeout_both() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/timeout" 2 /system/bin/sh -c 'echo TIMEOUT_BOTH_OK'; }
t_apt_plain() { LD_LIBRARY_PATH="$L" "$P/bin/apt" --version; }
t_apt_compat() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C" "$P/bin/apt" --version; }
t_apt_both() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/apt" --version; }
t_dpkg_audit_plain() { LD_LIBRARY_PATH="$L" "$P/bin/dpkg" --audit; }
t_dpkg_audit_both() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/dpkg" --audit; }
t_curl_plain() { LD_LIBRARY_PATH="$L" "$P/bin/curl" --version; }
t_curl_both() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/curl" --version; }
t_bash_login() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/bash" -lc 'echo BASH_LOGIN_OK; uname -a; id; command -v apt dpkg pkg nano busybox'; }
t_login_cmd() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/login" -c 'echo LOGIN_CMD_OK; command -v apt'; }
t_system_sleep() { /system/bin/sleep 1; }
t_sleep_short() { LD_LIBRARY_PATH="$L" "$P/bin/sleep" 0.1; }
t_timeout_true() { LD_LIBRARY_PATH="$L" "$P/bin/timeout" 1 "$P/bin/true"; }
t_timeout_kill() { LD_LIBRARY_PATH="$L" "$P/bin/timeout" 1 "$P/bin/sleep" 5; rc=$?; echo TIMEOUT_KILL_RC=$rc; [ "$rc" -eq 124 ]; }
t_timeout_true_both() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/timeout" 1 "$P/bin/true"; }
t_seq() { LD_LIBRARY_PATH="$L" "$P/bin/seq" 0.1 0.1 0.3; }
t_tail_s() { printf 'x\n' | LD_LIBRARY_PATH="$L" "$P/bin/tail" -s 0.1 -n 1; }
t_sort_g() { printf '2\n1.5\n' | LD_LIBRARY_PATH="$L" "$P/bin/sort" -g; }
t_printf_float() { LD_LIBRARY_PATH="$L" "$P/bin/printf" '%.2f\n' 1.25; }
t_date() { LD_LIBRARY_PATH="$L" "$P/bin/date" +%Y; }
t_stat() { LD_LIBRARY_PATH="$L" "$P/bin/stat" -c %s "$P/bin/bash"; }
t_kill0() { LD_LIBRARY_PATH="$L" "$P/bin/kill" -0 $$; }
t_pwd() { LD_LIBRARY_PATH="$L" "$P/bin/pwd"; }
t_realpath() { LD_LIBRARY_PATH="$L" "$P/bin/realpath" "$P/bin/bash"; }
t_nproc() { LD_LIBRARY_PATH="$L" "$P/bin/nproc"; }
t_mktemp() { f=$(LD_LIBRARY_PATH="$L" "$P/bin/mktemp" "$P/tmp/devsmoke.XXXXXX") && [ -f "$f" ] && rm -f "$f" && echo "$f"; }
t_stdbuf() { LD_LIBRARY_PATH="$L" "$P/bin/stdbuf" -oL "$P/bin/echo" STDBUF_OK; }

t_bash_children() { LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" PATH="$P/bin:$PATH" "$P/bin/bash" -c 'sleep 1; echo BASH_SLEEP1_OK; timeout 2 /system/bin/sh -c "echo BASH_TIMEOUT_OK"; echo BASH_TIMEOUT_RC=$?'; }

echo "PROBE_START"
echo -n "LS_SUPPORT: "; ls -l "$L/libandroid-support.so" 2>&1
echo -n "LS_COMPAT: "; ls -l "$C" 2>&1
echo -n "LS_TERMUX_EXEC: "; ls -l "$T" 2>&1
echo "PLAIN:"
"$P/bin/sh" -c 'echo SH_PLAIN_OK' 2>&1
echo "LIBPATH:"
LD_LIBRARY_PATH="$L" "$P/bin/sh" -c 'echo SH_LIBPATH_OK' 2>&1
echo "COMPAT:"
LD_LIBRARY_PATH="$L" LD_PRELOAD="$C" "$P/bin/sh" -c 'echo SH_COMPAT_OK' 2>&1
echo "BOTH:"
LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/sh" -c 'echo SH_BOTH_OK' 2>&1
echo "BASH_LIBPATH:"
LD_LIBRARY_PATH="$L" "$P/bin/bash" -c 'echo BASH_LIBPATH_OK' 2>&1
echo "BASH_BOTH:"
LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/bash" -c 'echo BASH_BOTH_OK' 2>&1
echo "DPKG_LIBPATH:"
LD_LIBRARY_PATH="$L" "$P/bin/dpkg" --version 2>&1
echo "DPKG_BOTH:"
LD_LIBRARY_PATH="$L" LD_PRELOAD="$C:$T" "$P/bin/dpkg" --version 2>&1
run system_sleep t_system_sleep
run sleep_plain t_sleep_plain
run sleep_compat t_sleep_compat
run sleep_texec t_sleep_texec
run sleep_both t_sleep_both
run timeout_plain t_timeout_plain
run timeout_compat t_timeout_compat
run timeout_texec t_timeout_texec
run timeout_both t_timeout_both
run sleep_0_1 t_sleep_short
run timeout_true t_timeout_true
run timeout_true_both t_timeout_true_both
run timeout_kill t_timeout_kill
run seq t_seq
run tail_s t_tail_s
run sort_g t_sort_g
run printf_float t_printf_float
run date t_date
run stat t_stat
run kill0 t_kill0
run pwd t_pwd
run realpath t_realpath
run nproc t_nproc
run mktemp t_mktemp
run stdbuf t_stdbuf
run apt_plain t_apt_plain
run apt_compat t_apt_compat
run apt_both t_apt_both
run dpkg_audit_plain t_dpkg_audit_plain
run dpkg_audit_both t_dpkg_audit_both
run curl_plain t_curl_plain
run curl_both t_curl_both
run bash_login t_bash_login
run login_cmd t_login_cmd
run bash_children t_bash_children
echo "PROBE_END"

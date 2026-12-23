# termux-android4-test

Smoke-test harness for the Termux Android 4.2.2 (API 17) port
(`Patrick-9936/termux-app-android4`). Three checks:

1. **Emulator smoke test** (`.github/workflows/emulator-smoke.yml`) — boots a real
   API 17 `armeabi-v7a` emulator on a GitHub-hosted `ubuntu-latest` runner,
   installs any APK URL, launches Termux, and exercises the prefix.
2. **Static APK smoke test** (`.github/workflows/static-apk-smoke.yml`) — fast,
   no emulator; audits APK metadata, embedded bootstrap, and disassembles
   `libtermux.so` plus **all embedded bootstrap ELFs** for NEON instructions.
3. **Device smoke test** (`scripts/device-smoke-test.sh`) — runs inside Termux on
   the real Samsung SM-T110 (or via root helper on the emulator) and saves an
   ASCII report to `/sdcard/Download/termux-smoke.txt`.

## Current status — android4-v0.5 (2026-12-23)

- **Static audit: PASS.** `libtermux.so` and all 135 bootstrap ELFs contain
  **0 NEON instructions**; APK metadata/bootstrap/symlink/ARM-ELF checks pass.
  Run: https://github.com/Patrick-9936/termux-android4-test/actions/runs/51467135000
  (`v0.3` fails the same audit with 6 NEON in `libtermux.so` + 1064 across 14
  bootstrap ELFs, so regressions are caught).
- **Emulator default path (real TermuxInstaller extraction + second stage): PASS.**
  Run: https://github.com/Patrick-9936/termux-android4-test/actions/runs/51467128162
  — Overall **PASSED** in 213 s, boot 51 s, bootstrap extraction 27 s, second
  stage ran from the app (no "Unable to install bootstrap", no linker errors),
  interactive prefix shell/login process alive (`terminal-session-process` PASS),
  foreground TermuxActivity, app process alive. 0 tombstones, empty crash log.
  `device-smoke-test.sh`: **PASS=41 FAIL=0 WARN=2** (WARNs: ICMP ping blocked
  by emulator NAT and missing `/dev/log/main`; optional `/sdcard/Download`
  export skipped on emulator). Verified: bash 5.0.11, apt/dpkg/curl, `nano 4.6`, `unzip 6.00`,
  `busybox 1.31.1`, `patch 2.7.6`, coreutils `sleep 0.1`, `timeout 1 true`,
  `timeout 1 /system/bin/sleep 5` → exit 124, ping, HTTPS (`http_code=200
  ssl_verify_result=0`), `apt update`, `pkg install -y ncurses-utils`
  (`6.1.20190511-8`), `tput -V`, `tput -T xterm colors` → 8, `infocmp -V`.
- **v0.4 blockers fixed in v0.5:**
  - App `TermuxShellUtils.buildEnvironment()` (commit 66f9aa5) now exports
    `LD_LIBRARY_PATH=$PREFIX/lib` and
    `LD_PRELOAD=libandroid-compat.so:libtermux-exec-ld-preload.so`; API 17
    bionic ignores `DT_RUNPATH` (supported only from API 24), which previously
    made `$PREFIX/bin/sh` fail to load `libandroid-support.so` during second
    stage and broke interactive login.
  - Bootstrap `coreutils` 8.31-6 fixes the `sleep`/`timeout` SIGSEGV
    (`strtold/strtod` recursion); all preload combinations in
    `prefix-shell-probes.txt` return RC=0.
- **Emulator clock / TLS:** the API 17 AVD has no working RTC and boots at
  1970-01-01, so HTTPS fails with `certificate is not yet valid` until the
  harness runs `scripts/set-time.armv7` (settimeofday from runner epoch).
- **Emulator DNS under `run-as`:** API 17 `run-as` drops supplementary groups
  (3003/inet), so AF_INET/DNS is blocked. The harness uses
  `scripts/run-with-groups.armv7` (runs as root, sets app uid/gid/gids from
  `dumpsys package`, then execs the wrapper) so the smoke test runs with the
  real app credentials (`groups=1015,1028,3003,10047`).
- **`manual_bootstrap=true`** remains available as a diagnostic bypass (used
  for v0.4 before the app env fix; default `false` is the full real path and
  passes on v0.5).
- **Logcat:** the API 17 image has no `/dev/log/main`, so `adb logcat` cannot
  open the log device; crash evidence is collected via root tombstones,
  dropbox, `$HOME/crash_log.md`, and UI dumps. v0.5 run: no app crashes,
  `crash-log.md` empty; tombstones 0 after avoiding `head -n 1` SIGPIPE pipes.

## Emulator NEON note

The API 17 ARM emulator image still has **no NEON** (`/proc/cpuinfo` lacks
`neon`; ARM and Thumb NEON probe binaries print `Illegal instruction`; VFP
works; `-qemu -cpu max` does not help; legacy `kernel-qemu` 3.4.67 is rejected
by emulator 34's backend which requires kernel >= 3.10). v0.4/v0.5 avoid NEON in
both `libtermux.so` and bootstrap, so this is no longer a blocker. Probe
results: run https://github.com/Patrick-9936/termux-android4-test/actions/runs/51416158002.

## Run the emulator test

```sh
# default android4-v0.5 (real TermuxInstaller path)
gh workflow run emulator-smoke.yml -R Patrick-9936/termux-android4-test

# diagnostic alternative: pre-stage embedded bootstrap via adb (manual_bootstrap=true)
gh workflow run emulator-smoke.yml -R Patrick-9936/termux-android4-test \
  -f apk_url='https://github.com/Patrick-9936/termux-app-android4/releases/download/android4-v0.5/termux-app_0.118.3-android4.2.2_armeabi-v7a-debug.apk' \
  -f manual_bootstrap=true

gh run list -R Patrick-9936/termux-android4-test --workflow emulator-smoke.yml -L 3
gh run watch <run-id> -R Patrick-9936/termux-android4-test --exit-status
```

Inputs:

| Input | Default | Meaning |
|---|---|---|
| `apk_url` | v0.5 release asset | APK to download, install and test (debuggable, armv7) |
| `boot_timeout_seconds` | `2700` | Max wait for `sys.boot_completed=1` (actual ~40–60 s) |
| `bootstrap_timeout_seconds` | `900` | Hard max wait for bootstrap extraction |
| `bootstrap_stall_seconds` | `240` | Fail early if no prefix appears and process is dead/service-only |
| `require_network_tests` | `true` | Fail unless HTTPS/apt update/pkg install succeed in the guest |
| `emulator_cores` | `2` | Cores passed to the emulator (`-cores`) |
| `manual_bootstrap` | `false` | Diagnostic only: pre-stage embedded bootstrap via root adb helper, run second-stage manually with working env, then launch TermuxActivity and run the prefix smoke test |

The workflow installs Android cmdline-tools, `platform-tools`,
`platforms;android-17`, `system-images;android-17;default;armeabi-v7a` (rev 6)
and **emulator 34.1.19** (build 11525734, SHA-256 pinned; newer emulators
removed 32-bit ARM guest support). It creates a cold-boot AVD (1024 MB RAM,
2 GB data, `swiftshader_indirect`, no audio/camera/SD), boots headless with
`-no-accel`, enables `adb root`, sets the guest clock from the runner epoch,
captures `/proc/cpuinfo` and VFP/NEON probe results, installs the APK, launches
`com.termux/.app.TermuxActivity`, waits for `bash`/`login` using explicit stdout
markers (API 17 `adb shell` does not propagate remote exit codes), watches for
tombstones and `$HOME/crash_log.md`, then runs `scripts/device-smoke-test.sh`
inside the prefix via `scripts/emulator-prefix-wrapper.sh`. In `manual_bootstrap`
mode it packages the embedded bootstrap zip on the host
(`scripts/manual-bootstrap-package.py`), pushes `usr.tar.gz` + busybox, extracts
as root, chowns to the app UID, runs the embedded second-stage script with
`LD_LIBRARY_PATH` + compat preload, and launches TermuxActivity with the
pre-staged prefix.

Artifacts per run (`api17-emulator-smoke-<run_id>`): `summary.md`,
`results.tsv`, `emulator.log`, `am-start.log`, `install-host.log`, `cpuinfo.txt`,
`neon-probe-{arm,thumb}.txt`, `set-time.log`, `run-with-groups-check.txt`,
`prefix-smoke.log`, `bootstrap-files.txt`, `ps.txt`, `activity-top.txt`, `diag/`
(guest `/proc/cpuinfo`, `dmesg`, tombstone/crash/dropbox/ANR captures,
`prefix-present-ls.txt`, `prefix-shell-probes.txt`, `uiautomator` UI dumps,
notifications), `screenshot.png`, and logcat captures (empty/error on this image
because `/dev/log/main` is absent).

## Run the static APK audit

```sh
gh workflow run static-apk-smoke.yml -R Patrick-9936/termux-android4-test
# with a specific APK:
gh workflow run static-apk-smoke.yml -R Patrick-9936/termux-android4-test \
  -f apk_url='https://github.com/Patrick-9936/termux-app-android4/releases/download/android4-v0.5/termux-app_0.118.3-android4.2.2_armeabi-v7a-debug.apk'
```

Locally (Python 3, `capstone`, `aapt2` in PATH or `--aapt2`):

```sh
python3 scripts/static-apk-smoke.py termux.apk --out artifacts/static
```

Checks: SHA-256/ZIP CRC; ABI layout (`armeabi-v7a` only); `classes*.dex`; via
`aapt2` — package `com.termux`, `minSdkVersion=17`, targetSdk, debuggable,
`com.termux.app.TermuxActivity`, `native-code: armeabi-v7a`, `TermuxApplication`,
`extractNativeLibs=true`; dex classes (MultiDex, Application, Activity,
Installer, OsCompat); `libtermux.so` ELF32 ARM + API 17 note + NEON audit;
`libtermux-bootstrap.so` ELF + embedded zip: required files, `bin/sh -> dash`,
valid `SYMLINKS.txt`, ARM ELF `bash`/`dash`/`libandroid-compat.so`/
`libtermux-exec-ld-preload.so`, `bin/login` script, trusted APT source;
**NEON audit of every embedded bootstrap ELF**:
- ELFs with `.symtab` (all 135 in v0.4/v0.5) are scanned per FUNC symbol in declared
  ARM/Thumb mode, splitting out `$d` mapping-symbol data ranges, so literal
  pools and linker ARM veneers are not misdecoded as code;
- stripped ELFs (`libtermux.so`) use `.ARM.exidx`-bounded CFG walks in both
  ARM and Thumb modes with Capstone `disasm_lite` + NEON-group verification.

On v0.4/v0.5 all checks pass (`135 ARM ELFs scanned, 0 NEON instructions`); on
v0.3 it fails `libtermux-no-neon` (6) and `bootstrap-elf-no-neon` (1064 hits
across 14 ELFs).

## Run the device smoke test on the SM-T110

The script checks SDK 17/armv7, env and `LD_PRELOAD`, prefix writability/layout,
`bash`/`login`/`apt`/`dpkg`/`pkg`/`curl`/`sh`/`tput`/`dpkg --audit`, bundled
`nano`/`unzip`/`busybox`/`patch`, HTTPS to the APT repo, `apt update`,
`pkg install -y ncurses-utils`, and runs `tput`/`infocmp`, plus coreutils
`sleep 0.1` / `timeout 1 true` / `timeout 1 sleep 5` → 124 regression checks.
It uses `/system/bin/sleep` + a shell timeout wrapper for its own command
timeouts (with direct coreutils checks regardless). Reports go to
`$HOME/termux-smoke-<timestamp>.txt`
and an ASCII-only copy to **`/sdcard/Download/termux-smoke.txt`**.

Option 1 — inside Termux on the tablet:

```sh
bash ~/device-smoke-test.sh
# offline:  bash ~/device-smoke-test.sh --optional-network
# no net:   bash ~/device-smoke-test.sh --skip-network
```

Option 2 — from a host with adb (needs root/helper for supplementary inet
group, or run as the app's own shell):

```sh
adb push scripts/device-smoke-test.sh /data/local/tmp/termux-device-smoke.sh
adb push scripts/emulator-prefix-wrapper.sh /data/local/tmp/termux-prefix-wrapper.sh
adb shell "run-as com.termux sh /data/local/tmp/termux-prefix-wrapper.sh"
```

Flags: `--package NAME` (default `ncurses-utils`), `--require-network` (default),
`--optional-network`, `--skip-network`, `--report-dir DIR`, `--export-dir DIR`,
`--no-export`.

## Files

| File | Purpose |
|---|---|
| `.github/workflows/emulator-smoke.yml` | Manual API 17 emulator workflow (`apk_url`, timeouts, network/cores, `manual_bootstrap`) |
| `.github/workflows/static-apk-smoke.yml` | Manual static APK workflow (aapt2 + Python + Capstone, no emulator) |
| `.github/workflows/emulator-neon-probe.yml` | Diagnostic CPU/kernel VFP/NEON probe matrix |
| `scripts/setup-sdk.sh` | SDK cmdline-tools, API 17 platform/image, pinned emulator 34.1.19 |
| `scripts/install-host-deps.sh` | Host emulator libraries; `/dev/kvm` report |
| `scripts/run-emulator-smoke.sh` | AVD, boot, root, clock, probes, install, bootstrap poll/crash capture, manual staging, prefix smoke, artifacts |
| `scripts/emulator-prefix-wrapper.sh` | POSIX-sh wrapper setting Termux env then exec'ing prefix bash |
| `scripts/device-smoke-test.sh` | Device/emulator prefix smoke test + ASCII report export |
| `scripts/static-apk-smoke.py` | Static APK/bootstrap/all-ELF NEON audit |
| `scripts/emulator-bootstrap-probe.sh` | On-device probe for LD_LIBRARY_PATH/preloads/sleep/timeout/apt/curl/login |
| `scripts/manual-bootstrap-package.py` | Host packager for embedded bootstrap -> `usr.tar.gz` + busybox helpers |
| `scripts/run-with-groups.c/.armv7` | Static ARM helper: set supplementary groups (inet) + app uid/gid + exec |
| `scripts/set-time.c/.armv7` | Static ARM helper: settimeofday from runner epoch |
| `scripts/probe-emulator-variants.sh` | Emulator CPU/kernel variant probe driver |
| `scripts/vfp-probe.armv7`, `scripts/neon-probe*.armv7` | Tiny static VFP/NEON probe executables |

## Notes and limits

- Software TCG boot is ~40–60 s; job timeout 300 min.
- API 17 image has no `/dev/log/main`, so `adb logcat` fails; crash evidence
  comes from `/data/tombstones` (after `adb root`), dropbox, Termux
  `$HOME/crash_log.md`; all saved under `artifacts/diag/`.
- API 17 `adb shell` returns exit code 0 regardless of remote status; all checks
  use explicit stdout markers.
- API 17 emulator lacks an RTC and NEON; harness sets clock and avoids NEON
  binaries.
- `/sdcard/Download` is not writable on the emulator without emulated storage;
  the device script emits WARN and keeps the `$HOME` report.
- Debug release APK assets are required for `run-as`.
- Artifacts kept 14 days on GitHub.

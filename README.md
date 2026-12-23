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

## Current status — android4-v0.4 (2026-12-23)

- **Static audit: PASS.** `libtermux.so` and all 135 bootstrap ELFs contain
  **0 NEON instructions** (`api17` note, ARM ELF, bootstrap metadata and
  `SYMLINKS.txt` checks pass). `v0.3` fails the same audit (6 NEON in
  `libtermux.so` + 1064 NEON across 14 bootstrap ELFs), so the scan catches
  regressions.
- **Emulator + bootstrap + apt/pkg: PASS using the diagnostic manual-staging
  option** (`manual_bootstrap=true`, run
  https://github.com/Patrick-9936/termux-android4-test/actions/runs/51448392589):
  boot 51 s TCG, APK install, embedded second-stage script completed, Termux
  prefix shell, `apt update`, `pkg install -y ncurses-utils`, `tput`/`infocmp`
  and `nano`/`unzip`/`busybox`/`patch` all pass (`PASS=39 FAIL=0 WARN=1`).
- **Default TermuxInstaller path: still fails at second-stage — app bug (below).**
  Latest default run: https://github.com/Patrick-9936/termux-android4-test/actions/runs/51451663474
  (132 s; fails fast with `usr`/`usr-staging` disappearance and UI dump "Unable to install bootstrap").
  (Static v0.4 audit run: https://github.com/Patrick-9936/termux-android4-test/actions/runs/51449635269 — success in 37 s.)
  `TermuxActivity` extracts the prefix, then `TermuxShellEnvironmentClient`
  launches the second-stage script through `$PREFIX/bin/sh` without
  `LD_LIBRARY_PATH`. API 17 bionic ignores `DT_RUNPATH` (supported only from
  API 24), so `dash` cannot load `libandroid-support.so`; TermuxInstaller
  treats the failed command as fatal, shows "Unable to install bootstrap" and
  deletes `files/usr`. The same env gap affects the interactive login session
  (no login/bash process is spawned; `terminal-session-process` WARN).
- **v0.4 bootstrap coreutils bug:** `bin/sleep` and `bin/timeout` (symlinks to
  `coreutils`) segfault with exit 139 on API 17, with or without
  `LD_LIBRARY_PATH` / `libandroid-compat.so` / `libtermux-exec-ld-preload.so`.
  `/system/bin/sleep` works, and `nano`/`unzip`/`patch`/`busybox`/`bash`/`apt`/
  `dpkg`/`curl` work. The device smoke script works around this with a shell
  timeout wrapper and `/system/bin/sleep`.
- **Emulator clock / TLS:** the API 17 AVD has no working RTC and boots at
  1970-01-01, so HTTPS fails with `certificate is not yet valid` until the
  harness runs `scripts/set-time.armv7` (settimeofday from runner epoch).
- **Emulator DNS under `run-as`:** API 17 `run-as` drops supplementary groups
  (3003/inet), so AF_INET/DNS is blocked. The harness uses
  `scripts/run-with-groups.armv7` (runs as root, sets app uid/gid/gids from
  `dumpsys package`, then execs the wrapper) so the smoke test runs with the
  real app credentials (`groups=1015,1028,3003,10047`).

### Fix needed in `termux-app-android4` (blocking default emulator path)

`termux-shared/src/main/java/com/termux/shared/shell/TermuxShellUtils.java`,
`buildEnvironment()`: add the API 17 runtime env before starting TermuxTask /
TermuxSession processes:

```java
environment.add("LD_LIBRARY_PATH=" + TermuxConstants.TERMUX_PREFIX_DIR_PATH + "/lib");
environment.add("LD_PRELOAD=" + TermuxConstants.TERMUX_PREFIX_DIR_PATH + "/lib/libandroid-compat.so:"
    + TermuxConstants.TERMUX_PREFIX_DIR_PATH + "/lib/libtermux-exec-ld-preload.so");
```

Probe evidence (`scripts/emulator-bootstrap-probe.sh`, artifacts
`diag/prefix-shell-probes.txt`):

- plain `$PREFIX/bin/sh`: `soinfo_link_image(linker.cpp:1635): could not load
  library "libandroid-support.so" needed by ".../usr/bin/sh"; ... not found`
- with `LD_LIBRARY_PATH=$PREFIX/lib`: `SH_LIBPATH_OK` (also `BASH_LIBPATH_OK`,
  `dpkg --version` works)
- with compat+termux-exec preload: `SH_COMPAT_OK`, `SH_BOTH_OK`, `apt`/`curl`
  work identically with or without preloads.

### Fix needed in bootstrap/coreutils (v0.4)

`/data/data/com.termux/files/usr/bin/sleep 1` and
`/data/data/com.termux/files/usr/bin/timeout 2 /system/bin/sh -c 'echo ok'`
die with SIGSEGV (exit 139) on API 17 in every preload combination. Rebuild or
patch `coreutils` (or restore working `sleep`/`timeout` applets); until then
scripts must use `/system/bin/sleep` + a shell timeout or busybox.

## Emulator NEON note

The API 17 ARM emulator image still has **no NEON** (`/proc/cpuinfo` lacks
`neon`; ARM and Thumb NEON probe binaries print `Illegal instruction`; VFP
works; `-qemu -cpu max` does not help; legacy `kernel-qemu` 3.4.67 is rejected
by emulator 34's backend which requires kernel >= 3.10). v0.4 avoids NEON in
both `libtermux.so` and bootstrap, so this is no longer a blocker. Probe
results: run https://github.com/Patrick-9936/termux-android4-test/actions/runs/51416158002.

## Run the emulator test

```sh
# default android4-v0.4 (real TermuxInstaller path)
gh workflow run emulator-smoke.yml -R Patrick-9936/termux-android4-test

# diagnostic: pre-stage embedded bootstrap via adb (bypasses the app second-stage env bug)
gh workflow run emulator-smoke.yml -R Patrick-9936/termux-android4-test \
  -f apk_url='https://github.com/Patrick-9936/termux-app-android4/releases/download/android4-v0.4/termux-app_0.118.3-android4.2.2_armeabi-v7a-debug.apk' \
  -f manual_bootstrap=true

gh run list -R Patrick-9936/termux-android4-test --workflow emulator-smoke.yml -L 3
gh run watch <run-id> -R Patrick-9936/termux-android4-test --exit-status
```

Inputs:

| Input | Default | Meaning |
|---|---|---|
| `apk_url` | v0.4 release asset | APK to download, install and test (debuggable, armv7) |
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
  -f apk_url='https://github.com/Patrick-9936/termux-app-android4/releases/download/android4-v0.4/termux-app_0.118.3-android4.2.2_armeabi-v7a-debug.apk'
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
- ELFs with `.symtab` (all 135 in v0.4) are scanned per FUNC symbol in declared
  ARM/Thumb mode, splitting out `$d` mapping-symbol data ranges, so literal
  pools and linker ARM veneers are not misdecoded as code;
- stripped ELFs (`libtermux.so`) use `.ARM.exidx`-bounded CFG walks in both
  ARM and Thumb modes with Capstone `disasm_lite` + NEON-group verification.

On v0.4 all checks pass (`135 ARM ELFs scanned, 0 NEON instructions`); on
v0.3 it fails `libtermux-no-neon` (6) and `bootstrap-elf-no-neon` (1064 hits
across 14 ELFs).

## Run the device smoke test on the SM-T110

The script checks SDK 17/armv7, env and `LD_PRELOAD`, prefix writability/layout,
`bash`/`login`/`apt`/`dpkg`/`pkg`/`curl`/`sh`/`tput`/`dpkg --audit`, bundled
`nano`/`unzip`/`busybox`/`patch`, HTTPS to the APT repo, `apt update`,
`pkg install -y ncurses-utils`, and runs `tput`/`infocmp`. It uses
`/system/bin/sleep` and a shell timeout wrapper instead of the broken v0.4
coreutils `sleep`/`timeout`. Reports go to `$HOME/termux-smoke-<timestamp>.txt`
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

# termux-android4-test

Smoke-test harness for the Termux Android 4.2.2 (API 17) port
(`Patrick-9936/termux-app-android4`). It contains three independent checks:

1. **Emulator smoke test** (`.github/workflows/emulator-smoke.yml`) — boots a real
   API 17 `armeabi-v7a` emulator on a GitHub-hosted `ubuntu-latest` runner,
   installs any APK URL you give it, launches Termux, and exercises the prefix.
2. **Static APK smoke test** (`.github/workflows/static-apk-smoke.yml`) — fast,
   no emulator; audits APK metadata, embedded bootstrap, and disassembles
   `libtermux.so` for illegal NEON instructions on non-NEON ARMv7 targets.
3. **Device smoke test** (`scripts/device-smoke-test.sh`) — run inside Termux on
   the real Samsung SM-T110 (or via `run-as`/adb); saves an ASCII report to
   `/sdcard/Download/termux-smoke.txt`.

## Current status (android4-v0.2 / android4-v0.3)

The API 17 emulator itself works well under software TCG: it boots in **~51 s**
on `ubuntu-latest` with no KVM, `adb root` succeeds, the APK installs, and
`run-as com.termux` works.

**The current blocker is in the APK, not the harness:** `libtermux.so` uses
NEON instructions on the API 17 emulator, which has no usable NEON unit.

- Guest `/proc/cpuinfo`: `swp half thumb fastmult vfp edsp vfpv3 tls vfpv4
  idiva idivt vfpd32 evtstrm` — **no `neon`**.
- Probe binaries in `scripts/`: `vfp-probe.armv7` prints `VFP_OK`, while both
  `neon-probe.armv7` (ARM mode) and `neon-probe-thumb.armv7` (Thumb-2 mode) die
  with `Illegal instruction` (SIGILL). Emulator CPU/kernel probes are run by
  `.github/workflows/emulator-neon-probe.yml`; results are summarised below.
- `lib/armeabi-v7a/libtermux.so` in both `android4-v0.2` and `android4-v0.3`
  contains **6 NEON instructions** in the `fill_stat()` helper called by
  `OsCompat.nativeStat` (`vld1.32`, `vmovl.u32`, `vld1.32`, `vst1.64`,
  `vmovl.s32`, `vst1.64`, first at file offset `0x167c`).
- Termux therefore aborts during bootstrap in a background thread with
  `SIGILL (ILL_ILLOPC)` at `/data/app-lib/com.termux-1/libtermux.so+0x167c`,
  before any prefix files are extracted. A sticky `TermuxService` process may
  be restarted afterwards, which is why process-alive checks alone are
  misleading; the harness now detects tombstones directly.

Why it happens: NDK r22b clang defaults `armv7a-linux-androideabi` to
`+neon +d32`; at `-Os` it auto-vectorises the zero-initialised `jlong values[13]`
array in `terminal-emulator/src/main/jni/compat.c` into NEON stores. The linked
ELF attributes still say `VFPv3-D16` (no NEON tag), so the library looks
non-NEON on paper while containing NEON code. This also breaks any real ARMv7
device without NEON (e.g. Tegra 2), even though the SM-T110's CPU has NEON.

**Fix in `termux-app-android4`:** force a non-NEON FPU for `libtermux.so`, e.g.
in `terminal-emulator/build.gradle` add to the `externalNativeBuild.ndkBuild`
`cFlags`:

```groovy
cFlags "...", "-mfpu=vfpv3-d16", "-fno-vectorize", "-fno-slp-vectorize"
```

Rebuild, then run `static-apk-smoke.yml` (or `python3 scripts/static-apk-smoke.py
app.apk`) — it now fails on `libtermux-no-neon` and will pass once no NEON
instructions remain. After that, dispatch the emulator workflow with the new
APK URL.

Note: the API 17 image's legacy `kernel-qemu` (3.4.67) is rejected by the pinned
emulator 34 QEMU2 backend ("minimum kernel version 3.10+"), and API 22/23 images
only ship `kernel-qemu`; `-qemu -cpu max` and `-qemu -cpu cortex-a9/a8` do not
produce a working NEON-enabled API 17 guest. See probe results below.

### Emulator NEON probe results (`emulator-neon-probe.yml`, run 51416158002)

| Variant | Boot | VFP | NEON ARM | NEON Thumb |
|---|---|---|---|---|
| default (`-cpu cortex-a15`, `kernel-ranchu`) | ok (44 s) | VFP_OK | SIGILL | SIGILL |
| `-qemu -cpu max` | ok (45 s) | VFP_OK | SIGILL | SIGILL |
| `-qemu -cpu cortex-a9` | fail (no adb, 153 s) | — | — | — |
| `-qemu -cpu cortex-a8` | fail (no adb, 153 s) | — | — | — |
| `-kernel kernel-qemu` (3.4.67) | fail immediately (backend requires ≥3.10) | — | — | — |

Full logs/artifacts: GitHub Actions artifact `api17-neon-probe-51416158002`.

## Run the emulator test

```sh
# android4-v0.2 (workflow default)
gh workflow run emulator-smoke.yml -R Patrick-9936/termux-android4-test

# latest android4-v0.3
gh workflow run emulator-smoke.yml -R Patrick-9936/termux-android4-test \
  -f apk_url='https://github.com/Patrick-9936/termux-app-android4/releases/download/android4-v0.3/termux-app_0.118.3-android4.2.2_armeabi-v7a-debug.apk'

gh run list -R Patrick-9936/termux-android4-test --workflow emulator-smoke.yml -L 3
gh run watch <run-id> -R Patrick-9936/termux-android4-test --exit-status
```

Inputs:

| Input | Default | Meaning |
|---|---|---|
| `apk_url` | v0.2 release asset | APK to download, install and test (debuggable, armv7) |
| `boot_timeout_seconds` | `2700` | Max wait for `sys.boot_completed=1` (actual boot is ~51 s) |
| `bootstrap_timeout_seconds` | `900` | Hard max wait for embedded bootstrap extraction |
| `bootstrap_stall_seconds` | `240` | Fail early if no prefix appears and process is dead/service-only |
| `require_network_tests` | `true` | Fail unless `apt update` and `pkg install -y ncurses-utils` succeed in the guest |
| `emulator_cores` | `2` | Cores passed to the emulator |

The workflow installs Android cmdline-tools, `platform-tools`,
`platforms;android-17`, `system-images;android-17;default;armeabi-v7a` (rev 6),
and **emulator 34.1.19** (build 11525734, SHA-256 pinned) because newer emulators
removed 32-bit ARM guest support. It creates a cold-boot AVD (1024 MB RAM, 2 GB
data, `swiftshader_indirect`, no audio/camera/SD), boots with `-no-accel`,
enables `adb root`, captures `/proc/cpuinfo` and runs the VFP/NEON probes,
installs the APK, launches `com.termux/.app.TermuxActivity`, polls with an
explicit stdout marker (API 17 `adb shell` does **not** propagate remote exit
codes), watches for tombstones and `$HOME/crash_log.md`, then runs
`scripts/device-smoke-test.sh` inside the prefix via
`scripts/emulator-prefix-wrapper.sh` and collects artifacts even on failure.

Artifacts uploaded per run (`api17-emulator-smoke-<run_id>`): `summary.md`,
`results.tsv`, `emulator.log`, `am-start.log`, `install-host.log`, `cpuinfo.txt`,
`neon-probe-{arm,thumb}.txt`, `prefix-smoke.log`, `ps.txt`, `activity-top.txt`,
`diag/` (tombstone, crash log, dropbox entries, ANR traces if any, `dmesg`,
guest `logcat`), `screenshot.png`, and logcat captures.

## Run the static APK audit

```sh
gh workflow run static-apk-smoke.yml -R Patrick-9936/termux-android4-test \
  -f apk_url='https://github.com/Patrick-9936/termux-app-android4/releases/download/android4-v0.3/termux-app_0.118.3-android4.2.2_armeabi-v7a-debug.apk'
```

Locally (Python 3, `capstone`, and `aapt2` in PATH or `--aapt2`):

```sh
python3 scripts/static-apk-smoke.py termux.apk --out artifacts/static
```

It checks: SHA-256 and ZIP CRC; ABI layout (`armeabi-v7a` only); `classes*.dex`;
via `aapt2` — package `com.termux`, `minSdkVersion=17`, targetSdk, debuggable,
launchable `com.termux.app.TermuxActivity`, `native-code: armeabi-v7a`,
`TermuxApplication`, `extractNativeLibs=true`; key classes in dex (MultiDex,
Application, Activity, Installer, OsCompat); `libtermux.so` ELF32 ARM +
`android_api=17` note + `.ARM.exidx`-bounded Capstone CFG walk for NEON
instructions; `libtermux-bootstrap.so` ELF + embedded zip (1779 entries in v0.2,
1880 in v0.3): required files, `bin/sh -> dash` symlink, valid `SYMLINKS.txt`
lines, ARM ELF `bash`/`dash`/`libandroid-compat.so`/`libtermux-exec-ld-preload.so`,
`bin/login` script, and the trusted APT source URL. On v0.2/v0.3 the only
failing check is `libtermux-no-neon` (expected until the APK is rebuilt without
NEON).

## Run the device smoke test on the SM-T110

The script runs inside Termux, checks SDK 17 / armv7, env and `LD_PRELOAD`
(`libandroid-compat.so`, `libtermux-exec-ld-preload.so`), prefix writability,
layout, executability and versions of `bash`, `login`, `apt`, `dpkg`, `pkg`,
`curl`, `sh`, `tput`, `dpkg --audit`, HTTPS access to the APT repo, `apt update`,
`pkg install -y ncurses-utils`, and runs `tput`/`infocmp`. It writes a timestamped
report to `$HOME/termux-smoke-YYYYMMDD-HHMMSS.txt` and an ASCII-only copy (bytes
`0x09,0x0a,0x0d,0x20-0x7e` only) to **`/sdcard/Download/termux-smoke.txt`**
(override with `--export-dir DIR`, or disable with `--no-export`).

Option 1 — inside a normal Termux terminal on the tablet (copy the script over or
`curl` it from the repo):

```sh
bash ~/device-smoke-test.sh
# offline / no network:
bash ~/device-smoke-test.sh --optional-network
# installed package check only, skip network:
bash ~/device-smoke-test.sh --skip-network
```

Option 2 — from a host with adb (if the tablet is rooted or the build debuggable):

```sh
adb push scripts/device-smoke-test.sh /data/local/tmp/device-smoke-test.sh
adb shell "run-as com.termux sh -c 'export PREFIX=/data/data/com.termux/files/usr HOME=/data/data/com.termux/files/home PATH=\$PREFIX/bin:\$PATH LD_LIBRARY_PATH=\$PREFIX/lib LD_PRELOAD=\$PREFIX/lib/libandroid-compat.so:\$PREFIX/lib/libtermux-exec-ld-preload.so TMPDIR=\$PREFIX/tmp; exec \$PREFIX/bin/bash /data/local/tmp/device-smoke-test.sh'"
```

Then pull the report:

```sh
adb pull /sdcard/Download/termux-smoke.txt
```

Flags: `--package NAME` (default `ncurses-utils`), `--require-network` (default),
`--optional-network`, `--skip-network`, `--report-dir DIR`, `--export-dir DIR`,
`--no-export`.

## Files

| File | Purpose |
|---|---|
| `.github/workflows/emulator-smoke.yml` | Manual API 17 emulator workflow taking `apk_url`, timeouts, stall limit, network/cores inputs |
| `.github/workflows/static-apk-smoke.yml` | Manual static APK workflow (aapt2 + Python + Capstone, no emulator) |
| `.github/workflows/emulator-neon-probe.yml` | Manual diagnostic: probes emulator CPU/kernel variants for VFP/NEON support |
| `scripts/setup-sdk.sh` | Installs SDK cmdline-tools, API 17 platform/image, pinned emulator 34.1.19 |
| `scripts/install-host-deps.sh` | Installs host libraries for the emulator; reports `/dev/kvm` |
| `scripts/run-emulator-smoke.sh` | AVD setup, emulator launch, root, probes, install, bootstrap poll, tombstone/crash capture, prefix smoke, artifacts |
| `scripts/emulator-prefix-wrapper.sh` | POSIX-sh (API 17 mksh compatible) wrapper that exports login-like env and execs prefix bash |
| `scripts/device-smoke-test.sh` | Device-side smoke test; saves report + ASCII `/sdcard/Download/termux-smoke.txt` |
| `scripts/static-apk-smoke.py` | Static APK/bootstrap/NEON audit |
| `scripts/probe-emulator-variants.sh` | CPU/kernel variant probe driver |
| `scripts/vfp-probe.armv7`, `scripts/neon-probe*.armv7` | Tiny static ARM/Thumb probe executables (VFP/NEON) |

## Notes and limits

- Software TCG boot is ~51 s on `ubuntu-latest`; the job timeout is 300 min.
- The API 17 ARM image has **no `/dev/log/main`**, so `adb logcat` fails with
  `Unable to open log device '/dev/log/main'`. Crash evidence is collected from
  `/data/tombstones` (after `adb root`), `/data/system/dropbox`, and Termux's
  `$HOME/crash_log.md`; the harness saves these under `artifacts/diag/`.
- API 17 `adb shell` returns exit code 0 regardless of the remote command's
  status; the harness checks explicit stdout markers instead.
- `/sdcard/Download` is not writable on the emulator when no SD card/emulated
  storage is mounted; the device script then reports a WARN and still keeps the
  `$HOME` report.
- Release builds without `debuggable` cannot use `run-as`; the emulator workflow
  is intended for the debug APK assets.
- Artifacts are kept for 14 days on GitHub.

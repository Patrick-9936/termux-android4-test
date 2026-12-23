#!/usr/bin/env python3
"""Static API 17 / armv7 smoke checks for a Termux Android 4.2.2 APK.

Runs on the host without booting an emulator:
  * APK SHA-256, ZIP integrity, ABI layout, classes*.dex presence
  * AndroidManifest metadata via aapt2 (package, versions, minSdk, debuggable,
    launchable activity, native-code ABI, application class)
  * libtermux.so ELF checks and a Capstone NEON-instruction audit (API 17 ARM
    emulator images expose no NEON and SIGILL on NEON opcodes; so does any
    non-NEON ARMv7 device)
  * embedded bootstrap zip inside libtermux-bootstrap.so: required files,
    SYMLINKS.txt validity, ELF headers of bash/libandroid-compat, apt sources
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import zipfile

RESULTS = []
FAILED = 0


def record(status, check, detail=""):
    global FAILED
    detail = str(detail).replace("\t", " ").replace("\n", " ").replace("\r", " ")
    RESULTS.append((status, check, detail))
    print(f"[{status}] {check} - {detail}" if detail else f"[{status}] {check}")
    if status == "FAIL":
        FAILED += 1


def elf_info(data):
    if len(data) < 52 or data[:4] != b"\x7fELF":
        return None
    ei_class, ei_data = data[4], data[5]
    if ei_class != 1 or ei_data != 1:
        return {"class": ei_class, "data": ei_data, "machine": None}
    (e_type, e_machine, e_version, e_entry, e_phoff, e_shoff, e_flags,
     e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from(
        "<HHIIIIIHHHHHH", data, 16)
    info = {
        "class": 1, "data": 1, "type": e_type, "machine": e_machine,
        "entry": e_entry, "phoff": e_phoff, "shoff": e_shoff,
        "phentsize": e_phentsize, "phnum": e_phnum,
        "shentsize": e_shentsize, "shnum": e_shnum, "shstrndx": e_shstrndx,
        "sections": [], "symbols": [], "android_api": None, "android_ndk": None,
    }
    secs = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        if off + 40 > len(data):
            break
        (sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size, sh_link,
         sh_info, sh_addralign, sh_entsize) = struct.unpack_from("<IIIIIIIIII", data, off)
        secs.append({"name_off": sh_name, "type": sh_type, "flags": sh_flags,
                     "addr": sh_addr, "offset": sh_offset, "size": sh_size,
                     "link": sh_link, "info": sh_info, "entsize": sh_entsize})
    shstr = b""
    if 0 <= e_shstrndx < len(secs):
        s = secs[e_shstrndx]
        shstr = data[s["offset"]:s["offset"] + s["size"]]
    for s in secs:
        end = shstr.find(b"\x00", s["name_off"])
        s["name"] = shstr[s["name_off"]:end].decode("latin1") if end >= 0 else ""
    info["sections"] = secs
    for s in secs:
        if s["name"] == ".note.android.ident":
            blob = data[s["offset"]:s["offset"] + s["size"]]
            m = re.search(rb"Android\x00", blob)
            if m:
                rest = blob[m.end():]
                if len(rest) >= 8:
                    api = struct.unpack_from("<I", rest, 0)[0]
                    ndk = rest[4:16].split(b"\x00")[0].decode("latin1", "replace")
                    info["android_api"] = api
                    info["android_ndk"] = ndk
        if s["name"] == ".symtab":
            entsize = s["entsize"] or 16
            strtab = secs[s["link"]] if 0 <= s["link"] < len(secs) else None
            strs = data[strtab["offset"]:strtab["offset"] + strtab["size"]] if strtab else b""
            n = s["size"] // entsize
            for i in range(n):
                off = s["offset"] + i * entsize
                if off + 16 > len(data):
                    break
                st_name, st_value, st_size, st_info, st_other, st_shndx = struct.unpack_from("<IIIBBH", data, off)
                if st_name < len(strs):
                    e = strs.find(b"\x00", st_name)
                    nm = strs[st_name:e].decode("latin1", "replace")
                else:
                    nm = ""
                info["symbols"].append({"name": nm, "value": st_value, "size": st_size,
                                        "type": st_info & 0xf, "bind": st_info >> 4,
                                        "shndx": st_shndx})
    return info


def section_for_addr(info, addr):
    for s in info["sections"]:
        if s["addr"] and s["addr"] <= addr < s["addr"] + s["size"] and s["type"] != 8:
            return s
    return None


def _prel31(w, offset):
    v = w & 0x7fffffff
    if w & 0x40000000:
        v -= 0x80000000
    return (offset + v) & 0xffffffff


def _exidx_functions(data, info):
    ex = next((s for s in info["sections"] if s["name"] == ".ARM.exidx"), None)
    text = next((s for s in info["sections"] if s["name"] == ".text"), None)
    if not ex or not text or ex["size"] < 8:
        return None, None
    starts = set()
    for i in range(0, ex["size"] - 7, 8):
        w0, _w1 = struct.unpack_from("<II", data, ex["offset"] + i)
        a = _prel31(w0, ex["addr"] + i)
        if text["addr"] <= a < text["addr"] + text["size"]:
            starts.add(a)
    starts = sorted(starts)
    if not starts:
        return None, None
    return starts, text


def _walk_function(cs, data, text, start, end, thumb):
    """Reachable-instruction walk within [start, end); returns (score, neon_hits)."""
    md = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB if thumb else cs.CS_MODE_ARM)
    md.detail = True
    work = [start]
    seen = set()
    insn_count = 0
    terminated = False
    had_invalid = False
    hits = []
    tbase = text["offset"] - text["addr"]
    while work:
        pc = work.pop()
        while start <= pc < end and pc not in seen:
            seen.add(pc)
            off = pc + tbase
            if off < 0 or off >= len(data):
                had_invalid = True
                break
            ins = next(md.disasm(data[off:off + 4] if not thumb else data[off:off + 4], pc, count=1), None)
            if ins is None or ins.id == 0:
                had_invalid = True
                break
            insn_count += 1
            gnames = [ins.group_name(g) for g in ins.groups or []]
            if "neon" in gnames:
                hits.append((ins.address, ins.mnemonic + " " + ins.op_str))
            is_jump = ins.group(cs.CS_GRP_JUMP)
            is_call = ins.group(cs.CS_GRP_CALL)
            is_ret = ins.group(cs.CS_GRP_RET)
            mn = ins.mnemonic
            ops = ins.op_str
            if is_ret or (mn.startswith("pop") and "pc" in ops) or mn == "bx" or \
               (mn.startswith("mov") and "pc" in ops) or \
               (mn.startswith("ldr") and ops.strip().split(",")[-1].strip() == "pc"):
                terminated = True
                break
            if is_call:
                for op in ins.operands:
                    if op.type == cs.arm.ARM_OP_IMM:
                        tgt = op.imm & 0xffffffff
                        if start <= tgt < end and tgt not in seen:
                            work.append(tgt)
                pc += ins.size
                continue
            if is_jump:
                tgt = None
                for op in ins.operands:
                    if op.type == cs.arm.ARM_OP_IMM:
                        tgt = op.imm & 0xffffffff
                # Determine whether the branch is unconditional.
                uncond = mn in ("b", "b.w", "bal")
                if tgt is not None and start <= tgt < end and tgt not in seen:
                    work.append(tgt)
                if uncond:
                    terminated = True
                    break
                pc += ins.size
                continue
            pc += ins.size
        else:
            if pc >= end:
                terminated = False
    score = insn_count * 4 + (300 if terminated else 0) + (100 if not had_invalid else 0)
    return score, hits


def _mapping_segments(info, text):
    """Return [(addr, end, mode)] from $a/$t/$d mapping symbols in .text."""
    lo, hi = text["addr"], text["addr"] + text["size"]
    pts = {}
    for sym in info["symbols"]:
        nm = sym["name"]
        if nm in ("$a", "$t", "$d") or nm.startswith(("$a.", "$t.", "$d.")):
            addr = sym["value"] & ~1
            if lo <= addr < hi:
                pts[addr] = nm[1]
    if not pts:
        return None
    addrs = sorted(pts)
    if addrs[0] > lo:
        pts[lo] = "t"
        addrs = [lo] + addrs
    segs = []
    for i, a in enumerate(addrs):
        end = addrs[i + 1] if i + 1 < len(addrs) else hi
        if end > a:
            segs.append((a, end, pts[a]))
    return segs


def _scan_segment(cs, data, text, start, end, mode_char):
    """Linear-scan a mapped Thumb/ARM code segment without skipdata. Stops at
    the first undecodable instruction (linker veneers/inline data), so embedded
    ARM veneers or literal pools are not misdecoded as Thumb NEON."""
    if mode_char == "d":
        return 0, []
    mode = cs.CS_MODE_THUMB if mode_char == "t" else cs.CS_MODE_ARM
    md = cs.Cs(cs.CS_ARCH_ARM, mode)
    off = text["offset"] + (start - text["addr"])
    code = data[off:off + (end - start)]
    hits = []
    count = 0
    md_detail = None
    for addr, size, mn, ops in md.disasm_lite(code, start):
        count += 1
        if not mn.startswith("v"):
            continue
        if md_detail is None:
            md_detail = cs.Cs(cs.CS_ARCH_ARM, mode)
            md_detail.detail = True
        rel = addr - start
        single = next(md_detail.disasm(code[rel:rel + size], addr, count=1), None)
        if single is None:
            continue
        try:
            gnames = [single.group_name(g) for g in single.groups or []]
        except Exception:
            continue
        if "neon" in gnames:
            hits.append((addr, mn + " " + ops))
    return count, hits


def _scan_code_range(cs, data, text, start, end, thumb, md_cache):
    """Linear disasm_lite scan of [start, end); only 'v*' mnemonics are
    re-decoded with detail to test the Capstone NEON group."""
    mode = cs.CS_MODE_THUMB if thumb else cs.CS_MODE_ARM
    pair = md_cache.get(mode)
    if pair is None:
        md_lite = cs.Cs(cs.CS_ARCH_ARM, mode)
        md_det = cs.Cs(cs.CS_ARCH_ARM, mode)
        md_det.detail = True
        pair = (md_lite, md_det)
        md_cache[mode] = pair
    md_lite, md_det = pair
    off = text["offset"] + (start - text["addr"])
    code = data[off:off + (end - start)]
    hits = []
    for addr, size, mn, ops in md_lite.disasm_lite(code, start):
        if not mn.startswith("v"):
            continue
        rel = addr - start
        single = next(md_det.disasm(code[rel:rel + size], addr, count=1), None)
        if single is None:
            continue
        try:
            gnames = [single.group_name(g) for g in single.groups or []]
        except Exception:
            continue
        if "neon" in gnames:
            hits.append((addr, mn + " " + ops))
    return hits


def audit_neon(data, info):
    """Collect NEON-group instructions from executable code without decoding
    data as code.

    ELFs with .symtab (bootstrap binaries): scan each FUNC symbol's byte range
    in its declared ARM/Thumb mode, splitting out $d mapping-symbol data ranges
    (literal pools). This avoids misdecoding literal pools and linker ARM
    veneers embedded in Thumb code.
    Stripped ELFs (libtermux.so): fall back to .ARM.exidx-bounded CFG walks in
    both ARM and Thumb modes."""
    try:
        import capstone as cs
    except Exception:
        return None, "capstone module not installed"
    text = next((s for s in info["sections"] if s["name"] == ".text"), None)
    if not text:
        return None, "no .text section"
    lo, hi = text["addr"], text["addr"] + text["size"]
    segs = _mapping_segments(info, text) or []
    dranges = sorted((a, b) for a, b, m in segs if m == "d")
    funcs = {}
    for sym in info["symbols"]:
        if sym["type"] != 2 or sym["size"] == 0 or sym["shndx"] == 0:
            continue
        st = sym["value"] & ~1
        if not (lo <= st < hi):
            continue
        en = min(st + sym["size"], hi)
        funcs[(st, en, bool(sym["value"] & 1))] = sym["name"]
    if funcs:
        md_cache = {}
        hits = []
        for (st, en, thumb) in sorted(funcs):
            cur = st
            pieces = []
            for a, b in dranges:
                if b <= cur or a >= en:
                    continue
                if a > cur:
                    pieces.append((cur, min(a, en)))
                cur = max(cur, b)
                if cur >= en:
                    break
            if cur < en:
                pieces.append((cur, en))
            for a, b in pieces:
                for addr, text_ins in _scan_code_range(cs, data, text, a, b, thumb, md_cache):
                    hits.append((f"sub_{addr:x}", addr, text_ins))
        hits.sort(key=lambda h: h[1])
        return hits, None
    starts, text2 = _exidx_functions(data, info)
    if not starts:
        return None, "no FUNC symbols and no .ARM.exidx/.text to bound disassembly"
    hits = []
    for idx, fn in enumerate(starts):
        end = starts[idx + 1] if idx + 1 < len(starts) else text2["addr"] + text2["size"]
        arm_score, arm_hits = _walk_function(cs, data, text2, fn, end, thumb=False)
        th_score, th_hits = _walk_function(cs, data, text2, fn, end, thumb=True)
        chosen = arm_hits if arm_score > th_score else th_hits
        for addr, text_ins in chosen:
            hits.append((f"sub_{addr:x}", addr, text_ins))
    hits.sort(key=lambda h: h[1])
    return hits, None


def scan_bootstrap_elves(bz, bnames, out):
    """Mapping-aware NEON audit of every ELF inside the embedded bootstrap zip."""
    scan_count = 0
    all_hits = []
    skipped = []
    audit_lines = []
    for n in bnames:
        if n.endswith("/"):
            continue
        try:
            with bz.open(n) as f:
                if f.read(4) != b"\x7fELF":
                    continue
            data = bz.read(n)
        except Exception:
            continue
        info = elf_info(data)
        if not info or info.get("machine") != 40:
            skipped.append((n, "not ELF32 ARM"))
            continue
        hits, err = audit_neon(data, info)
        if err:
            skipped.append((n, err))
            audit_lines.append(f"SKIP\t{n}\t{err}")
            continue
        scan_count += 1
        if hits:
            all_hits.append((n, hits))
            audit_lines.append(f"FAIL\t{n}\t{len(hits)} NEON hits\t" +
                               "; ".join(f"0x{a:x}: {t}" for _nm, a, t in hits[:4]))
        else:
            audit_lines.append(f"PASS\t{n}\t0 NEON")
    open(os.path.join(out, "bootstrap-neon-audit.txt"), "w").write("\n".join(audit_lines) + "\n")
    return scan_count, all_hits, skipped


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("apk")
    ap.add_argument("--out", default="artifacts/static")
    ap.add_argument("--aapt2", default=os.environ.get("AAPT2") or shutil.which("aapt2") or "aapt2")
    args = ap.parse_args()
    out = args.out
    os.makedirs(out, exist_ok=True)

    apk = args.apk
    if not os.path.isfile(apk):
        record("FAIL", "apk-exists", "file not found: " + apk)
        write_summary(out, apk, "", "")
        return 1
    data = open(apk, "rb").read()
    size = len(data)
    sha = hashlib.sha256(data).hexdigest()
    open(os.path.join(out, "apk-sha256.txt"), "w").write(f"{sha}  {os.path.basename(apk)} ({size} bytes)\n")
    record("PASS", "apk-sha256", f"{size} bytes, sha256={sha}")

    try:
        zf = zipfile.ZipFile(apk)
        bad = zf.testzip()
        names = zf.namelist()
        if bad:
            record("FAIL", "apk-zip-integrity", f"corrupt entry: {bad}")
        else:
            record("PASS", "apk-zip-integrity", f"{len(names)} entries, CRC ok")
        open(os.path.join(out, "apk-contents.txt"), "w").write("\n".join(names) + "\n")
    except Exception as e:
        record("FAIL", "apk-zip-integrity", f"{type(e).__name__}: {e}")
        write_summary(out, apk, sha, size)
        return 1

    abis = sorted({n.split("/")[1] for n in names if n.startswith("lib/") and n.count("/") >= 2})
    if abis == ["armeabi-v7a"]:
        record("PASS", "apk-abi-layout", "armeabi-v7a only")
    else:
        record("FAIL", "apk-abi-layout", f"ABIs present: {abis}")
    dexes = sorted(n for n in names if re.fullmatch(r"classes\d*\.dex", n))
    if dexes and "classes.dex" in dexes:
        record("PASS", "apk-dex-files", ", ".join(dexes))
    else:
        record("FAIL", "apk-dex-files", f"unexpected dex entries: {dexes}")
    for req in ("AndroidManifest.xml", "resources.arsc"):
        if req in names:
            record("PASS", "apk-entry-" + req.replace(".", "-"), "present")
        else:
            record("FAIL", "apk-entry-" + req.replace(".", "-"), "missing")

    # --- aapt2 metadata ---
    aapt2 = args.aapt2
    badging = ""
    xmltree = ""
    if shutil.which(aapt2) or os.path.isfile(aapt2):
        r = subprocess.run([aapt2, "dump", "badging", apk], capture_output=True, text=True, errors="replace")
        badging = r.stdout or ""
        open(os.path.join(out, "aapt2-badging.txt"), "w").write(badging[:200000])
        r2 = subprocess.run([aapt2, "dump", "xmltree", apk, "--file", "AndroidManifest.xml"],
                            capture_output=True, text=True, errors="replace")
        xmltree = r2.stdout or ""
        open(os.path.join(out, "aapt2-manifest.xmltree.txt"), "w").write(xmltree[:300000])
    else:
        record("WARN", "aapt2", f"not found ({aapt2}); skipping manifest metadata checks")

    if badging:
        m = re.search(r"package: name='([^']+)' versionCode='([^']+)' versionName='([^']+)'", badging)
        if m and m.group(1) == "com.termux":
            record("PASS", "apk-package", f"{m.group(1)} versionName={m.group(3)} versionCode={m.group(2)}")
        else:
            record("FAIL", "apk-package", "package line not com.termux or missing")
        m = re.search(r"(?:minSdkVersion|sdkVersion):'(\d+)'", badging)
        if m and m.group(1) == "17":
            record("PASS", "apk-min-sdk", "minSdkVersion=17")
        else:
            record("FAIL", "apk-min-sdk", f"minSdkVersion={m.group(1) if m else 'missing'} (expected 17)")
        m = re.search(r"targetSdkVersion:'(\d+)'", badging)
        record("INFO", "apk-target-sdk", f"targetSdkVersion={m.group(1) if m else 'missing'}")
        m = re.search(r"native-code: '([^']*)'", badging)
        if m and m.group(1) == "armeabi-v7a":
            record("PASS", "apk-native-code", "armeabi-v7a")
        else:
            record("FAIL", "apk-native-code", f"native-code={m.group(1) if m else 'missing'}")
        m = re.search(r"launchable-activity: name='([^']+)'", badging)
        if m and m.group(1) == "com.termux.app.TermuxActivity":
            record("PASS", "apk-launchable-activity", m.group(1))
        else:
            record("FAIL", "apk-launchable-activity", f"{m.group(1) if m else 'missing'}")
        if "application-debuggable" in badging or "DEBUGGABLE" in badging:
            record("PASS", "apk-debuggable", "debuggable flag present")
        else:
            record("WARN", "apk-debuggable", "debuggable flag not seen in badging output")
        if re.search(r"application: label='Termux'", badging):
            record("INFO", "apk-label", "Termux")
    if xmltree:
        if re.search(r'android:name\(0x01010003\)="com\.termux\.app\.TermuxApplication"', xmltree):
            record("PASS", "apk-application-class", "com.termux.app.TermuxApplication")
        else:
            record("FAIL", "apk-application-class", "com.termux.app.TermuxApplication not found in manifest")
        if re.search(r"extractNativeLibs\(0x010104ea\)=true", xmltree):
            record("PASS", "apk-extract-native-libs", "extractNativeLibs=true")
        else:
            record("WARN", "apk-extract-native-libs", "extractNativeLibs=true not seen")

    # --- main dex contains launcher/application/multidex classes ---
    all_dex = b"".join(zf.read(n) for n in dexes if n in names)
    for label, token in [
        ("dex-multidex", b"Landroidx/multidex/MultiDex;"),
        ("dex-application", b"Lcom/termux/app/TermuxApplication;"),
        ("dex-activity", b"Lcom/termux/app/TermuxActivity;"),
        ("dex-installer", b"Lcom/termux/app/TermuxInstaller;"),
        ("dex-oscompat", b"Lcom/termux/terminal/OsCompat;"),
    ]:
        if token in all_dex:
            record("PASS", label, token.decode())
        else:
            record("FAIL", label, f"missing {token.decode()}")

    # --- libtermux.so ---
    lt_name = "lib/armeabi-v7a/libtermux.so"
    if lt_name in names:
        lt = zf.read(lt_name)
        open(os.path.join(out, "libtermux.so"), "wb").write(lt)
        info = elf_info(lt)
        if info and info.get("machine") == 40 and info.get("type") == 3:
            record("PASS", "libtermux-elf", f"ELF32 ARM shared object, android_api={info.get('android_api')}, ndk={info.get('android_ndk')}")
        else:
            record("FAIL", "libtermux-elf", f"unexpected ELF: {info and {k: info[k] for k in ('machine','type','android_api')}}")
        api = info.get("android_api") if info else None
        if api == 17:
            record("PASS", "libtermux-min-api", "ELF note android_api=17")
        elif api is not None and api <= 17:
            record("PASS", "libtermux-min-api", f"ELF note android_api={api} (<=17)")
        else:
            record("FAIL", "libtermux-min-api", f"ELF note android_api={api} (expected <=17)")
        hits, err = audit_neon(lt, info) if info else (None, "bad ELF")
        if err:
            record("WARN", "libtermux-no-neon", f"NEON audit skipped: {err}")
        elif hits:
            sample = "; ".join(f"{n}@0x{a:04x}: {t}" for n, a, t in hits[:5])
            open(os.path.join(out, "libtermux-neon.txt"), "w").write("\n".join(
                f"{n}\t0x{a:08x}\t{t}" for n, a, t in hits) + "\n")
            record("FAIL", "libtermux-no-neon",
                   f"{len(hits)} NEON instructions found in armeabi-v7a libtermux.so (SIGILL on API 17 emulator / non-NEON ARMv7): {sample}")
        else:
            record("PASS", "libtermux-no-neon", "no NEON instructions found in executable code")
    else:
        record("FAIL", "libtermux-elf", f"{lt_name} missing from APK")

    # --- libtermux-bootstrap.so embedded zip ---
    bs_name = "lib/armeabi-v7a/libtermux-bootstrap.so"
    if bs_name in names:
        bs = zf.read(bs_name)
        binfo = elf_info(bs)
        if binfo and binfo.get("machine") == 40 and binfo.get("type") == 3:
            record("PASS", "bootstrap-elf", f"ELF32 ARM shared object ({len(bs)} bytes), android_api={binfo.get('android_api')}")
        else:
            record("FAIL", "bootstrap-elf", "libtermux-bootstrap.so is not an ELF32 ARM shared object")
        bs_path = os.path.join(out, "libtermux-bootstrap.so")
        open(bs_path, "wb").write(bs)
        try:
            bz = zipfile.ZipFile(bs_path)
            bnames = bz.namelist()
            open(os.path.join(out, "bootstrap-contents.txt"), "w").write("\n".join(bnames) + "\n")
            record("PASS", "bootstrap-zip", f"{len(bnames)} entries")
            required = [
                "bin/bash", "bin/login", "bin/apt", "bin/apt-get", "bin/dpkg", "bin/pkg",
                "bin/curl", "lib/libandroid-compat.so",
                "lib/libtermux-exec-ld-preload.so", "etc/apt/sources.list",
                "etc/tls/cert.pem", "SYMLINKS.txt",
            ]
            symlink_links = set()
            symlink_pairs = {}
            if "SYMLINKS.txt" in bnames:
                txt = bz.read("SYMLINKS.txt").decode("utf-8", "replace")
                lines = [l for l in txt.splitlines() if l.strip()]
                bad = [l for l in lines if l.count("\u2190") != 1]
                if lines and not bad:
                    record("PASS", "bootstrap-symlinks", f"{len(lines)} symlink entries, all with one U+2190 arrow")
                    for l in lines:
                        tgt, lnk = l.split("\u2190")
                        lnk = re.sub(r"^\./", "", lnk.strip())
                        symlink_links.add(lnk)
                        symlink_pairs[lnk] = tgt.strip()
                else:
                    record("FAIL", "bootstrap-symlinks", f"{len(lines)} lines, {len(bad)} malformed: {bad[:2]}")
            else:
                record("FAIL", "bootstrap-symlinks", "SYMLINKS.txt missing")
            missing = [p for p in required if p not in bnames and p not in symlink_links]
            if missing:
                record("FAIL", "bootstrap-required-files", "missing: " + ", ".join(missing))
            else:
                record("PASS", "bootstrap-required-files", f"{len(required)} required entries present (bin/sh via symlink)")
            if "bin/sh" in symlink_links:
                record("PASS", "bootstrap-bin-sh-symlink", f"bin/sh -> {symlink_pairs.get('bin/sh')}")
            else:
                record("FAIL", "bootstrap-bin-sh-symlink", "bin/sh is neither an entry nor a SYMLINKS.txt link")
            for f in ("bin/bash", "bin/dash", "lib/libandroid-compat.so", "lib/libtermux-exec-ld-preload.so"):
                if f in bnames:
                    fi = elf_info(bz.read(f))
                    if fi and fi.get("machine") == 40:
                        record("PASS", "bootstrap-elf-" + f.replace("/", "-"), f"ARM ELF, android_api={fi.get('android_api')}")
                    else:
                        record("FAIL", "bootstrap-elf-" + f.replace("/", "-"), "not an ARM ELF")
            if "bin/login" in bnames:
                blob = bz.read("bin/login")
                if blob.startswith(b"#!"):
                    record("PASS", "bootstrap-login-script", "bin/login is a shell script: " + blob.split(b"\n", 1)[0].decode("latin1", "replace")[:80])
                else:
                    fi = elf_info(blob)
                    record("PASS" if fi and fi.get("machine") == 40 else "WARN",
                           "bootstrap-elf-bin-login", "ELF" if fi and fi.get("machine") == 40 else "not ELF/script")
            if "etc/apt/sources.list" in bnames:
                src = bz.read("etc/apt/sources.list").decode("utf-8", "replace")
                open(os.path.join(out, "bootstrap-sources.list"), "w").write(src)
                m = re.search(r"^deb\s+\[trusted=yes\]\s+(https?://\S+)\s+(\S+)\s+(\S+)", src, re.M)
                if m:
                    record("PASS", "bootstrap-apt-source", f"{m.group(1)} {m.group(2)} {m.group(3)}")
                else:
                    record("FAIL", "bootstrap-apt-source", "no trusted=yes deb line found")
            scan_count, all_hits, skipped = scan_bootstrap_elves(bz, bnames, out)
            if all_hits:
                total_hits = sum(len(h) for _, h in all_hits)
                sample = "; ".join(f"{n}: " + ", ".join(f"0x{a:x} {t}" for _nm, a, t in h[:2])
                                   for n, h in all_hits[:3])
                record("FAIL", "bootstrap-elf-no-neon",
                       f"{total_hits} NEON instructions across {len(all_hits)} bootstrap ELFs: {sample}")
            elif skipped:
                record("WARN", "bootstrap-elf-no-neon",
                       f"{scan_count} ARM ELFs scanned with 0 NEON; {len(skipped)} skipped: {skipped[:3]}")
            else:
                record("PASS", "bootstrap-elf-no-neon",
                       f"{scan_count} ARM ELFs scanned (mapping-aware), 0 NEON instructions")
            extra = [p for p in ("bin/busybox", "bin/nano", "bin/unzip", "bin/patch", "bin/curl", "bin/dpkg", "bin/apt")
                     if p in bnames]
            record("INFO", "bootstrap-tools", ", ".join(extra) + " present" if extra else "none of busybox/nano/unzip/patch")
            second = [n for n in bnames if "second-stage" in n or "bootstrap" in n and n.startswith("etc/")]
            record("INFO", "bootstrap-second-stage", ", ".join(second) if second else "not embedded (optional)")
        except Exception as e:
            record("FAIL", "bootstrap-zip", f"{type(e).__name__}: {e}")
    else:
        record("FAIL", "bootstrap-elf", f"{bs_name} missing from APK")

    write_summary(out, apk, sha, size)
    return 0 if FAILED == 0 else 1


def write_summary(out, apk, sha, size):
    lines = [
        "# Static API 17 APK smoke test",
        "",
        f"- **APK:** `{os.path.basename(apk)}`",
        f"- **Size:** {size} bytes",
        f"- **SHA-256:** `{sha or 'n/a'}`",
        f"- **Overall:** {'PASSED' if FAILED == 0 else 'FAILED'} ({sum(1 for r in RESULTS if r[0]=='PASS')} passed, {sum(1 for r in RESULTS if r[0]=='FAIL')} failed, {sum(1 for r in RESULTS if r[0]=='WARN')} warnings)",
        "",
        "| Status | Check | Detail |",
        "|---|---|---|",
    ]
    for st, check, detail in RESULTS:
        lines.append(f"| {st} | {check} | {detail.replace('|', '\\|')} |")
    open(os.path.join(out, "summary.md"), "w").write("\n".join(lines) + "\n")
    open(os.path.join(out, "results.tsv"), "w").write(
        "".join(f"{st}\t{c}\t{d}\n" for st, c, d in RESULTS))


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Extract the embedded Termux bootstrap zip from an APK into a host directory
and package it as usr.tar.gz plus minimal busybox helpers for manual staging on
an API 17 emulator (diagnostic workaround for TermuxInstaller second-stage)."""
import os
import shutil
import sys
import tarfile
import zipfile


def main():
    if len(sys.argv) != 3:
        print("usage: manual-bootstrap-package.py APK OUTDIR")
        return 2
    apk, outdir = sys.argv[1], sys.argv[2]
    if os.path.exists(outdir):
        shutil.rmtree(outdir)
    os.makedirs(outdir, exist_ok=True)
    with zipfile.ZipFile(apk) as zf:
        bs = zf.read("lib/armeabi-v7a/libtermux-bootstrap.so")
    bs_path = os.path.join(outdir, "libtermux-bootstrap.so")
    with open(bs_path, "wb") as f:
        f.write(bs)

    root = os.path.join(outdir, "usr")
    os.makedirs(root, exist_ok=True)
    symlinks_txt = ""
    entries = 0
    with zipfile.ZipFile(bs_path) as bz:
        for info in bz.infolist():
            name = info.filename
            if name.endswith("/"):
                os.makedirs(os.path.join(root, name), exist_ok=True)
                continue
            if name == "SYMLINKS.txt":
                symlinks_txt = bz.read(info).decode("utf-8", "replace")
                continue
            if name.startswith("/") or ".." in name.split("/"):
                continue
            dest = os.path.join(root, name)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with bz.open(info) as src, open(dest, "wb") as dst:
                shutil.copyfileobj(src, dst)
            os.chmod(dest, 0o600)
            entries += 1

    exec_paths = 0
    for dirpath, _dirnames, filenames in os.walk(root):
        os.chmod(dirpath, 0o700)
        for fn in filenames:
            p = os.path.join(dirpath, fn)
            if os.path.islink(p):
                continue
            rel = os.path.relpath(p, root)
            if (rel.startswith("bin/") or rel.startswith("libexec/") or
                    rel == "lib/apt/apt-helper" or rel.startswith("lib/apt/methods/") or
                    rel == "etc/termux/bootstrap/termux-bootstrap-second-stage.sh"):
                os.chmod(p, 0o700)
                exec_paths += 1

    symlinks = 0
    for line in symlinks_txt.splitlines():
        if not line.strip() or line.count("\u2190") != 1:
            continue
        tgt, lnk = line.split("\u2190")
        lnk = lnk.strip()
        if lnk.startswith("./"):
            lnk = lnk[2:]
        if not lnk or lnk.startswith("/") or ".." in lnk.split("/"):
            continue
        dest = os.path.join(root, lnk)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        if os.path.lexists(dest):
            os.unlink(dest)
        os.symlink(tgt, dest)
        symlinks += 1

    # Minimal helpers for busybox tar extraction on the guest.
    bbdir = os.path.join(outdir, "bb")
    os.makedirs(bbdir, exist_ok=True)
    for src_rel, name in (("bin/busybox", "busybox"),
                          ("lib/libandroid-support.so", "libandroid-support.so"),
                          ("lib/libandroid-compat.so", "libandroid-compat.so")):
        src = os.path.join(root, src_rel)
        if os.path.isfile(src):
            shutil.copyfile(src, os.path.join(bbdir, name))
            os.chmod(os.path.join(bbdir, name), 0o755)

    tar_path = os.path.join(outdir, "usr.tar.gz")
    with tarfile.open(tar_path, "w:gz", compresslevel=6) as tf:
        tf.add(root, arcname="usr", recursive=True)
    print(f"packaged bootstrap: files={entries} exec={exec_paths} symlinks={symlinks} "
          f"tar_bytes={os.path.getsize(tar_path)} busybox={os.path.isfile(os.path.join(bbdir, 'busybox'))}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""carve-phxaccel.py — 把 Apple ld 编的 PhxAccel.kext 削成「只发布帧缓冲」的 PhxFB.kext

为什么这么做（依据）：
  * PhxAccel.kext 是整套包里唯一由 Apple ld 链接出来的二进制（filetype 11 = MH_KEXT_BUNDLE，
    flags 0x85），也就是 OpenCore 的结构检查能过的那种形态；ld64.lld 产物在 #54 里被拒。
  * 它注入失败的唯一已知原因（#54 日志）是 `OCAK: Vtable patching failed for kext com.luuumi.PhxAccel`，
    而 vtable 补丁是**按符号逐个**做的（Vtables.c: InternalPatchByVtables 遍历 __ZTV 符号）。
  * 我们只需要 PhxAMDFB 这 1 个类（2 个 __ZTV 符号）。其余 26 个类的 vtable 补丁对我们毫无用处，
    但每一个都可能因为「超类 vtable 在安装器 BootKC 里找不到」而让整次注入失败。
  * 所以：把不需要的类的 __ZTV 符号「改名」，让 OpenCore 认不出来、跳过它们；代码本体不动，
    符号索引不动（只改字符串表里的 4 个字节），重定位不会坏。

用法：
    python carve-phxaccel.py <PhxAccel.kext> <输出目录> [--keep PhxAMDFB,PhxBacklight]
"""
import argparse
import os
import plistlib
import shutil
import struct
import sys

LC_SYMTAB = 0x2
MH_MAGIC_64 = 0xFEEDFACF

# 这些类留在 patch 列表里（PhxAMDFB 是我们真正要的帧缓冲；PhxBacklight 由它实例化）
DEFAULT_KEEP = ("PhxAMDFB", "PhxBacklight")


def parse_macho(path):
    d = bytearray(open(path, "rb").read())
    magic, _, _, ft, ncmds, _, flags, _ = struct.unpack_from("<IiiIIIII", d, 0)
    if magic != MH_MAGIC_64:
        raise SystemExit("不是 64 位 Mach-O：%#x" % magic)
    off, symtab = 32, None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", d, off)
        if cmd == LC_SYMTAB:
            symtab = struct.unpack_from("<IIII", d, off + 8)
        off += cmdsize
    if symtab is None:
        raise SystemExit("没有 LC_SYMTAB")
    return d, ft, flags, symtab


def symbol_names(d, symtab):
    symoff, nsyms, stroff, _ = symtab
    out = []
    for i in range(nsyms):
        n_strx, n_type, n_sect, _n_desc, _n_val = struct.unpack_from("<IBBhQ", d, symoff + i * 16)
        if n_strx == 0:
            continue
        start = stroff + n_strx
        end = d.index(b"\0", start)
        out.append((i, start, bytes(d[start:end]).decode("latin1"), n_type, n_sect))
    return out


def class_of(name):
    """__ZTV8PhxAMDFB / __ZTVN8PhxAMDFB9MetaClassE -> PhxAMDFB"""
    n = name[5:]  # 去掉 __ZTV
    if n.startswith("N"):
        n = n[1:]
        if "9MetaClassE" in n:
            n = n[: -len("9MetaClassE")]
    digits = ""
    while n and n[0].isdigit():
        digits += n[0]
        n = n[1:]
    return n if digits else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("kext")
    ap.add_argument("outdir")
    ap.add_argument("--keep", default=",".join(DEFAULT_KEEP))
    ap.add_argument("--name", default="PhxFB.kext")
    a = ap.parse_args()
    keep = tuple(x for x in a.keep.split(",") if x)

    src_bin = os.path.join(a.kext, "Contents/MacOS/PhxAccel")
    if not os.path.exists(src_bin):
        raise SystemExit("找不到 %s" % src_bin)

    dst = os.path.join(a.outdir, "PhxFB.kext")
    if os.path.exists(dst):
        shutil.rmtree(dst)
    os.makedirs(os.path.join(dst, "Contents/MacOS"))
    shutil.copy2(src_bin, os.path.join(dst, "Contents/MacOS/PhxAccel"))
    binp = os.path.join(dst, "Contents/MacOS/PhxAccel")

    d, ft, flags, symtab = parse_macho(binp)
    syms = symbol_names(d, symtab)

    renamed, kept = [], []
    for _i, start, name, _t, n_sect in syms:
        if not name.startswith("__ZTV"):
            continue
        cls = class_of(name)
        if cls is None:
            continue
        if any(k in cls for k in keep):
            kept.append(name)
            continue
        # 只动**本 kext 自己定义的**类：n_sect != 0 才是定义在某个 section 里的符号。
        # 未定义符号（__ZTV13IOFramebuffer / __ZTV9IOService / __ZTV22IOGraphicsAccelerator2 …）
        # 是拿去向 IOGraphicsFamily / IOKit 解析的，改了名字就会变成无法解析的符号 → 注入直接失败。
        if n_sect == 0:
            continue
        if not ("NMX" in cls or "PhxDeviceControl" in cls):
            continue
        # 把 __ZTV 的 'Z' 改成 'X'：长度不变、前缀不再匹配 OcMachoLib 的 SMCP 判定
        d[start + 2] = ord("X")
        renamed.append(name)

    open(binp, "wb").write(bytes(d))

    # Info.plist：只留 PhxFB personality，库依赖保持与原包一致（二进制里的未定义符号不变）
    info = {
        "CFBundleDevelopmentRegion": "English",
        "CFBundleExecutable": "PhxAccel",
        "CFBundleIdentifier": "com.luuumi.PhxAccel",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "PhxFB",
        "CFBundlePackageType": "KEXT",
        "CFBundleShortVersionString": "0.4.0-carved",
        "CFBundleVersion": "0.4.0",
        "OSBundleRequired": "Root",
        "OSBundleLibraries": {
            "com.apple.AppleGraphicsDeviceControl": "1.0.0",
            "com.apple.iokit.IOAcceleratorFamily2": "2.0.0",
            "com.apple.iokit.IOGraphicsFamily": "1.0.0b1",
            "com.apple.iokit.IOPCIFamily": "1.0.0b1",
            "com.apple.iokit.IOSurface": "1.0",
            "com.apple.kpi.iokit": "8.0",
            "com.apple.kpi.libkern": "8.0",
            "com.apple.kpi.mach": "8.0",
            "com.apple.kpi.bsd": "8.0",
        },
        "IOKitPersonalities": {
            "PhxFB": {
                "CFBundleIdentifier": "com.luuumi.PhxAccel",
                "IOClass": "PhxAMDFB",
                "IOProviderClass": "IOPCIDevice",
                "IOPCIMatch": "0x19001002 0x15bf1002 0x15c81002 0x164e1002",
                "IOProbeScore": 60000,
                "IOMatchCategory": "IOFramebuffer",
            }
        },
    }
    with open(os.path.join(dst, "Contents/Info.plist"), "wb") as f:
        plistlib.dump(info, f, sort_keys=True)

    print("源二进制 filetype=%d flags=%#x（11 = MH_KEXT_BUNDLE）" % (ft, flags))
    print("保留 vtable 补丁的类：")
    for n in kept:
        print("   ", n)
    print("改名跳过补丁的类（%d 个符号）：" % len(renamed))
    for n in sorted(set(renamed)):
        print("   ", n)
    print("\n产出：%s" % dst)
    print("  体积 %.1f KB" % (os.path.getsize(binp) / 1024.0))
    print("\n注意：_CodeSignature 未复制（二进制改过，旧签名必须丢弃；amfi=0x80 放行未签 kext）")


if __name__ == "__main__":
    main()

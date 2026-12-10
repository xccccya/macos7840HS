#!/usr/bin/env python3
"""patch-config.py — 把 PhxFB.kext 和 phxfb-boot arming 写进 OpenCore config.plist

  python patch-config.py <config.plist> --kext PhxFB-min      # 注入最小版
  python patch-config.py <config.plist> --kext PhxFB          # 注入完整版
  python patch-config.py <config.plist> --off                 # 只关掉 arming（保留 kext 条目）

做三件事：
  1. Kernel/Add 里加/改一条 PhxFB 条目（BundlePath = <kext名>.kext），放在最后；
  2. NVRAM/Add/<7C43...> 里加 phxfb-boot = 01 —— phxfb.cpp 只判断“存在与否”，值不重要，
     但 PhxAMDFB::start() 接管面板后会自己删掉这个变量并 commit NVRAM，
     所以每次开机都由 OpenCore 重新写一次，等于“每次开机都 arm 一次”；
  3. 备份原文件为 config.plist.bak-phxfb，写完回读校验。

注意：不要在 NVRAM/Delete 里放 7C436110 这条 GUID 的 phxfb-boot，否则 OpenCore 会先删后加，
顺序上没问题，但排查时会把自己绕进去。
"""
import argparse
import plistlib
import shutil
import sys

BOOT_GUID = "7C436110-AB2A-4BBB-A880-FE41995C9F82"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("config")
    ap.add_argument("--kext", default="PhxFB-min",
                    help="EFI/OC/Kexts 下的 kext 名（不带 .kext），默认 PhxFB-min")
    ap.add_argument("--exec", default=None,
                    help="可执行文件名（默认与 kext 同名；carve 出来的 PhxFB.kext 里叫 PhxAccel）")
    ap.add_argument("--off", action="store_true", help="删除 phxfb-boot arming")
    ap.add_argument("--no-backup", action="store_true")
    a = ap.parse_args()

    with open(a.config, "rb") as f:
        cfg = plistlib.load(f)
    if not a.no_backup:
        shutil.copy2(a.config, a.config + ".bak-phxfb")

    kernel = cfg.setdefault("Kernel", {})
    add = kernel.setdefault("Add", [])

    # 先清掉旧的 PhxFB 条目（幂等）
    add[:] = [e for e in add if not str(e.get("BundlePath", "")).lower().startswith("phxfb")]

    if not a.off:
        entry = {
            "Arch": "Any",
            "BundlePath": a.kext + ".kext",
            "Comment": "PhxAMDFB — installer framebuffer (bootstrap display for BaseSystem)",
            "Enabled": True,
            "ExecutablePath": "Contents/MacOS/" + (a.exec or a.kext),
            "MaxKernel": "",
            "MinKernel": "25.0.0",
            "PlistPath": "Contents/Info.plist",
        }
        add.append(entry)
        print("+ Kernel/Add: %s.kext (MinKernel 25.0.0)" % a.kext)

    nvram_add = cfg.setdefault("NVRAM", {}).setdefault("Add", {}).setdefault(BOOT_GUID, {})
    if a.off:
        if "phxfb-boot" in nvram_add:
            del nvram_add["phxfb-boot"]
            print("- NVRAM phxfb-boot 已移除")
    else:
        nvram_add["phxfb-boot"] = b"\x01"
        print("+ NVRAM/%s/phxfb-boot = <01>" % BOOT_GUID[:8])

    # 顺手把 boot-args 里可能残留的 -phxfboff 摘掉（它会直接让 start() 放弃接管）
    ba = nvram_add.get("boot-args", "")
    if "-phxfboff" in ba:
        nvram_add["boot-args"] = ba.replace("-phxfboff", "").replace("  ", " ").strip()
        print("! boot-args 里的 -phxfboff 已移除")

    with open(a.config, "wb") as f:
        plistlib.dump(cfg, f, sort_keys=False)

    # 回读校验
    with open(a.config, "rb") as f:
        back = plistlib.load(f)
    paths = [e["BundlePath"] for e in back["Kernel"]["Add"] if e.get("Enabled")]
    arm = back["NVRAM"]["Add"][BOOT_GUID].get("phxfb-boot")
    print("\n写入后 Enabled kext (%d 条):" % len(paths))
    for p in paths:
        print("   ", p)
    print("phxfb-boot =", "缺失" if arm is None else arm)
    if not a.off and not any(p.lower().startswith("phxfb") for p in paths):
        print("✗ 条目没写进去", file=sys.stderr)
        return 1
    print("\n✓ 完成。把 EFI/OC/Kexts/%s.kext 一起拷到 U 盘同名位置。" % a.kext)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

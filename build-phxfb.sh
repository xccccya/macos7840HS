#!/bin/bash
# build-phxfb.sh — 把 nullarc 的 PhxAMDFB 单独编成一个 OpenCore 可注入的帧缓冲 kext
#
#   用法（必须 macOS + Xcode 命令行工具，因为 OpenCore 只收 Apple ld 产物）：
#     ./build-phxfb.sh <nullarc/src/phxaccel> <MacKernelSDK 路径> [输出目录]
#   例：
#     ./build-phxfb.sh src/nullarc-main/src/phxaccel /path/to/MacKernelSDK out
#
#   产出：
#     out/PhxFB.kext      —— phxfb.o + phxagdc.o（带 AppleGraphicsDeviceControl，WindowServer 拿时序用）
#     out/PhxFB-min.kext  —— phxfb.o + stub（不依赖 AGDC，注入成功率最高，先试这个）
#
#   为什么必须是 macOS：clang 交叉编译本身不是问题，问题是 ld64.lld 产出的 Mach-O
#   （带 __TEXT,__stubs / __stub_helper / __DATA,__la_symbol_ptr 懒绑定）会被
#   OcAppleKernelLib 以 EFI_INVALID_PARAMETER 拒收 —— 上游 issue #54 已经踩穿。
set -euo pipefail

SRC=${1:?用法: build-phxfb.sh <src/phxaccel> <MacKernelSDK> [out]}
MKSDK=${2:?用法: build-phxfb.sh <src/phxaccel> <MacKernelSDK> [out]}
OUT=${3:-out}
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$SRC" && pwd)
MKSDK=$(cd "$MKSDK" && pwd)

if [ ! -d "$MKSDK/Headers" ] || [ ! -d "$MKSDK/Library/x86_64" ]; then
  echo "✗ $MKSDK 不像 MacKernelSDK（应有 Headers/ 和 Library/x86_64/）" >&2; exit 1
fi
if [ ! -f "$SRC/accel/phxfb.cpp" ]; then
  echo "✗ 找不到 $SRC/accel/phxfb.cpp" >&2; exit 1
fi

WORK="$HERE/.work"; rm -rf "$WORK" "$HERE/$OUT"; mkdir -p "$WORK" "$HERE/$OUT"

# 与 src/phxaccel/build.sh 中 phxfb.o / phxagdc.o 两条规则完全一致（不定义 NMX_ACCEL / PHX_FB / NM_TAHOE，
# 那两个只给 nvrm-accel.cpp 用；phxfb.cpp 全文没有一处引用 NMXAccel 符号）
CFLAGS=(
  -arch x86_64 -mmacosx-version-min=11.0
  -fapple-kext -mkernel -nostdinc
  -I"$MKSDK/Headers" -I"$SRC"
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT
  -std=c++17 -fno-rtti -fno-exceptions -fno-builtin -fno-common -O2
  -Wall -Wno-unused-parameter -Wno-inconsistent-missing-override
)

echo "== 探测 -fapple-kext =="
if ! clang++ "${CFLAGS[@]}" -c "$SRC/accel/phxfb.cpp" -o "$WORK/probe.o" 2>"$WORK/probe.err"; then
  echo "! 本机 clang 不接受 -fapple-kext，改用 MacKernelSDK 的等价组合"
  grep -m2 -i "unknown argument\|unsupported" "$WORK/probe.err" || true
  CFLAGS=("${CFLAGS[@]/#-fapple-kext/}" -nostdlibinc)
  clang++ "${CFLAGS[@]}" -c "$SRC/accel/phxfb.cpp" -o "$WORK/probe.o"
fi
echo "✓ phxfb.o（探测通过）"

compile() { clang++ "${CFLAGS[@]}" -c "$1" -o "$2"; echo "  ✓ $(basename "$2")"; }
compile "$SRC/accel/phxfb.cpp"  "$WORK/phxfb.o"
compile "$SRC/accel/phxagdc.cpp" "$WORK/phxagdc.o"
compile "$HERE/phxagdc_stub.cpp" "$WORK/stub.o"

link() {  # link <输出名> <objects...>
  local name=$1; shift
  # -force_load libkmod.a 是关键：-lkmod 只拉取被引用的目标文件，而没有任何代码
  # 引用 _kmod_info，链接器就把它丢了；OpenCore 靠这个符号建 kmod 条目，缺了直接
  # 返回 EFI_INVALID_PARAMETER（上游 #54 踩过同一个坑）。
  clang++ -arch x86_64 -mmacosx-version-min=11.0 -nostdlib -Xlinker -kext \
    -L"$MKSDK/Library/x86_64" -lkmodc++ -lcc_kext \
    -Wl,-force_load,"$MKSDK/Library/x86_64/libkmod.a" \
    "$@" -o "$WORK/$name"
  if nm -g "$WORK/${name}" 2>/dev/null | grep -q " _kmod_info"; then
    echo "  ✓ 链接 ${name}（$(du -h "$WORK/${name}" | cut -f1)），_kmod_info 存在"
  else
    echo "  ✗ ${name} 缺 _kmod_info，OpenCore 会以 Invalid Parameter 拒收" >&2
    return 1
  fi
}

assemble() {  # assemble <kext名> <二进制名> <Info.plist>
  local k=$1 bin=$2 plist=$3 dst="$HERE/$OUT/$1.kext"
  mkdir -p "$dst/Contents/MacOS"
  cp "$WORK/$bin" "$dst/Contents/MacOS/$bin"
  cp "$plist" "$dst/Contents/Info.plist"
  plutil -lint "$dst/Contents/Info.plist" >/dev/null
  codesign --force --sign - --timestamp=none "$dst" 2>/dev/null || {
    echo "  ! codesign 失败（不影响注入，amfi=0x80 会放行未签 kext）"
  }
  # 体检：确认没有 lld 留下的懒绑定段（有的话 OpenCore 一定拒）
  if otool -l "$dst/Contents/MacOS/$bin" | grep -q "__la_symbol_ptr\|__stub_helper"; then
    echo "  ✗ $bin 里还有懒绑定段，这个产物 OpenCore 会拒收" >&2
  else
    echo "  ✓ $k.kext 无懒绑定段，形态与 Apple ld 产物一致"
  fi
}

echo "== 链接 =="
link PhxFB     "$WORK/phxfb.o" "$WORK/phxagdc.o"
link PhxFB-min "$WORK/phxfb.o" "$WORK/stub.o"

echo "== 组装 =="
assemble PhxFB     PhxFB     "$HERE/Info-PhxFB.plist"
assemble PhxFB-min PhxFB-min "$HERE/Info-PhxFB-min.plist"

cat <<EOF

完成。产物在 $HERE/$OUT/
  PhxFB.kext       完整版（含 AGDC，WindowServer 首选）
  PhxFB-min.kext   最小版（只发布 IOFramebuffer，注入最稳）

下一步：把其中一个拷进 U 盘 EFI/OC/Kexts/，然后
  python 06-installer-fb/patch-config.py <U盘>/EFI/OC/config.plist --kext PhxFB-min
EOF

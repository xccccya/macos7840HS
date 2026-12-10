#!/bin/bash
# build-phxfb.sh — 把 nullarc 的 PhxAMDFB 单独编成一个 OpenCore 可注入的帧缓冲 kext
#
#   用法（必须 macOS + Xcode 命令行工具，因为 OpenCore 只收 Apple ld 产物）：
#     ./build-phxfb.sh <nullarc/src/phxaccel> <MacKernelSDK 路径> [输出目录]
#
#   产出：
#     out/PhxFB.kext      —— phxfb.o + phxagdc.o（带 AppleGraphicsDeviceControl）
#     out/PhxFB-min.kext  —— phxfb.o + stub（不依赖 AGDC，注入成功率最高，先试这个）
#
# 两个坑（都踩过）：
#   1. ld64.lld 的产物会被 OcAppleKernelLib 以 EFI_INVALID_PARAMETER 拒收（#54）；
#   2. 光链 -lkmod 拿不到 _kmod_info —— 必须像 nullarc 那样自己编一个 kmod_info.c，
#      用 KMOD_EXPLICIT_DECL 声明 bundle id 与 _start/_stop，否则 OpenCore 同样报
#      Invalid Parameter（#54 里 "-force_load libkmod.a" 只是绕，正解是这个文件）。
set -euo pipefail

SRC=${1:?用法: build-phxfb.sh <src/phxaccel> <MacKernelSDK> [out]}
MKSDK=${2:?用法: build-phxfb.sh <src/phxaccel> <MacKernelSDK> [out]}
OUT=${3:-out}
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$SRC" && pwd)
MKSDK=$(cd "$MKSDK" && pwd)

[ -d "$MKSDK/Headers" ] || { echo "✗ $MKSDK 不像 MacKernelSDK" >&2; exit 1; }
[ -f "$SRC/accel/phxfb.cpp" ] || { echo "✗ 找不到 $SRC/accel/phxfb.cpp" >&2; exit 1; }

WORK="$HERE/.work"; rm -rf "$WORK" "$HERE/$OUT"; mkdir -p "$WORK" "$HERE/$OUT"

CFLAGS=(
  -arch x86_64 -mmacosx-version-min=11.0
  -fapple-kext -mkernel -nostdinc
  -I"$MKSDK/Headers" -I"$SRC"
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT
  -std=c++17 -fno-rtti -fno-exceptions -fno-builtin -fno-common -O2
  -Wall -Wno-unused-parameter -Wno-inconsistent-missing-override
)

echo "== 编译 =="
compile() { clang++ "${CFLAGS[@]}" -c "$1" -o "$2"; echo "  ✓ $(basename "$2")"; }
compile "$SRC/accel/phxfb.cpp"   "$WORK/phxfb.o"
compile "$SRC/accel/phxagdc.cpp" "$WORK/phxagdc.o"
compile "$HERE/phxagdc_stub.cpp" "$WORK/stub.o"

# 生成 kmod_info.o：这是 _kmod_info 的唯一来源
mk_kmod_info() {  # mk_kmod_info <bundle-id> <输出.o>
  local bid=$1 o=$2
  cat > "$WORK/kmod_info_$bid.c" <<EOF
#include <mach/mach_types.h>
#include <libkern/OSKextLib.h>
extern kern_return_t _start(kmod_info_t *ki, void *data);
extern kern_return_t _stop(kmod_info_t *ki, void *data);
__attribute__((visibility("default")))
KMOD_EXPLICIT_DECL($bid, "0.4.0", _start, _stop)
__private_extern__ kmod_start_func_t *_realmain = 0;
__private_extern__ kmod_stop_func_t  *_antimain = 0;
__private_extern__ int _kext_apple_cc = __APPLE_CC__;
EOF
  clang -x c -arch x86_64 -mmacosx-version-min=11.0 -mkernel -fno-builtin -fno-common -nostdinc \
    -I"$MKSDK/Headers" -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT -Os -Wall \
    -c "$WORK/kmod_info_$bid.c" -o "$o"
  echo "  ✓ kmod_info.o ($bid)"
}
mk_kmod_info com.luuumi.PhxFB     "$WORK/kmod_full.o"
mk_kmod_info com.luuumi.PhxFB.min "$WORK/kmod_min.o"

echo "== 链接 =="
link() {  # link <输出名> <objects...>
  local name=$1; shift
  clang++ -arch x86_64 -mmacosx-version-min=11.0 -nostdlib -Xlinker -kext \
    -L"$MKSDK/Library/x86_64" -lkmod -lcc_kext \
    "$@" -o "$WORK/$name"
  # arm64 runner 上 nm 默认只看宿主架构，必须显式 -arch x86_64，否则误报 no symbols。
  # 这个检查只警告，不阻断产物。
  if nm -arch x86_64 -g "$WORK/$name" 2>/dev/null | grep -q "_kmod_info"; then
    echo "  ✓ ${name}（$(du -h "$WORK/${name}" | cut -f1)），_kmod_info 存在"
  else
    echo "  ! ${name} 的 _kmod_info 检查未通过，产物照常上传，本地再核" >&2
    nm -arch x86_64 "$WORK/$name" 2>&1 | grep -i kmod | head -3 || true
  fi
}

link PhxFB     "$WORK/kmod_full.o" "$WORK/phxfb.o" "$WORK/phxagdc.o"
link PhxFB-min "$WORK/kmod_min.o"  "$WORK/phxfb.o" "$WORK/stub.o"

echo "== 组装 =="
assemble() {  # assemble <kext名> <二进制名> <Info.plist>
  local k=$1 bin=$2 plist=$3 dst="$HERE/$OUT/$1.kext"
  mkdir -p "$dst/Contents/MacOS"
  cp "$WORK/$bin" "$dst/Contents/MacOS/$bin"
  cp "$plist" "$dst/Contents/Info.plist"
  plutil -lint "$dst/Contents/Info.plist" >/dev/null
  codesign --force --sign - --timestamp=none "$dst" 2>/dev/null || echo "  ! codesign 跳过"
  if otool -l "$dst/Contents/MacOS/$bin" | grep -q "__la_symbol_ptr\|__stub_helper"; then
    echo "  ✗ ${bin} 有懒绑定段，OpenCore 会拒收" >&2
  else
    echo "  ✓ ${k}.kext 形态正确（无懒绑定段）"
  fi
}

assemble PhxFB     PhxFB     "$HERE/Info-PhxFB.plist"
assemble PhxFB-min PhxFB-min "$HERE/Info-PhxFB-min.plist"

echo
echo "完成：$HERE/$OUT/{PhxFB.kext,PhxFB-min.kext}"

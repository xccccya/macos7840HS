#!/bin/bash
# build-phxfb.sh — 把 nullarc 的 PhxAMDFB 编成 OpenCore 可注入的帧缓冲 kext（装机专用）
#
#   ./build-phxfb.sh <nullarc/src/phxaccel> <MacKernelSDK> [out]
#
# 产出：
#   out/PhxFB-min.kext —— 只发布 IOFramebuffer，AGDC 入口 stub 掉（注入最稳，已实测能发布面板）
#   out/PhxFB.kext     —— 完整版，且开机即 arm AGDC（上游是 sysctl debug.phxagdc=1 手动
#                        arming，安装器里没有 userland，所以必须自己打开）
#
# 三个已知坑：
#   1. ld64.lld 产物被 OcAppleKernelLib 以 EFI_INVALID_PARAMETER 拒收 → 必须 Apple ld；
#   2. 光链 -lkmod 拿不到 _kmod_info → 必须自编 kmod_info.c 用 KMOD_EXPLICIT_DECL；
#   3. AGDC 默认不在开机时创建 → 给 phxagdc 追加 phxAgdcBootArm() 并在 PhxAMDFB::start 里调用。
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

compile() { clang++ "${CFLAGS[@]}" -c "$1" -o "$2"; echo "  ✓ $(basename "$2")"; }

mk_kmod_info() {  # mk_kmod_info <bundle-id> <输出.o>
  local bid=$1 o=$2
  cat > "$WORK/kmod_$bid.c" <<EOF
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
    -c "$WORK/kmod_$bid.c" -o "$o"
  echo "  ✓ kmod_info.o ($bid)"
}

link() {  # link <输出名> <objects...>
  local name=$1; shift
  clang++ -arch x86_64 -mmacosx-version-min=11.0 -nostdlib -Xlinker -kext \
    -L"$MKSDK/Library/x86_64" -lkmod -lcc_kext \
    "$@" -o "$WORK/$name"
  if nm -arch x86_64 -g "$WORK/$name" 2>/dev/null | grep -q "_kmod_info"; then
    echo "  ✓ ${name}（$(du -h "$WORK/${name}" | cut -f1)），_kmod_info 存在"
  else
    echo "  ! ${name} 的 _kmod_info 未确认，产物照常上传" >&2
  fi
}

assemble() {  # assemble <kext名> <二进制名> <Info.plist>
  local k=$1 bin=$2 plist=$3 dst="$HERE/$OUT/$1.kext"
  mkdir -p "$dst/Contents/MacOS"
  cp "$WORK/$bin" "$dst/Contents/MacOS/$bin"
  cp "$plist" "$dst/Contents/Info.plist"
  plutil -lint "$dst/Contents/Info.plist" >/dev/null
  codesign --force --sign - --timestamp=none "$dst" 2>/dev/null || true
  if otool -l "$dst/Contents/MacOS/$bin" | grep -q "__la_symbol_ptr\|__stub_helper"; then
    echo "  ✗ ${bin} 有懒绑定段，OpenCore 会拒收" >&2
  else
    echo "  ✓ ${k}.kext 形态正确"
  fi
}

echo "== 先编 min 变体（用未改动的源码）=="
compile "$SRC/accel/phxfb.cpp"   "$WORK/phxfb.o"
compile "$HERE/phxagdc_stub.cpp" "$WORK/stub.o"
mk_kmod_info com.luuumi.PhxFB.min "$WORK/kmod_min.o"
link PhxFB-min "$WORK/kmod_min.o" "$WORK/phxfb.o" "$WORK/stub.o"

echo "== 打补丁：开机即 arm AGDC =="
AGDC="$SRC/accel/phxagdc.cpp"; FB="$SRC/accel/phxfb.cpp"
if ! grep -q phxAgdcBootArm "$AGDC"; then
  cat >> "$AGDC" <<'EOF'

// ---- 装机补丁：开机即创建 AGDC ----
// 上游把 AGDC 的创建留给 userland（sysctl debug.phxagdc=1，M2 步骤），
// 但安装器里没有 userland，WindowServer 也就永远拿不到显示列表。
void phxAgdcBootArm()
{
    gWant = 1;
    if (!gCall) gCall = thread_call_allocate(agdcWork, nullptr);
    if (gCall) thread_call_enter(gCall);
}
EOF
fi
perl -0pi -e 's/        phxAgdcInstall\(\);/        phxAgdcInstall(); { extern void phxAgdcBootArm(); phxAgdcBootArm(); }/' "$FB"
# kBootHoldSec=120 是给"有加速器"的正式机准备等加速器用的；安装器里没有加速器，
# 白等两分钟才超时释放。压到 8 秒。
perl -0pi -e 's/kBootHoldSec = 120/kBootHoldSec = 8/' "$FB"
# -phxfbtest 时往 framebuffer 写渐变，用来判定 fBase 对不对（屏变=对，屏不变=错）
perl "$HERE/insert.pl" "$FB" "$HERE/phxfb_paint.inc"
grep -n "kBootHoldSec = " "$FB" | head -2
grep -n "phxAgdcBootArm" "$FB" | head -3

echo "== 编完整版（armed）=="
compile "$SRC/accel/phxfb.cpp"   "$WORK/phxfb_full.o"
compile "$SRC/accel/phxagdc.cpp" "$WORK/phxagdc.o"
mk_kmod_info com.luuumi.PhxFB "$WORK/kmod_full.o"
link PhxFB "$WORK/kmod_full.o" "$WORK/phxfb_full.o" "$WORK/phxagdc.o"

echo "== 组装 =="
assemble PhxFB-min PhxFB-min "$HERE/Info-PhxFB-min.plist"
assemble PhxFB     PhxFB     "$HERE/Info-PhxFB.plist"

echo
echo "完成：$HERE/$OUT/{PhxFB-min.kext,PhxFB.kext}"

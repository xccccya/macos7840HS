# 06 · 装机帧缓冲（PhxFB）

> 目标：让 macOS 安装器（BaseSystem）出图形界面，绕开 issue #54 的死结。
> 结论先说：**不需要写驱动**。nullarc 的 `PhxAMDFB` 就是一个成品 IOFramebuffer，
> 缺的只是把它单独打成一个 OpenCore 收得下的小 kext。

---

## 1 为什么是这个东西

`06-installer-fb/src/nullarc-main/src/phxaccel/accel/phxfb.cpp` 头 8 行自述：

> Like NullMoth's NMIntelFB (phase 1), it takes over the mode the firmware (GOP) already lit,
> at boot in place of the firmware framebuffer (IONDRV), and writes nothing to the display engine:
> the scan-out surface is the boot console's (IOPlatformExpert::getConsoleInfo) …

即：它不碰显示引擎，直接把**固件已经点亮的那块 scan-out 显存**包装成 `IOFramebuffer` 发布出去。
这正是安装器缺的那一环。而且它**已经在参考机上跑通了**（WindowServer 在 780M 上合成 120 Hz 桌面）。

arming 语义（`phxfb.cpp:1085-1110`，`takeBootArming()`）：

* 读 `IODT:/options` 的 `phxfb-boot`，**存在即 arm**，值不看；
* 接管后立刻 `removeProperty` + `IONVRAM-FORCESYNCNOW-PROPERTY` 强制提交 NVRAM；
* 所以它是「一次一 arm」——arm 的那次开机之后变量就没了，下次开机由 OpenCore 重新写入。
  这条设计正好防「接管后 panic 永远起不来」。
* `-phxfboff` 是临时旁路开关。

上游 **issue #54** 是同一族机器（MECHREVO 无界14，8745HS，780M，1002:1900）的同一问题，
作者已经把范围缩到最后一格：

```
OCAK: Vtable patching failed for kext com.luuumi.PhxAccel        ← 全量二进制注入失败（NMXAccel 的 vtable）
OC: Prelinked injection PhxAccel.kext (...) - Invalid Parameter
```

去掉 `nvrm-accel.o` 后 vtable 那关过了，剩下的 `Invalid Parameter` 是 **OpenCore 的链接器拒收
`ld64.lld` 产物**：lld 会留下 `__TEXT,__stubs`、`__stub_helper`、`__DATA,__la_symbol_ptr`（懒绑定）、
`__unwind_info`、`__eh_frame`，而 Apple 的 `ld` 编出来的 kext 里没有这些段。

**所以这是一次构建形态问题，不是驱动问题。** 只要用 Apple 的 `ld` 编一次即可。

## 2 目录内容

| 文件 | 作用 |
|---|---|
| `build-phxfb.sh` | macOS 上编译：只编 `phxfb.cpp` + `phxagdc.cpp`，两个变体；自带懒绑定段体检 |
| `phxagdc_stub.cpp` | `PhxFB-min` 的替身，顶掉 4 个 AGDC 入口，去掉 `AppleGraphicsDeviceControl` 依赖 |
| `Info-PhxFB.plist` | 单 `PhxFB` personality（`PhxAMDFB` / `IOMatchCategory IOFramebuffer` / score 60000） |
| `Info-PhxFB-min.plist` | 同上，`OSBundleLibraries` 只留 `IOGraphicsFamily` + `IOPCIFamily` + kpi |
| `.github/workflows/build-phxfb.yml` | 免费 macOS runner 上跑一遍，产出两个 kext |
| `patch-config.py` | 把 kext 条目 + `phxfb-boot` arming 写进 `config.plist`（幂等，带备份与回读校验） |
| `src/nullarc-main/` | nullarc main 分支源码快照（2026-12-10），供本地复现 |
| `src/nullarc.tar.gz` 来源 | `https://codeload.github.com/luuumi-dev/nullarc/tar.gz/refs/heads/main` |

两个变体：

* `PhxFB.kext` —— 带 `phxagdc.o`，会创建 `AppleGraphicsDeviceControl` 把面板时序报给 WindowServer。
  正统做法，但多一个 `com.apple.AppleGraphicsDeviceControl` 依赖（安装器 BootKC 里不一定有）。
* `PhxFB-min.kext` —— 只有 `phxfb.o` + stub。只发布 `IOFramebuffer`，未解析符号最少，
  **注入成功率最高，先试它**。代价是 WindowServer 拿不到 AGDC 时序，可能只有默认模式。

## 3 三种拿到 Apple ld 产物（不需要买 Mac）

### 3.1 GitHub Actions（推荐，零成本）

1. 建一个仓库（private 也行，macOS runner 消耗约 10 分钟额度）；
2. 上传这 5 个文件，保持相对路径：
   ```
   build-phxfb.sh
   phxagdc_stub.cpp
   Info-PhxFB.plist
   Info-PhxFB-min.plist
   .github/workflows/build-phxfb.yml
   ```
   （`src/` 不用传，workflow 自己从上游拉）
3. Actions → **build PhxFB (installer framebuffer)** → Run workflow；
4. 跑完下载 `PhxFB-kexts` artifact。

workflow 的最后一个 step 会把 `otool -l` 的段名和 `nm -u` 的未解析符号打出来 ——
**看 `__la_symbol_ptr` / `__stub_helper` 必须是 none**，那就是 OpenCore 能收的形态。

### 3.2 任何一台 Mac（5 分钟，只需要编译，不需要在上面装系统）

```sh
xcode-select --install                       # 只要命令行工具，不用装 Xcode
curl -L -o mksdk.zip https://github.com/acidanthera/MacKernelSDK/archive/refs/heads/master.zip
unzip -q mksdk.zip
./build-phxfb.sh <本目录>/src/nullarc-main/src/phxaccel ./MacKernelSDK-master out
```

### 3.3 直接找上游要

#54 是作者自己以 “Done” 关掉的，说明他那边大概率已经有能用的构建。
在 #54 下追加一条评论，说明「同族机器（无界14 Pro / 7845HS 同款 15bf rev c2）、
只要 framebuffer-only 的构建」，比我们自己排 `Invalid Parameter` 省事。

## 4 上机步骤

```sh
# 1. 拷 kext 到 U 盘
cp -r out/PhxFB-min.kext  G:/EFI/OC/Kexts/

# 2. 改 config（自动备份为 config.plist.bak-phxfb）
python 06-installer-fb/patch-config.py G:/EFI/OC/config.plist --kext PhxFB-min

# 3. 上机开机，OpenCore 里照常选 UBUNTU 26_0 (external) (dmg)
```

## 5 期望看到的日志（成功判据）

在 `-v` 白字里，`PhxFB:` 前缀的行会插在 PS2 published 之后：

| 日志 | 含义 |
|---|---|
| `PhxFB: NVRAM phxfb-boot taken (removed and committed)` | arming 生效 |
| `PhxFB: console: 2880x1800 row 11520 depth 32 at physical 0x…` | 拿到了固件 scan-out，`row 11520 = 2880×4` |
| `PhxFB: BAR index N at 0x…: 16384 of 16384 words match the console` | 控制台在内核虚拟地址时，靠这段把物理地址反查出来 |
| 随后出现 `IOConsoleUsers: gIOScreenLockState 3, hs 0, bs 0` | **这才是真正的成功标志**：图形会话建立 |
| 然后是「macOS 恢复」窗口 | 到这一步就能抹盘装系统了 |

## 6 失败模式对照

| 日志 | 原因 | 处置 |
|---|---|---|
| 没有一行 `PhxFB:` | kext 没注入（看 OpenCore 日志是否有 `Prelinked injection ... Invalid Parameter`） | 换 `PhxFB-min`；确认 `MinKernel` / `BundlePath` 与文件名一致 |
| `OC: Prelinked injection PhxFB.kext - Invalid Parameter` | 二进制还是 lld 产物（有懒绑定段） | 换 Apple ld 构建，看 workflow 里 `otool` 那段 |
| `PhxFB: NVRAM phxfb-boot not set` | arming 没写进去 | 检查 `patch-config.py` 是否用的是要上机的那份 config；`boot-args` 里别有 `-phxfboff` |
| `PhxFB: no usable boot console (base 0x… …)` | `getConsoleInfo` 给的深度不是 32bpp / 宽高为 0 | 说明本机控制台不是 32bpp，需要改 `phxfb.cpp` 的判据（上游 #54 说这台是 32bpp，正常不该出现） |
| `PhxFB: the console surface is in none of the GPU's BARs` | 控制台在 carve-out 里、而 BAR 探针没匹配上 | 试 `debug.phxfb_alias` 相关的 sysctl；或直接把 `v.v_baseAddr` 当物理地址用 |
| 有 `PhxFB:` 全套行，但仍无 `IOConsoleUsers` | 帧缓冲起来了但 WindowServer 没接管（可能缺 AGDC） | 换 `PhxFB.kext` 完整版 |

## 7 风险与回滚

* 一次一 arm：接管那次之后变量自动消失，下一次开机自动回到固件帧缓冲 —— 不会变砖。
* 手工旁路：boot-args 加 `-phxfboff`，或 `patch-config.py --off`。
* kext 只在安装阶段需要；**装完系统后要把这条 `Kernel/Add` 关掉**，否则它和 `PhxAccel` 的
  正式帧缓冲路径会抢同一个 `IOMatchCategory`（正式路径由 `phxboot.sh` 在用户态接管）。

---

## 8 路线 0（已部署）：削裁 PhxAccel，不需要任何编译器

`carve-phxaccel.py` 把 `nullarc/Library/Extensions/PhxAccel.kext` 削成 `PhxFB.kext`：

**依据**

1. `PhxAccel` 是整套包里唯一由 **Apple ld** 链接出来的二进制（filetype 11 = `MH_KEXT_BUNDLE`，
   flags `0x85`），也就是 OpenCore 结构检查能过的那种形态 —— lld 产物在 #54 里被拒的正是这一点。
2. 它注入失败的**唯一已知原因**（#54 原日志）是 `OCAK: Vtable patching failed for kext com.luuumi.PhxAccel`。
   而 vtable 补丁是**逐符号**做的（`OcAppleKernelLib/Vtables.c: InternalPatchByVtables` 遍历 `__ZTV` 符号）。
3. 我们只要 `PhxAMDFB` 一个类（2 个 `__ZTV` 符号）。其余 26 个类的补丁毫无用处，但每个都可能因为
   「超类 vtable 在安装器 BootKC 里找不到」让整次注入失败。`PhxDeviceControl`
   （`AppleGraphicsDeviceControl` 的子类）是头号嫌疑——它的 AGDC 服务默认根本不创建
   （`phxAgdcInstall()` 只注册 sysctl，`debug.phxagdc=1` 才会创建）。

**做法**

把不需要的类的 `__ZTV` 符号名字里的 `Z` 改成 `X`（`__XTV8NMXAccel`），OpenCore 就认不出、
跳过它们。**代码本体一个字节不动，符号表条目一个不删**（删会打乱重定位用的符号索引），
所以重定位、未定义符号解析全部保持原样。

校验（`carve-phxaccel.py` 自带）：文件大小不变、符号数 1804 不变、
**1000 个未定义符号逐个一致**、全文件只有 34 字节差异（就是那 34 个符号首部各 1 字节）。
`__ZTV13IOFramebuffer` / `__ZTV9IOService` / `__ZTV22IOGraphicsAccelerator2` 这些 **import** 符号
一个都没动 —— 动了就会变成无法解析的符号，注入立刻失败。

**新 Info.plist**：只留 `PhxFB` personality，identifier 保持 `com.luuumi.PhxAccel`，
`OSBundleLibraries` 保持原 9 条（二进制里的未定义符号没变，少写一条就会解析失败）。
`_CodeSignature` 不复制（二进制改过，旧签名必须丢；`amfi=0x80` 放行未签 kext）。

**已知风险**：`PhxAMDFB` 自己的 vtable 补丁仍需要 OpenCore 在 BootKC 里找到
`__ZTV13IOFramebuffer`；`PhxDeviceControl` 的代码还在（只是不补丁、不实例化）。
如果日志仍然报 `Vtable patching failed`，说明失败的类不是 NMX 那批 ——
把 `--keep` 里的 `PhxBacklight` 也去掉再削一次；如果报 `unresolved symbol`，
说明 `AppleGraphicsDeviceControl` / `IOAcceleratorFamily2` 不在安装器 BootKC 里，只能走 Apple ld 重编。

// phxagdc_stub.cpp — PhxFB-min.kext 的替身：把 phxfb.cpp 用到的四个 phxagdc.cpp 入口做成空实现。
//
// 目的：装机阶段只求“屏亮”，不需要 AppleGraphicsDeviceControl 参与。
// 去掉 phxagdc.o 能同时去掉 OSBundleLibraries 里的 com.apple.AppleGraphicsDeviceControl 依赖
// （安装器的 BootKC 里不一定有这个 kext，少一个未解析符号就少一分被 OpenCore 拒收的风险）。
// 这几个符号全部是 phxfb.cpp 里的软引用：AGDC 缺失时它自己也会走降级路径，所以空实现是安全的。
#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>

void phxAgdcInstall()
{
	IOLog("PhxFB-min: phxAgdcInstall() stubbed (no AGDC in the installer boot)\n");
}

void phxAgdcRemove()
{
}

void phxHoldInit(IOService *fb, unsigned bootHoldSec)
{
	(void)fb; (void)bootHoldSec;
}

void phxHoldAdd(IOService *fb)
{
	(void)fb;
}

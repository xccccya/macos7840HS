// phxfb_paint.inc — 装机调试代码，由 insert.pl 插进 PhxAMDFB::start() 末尾。
//
// 两个开关：
//   -phxfbtest  立刻往已发布的 framebuffer 写渐变（判定 fBase 对不对）
//   -phxdiag    +20 秒后打印图形栈状态（判定 WindowServer 有没有摸到这块 fb）
        if (PE_parse_boot_argn("-phxfbtest", arg, sizeof arg)) {
            uint32_t *px = fSurfMap ? (uint32_t *)fSurfMap->getVirtualAddress() : nullptr;
            if (px != nullptr && fWidth && fHeight && fRowBytes >= fWidth * 4) {
                for (uint32_t y = 0; y < fHeight; y++) {
                    uint32_t *row = px + (size_t)y * (fRowBytes / 4);
                    for (uint32_t x = 0; x < fWidth; x++)
                        row[x] = 0xFF000000u | ((x * 255u / fWidth) << 16) | ((y * 255u / fHeight) << 8);
                }
                PFBLOG("paint test: gradient written into 0x%llx (%ux%u)", (unsigned long long)fBase, fWidth, fHeight);
            } else {
                PFBLOG("paint test: no writable surface map (px=%p)", px);
            }
        }
        {
            struct PhxDiag {
                static void fire(thread_call_param_t p0, thread_call_param_t)
                {
                    IOService *fb = (IOService *)p0;
                    PFBLOG("diag: ---- graphics stack at +20s ----");
                    if (fb != nullptr) {
                        PFBLOG("diag: fb %s isOpen=%d retainCount=%d", fb->getName(),
                               fb->isOpen() ? 1 : 0, fb->getRetainCount());
                        if (OSIterator *it = fb->getChildIterator(gIOServicePlane)) {
                            while (OSObject *o = it->getNextObject()) {
                                IOService *s = OSDynamicCast(IOService, o);
                                OSString *cl = s ? OSDynamicCast(OSString, s->getProperty("IOClass")) : nullptr;
                                PFBLOG("diag: fb child: %s", cl ? cl->getCStringNoCopy() : "(no IOClass)");
                            }
                            it->release();
                        } else {
                            PFBLOG("diag: fb has no children at all");
                        }
                    }
                    const char *names[] = {"IOFramebuffer", "IOSurface", "AppleGPUWrangler",
                                           "AppleGraphicsDeviceControl", "AppleDisplay", "PhxAMDFB"};
                    for (unsigned i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
                        OSDictionary *m = IOService::serviceMatching(names[i]);
                        IOService *s = m ? IOService::copyMatchingService(m) : nullptr;
                        PFBLOG("diag: service %s -> %s", names[i], s ? "present" : "ABSENT");
                        OSSafeReleaseNULL(m);
                        OSSafeReleaseNULL(s);
                    }
                    PFBLOG("diag: ---- end ----");
                }
            };
            if (PE_parse_boot_argn("-phxdiag", arg, sizeof arg)) {
                thread_call_t dc = thread_call_allocate(&PhxDiag::fire, this);
                if (dc != nullptr) {
                    uint64_t dl = 0;
                    clock_interval_to_deadline(20000, kMicrosecondScale, &dl);
                    thread_call_enter_delayed(dc, dl);
                    PFBLOG("diag: armed for +20s");
                } else {
                    PFBLOG("diag: thread_call_allocate failed");
                }
            }
        }

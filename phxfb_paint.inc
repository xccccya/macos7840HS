// phxfb_paint.inc — 装机调试代码，由 insert.pl 插进 PhxAMDFB::start() 末尾。
//
//   -phxfbtest  立刻往 framebuffer 写渐变（判定 fBase 对不对）
//   -phxdiag    +20s 与 +60s 各打印一次图形栈状态（判定 WindowServer 有没有摸到这块 fb）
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

        // ---- -phxconnect: 自己建 IODisplayConnect（IODisplayWrangler 没有替我们建）----
        // IODisplayConnect::initWithConnection 是 protected，子类可以调用；建好之后
        // AppleDisplay（IOProviderClass = IODisplayConnect）才会挂上来，CoreDisplay 才有显示器。
        if (PE_parse_boot_argn("-phxconnect", arg, sizeof arg)) {
            struct PhxConnect : public IODisplayConnect {
                bool setup(IOService *fb, IOIndex idx)
                {
                    if (!this->initWithConnection(fb->getRegistryEntryID(), idx)) return false;
                    if (!this->attach(fb)) return false;
                    this->registerService();
                    return true;
                }
            };
            PhxConnect *c = OSTypeAlloc(PhxConnect);
            if (c != nullptr && c->setup(this, 0)) {
                PFBLOG("display connect published (idx 0, fbRegID %#llx)",
                       (unsigned long long)this->getRegistryEntryID());
                if (PE_parse_boot_argn("-phxdisplay", arg, sizeof arg)) {
                    OSSymbol *nm = OSSymbol::withCStringNoCopy("AppleDisplay");
                    OSMetaClass *mc = nm ? OSMetaClass::getMetaClassWithName(nm) : nullptr;
                    OSSafeReleaseNULL(nm);
                    IOService *d = mc ? (IOService *)mc->alloc() : nullptr;
                    if (d != nullptr && d->init()) {
                        if (d->attach(c) && (d->registerService(), true)) {
                            PFBLOG("AppleDisplay force-attached to the connect nub");
                        } else {
                            PFBLOG("AppleDisplay attach/register FAILED");
                            d->release();
                        }
                    } else {
                        PFBLOG("AppleDisplay alloc FAILED (metaClass=%p)", mc);
                        if (d != nullptr) d->release();
                    }
                }
            } else {
                PFBLOG("display connect creation FAILED");
                if (c != nullptr) c->release();
            }
        }
        {
            struct PhxDiag {
                static void dump(IOService *fb, const char *tag)
                {
                    PFBLOG("diag: ---- %s ----", tag);
                    if (fb != nullptr) {
                        PFBLOG("diag: fb %s isOpen=%d retain=%d", fb->getName(),
                               fb->isOpen() ? 1 : 0, fb->getRetainCount());
                        if (OSIterator *it = fb->getChildIterator(gIOServicePlane)) {
                            while (OSObject *o = it->getNextObject()) {
                                IOService *s = OSDynamicCast(IOService, o);
                                const char *cn = s ? s->getMetaClass()->getClassName() : "?";
                                OSString *ic = s ? OSDynamicCast(OSString, s->getProperty("IOClass")) : nullptr;
                                PFBLOG("diag: fb child: %s (IOClass=%s)", cn, ic ? ic->getCStringNoCopy() : "none");
                            }
                            it->release();
                        } else {
                            PFBLOG("diag: fb has no children");
                        }
                        OSDictionary *nm2 = IOService::serviceMatching("IODisplayConnect");
                        IOService *nc = nm2 ? IOService::copyMatchingService(nm2) : nullptr;
                        if (nc != nullptr) {
                            if (OSIterator *ci = nc->getChildIterator(gIOServicePlane)) {
                                while (OSObject *o = ci->getNextObject())
                                    if (IOService *s = OSDynamicCast(IOService, o))
                                        PFBLOG("diag: connect child: %s", s->getMetaClass()->getClassName());
                                ci->release();
                            } else {
                                PFBLOG("diag: connect has NO children (no AppleDisplay)");
                            }
                        }
                        OSSafeReleaseNULL(nm2);
                        OSSafeReleaseNULL(nc);
                    }
                    const char *names[] = {"IOFramebuffer", "IOSurface", "IOAcceleratorFamily2",
                                           "IODisplayConnect", "IODisplayWrangler", "AppleDisplay",
                                           "AppleGPUWrangler", "AppleGraphicsDeviceControl", "PhxAMDFB"};
                    for (unsigned i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
                        OSDictionary *m = IOService::serviceMatching(names[i]);
                        IOService *s = m ? IOService::copyMatchingService(m) : nullptr;
                        PFBLOG("diag: %s -> %s", names[i], s ? "present" : "ABSENT");
                        OSSafeReleaseNULL(m);
                        OSSafeReleaseNULL(s);
                    }
                }
                static void fire60(thread_call_param_t p0, thread_call_param_t)
                {
                    dump((IOService *)p0, "graphics stack at +60s");
                }
                static void fire(thread_call_param_t p0, thread_call_param_t)
                {
                    dump((IOService *)p0, "graphics stack at +20s");
                    if (thread_call_t t = thread_call_allocate(&PhxDiag::fire60, p0)) {
                        uint64_t dl = 0;
                        clock_interval_to_deadline(40000, kMicrosecondScale, &dl);
                        thread_call_enter_delayed(t, dl);
                    }
                }
            };
            if (PE_parse_boot_argn("-phxdiag", arg, sizeof arg)) {
                thread_call_t dc = thread_call_allocate(&PhxDiag::fire, this);
                if (dc != nullptr) {
                    uint64_t dl = 0;
                    clock_interval_to_deadline(20000, kMicrosecondScale, &dl);
                    thread_call_enter_delayed(dc, dl);
                    PFBLOG("diag: armed for +20s and +60s");
                } else {
                    PFBLOG("diag: thread_call_allocate failed");
                }
            }
        }

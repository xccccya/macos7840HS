// phxfb_paint.inc — 装机调试用的一段代码，由 insert.pl 插进 PhxAMDFB::start() 的末尾。
// 只在 boot-args 带 -phxfbtest 时执行：往已发布的 framebuffer 里写一个渐变。
// 判据：屏幕变渐变 => fBase 正确、面板确实由这块 buffer 驱动；
//       屏幕毫无变化 => fBase 错的，WindowServer 即使跑起来也画在别处。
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

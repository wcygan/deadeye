// Deadeye Metal 3 — Fast GPU Upload for Geometry, Scene Tables, Bindless 2D/Cube
// Textures (Native BC1/BC3/BC4/BC5/BC6H/BC7/RGBA8/RGBA16F/R32F + All Mips),
// 3D Probe/LUT/Smoke Volumes, Fire Flipbooks, and Skinned/Prop Meshes.
#define DEYE_M3_INTERNAL 1
#import "m3_types.h"

#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#import "m3_upload_profile.h"

MTLPixelFormat deye_m3_pixel_format(uint32_t fmt) {
    switch (fmt) {
        case DEYE_M3_TEX_RGBA8_UNORM:     return MTLPixelFormatRGBA8Unorm;
        case DEYE_M3_TEX_RGBA8_SRGB:      return MTLPixelFormatRGBA8Unorm_sRGB;
        case DEYE_M3_TEX_BC1_UNORM:       return MTLPixelFormatBC1_RGBA;
        case DEYE_M3_TEX_BC1_SRGB:        return MTLPixelFormatBC1_RGBA_sRGB;
        case DEYE_M3_TEX_BC3_UNORM:       return MTLPixelFormatBC3_RGBA;
        case DEYE_M3_TEX_BC3_SRGB:        return MTLPixelFormatBC3_RGBA_sRGB;
        case DEYE_M3_TEX_BC4_UNORM:       return MTLPixelFormatBC4_RUnorm;
        case DEYE_M3_TEX_BC5_UNORM:       return MTLPixelFormatBC5_RGUnorm;
        case DEYE_M3_TEX_BC6H_RGB_UFLOAT: return MTLPixelFormatBC6H_RGBUfloat;
        case DEYE_M3_TEX_BC6H_RGB_FLOAT:  return MTLPixelFormatBC6H_RGBFloat;
        case DEYE_M3_TEX_BC7_UNORM:       return MTLPixelFormatBC7_RGBAUnorm;
        case DEYE_M3_TEX_BC7_SRGB:        return MTLPixelFormatBC7_RGBAUnorm_sRGB;
        case DEYE_M3_TEX_RGBA16_FLOAT:    return MTLPixelFormatRGBA16Float;
        case DEYE_M3_TEX_R32_FLOAT:       return MTLPixelFormatR32Float;
        default:                          return MTLPixelFormatInvalid;
    }
}

static uint32_t m3_bytes_per_row_default(uint32_t fmt, uint32_t width) {
    uint32_t blocks = (width + 3u) / 4u;
    if (blocks == 0) blocks = 1;
    switch (fmt) {
        case DEYE_M3_TEX_BC1_UNORM:
        case DEYE_M3_TEX_BC1_SRGB:
        case DEYE_M3_TEX_BC4_UNORM:
            return blocks * 8u;
        case DEYE_M3_TEX_BC3_UNORM:
        case DEYE_M3_TEX_BC3_SRGB:
        case DEYE_M3_TEX_BC5_UNORM:
        case DEYE_M3_TEX_BC6H_RGB_UFLOAT:
        case DEYE_M3_TEX_BC6H_RGB_FLOAT:
        case DEYE_M3_TEX_BC7_UNORM:
        case DEYE_M3_TEX_BC7_SRGB:
            return blocks * 16u;
        case DEYE_M3_TEX_RGBA16_FLOAT:
            return width * 8u;
        default: // RGBA8 / R32F
            return width * 4u;
    }
}

static uint32_t m3_format_align_bytes(uint32_t fmt) {
    switch (fmt) {
        case DEYE_M3_TEX_BC1_UNORM:
        case DEYE_M3_TEX_BC1_SRGB:
        case DEYE_M3_TEX_BC4_UNORM:
        case DEYE_M3_TEX_RGBA16_FLOAT:
            return 8u;
        case DEYE_M3_TEX_BC3_UNORM:
        case DEYE_M3_TEX_BC3_SRGB:
        case DEYE_M3_TEX_BC5_UNORM:
        case DEYE_M3_TEX_BC6H_RGB_UFLOAT:
        case DEYE_M3_TEX_BC6H_RGB_FLOAT:
        case DEYE_M3_TEX_BC7_UNORM:
        case DEYE_M3_TEX_BC7_SRGB:
            return 16u;
        default: // RGBA8 / R32F
            return 4u;
    }
}

static BOOL m3_format_is_hdr_or_float(uint32_t fmt) {
    return fmt == DEYE_M3_TEX_BC6H_RGB_UFLOAT ||
           fmt == DEYE_M3_TEX_BC6H_RGB_FLOAT ||
           fmt == DEYE_M3_TEX_RGBA16_FLOAT ||
           fmt == DEYE_M3_TEX_R32_FLOAT;
}

// Submit decoded assets sooner so the GPU can release transient copies as
// subsequent meshes and textures are prepared. Mapped packs rarely need staging.
static const size_t kM3CopiedFlushBytes = 8u * 1024u * 1024u;
static const size_t kM3MappedFlushBytes = 64u * 1024u * 1024u;
// 128 MB zero-copy blit pipeline ceiling (pipelines GPU DMA with CPU encoding on 1-2 GB maps).
static const size_t kM3ZeroCopyFlushBytes = 128u * 1024u * 1024u;
// 64 MB private MTLHeap slab size for bindless map 2D textures (useHeaps: O(slabs) vs O(textures)).
static const NSUInteger kM3TexHeapSlabBytes = 64u * 1024u * 1024u;

// On memory-constrained Macs the caller supplies the descriptor for the
// mapped pack. Read only the requested ranges, keeping at most two staging
// buffers live. The GPU can consume one while the CPU fills the other.
static const size_t kM3StagingSlotBytes = 16u * 1024u * 1024u;

@interface DYE3PackRead : NSObject {
@public
    int fd;
    uintptr_t base;
    size_t length, rangeStart, fileOffset;
}
@end
@implementation DYE3PackRead
@end

// Only the buffers survive the first end_upload. Never borrow a pointer
// from the decoded tables, meshes or textures uploaded in the second scope.
@interface DYE3UploadRing : NSObject {
@public
    size_t used;
    unsigned slot;
    id<MTLBuffer> buffers[2];
    id<MTLCommandBuffer> commands[2];
}
@end
@implementation DYE3UploadRing
@end

static BOOL m3_open_read(DYE3Context *ctx, int fd, const uint8_t *pack, size_t length) {
    if (fd < 0 || !pack || !length || length > UINTPTR_MAX - (uintptr_t)pack) return YES;
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode)) return YES;
    // An unavailable descriptor permits mapped staging. A known size change
    // invalidates the mapping itself, so reject before opening the scope.
    if (st.st_size < 0 || (uint64_t)st.st_size != length) return NO;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || (flags & O_ACCMODE) != O_RDONLY) return YES;
    DYE3PackRead *r = [DYE3PackRead new];
    r->fd = fd;
    r->base = (uintptr_t)pack;
    r->length = length;
    ctx->packRead = r;
    return YES;
}

static BOOL m3_pack_contains(DYE3PackRead *r, const void *src, size_t bytes) {
    return r && (uintptr_t)src >= r->base && bytes <= r->length &&
           (uintptr_t)src - r->base <= r->length - bytes;
}

// A source starting in this pack must never fall back to copying past EOF.
static BOOL m3_pack_overrun(DYE3PackRead *r, const void *src, size_t bytes) {
    return m3_pack_contains(r, src, 0) && !m3_pack_contains(r, src, bytes);
}

static void m3_wait_upload_slot(DYE3Context *ctx, unsigned slot, BOOL reuse) {
    DYE3UploadRing *r = ctx->uploadRing;
    id<MTLCommandBuffer> cmd = r->commands[slot];
    if (!cmd) return;
    uint64_t start = ctx->uploadProfile ? m3_upload_now() : 0;
    [cmd waitUntilCompleted];
    if (reuse && ctx->uploadProfile) ctx->uploadProfile->reuseWaitNs += m3_upload_now() - start;
    if (cmd.status != MTLCommandBufferStatusCompleted) ctx->uploadFailed = YES;
    r->commands[slot] = nil;
}

// The encoder records addresses only. Fill a run of adjacent file ranges
// directly into its final staging addresses before committing the command.
static void m3_fill_pack_run(DYE3Context *ctx) {
    DYE3PackRead *r = ctx->packRead;
    DYE3UploadRing *ring = ctx->uploadRing;
    if (ctx->uploadFailed || r->rangeStart == ring->used) return;
    DYE3UploadProfile *p = ctx->uploadProfile;
    uint64_t start = p ? m3_upload_now() : 0;
    uint8_t *data = ring->buffers[ring->slot].contents;
    while (r->rangeStart < ring->used) {
        ssize_t got = pread(r->fd, data + r->rangeStart, ring->used - r->rangeStart, (off_t)r->fileOffset);
        if (p) p->readCalls++;
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) {
            if (p) p->readFailures++;
            ctx->uploadFailed = YES;
            break;
        }
        r->rangeStart += (size_t)got;
        r->fileOffset += (size_t)got;
        if (p) p->readBytes += (size_t)got;
    }
    if (p) p->readNs += m3_upload_now() - start;
}

// Non-ring batches may submit several commands before end_upload. Check
// each result and release completed commands as the next batch arrives.
static void m3_check_pending(DYE3Context *ctx, BOOL drain) {
    while (ctx->pendingUploads.count) {
        id<MTLCommandBuffer> cmd = ctx->pendingUploads.firstObject;
        if (drain) [cmd waitUntilCompleted];
        else if (cmd.status != MTLCommandBufferStatusCompleted && cmd.status != MTLCommandBufferStatusError) break;
        if (cmd.status != MTLCommandBufferStatusCompleted) ctx->uploadFailed = YES;
        [ctx->pendingUploads removeObjectAtIndex:0];
    }
}

void deye_m3_flush_uploads(DYE3Context *ctx, BOOL waitForCompletion) {
    if (!ctx) return;
    if (ctx->uploadCmd) {
        if (ctx->uploadBlit) {
            [ctx->uploadBlit endEncoding];
            ctx->uploadBlit = nil;
        }
        id<MTLCommandBuffer> cmd = ctx->uploadCmd;
        NSArray<id<MTLBuffer>> *retained = [ctx->uploadStaging copy];
        size_t payload = ctx->uploadStagingBytes + ctx->uploadBlitBytes;
        DYE3UploadRing *r = ctx->uploadRing;
        if (r) {
            m3_wait_upload_slot(ctx, r->slot, YES);
            if (ctx->packRead) {
                m3_fill_pack_run(ctx);
                ctx->packRead->rangeStart = 0;
            }
            r->used = 0;
        }
        ctx->uploadCmd = nil;
        // Keep staging buffers alive until GPU finishes the blit, then release automatically.
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            (void)cb;
            (void)retained;
        }];
        // A failed or truncated read must never submit partially filled bytes.
        if (ctx->pendingUploads) m3_check_pending(ctx, NO);
        if (!ctx->uploadFailed) {
            if (ctx->uploadProfile) m3_profile_upload_commit(ctx->uploadProfile, cmd, payload);
            else [cmd commit];
            ctx->lastUploadCmd = cmd;
            if (r) {
                r->commands[r->slot] = cmd;
                r->slot ^= 1u;
            } else {
                [ctx->pendingUploads addObject:cmd];
            }
        }
    }
    // Staging precedes command creation. Release it even if the queue failed
    // to return a command buffer and there was nothing to submit.
    [ctx->uploadStaging removeAllObjects];
    ctx->uploadStagingBytes = 0;
    ctx->uploadBlitBytes = 0;
    if (waitForCompletion && ctx->lastUploadCmd) {
        uint64_t start = ctx->uploadProfile ? m3_upload_now() : 0;
        if (ctx->uploadRing) {
            // Drain both slots even on early return or a failed read.
            m3_wait_upload_slot(ctx, 0, NO);
            m3_wait_upload_slot(ctx, 1, NO);
        } else if (ctx->pendingUploads) {
            m3_check_pending(ctx, YES);
        } else {
            [ctx->lastUploadCmd waitUntilCompleted];
        }
        if (ctx->uploadProfile) ctx->uploadProfile->waitNs += m3_upload_now() - start;
        ctx->lastUploadCmd = nil;
    }
}

uint64_t deye_m3_begin_upload(uint64_t host, int32_t fd, const uint8_t *pack, size_t pack_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || ctx->zeroCopyUpload || !m3_open_read(ctx, fd, pack, pack_len)) return 0;
        ctx->zeroCopyUpload = YES;
        ctx->uploadFailed = NO;
        m3_begin_upload_profile(ctx, YES);
        ctx->uploadRing = ctx->packRead ? [DYE3UploadRing new] : nil;
        ctx->pendingUploads = ctx->uploadRing ? nil : [NSMutableArray new];
        if (ctx->uploadProfile && ctx->packRead) ctx->uploadProfile->readBlock = kM3StagingSlotBytes;
        return 1;
    }
}

uint64_t deye_m3_end_upload(uint64_t host) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        id<MTLCommandBuffer> last = ctx->uploadCmd ?: ctx->lastUploadCmd;
        deye_m3_flush_uploads(ctx, YES);
        BOOL failed = ctx->uploadFailed || (last && last.status != MTLCommandBufferStatusCompleted);
        if (ctx->packRead && ctx->uploadProfile) ctx->uploadProfile->readFailed = failed;
        ctx->packRead = nil;
        // Only a successful direct map load keeps the two slots for the
        // following scene-table and shared-asset uploads. No frame uses them.
        if (!ctx->zeroCopyUpload || failed) ctx->uploadRing = nil;
        ctx->pendingUploads = ctx->zeroCopyUpload && !failed && !ctx->uploadRing ? [NSMutableArray new] : nil;
        ctx->uploadFailed = NO;
        for (uint32_t i = 0; i < 4u; i++) {
            ctx->noCopyPtr[i] = NULL;
            ctx->noCopyLen[i] = 0;
            ctx->noCopyBase[i] = 0;
            ctx->noCopyBuf[i] = nil;
        }
        ctx->noCopyCount = 0;
        ctx->zeroCopyUpload = NO;
        if (ctx->uploadProfile) m3_end_upload_profile(ctx, failed);
        return !failed;
    }
}

void deye_m3_set_max_tex_dim(uint64_t host, uint32_t max_dim) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return;
        ctx->maxTexDim = max_dim;
    }
}

static id<MTLBlitCommandEncoder> m3_upload_blit(DYE3Context *ctx) {
    if (!ctx->uploadBlit) {
        ctx->uploadCmd = [ctx->queue commandBuffer];
        ctx->uploadBlit = [ctx->uploadCmd blitCommandEncoder];
        if (!ctx->uploadBlit && (ctx->uploadRing || ctx->pendingUploads)) ctx->uploadFailed = YES;
    }
    return ctx->uploadBlit;
}

// Align each source offset for buffer and texture blits. The caller advances
// used only after filling the bytes or registering their deferred file range.
static id<MTLBuffer> m3_reserve_slot(DYE3Context *ctx, size_t bytes, NSUInteger *offset) {
    DYE3UploadRing *r = ctx->uploadRing;
    if (ctx->uploadFailed || !bytes || bytes > kM3StagingSlotBytes) {
        ctx->uploadFailed = YES;
        return nil;
    }
    size_t next = (r->used + 255u) & ~(size_t)255u;
    if (bytes > kM3StagingSlotBytes - next) {
        deye_m3_flush_uploads(ctx, NO);
        next = 0;
    }
    if (!r->used) {
        m3_wait_upload_slot(ctx, r->slot, YES);
        if (ctx->uploadFailed) return nil;
        if (!r->buffers[r->slot]) {
            r->buffers[r->slot] = [ctx->program->device newBufferWithLength:kM3StagingSlotBytes options:MTLResourceStorageModeShared];
            if (!r->buffers[r->slot]) { ctx->uploadFailed = YES; return nil; }
            if (ctx->packRead && ctx->uploadProfile) ctx->uploadProfile->stagingPeak += r->buffers[r->slot].allocatedSize;
        }
    }
    *offset = next;
    return r->buffers[r->slot];
}

static id<MTLBuffer> m3_stage_read(DYE3Context *ctx, const void *src, size_t bytes, NSUInteger *offset) {
    DYE3PackRead *r = ctx->packRead;
    if (!m3_pack_contains(r, src, bytes)) { ctx->uploadFailed = YES; return nil; }
    id<MTLBuffer> buffer = m3_reserve_slot(ctx, bytes, offset);
    if (!buffer) return nil;
    size_t used = ctx->uploadRing->used;
    size_t fileOffset = (uintptr_t)src - r->base;
    if (!used || *offset != used || fileOffset != r->fileOffset + (used - r->rangeStart)) {
        m3_fill_pack_run(ctx);
        if (ctx->uploadFailed) return nil;
        r->fileOffset = fileOffset;
        r->rangeStart = *offset;
    }
    ctx->uploadRing->used = *offset + bytes;
    ctx->uploadBlitBytes += bytes;
    if (ctx->uploadProfile) ctx->uploadProfile->readPayload += bytes;
    return buffer;
}

static id<MTLBuffer> m3_stage_bytes(DYE3Context *ctx, const void *src, size_t byteLen, NSUInteger *offset) {
    *offset = 0;
    if (ctx->uploadFailed) return nil;
    // Oversize decoded payloads keep their original one-off staging buffer.
    BOOL reuse = ctx->uploadRing && !ctx->zeroCopyUpload && byteLen <= kM3StagingSlotBytes;
    id<MTLBuffer> stg = reuse ? m3_reserve_slot(ctx, byteLen, offset) : nil;
    if (reuse && !stg) return nil;
    // Measure slot waits separately from the synchronous copy.
    uint64_t start = ctx->uploadProfile ? m3_upload_now() : 0;
    if (reuse) {
        memcpy((uint8_t *)stg.contents + *offset, src, byteLen);
        ctx->uploadRing->used = *offset + byteLen;
    } else {
        stg = [ctx->program->device newBufferWithBytes:src length:byteLen options:MTLResourceStorageModeShared];
    }
    if (ctx->uploadProfile) {
        ctx->uploadProfile->copyNs += m3_upload_now() - start;
        if (stg) {
            ctx->uploadProfile->copiedBytes += byteLen;
            ctx->uploadProfile->copiedCalls++;
        }
    }
    if (!stg) {
        if (ctx->uploadRing || ctx->pendingUploads) ctx->uploadFailed = YES;
        return nil;
    }
    if (!reuse) [ctx->uploadStaging addObject:stg];
    ctx->uploadStagingBytes += byteLen;
    return stg;
}

static size_t m3_page_size(void) {
    static size_t ps = 0;
    if (ps == 0) {
        int v = getpagesize();
        ps = (v > 0) ? (size_t)v : 16384u;
    }
    return ps;
}

// Zero-copy page-aligned staging for deye_m3_begin_upload..deye_m3_end_upload scopes.
// Falls back transparently to m3_stage_bytes whenever zeroCopyUpload is off,
// alignment requirements are unmet, or newBufferWithBytesNoCopy returns nil.
static id<MTLBuffer> m3_stage_or_nocopy(DYE3Context *ctx,
                                        const void *regionBase, size_t regionLen,
                                        const void *src, size_t byteLen,
                                        uint32_t alignReq, NSUInteger *outOffset) {
    *outOffset = 0;
    if (!ctx->zeroCopyUpload) {
        return m3_stage_bytes(ctx, src, byteLen, outOffset);
    }
    id<MTLDevice> dev = ctx->program->device;
    const size_t ps = m3_page_size();
    const uintptr_t srcAddr = (uintptr_t)src;

    // 1. Fast path: reuse whole-region zero-copy MTLBuffer (e.g. entire mmap'd .pack textures slice).
    if (regionBase && regionLen >= 4096u) {
        const uintptr_t regStart = (uintptr_t)regionBase;
        if (srcAddr >= regStart && byteLen <= regionLen && srcAddr - regStart <= regionLen - byteLen) {
            id<MTLBuffer> cached = nil;
            uintptr_t cachedBase = 0;
            for (uint32_t i = 0; i < ctx->noCopyCount; i++) {
                if (ctx->noCopyPtr[i] == regionBase && ctx->noCopyLen[i] == regionLen) {
                    cached = ctx->noCopyBuf[i];
                    cachedBase = ctx->noCopyBase[i];
                    break;
                }
            }
            if (!cached && ctx->noCopyCount < 4u) {
                uintptr_t base = regStart & ~(uintptr_t)(ps - 1u);
                size_t delta = (size_t)(regStart - base);
                size_t span = (delta + regionLen + ps - 1u) & ~(ps - 1u);
                if (span > 0 && span <= (size_t)dev.maxBufferLength) {
                    uint64_t t = ctx->uploadProfile ? m3_upload_now() : 0;
                    if (span >= 65536u) {
                        (void)madvise((void *)base, span, MADV_SEQUENTIAL);
                    }
                    id<MTLBuffer> buf = [dev newBufferWithBytesNoCopy:(void *)base
                                                               length:span
                                                              options:MTLResourceStorageModeShared
                                                          deallocator:nil];
                    if (ctx->uploadProfile) m3_record_upload_wrap(&ctx->uploadProfile->region, t, regionLen, buf);
                    if (buf) {
                        uint32_t idx = ctx->noCopyCount++;
                        ctx->noCopyPtr[idx] = regionBase;
                        ctx->noCopyLen[idx] = regionLen;
                        ctx->noCopyBase[idx] = base;
                        ctx->noCopyBuf[idx] = buf;
                        cached = buf;
                        cachedBase = base;
                    }
                }
            }
            if (cached) {
                size_t off = (size_t)(srcAddr - cachedBase);
                if ((alignReq <= 1u || (off % alignReq) == 0u) && off <= cached.length && byteLen <= cached.length - off) {
                    *outOffset = (NSUInteger)off;
                    ctx->uploadBlitBytes += byteLen;
                    if (ctx->uploadProfile) {
                        ctx->uploadProfile->regionBytes += byteLen;
                        ctx->uploadProfile->regionCalls++;
                    }
                    return cached;
                }
            }
        }
    }

    // 2. Single-slice zero-copy wrap (e.g. deye_m3_upload_geometry or region > maxBufferLength).
    if (byteLen >= 4096u) {
        uintptr_t base = srcAddr & ~(uintptr_t)(ps - 1u);
        size_t delta = (size_t)(srcAddr - base);
        size_t span = (delta + byteLen + ps - 1u) & ~(ps - 1u);
        if ((alignReq <= 1u || (delta % alignReq) == 0u) && span > 0 && span <= (size_t)dev.maxBufferLength) {
            uint64_t start = ctx->uploadProfile ? m3_upload_now() : 0;
            if (span >= 65536u) (void)madvise((void *)base, span, MADV_SEQUENTIAL);
            id<MTLBuffer> buf = [dev newBufferWithBytesNoCopy:(void *)base
                                                       length:span
                                                      options:MTLResourceStorageModeShared
                                                  deallocator:nil];
            if (ctx->uploadProfile) {
                DYE3UploadProfile *p = ctx->uploadProfile;
                m3_record_upload_wrap(p->inGeometry ? &p->geometry : &p->slice, start, byteLen, buf);
                if (buf) {
                    p->singleBytes += byteLen;
                    p->singleCalls++;
                }
            }
            if (buf) {
                [ctx->uploadStaging addObject:buf];
                *outOffset = (NSUInteger)delta;
                ctx->uploadBlitBytes += byteLen;
                return buf;
            }
        }
    }

    // 3. Safe fallback (small or unaligned slice, or VM wrap unavailable).
    return m3_stage_bytes(ctx, src, byteLen, outOffset);
}

static void m3_maybe_flush_uploads(DYE3Context *ctx) {
    const size_t limit = ctx->zeroCopyUpload ? kM3MappedFlushBytes :
                         ctx->uploadRing ? kM3StagingSlotBytes : kM3CopiedFlushBytes;
    if (ctx->uploadStagingBytes >= limit || ctx->uploadBlitBytes >= kM3ZeroCopyFlushBytes) {
        deye_m3_flush_uploads(ctx, NO);
    }
}

static id<MTLBuffer> m3_upload_buffer(DYE3Context *ctx, const void *src, size_t byteLen, BOOL required) {
    if (!ctx || !src || byteLen == 0) return nil;
    id<MTLDevice> dev = ctx->program->device;
    if (byteLen > dev.maxBufferLength || m3_pack_overrun(ctx->packRead, src, byteLen)) return nil;
    id<MTLBuffer> priv = [dev newBufferWithLength:byteLen options:MTLResourceStorageModePrivate];
    if (!priv) {
        // An unavailable optional destination can fall back to CPU visibility.
        // Staging or command failures still invalidate the whole upload.
        if (required && ctx->uploadRing) ctx->uploadFailed = YES;
        return nil;
    }
    DYE3PackRead *r = ctx->packRead;
    if (byteLen >= 256u * 1024u && !(byteLen & 3u) && m3_pack_contains(r, src, byteLen)) {
        for (size_t dest = 0; dest < byteLen; ) {
            size_t n = MIN(kM3StagingSlotBytes, byteLen - dest);
            NSUInteger srcOff = 0;
            id<MTLBuffer> staging = m3_stage_read(ctx, (const uint8_t *)src + dest, n, &srcOff);
            if (!staging) return nil;
            id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
            if (!blit) return nil;
            [blit copyFromBuffer:staging sourceOffset:srcOff toBuffer:priv destinationOffset:dest size:n];
            deye_m3_flush_uploads(ctx, NO);
            if (ctx->uploadFailed) return nil;
            dest += n;
        }
        return priv;
    }
    NSUInteger srcOff = 0;
    id<MTLBuffer> staging = ((byteLen & 3u) == 0u)
        ? m3_stage_or_nocopy(ctx, NULL, 0, src, byteLen, 4u, &srcOff)
        : m3_stage_bytes(ctx, src, byteLen, &srcOff);
    id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
    if (!staging || !blit) return nil;
    [blit copyFromBuffer:staging sourceOffset:srcOff toBuffer:priv destinationOffset:0 size:byteLen];
    m3_maybe_flush_uploads(ctx);
    return priv;
}

static id<MTLBuffer> m3_upload_private_buffer(DYE3Context *ctx, const void *src, size_t byteLen) {
    return m3_upload_buffer(ctx, src, byteLen, YES);
}

static id<MTLTexture> m3_alloc_heap_tex2d(DYE3Context *ctx, MTLTextureDescriptor *td, BOOL *outOnHeap) {
    id<MTLDevice> dev = ctx->program->device;
    MTLSizeAndAlign sa = [dev heapTextureSizeAndAlignWithDescriptor:td];
    if (sa.size > 0 && sa.size <= kM3TexHeapSlabBytes) {
        // Try most recent heap slab first (O(1) fast path).
        if (ctx->texHeaps.count > 0) {
            id<MTLTexture> t = [ctx->texHeaps.lastObject newTextureWithDescriptor:td];
            if (t) { *outOnHeap = YES; return t; }
        }
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.size = kM3TexHeapSlabBytes;
        hd.storageMode = MTLStorageModePrivate;
        hd.type = MTLHeapTypeAutomatic;
        hd.hazardTrackingMode = MTLHazardTrackingModeTracked;
        id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
        if (heap) {
            [ctx->texHeaps addObject:heap];
            id<MTLTexture> t = [heap newTextureWithDescriptor:td];
            if (t) { *outOnHeap = YES; return t; }
        }
    }
    *outOnHeap = NO;
    return [dev newTextureWithDescriptor:td];
}

id<MTLBuffer> deye_m3_upload_ring_buf(id<MTLDevice> dev, id<MTLBuffer> __strong *slotBuf, const void *src, size_t bytes) {
    if (!src || bytes == 0) return nil;
    size_t aligned = (bytes + 255u) & ~((size_t)255u);
    if (!*slotBuf || (*slotBuf).length < aligned) {
        size_t cap = aligned;
        if (*slotBuf && (*slotBuf).length * 2 > cap) cap = (*slotBuf).length * 2;
        *slotBuf = [dev newBufferWithLength:cap options:MTLResourceStorageModeShared];
    }
    if (!*slotBuf) return nil;
    memcpy((*slotBuf).contents, src, bytes);
    return *slotBuf;
}

BOOL deye_m3_rebuild_tex2d_table_slot(DYE3Context *ctx, uint32_t slot) {
    if (!ctx || slot >= DEYE_M3_OUTPUT_RING_SIZE) return NO;
    id<MTLDevice> dev = ctx->program->device;
    uint32_t count = (uint32_t)ctx->tex2dObjs.count;
    if (count < ctx->tex2dCapacity) count = ctx->tex2dCapacity;
    if (count == 0) count = 1;
    size_t needed = (size_t)count * sizeof(MTLResourceID);
    if (!ctx->tex2dTable[slot] || ctx->tex2dTable[slot].length < needed) {
        ctx->tex2dTable[slot] = [dev newBufferWithLength:needed options:MTLResourceStorageModeShared];
    }
    MTLResourceID *ids = (MTLResourceID *)ctx->tex2dTable[slot].contents;
    if (!ids) return NO;
    MTLResourceID fallback = ctx->defWhite2D.gpuResourceID;
    for (uint32_t i = 0; i < count; i++) {
        id<MTLTexture> t = (i < ctx->tex2dObjs.count) ? ctx->tex2dObjs[i] : nil;
        ids[i] = t ? t.gpuResourceID : fallback;
    }
    ctx->tex2dTableDirty[slot] = NO;
    return YES;
}

BOOL deye_m3_rebuild_parallax_table(DYE3Context *ctx) {
    if (!ctx) return NO;
    id<MTLDevice> dev = ctx->program->device;
    uint32_t count = (uint32_t)ctx->parallaxCubeObjs.count;
    if (count == 0) count = 1;
    size_t needed = (size_t)count * sizeof(MTLResourceID);
    if (!ctx->parallaxCubeTable || ctx->parallaxCubeTable.length < needed) {
        ctx->parallaxCubeTable = [dev newBufferWithLength:needed options:MTLResourceStorageModeShared];
    }
    MTLResourceID *ids = (MTLResourceID *)ctx->parallaxCubeTable.contents;
    if (!ids) return NO;
    MTLResourceID fallback = ctx->defCube.gpuResourceID;
    for (uint32_t i = 0; i < count; i++) {
        id<MTLTexture> t = (i < ctx->parallaxCubeObjs.count) ? ctx->parallaxCubeObjs[i] : nil;
        ids[i] = t ? t.gpuResourceID : fallback;
    }
    ctx->parallaxTableDirty = NO;
    return YES;
}

static id<MTLTexture> m3_make_solid_2d(DYE3Context *ctx, const uint8_t rgba[4]) {
    id<MTLDevice> dev = ctx->program->device;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:1 height:1 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    [tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:rgba bytesPerRow:4];
    return tex;
}

BOOL deye_m3_make_defaults(DYE3Context *ctx) {
    id<MTLDevice> dev = ctx->program->device;
    const uint8_t white[4] = {255, 255, 255, 255};
    const uint8_t black[4] = {0, 0, 0, 0};
    const uint8_t flatN[4] = {128, 128, 255, 255};
    ctx->defWhite2D      = m3_make_solid_2d(ctx, white);
    ctx->defBlack2D      = m3_make_solid_2d(ctx, black);
    {
        MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                      width:1 height:1 mipmapped:NO];
        dd.storageMode = MTLStorageModePrivate;
        dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        ctx->defDepth2D = [dev newTextureWithDescriptor:dd];
        if (ctx->defDepth2D) {
            id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.depthAttachment.texture = ctx->defDepth2D;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            rp.depthAttachment.clearDepth = 0.0;
            id<MTLRenderCommandEncoder> clr = [cb renderCommandEncoderWithDescriptor:rp];
            if (!clr) return NO;
            [clr endEncoding];
            [cb commit];
        }
    }
    ctx->defFlatNormal2D = m3_make_solid_2d(ctx, flatN);
    ctx->defNoise2D      = m3_make_solid_2d(ctx, flatN);
    ctx->defPalette2D    = m3_make_solid_2d(ctx, white);

    // 1x1 default cube
    {
        MTLTextureDescriptor *td = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                         size:1 mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        ctx->defCube = [dev newTextureWithDescriptor:td];
        const uint8_t skyPx[4] = {168, 194, 219, 255};
        for (NSUInteger f = 0; f < 6; f++) {
            [ctx->defCube replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 slice:f withBytes:skyPx bytesPerRow:4 bytesPerImage:4];
        }
    }
    // 1x1x1 default cube array
    {
        MTLTextureDescriptor *td = [MTLTextureDescriptor new];
        td.textureType = MTLTextureTypeCubeArray;
        td.pixelFormat = MTLPixelFormatRGBA8Unorm;
        td.width = 1; td.height = 1; td.arrayLength = 1; td.mipmapLevelCount = 1;
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        ctx->defCubeArray = [dev newTextureWithDescriptor:td];
        for (NSUInteger f = 0; f < 6; f++) {
            [ctx->defCubeArray replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 slice:f withBytes:black bytesPerRow:4 bytesPerImage:4];
        }
    }
    // 1x1x1 default 3D volume (probes, smoke volumes/masks)
    {
        MTLTextureDescriptor *td = [MTLTextureDescriptor new];
        td.textureType = MTLTextureType3D;
        td.pixelFormat = MTLPixelFormatRGBA8Unorm;
        td.width = 1; td.height = 1; td.depth = 1; td.mipmapLevelCount = 1;
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        ctx->defVol3D = [dev newTextureWithDescriptor:td];
        [ctx->defVol3D replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1) mipmapLevel:0 slice:0 withBytes:black bytesPerRow:4 bytesPerImage:4];
        ctx->defSmokeNoise3D = [dev newTextureWithDescriptor:td];
        [ctx->defSmokeNoise3D replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1) mipmapLevel:0 slice:0 withBytes:flatN bytesPerRow:4 bytesPerImage:4];
    }
    // 2x2x2 identity 3D LUT
    {
        uint8_t lut2[2 * 2 * 2 * 4];
        for (uint32_t z = 0; z < 2; z++) {
            for (uint32_t y = 0; y < 2; y++) {
                for (uint32_t x = 0; x < 2; x++) {
                    size_t o = ((z * 2u + y) * 2u + x) * 4u;
                    lut2[o + 0] = (uint8_t)(x * 255u);
                    lut2[o + 1] = (uint8_t)(y * 255u);
                    lut2[o + 2] = (uint8_t)(z * 255u);
                    lut2[o + 3] = 255u;
                }
            }
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor new];
        td.textureType = MTLTextureType3D;
        td.pixelFormat = MTLPixelFormatRGBA8Unorm;
        td.width = 2; td.height = 2; td.depth = 2; td.mipmapLevelCount = 1;
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        ctx->defLut3D = [dev newTextureWithDescriptor:td];
        [ctx->defLut3D replaceRegion:MTLRegionMake3D(0, 0, 0, 2, 2, 2) mipmapLevel:0 slice:0 withBytes:lut2 bytesPerRow:8 bytesPerImage:16];
    }

    // Seed minimal non-null dummy storage buffers so empty scenes never bind nil buffers.
    uint32_t zeroWords[64];
    memset(zeroWords, 0, sizeof(zeroWords));
    ctx->probeVolsBuf    = [dev newBufferWithBytes:zeroWords length:sizeof(DeyeM3ProbeVolume) options:MTLResourceStorageModeShared];
    ctx->envMapsBuf      = [dev newBufferWithBytes:zeroWords length:sizeof(DeyeM3EnvMapVolume) options:MTLResourceStorageModeShared];
    ctx->indoorLightsBuf = [dev newBufferWithBytes:zeroWords length:sizeof(DeyeM3IndoorLight) options:MTLResourceStorageModeShared];
    ctx->slotListsBuf    = [dev newBufferWithBytes:zeroWords length:16 options:MTLResourceStorageModeShared];

    return ctx->defWhite2D && ctx->defBlack2D && ctx->defDepth2D && ctx->defFlatNormal2D &&
           ctx->defNoise2D && ctx->defPalette2D && ctx->defCube && ctx->defCubeArray &&
           ctx->defVol3D && ctx->defSmokeNoise3D && ctx->defLut3D;
}

// -----------------------------------------------------------------------------
// Geometry & Scene Table Uploads
// -----------------------------------------------------------------------------

uint64_t deye_m3_upload_geometry(uint64_t host, const uint8_t *bytes, size_t byte_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || !bytes || byte_len == 0) return 0;
        uint64_t start = ctx->uploadProfile ? m3_upload_now() : 0;
        if (ctx->uploadProfile) ctx->uploadProfile->inGeometry = YES;
        ctx->geomBuf = m3_upload_private_buffer(ctx, bytes, byte_len);
        if (!ctx->geomBuf && ctx->zeroCopyUpload) ctx->uploadFailed = YES;
        if (ctx->uploadProfile) {
            ctx->uploadProfile->inGeometry = NO;
            ctx->uploadProfile->geometryNs += m3_upload_now() - start;
            ctx->uploadProfile->geometryBytes += byte_len;
        }
        return ctx->geomBuf ? 1 : 0;
    }
}

uint64_t deye_m3_upload_slots(uint64_t host, const DeyeM3Slot *slots, size_t count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || !slots || count == 0) return 0;
        ctx->slotsBuf = m3_upload_private_buffer(ctx, slots, count * sizeof(DeyeM3Slot));
        return ctx->slotsBuf ? 1 : 0;
    }
}

uint64_t deye_m3_upload_materials(uint64_t host, const DeyeM3Material *mats, size_t count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || !mats || count == 0) return 0;
        ctx->materialsBuf = m3_upload_private_buffer(ctx, mats, count * sizeof(DeyeM3Material));
        return ctx->materialsBuf ? 1 : 0;
    }
}

void deye_m3_clear_batch_bounds(DYE3Context *ctx) {
    ctx->batchBoundsBuf = nil;
    ctx->batchBoundsCount = 0;
    ctx->mapOrderBuf = nil;
    ctx->mapOrderTotal = 0;
    memset(ctx->mapStageOffset, 0, sizeof(ctx->mapStageOffset));
    memset(ctx->mapStageCount, 0, sizeof(ctx->mapStageCount));
    for (uint32_t s = 0; s < DEYE_M3_OUTPUT_RING_SIZE; s++) {
        ctx->mapIcb[s] = nil;
        ctx->mapIcbArgBuf[s] = nil;
    }
    ctx->hizValid = NO;
}

uint64_t deye_m3_upload_batches(uint64_t host, const DeyeM3DrawBatch *batches, size_t count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        ctx->batches = NULL;
        ctx->batchData = nil;
        ctx->batchesBuf = nil;
        ctx->batchCount = 0;
        deye_m3_clear_batch_bounds(ctx);
        if (count == 0) return 1;
        if (!batches || count > UINT32_MAX || count > ctx->program->device.maxBufferLength / sizeof(*batches)) return 0;
        NSData *data = [[NSData alloc] initWithBytes:batches length:count * sizeof(*batches)];
        if (!data.bytes) return 0;
        ctx->batchesBuf = m3_upload_private_buffer(ctx, data.bytes, data.length);
        if (!ctx->batchesBuf) return 0;
        ctx->batchData = data;
        ctx->batches = data.bytes;
        ctx->batchCount = count;
        return 1;
    }
}

static BOOL m3_map_drawable(const DeyeM3DrawBatch *b) {
    return !(b->flags & DEYE_M3_BATCH_SKYBOX) && b->index_count && b->instance_count &&
           b->stage < DEYE_M3_NUM_STAGES;
}

// A successful upload tells Blood to skip its CPU visibility list. Publish the
// draw order only after every slot can actually cull and encode the map.
static BOOL m3_prepare_batch_order(DYE3Context *ctx) {
    for (size_t i = 0; i < ctx->batchCount; i++) {
        const DeyeM3DrawBatch *b = &ctx->batches[i];
        if (!m3_map_drawable(b)) continue;
        int cull = (b->flags & DEYE_M3_BATCH_DOUBLE_SIDED) ? 1 : 0;
        ctx->mapStageCount[b->stage][cull]++;
    }
    uint32_t cursor[DEYE_M3_NUM_STAGES][2];
    uint32_t total = 0;
    for (uint32_t st = 0; st < DEYE_M3_NUM_STAGES; st++) {
        for (int c = 0; c < 2; c++) {
            cursor[st][c] = total;
            ctx->mapStageOffset[st][c] = total;
            total += ctx->mapStageCount[st][c];
        }
    }
    if (!total) return NO;
    uint32_t *order = malloc((size_t)total * sizeof(*order));
    if (!order) return NO;
    for (size_t i = 0; i < ctx->batchCount; i++) {
        const DeyeM3DrawBatch *b = &ctx->batches[i];
        if (!m3_map_drawable(b)) continue;
        int cull = (b->flags & DEYE_M3_BATCH_DOUBLE_SIDED) ? 1 : 0;
        order[cursor[b->stage][cull]++] = (uint32_t)i;
    }
    ctx->mapOrderBuf = m3_upload_buffer(ctx, order, (size_t)total * sizeof(*order), NO);
    free(order);
    if (!ctx->mapOrderBuf) return NO;

    id<MTLDevice> dev = ctx->program->device;
    MTLIndirectCommandBufferDescriptor *icbd = [MTLIndirectCommandBufferDescriptor new];
    icbd.commandTypes = MTLIndirectCommandTypeDrawIndexed;
    icbd.inheritBuffers = YES;
    icbd.inheritPipelineState = YES;
    icbd.maxVertexBufferBindCount = 0;
    icbd.maxFragmentBufferBindCount = 0;
    for (uint32_t s = 0; s < DEYE_M3_OUTPUT_RING_SIZE; s++) {
        ctx->mapIcb[s] = [dev newIndirectCommandBufferWithDescriptor:icbd maxCommandCount:total
                                                            options:MTLResourceStorageModePrivate];
        if (!ctx->mapIcb[s]) return NO;
        ctx->mapIcbArgBuf[s] = [dev newBufferWithLength:sizeof(MTLResourceID) options:MTLResourceStorageModeShared];
        MTLResourceID *rid = ctx->mapIcbArgBuf[s].contents;
        if (!rid) return NO;
        *rid = ctx->mapIcb[s].gpuResourceID;
    }
    ctx->mapOrderTotal = total;
    return YES;
}

uint64_t deye_m3_upload_batch_bounds(uint64_t host, const float *aabb_min_max_6f, size_t batch_count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        deye_m3_clear_batch_bounds(ctx);
        if (!aabb_min_max_6f || !batch_count || batch_count != ctx->batchCount ||
            !ctx->batches || !ctx->batchesBuf || !ctx->program->cullAndEncodeIcbPipe) return 0;
        // Pack 6 floats/batch into 2x float4 (32 bytes/batch) for coalesced GPU loads.
        float *packed = (float *)calloc(batch_count * 8u, sizeof(float));
        if (!packed) return 0;
        for (size_t i = 0; i < batch_count; i++) {
            const float *s = aabb_min_max_6f + i * 6u;
            float *d = packed + i * 8u;
            d[0] = s[0]; d[1] = s[1]; d[2] = s[2]; d[3] = 0.0f;
            d[4] = s[3]; d[5] = s[4]; d[6] = s[5]; d[7] = 0.0f;
        }
        ctx->batchBoundsBuf = m3_upload_buffer(ctx, packed, batch_count * 32u, NO);
        free(packed);
        if (!ctx->batchBoundsBuf) return 0;
        ctx->batchBoundsCount = batch_count;

        if (!m3_prepare_batch_order(ctx)) {
            deye_m3_clear_batch_bounds(ctx);
            return 0;
        }
        return 1;
    }
}

uint64_t deye_m3_upload_probes(uint64_t host, const DeyeM3ProbeVolume *vols, size_t count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (!vols || count == 0) return 1;
        ctx->probeVolsBuf = m3_upload_private_buffer(ctx, vols, count * sizeof(DeyeM3ProbeVolume));
        return ctx->probeVolsBuf ? 1 : 0;
    }
}

uint64_t deye_m3_upload_env_maps(uint64_t host, const DeyeM3EnvMapVolume *vols, size_t count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (!vols || count == 0) return 1;
        ctx->envMapsBuf = m3_upload_private_buffer(ctx, vols, count * sizeof(DeyeM3EnvMapVolume));
        return ctx->envMapsBuf ? 1 : 0;
    }
}

uint64_t deye_m3_upload_indoor_lights(uint64_t host, const DeyeM3IndoorLight *lights, size_t count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (!lights || count == 0) return 1;
        ctx->indoorLightsBuf = m3_upload_private_buffer(ctx, lights, count * sizeof(DeyeM3IndoorLight));
        return ctx->indoorLightsBuf ? 1 : 0;
    }
}

uint64_t deye_m3_upload_slot_lists(uint64_t host, const uint32_t *indices, size_t count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (!indices || count == 0) return 1;
        ctx->slotListsBuf = m3_upload_private_buffer(ctx, indices, count * sizeof(uint32_t));
        return ctx->slotListsBuf ? 1 : 0;
    }
}

// -----------------------------------------------------------------------------
// Bindless 2D & Cubemap / 3D Texture Uploads (Blit to MTLStorageModePrivate)
// -----------------------------------------------------------------------------

static size_t m3_block_dim(uint32_t format) {
    return format >= DEYE_M3_TEX_BC1_UNORM && format <= DEYE_M3_TEX_BC7_SRGB ? 4u : 1u;
}

static BOOL m3_valid_mip(uint32_t format, const DeyeM3MipSlice *s) {
    size_t block = m3_block_dim(format), align = m3_format_align_bytes(format);
    size_t stride = s->bytes_per_row;
    size_t plane = ((s->height + block - 1u) / block) * stride;
    return s->width && s->height && s->depth && stride >= ((s->width + block - 1u) / block) * align &&
           stride % align == 0 && plane <= s->byte_len / s->depth && plane * s->depth == s->byte_len;
}

// The pack stores one padded row per four vertical pixels for BC formats.
// Keep each blit on a block boundary except for the final partial block.
static BOOL m3_copy_mip(DYE3Context *ctx, id<MTLTexture> tex, uint32_t format,
                        const DeyeM3MipSlice *s, size_t level, uint32_t face,
                        uint32_t expectedW, uint32_t expectedH, const void *regionBase, size_t regionLen) {
    if (ctx->uploadFailed || m3_pack_overrun(ctx->packRead, regionBase, regionLen)) return NO;
    DYE3PackRead *r = m3_pack_contains(ctx->packRead, regionBase, regionLen) ? ctx->packRead : nil;
    BOOL volume = tex.textureType == MTLTextureType3D;
    if (!s->data || !s->byte_len) return !r && !volume;
    uint32_t width = s->width ? s->width : expectedW;
    uint32_t height = s->height ? s->height : expectedH;
    size_t depth = volume ? s->depth : 1u;
    uint32_t align = m3_format_align_bytes(format);
    size_t stride = s->bytes_per_row ? s->bytes_per_row : m3_bytes_per_row_default(format, width);
    size_t block = m3_block_dim(format);
    size_t rows = (height + block - 1u) / block;
    size_t plane = rows * stride;
    if (r && !volume && (s->width != expectedW || s->height != expectedH || !m3_valid_mip(format, s))) return NO;
    // Group whole depth planes when possible. A plane larger than a
    // staging slot uses multiple row runs, each at the same destination z.
    if (r && stride > kM3StagingSlotBytes) return NO;
    size_t rowsPerBlit = r ? MIN(rows, kM3StagingSlotBytes / stride) : rows;
    size_t planesPerBlit = r ? MAX(1u, kM3StagingSlotBytes / plane) : depth;
    for (size_t z = 0; z < depth; z += planesPerBlit) {
        size_t planes = MIN(planesPerBlit, depth - z);
        for (size_t row = 0; row < rows; row += rowsPerBlit) {
            size_t count = MIN(rowsPerBlit, rows - row);
            size_t pitch = r || volume ? count * stride : s->byte_len;
            NSUInteger offset = 0;
            id<MTLBuffer> src;
            if (r) {
                const uint8_t *data = s->data + z * plane + row * stride;
                src = m3_stage_read(ctx, data, pitch * planes, &offset);
            } else if (volume) {
                // External and decoded probe bytes may expire before end_upload.
                src = m3_stage_bytes(ctx, s->data, s->byte_len, &offset);
            } else {
                src = m3_stage_or_nocopy(ctx, regionBase, regionLen, s->data, s->byte_len, align, &offset);
            }
            if (!src) return NO;
            // Reserving rows may have committed the previous batch.
            id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
            if (!blit) return NO;
            size_t y = row * block;
            [blit copyFromBuffer:src sourceOffset:offset sourceBytesPerRow:stride sourceBytesPerImage:pitch
                      sourceSize:MTLSizeMake(width, MIN(count * block, height - y), planes)
                       toTexture:tex destinationSlice:face destinationLevel:level destinationOrigin:MTLOriginMake(0, y, z)];
        }
    }
    return YES;
}

static id<MTLTexture> m3_create_and_upload_2d(DYE3Context *ctx, uint32_t format,
                                              uint32_t width, uint32_t height,
                                              const DeyeM3MipSlice *mips, size_t mipCount,
                                              const void *regionBase, size_t regionLen,
                                              BOOL useHeap, BOOL *outOnHeap) {
    MTLPixelFormat pf = deye_m3_pixel_format(format);
    if (pf == MTLPixelFormatInvalid || !width || !height || !mips || mipCount == 0) return nil;

    // Optional mip-0 cap for surface 2D textures (e.g. maxTexDim=1024 skips mip 0 of 2048^2 BC7 -> 4x less VRAM).
    // Never downcaps 1-mip lightmaps, HDR/float textures, fire assets, or flipbooks.
    size_t skip = 0;
    uint32_t effW = width;
    uint32_t effH = height;
    if (useHeap && ctx->maxTexDim > 0u && mipCount > 1u && !m3_format_is_hdr_or_float(format)) {
        while (skip + 1u < mipCount && (effW > ctx->maxTexDim || effH > ctx->maxTexDim)) {
            const DeyeM3MipSlice *next = &mips[skip + 1u];
            if (!next->data || next->byte_len == 0) break;
            skip++;
            effW = next->width ? next->width : ((width >> skip) ? (width >> skip) : 1u);
            effH = next->height ? next->height : ((height >> skip) ? (height >> skip) : 1u);
        }
    }
    const size_t effMipCount = mipCount - skip;

    id<MTLDevice> dev = ctx->program->device;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
                                                                                  width:effW
                                                                                 height:effH
                                                                              mipmapped:(effMipCount > 1)];
    td.mipmapLevelCount = effMipCount;
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead;
    BOOL onHeap = NO;
    uint64_t start = ctx->uploadProfile ? m3_upload_now() : 0;
    id<MTLTexture> tex = useHeap ? m3_alloc_heap_tex2d(ctx, td, &onHeap) : [dev newTextureWithDescriptor:td];
    if (ctx->uploadProfile) m3_record_upload_texture(ctx->uploadProfile, start, tex);
    if (outOnHeap) *outOnHeap = onHeap;
    if (!tex) return nil;

    for (size_t m = 0; m < effMipCount; m++) {
        if (!m3_copy_mip(ctx, tex, format, &mips[skip + m], m, 0, MAX(1u, effW >> m), MAX(1u, effH >> m),
                         regionBase, regionLen)) return nil;
    }
    m3_maybe_flush_uploads(ctx);
    return tex;
}

uint64_t deye_m3_reserve_textures(uint64_t host, uint32_t capacity) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        ctx->tex2dCapacity = capacity;
        while ((uint32_t)ctx->tex2dObjs.count < capacity) {
            [ctx->tex2dObjs addObject:ctx->defWhite2D];
        }
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) ctx->tex2dTableDirty[i] = YES;
        return 1;
    }
}

static uint64_t m3_upload_texture_2d_impl(uint64_t host, uint32_t slot, uint32_t format,
                                          uint32_t width, uint32_t height,
                                          const DeyeM3MipSlice *mips, size_t mip_count,
                                          const void *regionBase, size_t regionLen,
                                          BOOL retireOld) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || slot == DEYE_M3_NONE) return 0;
        if ((slot & DEYE_M3_SHARED_TEX_FLAG) != 0u) {
            uint32_t idx = slot & ~DEYE_M3_SHARED_TEX_FLAG;
            if (idx >= 65536u) return 0;
            BOOL onHeap = NO;
            id<MTLTexture> tex = m3_create_and_upload_2d(ctx, format, width, height, mips, mip_count,
                                                         regionBase, regionLen, NO, &onHeap);
            if (!tex) return 0;
            while ((uint32_t)ctx->sharedTexObjs.count <= idx) {
                [ctx->sharedTexObjs addObject:ctx->defWhite2D];
            }
            ctx->sharedTexObjs[idx] = tex;
            return 1;
        }
        if (slot >= 65536u) return 0;
        BOOL onHeap = NO;
        id<MTLTexture> tex = m3_create_and_upload_2d(ctx, format, width, height, mips, mip_count,
                                                     regionBase, regionLen, YES, &onHeap);
        if (!tex) return 0;
        while ((uint32_t)ctx->tex2dObjs.count <= slot) {
            [ctx->tex2dObjs addObject:ctx->defWhite2D];
        }
        if (retireOld) {
            id<MTLTexture> oldTex = ctx->tex2dObjs[slot];
            if (oldTex && oldTex != ctx->defWhite2D) {
                [ctx->retiredTex[ctx->activeSlot] addObject:oldTex];
            }
        }
        ctx->tex2dObjs[slot] = tex;
        if (!onHeap) [ctx->tex2dStandalone addObject:tex];
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) ctx->tex2dTableDirty[i] = YES;
        return 1;
    }
}

uint64_t deye_m3_upload_texture_2d(uint64_t host, uint32_t slot, uint32_t format,
                                   uint32_t width, uint32_t height,
                                   const DeyeM3MipSlice *mips, size_t mip_count) {
    return m3_upload_texture_2d_impl(host, slot, format, width, height, mips, mip_count, NULL, 0, NO);
}

static id<MTLTexture> m3_create_and_upload_cube(DYE3Context *ctx, uint32_t format, uint32_t size,
                                                uint32_t cubeCount, uint32_t mipCount,
                                                const DeyeM3MipSlice *slices, size_t totalSlices,
                                                const void *regionBase, size_t regionLen,
                                                BOOL isArray) {
    MTLPixelFormat pf = deye_m3_pixel_format(format);
    if (pf == MTLPixelFormatInvalid || !size || !cubeCount || !mipCount || mipCount > 32u || !slices) return nil;
    if (totalSlices < (size_t)cubeCount * 6u * (size_t)mipCount) return nil;
    id<MTLDevice> dev = ctx->program->device;
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = isArray ? MTLTextureTypeCubeArray : MTLTextureTypeCube;
    td.pixelFormat = pf;
    td.width = size;
    td.height = size;
    td.arrayLength = isArray ? cubeCount : 1;
    td.mipmapLevelCount = mipCount;
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead;
    uint64_t start = ctx->uploadProfile ? m3_upload_now() : 0;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (ctx->uploadProfile) m3_record_upload_texture(ctx->uploadProfile, start, tex);
    if (!tex) return nil;

    // Pack payloads group all faces of a mip together. Descriptors remain
    // face-major in both orders, so every destination gets the same bytes.
    const BOOL mipFirst = m3_pack_contains(ctx->packRead, regionBase, regionLen);
    const uint32_t faces = cubeCount * 6u;
    for (uint32_t outer = 0; outer < (mipFirst ? mipCount : faces); outer++) {
        for (uint32_t inner = 0; inner < (mipFirst ? faces : mipCount); inner++) {
            uint32_t m = mipFirst ? outer : inner;
            uint32_t dstSlice = mipFirst ? inner : outer;
            const DeyeM3MipSlice *s = &slices[(size_t)dstSlice * mipCount + m];
            uint32_t side = MAX(1u, size >> m);
            if (!m3_copy_mip(ctx, tex, format, s, m, dstSlice, side, side, regionBase, regionLen)) return nil;
        }
    }
    m3_maybe_flush_uploads(ctx);
    return tex;
}

static uint64_t m3_upload_sky_cube_impl(uint64_t host, uint32_t format, uint32_t size,
                                        const DeyeM3MipSlice *faces_and_mips, size_t mip_count,
                                        const void *regionBase, size_t regionLen) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || mip_count == 0) return 0;
        id<MTLTexture> tex = m3_create_and_upload_cube(ctx, format, size, 1, (uint32_t)mip_count,
                                                       faces_and_mips, 6u * mip_count,
                                                       regionBase, regionLen, NO);
        if (!tex) return 0;
        ctx->skyCube = tex;
        return 1;
    }
}

uint64_t deye_m3_upload_sky_cube(uint64_t host, uint32_t format, uint32_t size,
                                 const DeyeM3MipSlice *faces_and_mips, size_t mip_count) {
    return m3_upload_sky_cube_impl(host, format, size, faces_and_mips, mip_count, NULL, 0);
}

static uint64_t m3_upload_parallax_cube_impl(uint64_t host, uint32_t slot, uint32_t format, uint32_t size,
                                             const DeyeM3MipSlice *faces_and_mips, size_t mip_count,
                                             const void *regionBase, size_t regionLen) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || slot >= DEYE_M3_MAX_PARALLAX_CUBES || mip_count == 0) return 0;
        id<MTLTexture> tex = m3_create_and_upload_cube(ctx, format, size, 1, (uint32_t)mip_count,
                                                       faces_and_mips, 6u * mip_count,
                                                       regionBase, regionLen, NO);
        if (!tex) return 0;
        while ((uint32_t)ctx->parallaxCubeObjs.count <= slot) {
            [ctx->parallaxCubeObjs addObject:ctx->defCube];
        }
        ctx->parallaxCubeObjs[slot] = tex;
        ctx->parallaxTableDirty = YES;
        return 1;
    }
}

uint64_t deye_m3_upload_parallax_cube(uint64_t host, uint32_t slot, uint32_t format, uint32_t size,
                                      const DeyeM3MipSlice *faces_and_mips, size_t mip_count) {
    return m3_upload_parallax_cube_impl(host, slot, format, size, faces_and_mips, mip_count, NULL, 0);
}

static uint64_t m3_upload_env_cube_array_impl(uint64_t host, uint32_t format, uint32_t size,
                                              uint32_t cube_count, uint32_t mip_count,
                                              const DeyeM3MipSlice *slices, size_t total_slice_count,
                                              const void *regionBase, size_t regionLen) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || cube_count == 0 || mip_count == 0) return 0;
        id<MTLTexture> tex = m3_create_and_upload_cube(ctx, format, size, cube_count, mip_count,
                                                       slices, total_slice_count,
                                                       regionBase, regionLen, YES);
        if (!tex) return 0;
        ctx->envCubeArray = tex;
        return 1;
    }
}

uint64_t deye_m3_upload_env_cube_array(uint64_t host, uint32_t format, uint32_t size,
                                       uint32_t cube_count, uint32_t mip_count,
                                       const DeyeM3MipSlice *slices, size_t total_slice_count) {
    return m3_upload_env_cube_array_impl(host, format, size, cube_count, mip_count, slices, total_slice_count, NULL, 0);
}

static id<MTLTexture> m3_make_volume(DYE3Context *ctx, MTLPixelFormat pf, uint32_t w, uint32_t h, uint32_t d) {
    id<MTLDevice> dev = ctx->program->device;
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType3D;
    td.pixelFormat = pf;
    td.width = w; td.height = h; td.depth = d; td.mipmapLevelCount = 1;
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead;
    uint64_t start = ctx->uploadProfile ? m3_upload_now() : 0;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (ctx->uploadProfile) m3_record_upload_texture(ctx->uploadProfile, start, tex);
    return tex;
}

static id<MTLTexture> m3_upload_3d(DYE3Context *ctx, uint32_t format,
                                   uint32_t w, uint32_t h, uint32_t d,
                                   const uint8_t *bytes, size_t byteLen) {
    MTLPixelFormat pf = deye_m3_pixel_format(format);
    if (pf == MTLPixelFormatInvalid || !w || !h || !d || !bytes || byteLen == 0) return nil;
    id<MTLTexture> tex = m3_make_volume(ctx, pf, w, h, d);
    if (!tex) return nil;
    uint32_t bpr = m3_bytes_per_row_default(format, w);
    uint32_t rows = (format >= DEYE_M3_TEX_BC1_UNORM && format <= DEYE_M3_TEX_BC7_SRGB) ? ((h + 3u) / 4u) : h;
    if (rows == 0) rows = 1;
    uint32_t bpi = bpr * rows;
    NSUInteger offset = 0;
    id<MTLBuffer> stg = m3_stage_bytes(ctx, bytes, byteLen, &offset);
    id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
    if (!stg || !blit) return nil;
    [blit copyFromBuffer:stg sourceOffset:offset sourceBytesPerRow:bpr sourceBytesPerImage:bpi
              sourceSize:MTLSizeMake(w, h, d)
               toTexture:tex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    m3_maybe_flush_uploads(ctx);
    return tex;
}

uint64_t deye_m3_upload_probe_3d(uint64_t host, uint32_t shadow, uint32_t format,
                                 uint32_t width, uint32_t height, uint32_t depth, uint32_t bytes_per_row,
                                 const uint8_t *bytes, size_t byte_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        MTLPixelFormat pf = deye_m3_pixel_format(format);
        DeyeM3MipSlice mip = {bytes, byte_len, width, height, depth, bytes_per_row, 0};
        BOOL valid = shadow <= 1u && pf != MTLPixelFormatInvalid && bytes && m3_valid_mip(format, &mip) &&
                     !m3_pack_overrun(ctx->packRead, bytes, byte_len);
        id<MTLTexture> tex = valid ? m3_make_volume(ctx, pf, width, height, depth) : nil;
        if (!tex || !m3_copy_mip(ctx, tex, format, &mip, 0, 0, width, height, bytes, byte_len)) {
            if (ctx->zeroCopyUpload) ctx->uploadFailed = YES;
            return 0;
        }
        m3_maybe_flush_uploads(ctx);
        if (shadow) ctx->probeShadows3D = tex;
        else ctx->probeIrradiance3D = tex;
        return 1;
    }
}

uint64_t deye_m3_upload_lut_3d(uint64_t host, uint32_t dim, const uint8_t *rgba8, size_t byte_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || dim < 2 || dim > 64 || !rgba8 || byte_len < (size_t)dim * dim * dim * 4u) return 0;
        ctx->lut3D = m3_upload_3d(ctx, DEYE_M3_TEX_RGBA8_UNORM, dim, dim, dim, rgba8, byte_len);
        return ctx->lut3D ? 1 : 0;
    }
}

uint64_t deye_m3_upload_smoke_noise_3d(uint64_t host, uint32_t dim, const uint8_t *rgba8_or_r8, size_t byte_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || dim == 0 || !rgba8_or_r8 || byte_len == 0) return 0;
        size_t voxels = (size_t)dim * dim * dim;
        if (byte_len >= voxels * 4u) {
            ctx->smokeNoise3D = m3_upload_3d(ctx, DEYE_M3_TEX_RGBA8_UNORM, dim, dim, dim, rgba8_or_r8, voxels * 4u);
            return ctx->smokeNoise3D ? 1 : 0;
        }
        if (byte_len >= voxels) {
            // Upload R8 directly as MTLPixelFormatR8Unorm (shader reads .r).
            id<MTLDevice> dev = ctx->program->device;
            MTLTextureDescriptor *td = [MTLTextureDescriptor new];
            td.textureType = MTLTextureType3D;
            td.pixelFormat = MTLPixelFormatR8Unorm;
            td.width = dim; td.height = dim; td.depth = dim; td.mipmapLevelCount = 1;
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead;
            uint64_t start = ctx->uploadProfile ? m3_upload_now() : 0;
            id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
            if (ctx->uploadProfile) m3_record_upload_texture(ctx->uploadProfile, start, tex);
            NSUInteger offset = 0;
            id<MTLBuffer> stg = m3_stage_bytes(ctx, rgba8_or_r8, voxels, &offset);
            id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
            if (!tex || !stg || !blit) return 0;
            [blit copyFromBuffer:stg sourceOffset:offset sourceBytesPerRow:dim sourceBytesPerImage:dim * dim
                      sourceSize:MTLSizeMake(dim, dim, dim)
                       toTexture:tex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            m3_maybe_flush_uploads(ctx);
            ctx->smokeNoise3D = tex;
            return 1;
        }
        return 0;
    }
}

uint64_t deye_m3_upload_smoke_volume_3d(uint64_t host, uint32_t volume_id, uint32_t dim,
                                        const uint8_t *rgba8, size_t byte_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || volume_id >= DEYE_M3_MAX_SMOKE_SLOTS || dim == 0 || !rgba8 || byte_len < (size_t)dim * dim * dim * 4u) return 0;
        ctx->smokeVolumes[volume_id] = m3_upload_3d(ctx, DEYE_M3_TEX_RGBA8_UNORM, dim, dim, dim, rgba8, byte_len);
        return ctx->smokeVolumes[volume_id] ? 1 : 0;
    }
}

uint64_t deye_m3_upload_smoke_mask_3d(uint64_t host, uint32_t mask_id, uint32_t dim,
                                      const uint8_t *rgba8, size_t byte_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || mask_id >= DEYE_M3_MAX_SMOKE_SLOTS || dim == 0 || !rgba8 || byte_len < (size_t)dim * dim * dim * 4u) return 0;
        ctx->smokeMasks[mask_id] = m3_upload_3d(ctx, DEYE_M3_TEX_RGBA8_UNORM, dim, dim, dim, rgba8, byte_len);
        return ctx->smokeMasks[mask_id] ? 1 : 0;
    }
}

uint64_t deye_m3_upload_fire_assets(uint64_t host,
                                    uint32_t noise_w, uint32_t noise_h, const uint8_t *noise_rgba8, size_t noise_len,
                                    uint32_t pal_w, uint32_t pal_h, const uint8_t *pal_rgba8, size_t pal_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (noise_rgba8 && noise_len > 0) {
            DeyeM3MipSlice s = {noise_rgba8, noise_len, noise_w, noise_h, 1, noise_w * 4u, 0};
            ctx->fireNoise2D = m3_create_and_upload_2d(ctx, DEYE_M3_TEX_RGBA8_UNORM, noise_w, noise_h, &s, 1, NULL, 0, NO, NULL);
            if (!ctx->fireNoise2D) return 0;
        }
        if (pal_rgba8 && pal_len > 0) {
            DeyeM3MipSlice s = {pal_rgba8, pal_len, pal_w, pal_h, 1, pal_w * 4u, 0};
            ctx->firePalette2D = m3_create_and_upload_2d(ctx, DEYE_M3_TEX_RGBA8_UNORM, pal_w, pal_h, &s, 1, NULL, 0, NO, NULL);
            if (!ctx->firePalette2D) return 0;
        }
        return 1;
    }
}

static uint64_t m3_upload_flipbook_impl(uint64_t host, uint32_t book_slot, uint32_t format,
                                        uint32_t width, uint32_t height,
                                        const DeyeM3MipSlice *mips, size_t mip_count,
                                        const void *regionBase, size_t regionLen) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || book_slot >= DEYE_M3_MAX_FLIPBOOKS) return 0;
        id<MTLTexture> tex = m3_create_and_upload_2d(ctx, format, width, height, mips, mip_count,
                                                     regionBase, regionLen, NO, NULL);
        if (!tex) return 0;
        ctx->flipbooks[book_slot] = tex;
        return 1;
    }
}

uint64_t deye_m3_upload_flipbook(uint64_t host, uint32_t book_slot, uint32_t format,
                                 uint32_t width, uint32_t height,
                                 const DeyeM3MipSlice *mips, size_t mip_count) {
    return m3_upload_flipbook_impl(host, book_slot, format, width, height, mips, mip_count, NULL, 0);
}

// -----------------------------------------------------------------------------
// Pointer-Free Slice-Based Texture Uploaders (Blood FFI)
// -----------------------------------------------------------------------------

static BOOL m3_descs_to_slices(const uint8_t *bytes, size_t bytes_len,
                               const DeyeM3MipDesc *descs, size_t count,
                               DeyeM3MipSlice *out_slices) {
    if (!descs || count == 0 || (!bytes && bytes_len > 0)) return NO;
    for (size_t i = 0; i < count; i++) {
        const DeyeM3MipDesc *d = &descs[i];
        if (d->byte_offset > bytes_len || (size_t)d->byte_len > bytes_len - (size_t)d->byte_offset) {
            return NO;
        }
        out_slices[i].data = (d->byte_len > 0 && bytes) ? (bytes + d->byte_offset) : NULL;
        out_slices[i].byte_len = d->byte_len;
        out_slices[i].width = d->width;
        out_slices[i].height = d->height;
        out_slices[i].depth = 1u;
        out_slices[i].bytes_per_row = d->bytes_per_row;
        out_slices[i].bytes_per_image = 0u;
    }
    return YES;
}

// Some callers ignore individual return values. A failed map texture
// upload must still invalidate the batch at end_upload.
static uint64_t m3_texture_error(uint64_t host) {
    DYE3Context *ctx = deye_m3_lookup(host);
    if (ctx && ctx->zeroCopyUpload) ctx->uploadFailed = YES;
    return 0;
}

uint64_t deye_m3_upload_texture_2d_buf(uint64_t host, uint32_t slot, uint32_t format,
                                       uint32_t width, uint32_t height,
                                       const uint8_t *bytes, size_t bytes_len,
                                       const DeyeM3MipDesc *mips, size_t mip_count) {
    if (!mips || mip_count == 0 || mip_count > 32u) return m3_texture_error(host);
    DeyeM3MipSlice slices[32];
    if (!m3_descs_to_slices(bytes, bytes_len, mips, mip_count, slices)) return m3_texture_error(host);
    uint64_t ok = m3_upload_texture_2d_impl(host, slot, format, width, height, slices, mip_count, bytes, bytes_len, NO);
    return ok ? ok : m3_texture_error(host);
}

uint64_t deye_m3_upgrade_texture_2d_buf(uint64_t host, uint32_t slot, uint32_t format,
                                        uint32_t width, uint32_t height,
                                        const uint8_t *bytes, size_t bytes_len,
                                        const DeyeM3MipDesc *mips, size_t mip_count) {
    if (!mips || mip_count == 0 || mip_count > 32u) return m3_texture_error(host);
    DeyeM3MipSlice slices[32];
    if (!m3_descs_to_slices(bytes, bytes_len, mips, mip_count, slices)) return m3_texture_error(host);
    uint64_t ok = m3_upload_texture_2d_impl(host, slot, format, width, height, slices, mip_count, bytes, bytes_len, YES);
    return ok ? ok : m3_texture_error(host);
}

uint64_t deye_m3_upload_sky_cube_buf(uint64_t host, uint32_t format, uint32_t size, uint32_t mip_count,
                                     const uint8_t *bytes, size_t bytes_len,
                                     const DeyeM3MipDesc *slices, size_t slice_count) {
    if (!slices || !mip_count || mip_count > 32u || slice_count < 6u * (size_t)mip_count ||
        slice_count > SIZE_MAX / sizeof(DeyeM3MipSlice)) return m3_texture_error(host);
    DeyeM3MipSlice stackBuf[192];
    DeyeM3MipSlice *tmp = (slice_count <= 192u) ? stackBuf : (DeyeM3MipSlice *)malloc(slice_count * sizeof(DeyeM3MipSlice));
    if (!tmp) return m3_texture_error(host);
    uint64_t ok = m3_descs_to_slices(bytes, bytes_len, slices, slice_count, tmp)
        ? m3_upload_sky_cube_impl(host, format, size, tmp, mip_count, bytes, bytes_len)
        : 0u;
    if (tmp != stackBuf) free(tmp);
    return ok ? ok : m3_texture_error(host);
}

uint64_t deye_m3_upload_parallax_cube_buf(uint64_t host, uint32_t slot, uint32_t format, uint32_t size, uint32_t mip_count,
                                          const uint8_t *bytes, size_t bytes_len,
                                          const DeyeM3MipDesc *slices, size_t slice_count) {
    if (!slices || !mip_count || mip_count > 32u || slice_count < 6u * (size_t)mip_count ||
        slice_count > SIZE_MAX / sizeof(DeyeM3MipSlice)) return m3_texture_error(host);
    DeyeM3MipSlice stackBuf[192];
    DeyeM3MipSlice *tmp = (slice_count <= 192u) ? stackBuf : (DeyeM3MipSlice *)malloc(slice_count * sizeof(DeyeM3MipSlice));
    if (!tmp) return m3_texture_error(host);
    uint64_t ok = m3_descs_to_slices(bytes, bytes_len, slices, slice_count, tmp)
        ? m3_upload_parallax_cube_impl(host, slot, format, size, tmp, mip_count, bytes, bytes_len)
        : 0u;
    if (tmp != stackBuf) free(tmp);
    return ok ? ok : m3_texture_error(host);
}

uint64_t deye_m3_upload_env_cube_array_buf(uint64_t host, uint32_t format, uint32_t size,
                                           uint32_t cube_count, uint32_t mip_count,
                                           const uint8_t *bytes, size_t bytes_len,
                                           const DeyeM3MipDesc *slices, size_t slice_count) {
    if (!slices || !cube_count || cube_count > UINT32_MAX / 6u || !mip_count || mip_count > 32u ||
        slice_count > SIZE_MAX / sizeof(DeyeM3MipSlice)) return m3_texture_error(host);
    if (slice_count < (size_t)cube_count * 6u * (size_t)mip_count) return m3_texture_error(host);
    DeyeM3MipSlice stackBuf[192];
    DeyeM3MipSlice *tmp = (slice_count <= 192u) ? stackBuf : (DeyeM3MipSlice *)malloc(slice_count * sizeof(DeyeM3MipSlice));
    if (!tmp) return m3_texture_error(host);
    uint64_t ok = m3_descs_to_slices(bytes, bytes_len, slices, slice_count, tmp)
        ? m3_upload_env_cube_array_impl(host, format, size, cube_count, mip_count, tmp, slice_count, bytes, bytes_len)
        : 0u;
    if (tmp != stackBuf) free(tmp);
    return ok ? ok : m3_texture_error(host);
}

uint64_t deye_m3_upload_flipbook_buf(uint64_t host, uint32_t book_slot, uint32_t format,
                                     uint32_t width, uint32_t height,
                                     const uint8_t *bytes, size_t bytes_len,
                                     const DeyeM3MipDesc *mips, size_t mip_count) {
    if (!mips || mip_count == 0 || mip_count > 32u) return m3_texture_error(host);
    DeyeM3MipSlice slices[32];
    if (!m3_descs_to_slices(bytes, bytes_len, mips, mip_count, slices)) return m3_texture_error(host);
    uint64_t ok = m3_upload_flipbook_impl(host, book_slot, format, width, height, slices, mip_count, bytes, bytes_len);
    return ok ? ok : m3_texture_error(host);
}

// -----------------------------------------------------------------------------
// Skinned & Rigid Prop Meshes
// -----------------------------------------------------------------------------

uint64_t deye_m3_upload_skinned_mesh(uint64_t host, uint32_t mesh_id,
                                     const DeyeM3SkinnedVertex *verts, size_t vert_count,
                                     const uint32_t *indices, size_t index_count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || !verts || !vert_count || !indices || !index_count) return 0;
        DYE3Mesh *m = [DYE3Mesh new];
        m->vertices = m3_upload_private_buffer(ctx, verts, vert_count * sizeof(DeyeM3SkinnedVertex));
        m->indices  = m3_upload_private_buffer(ctx, indices, index_count * sizeof(uint32_t));
        m->vertexCount = (uint32_t)vert_count;
        m->indexCount  = (uint32_t)index_count;
        if (!m->vertices || !m->indices) return 0;
        ctx->skinnedMeshes[@(mesh_id)] = m;
        return 1;
    }
}

uint64_t deye_m3_upload_prop_mesh(uint64_t host, uint32_t mesh_id,
                                  const DeyeM3PropVertex *verts, size_t vert_count,
                                  const uint32_t *indices, size_t index_count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || !verts || !vert_count || !indices || !index_count) return 0;
        DYE3Mesh *m = [DYE3Mesh new];
        m->vertices = m3_upload_private_buffer(ctx, verts, vert_count * sizeof(DeyeM3PropVertex));
        m->indices  = m3_upload_private_buffer(ctx, indices, index_count * sizeof(uint32_t));
        m->vertexCount = (uint32_t)vert_count;
        m->indexCount  = (uint32_t)index_count;
        if (!m->vertices || !m->indices) return 0;
        ctx->propMeshes[@(mesh_id)] = m;
        return 1;
    }
}

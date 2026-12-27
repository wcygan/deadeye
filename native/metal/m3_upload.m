// Deadeye Metal 3 — Fast GPU Upload for Geometry, Scene Tables, Bindless 2D/Cube
// Textures (Native BC1/BC3/BC4/BC5/BC6H/BC7/RGBA8/RGBA16F/R32F + All Mips),
// 3D Probe/LUT/Smoke Volumes, Fire Flipbooks, and Skinned/Prop Meshes.
#define DEYE_M3_INTERNAL 1
#import "m3_types.h"

#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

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

void deye_m3_flush_uploads(DYE3Context *ctx, BOOL waitForCompletion) {
    if (!ctx) return;
    if (ctx->uploadCmd) {
        if (ctx->uploadBlit) {
            [ctx->uploadBlit endEncoding];
            ctx->uploadBlit = nil;
        }
        id<MTLCommandBuffer> cmd = ctx->uploadCmd;
        NSArray<id<MTLBuffer>> *retained = [ctx->uploadStaging copy];
        ctx->uploadCmd = nil;
        [ctx->uploadStaging removeAllObjects];
        ctx->uploadStagingBytes = 0;
        ctx->uploadBlitBytes = 0;
        // Keep staging buffers alive until GPU finishes the blit, then release automatically.
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            (void)cb;
            (void)retained;
        }];
        [cmd commit];
        ctx->lastUploadCmd = cmd;
    }
    if (waitForCompletion && ctx->lastUploadCmd) {
        [ctx->lastUploadCmd waitUntilCompleted];
        ctx->lastUploadCmd = nil;
    }
}

uint64_t deye_m3_begin_upload(uint64_t host) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        ctx->zeroCopyUpload = YES;
        return 1;
    }
}

uint64_t deye_m3_end_upload(uint64_t host) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        id<MTLCommandBuffer> checkCmd = ctx->uploadCmd ? ctx->uploadCmd : ctx->lastUploadCmd;
        deye_m3_flush_uploads(ctx, YES);
        for (uint32_t i = 0; i < 4u; i++) {
            ctx->noCopyPtr[i] = NULL;
            ctx->noCopyLen[i] = 0;
            ctx->noCopyBase[i] = 0;
            ctx->noCopyBuf[i] = nil;
        }
        ctx->noCopyCount = 0;
        ctx->zeroCopyUpload = NO;
        if (checkCmd && checkCmd.status != MTLCommandBufferStatusCompleted) return 0;
        return 1;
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
        if (!ctx->uploadCmd) return nil;
        ctx->uploadBlit = [ctx->uploadCmd blitCommandEncoder];
    }
    return ctx->uploadBlit;
}

static id<MTLBuffer> m3_stage_bytes(DYE3Context *ctx, const void *src, size_t byteLen) {
    id<MTLBuffer> stg = [ctx->program->device newBufferWithBytes:src length:byteLen options:MTLResourceStorageModeShared];
    if (!stg) return nil;
    [ctx->uploadStaging addObject:stg];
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
        return m3_stage_bytes(ctx, src, byteLen);
    }
    id<MTLDevice> dev = ctx->program->device;
    const size_t ps = m3_page_size();
    const uintptr_t srcAddr = (uintptr_t)src;

    // 1. Fast path: reuse whole-region zero-copy MTLBuffer (e.g. entire mmap'd .pack textures slice).
    if (regionBase && regionLen >= 4096u) {
        const uintptr_t regStart = (uintptr_t)regionBase;
        if (srcAddr >= regStart && (srcAddr - regStart) + byteLen <= regionLen) {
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
                    if (span >= 65536u) {
                        (void)madvise((void *)base, span, MADV_SEQUENTIAL);
                    }
                    id<MTLBuffer> buf = [dev newBufferWithBytesNoCopy:(void *)base
                                                               length:span
                                                              options:MTLResourceStorageModeShared
                                                          deallocator:nil];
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
                if ((alignReq <= 1u || (off % alignReq) == 0u) && (off + byteLen <= cached.length)) {
                    *outOffset = (NSUInteger)off;
                    ctx->uploadBlitBytes += byteLen;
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
            if (span >= 65536u) {
                (void)madvise((void *)base, span, MADV_SEQUENTIAL);
            }
            id<MTLBuffer> buf = [dev newBufferWithBytesNoCopy:(void *)base
                                                       length:span
                                                      options:MTLResourceStorageModeShared
                                                  deallocator:nil];
            if (buf) {
                [ctx->uploadStaging addObject:buf];
                *outOffset = (NSUInteger)delta;
                ctx->uploadBlitBytes += byteLen;
                return buf;
            }
        }
    }

    // 3. Safe fallback (small or unaligned slice, or VM wrap unavailable).
    return m3_stage_bytes(ctx, src, byteLen);
}

static void m3_maybe_flush_uploads(DYE3Context *ctx) {
    const size_t limit = ctx->zeroCopyUpload ? kM3MappedFlushBytes : kM3CopiedFlushBytes;
    if (ctx->uploadStagingBytes >= limit || ctx->uploadBlitBytes >= kM3ZeroCopyFlushBytes) {
        deye_m3_flush_uploads(ctx, NO);
    }
}

static id<MTLBuffer> m3_upload_private_buffer(DYE3Context *ctx, const void *src, size_t byteLen) {
    if (!ctx || !src || byteLen == 0) return nil;
    id<MTLDevice> dev = ctx->program->device;
    if (byteLen > dev.maxBufferLength) return nil;
    id<MTLBuffer> priv = [dev newBufferWithLength:byteLen options:MTLResourceStorageModePrivate];
    NSUInteger srcOff = 0;
    id<MTLBuffer> staging = ((byteLen & 3u) == 0u)
        ? m3_stage_or_nocopy(ctx, NULL, 0, src, byteLen, 4u, &srcOff)
        : m3_stage_bytes(ctx, src, byteLen);
    id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
    if (!staging || !priv || !blit) return nil;
    [blit copyFromBuffer:staging sourceOffset:srcOff toBuffer:priv destinationOffset:0 size:byteLen];
    m3_maybe_flush_uploads(ctx);
    return priv;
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

void deye_m3_rebuild_tex2d_table_slot(DYE3Context *ctx, uint32_t slot) {
    if (!ctx || slot >= DEYE_M3_OUTPUT_RING_SIZE) return;
    id<MTLDevice> dev = ctx->program->device;
    uint32_t count = (uint32_t)ctx->tex2dObjs.count;
    if (count < ctx->tex2dCapacity) count = ctx->tex2dCapacity;
    if (count == 0) count = 1;
    size_t needed = (size_t)count * sizeof(MTLResourceID);
    if (!ctx->tex2dTable[slot] || ctx->tex2dTable[slot].length < needed) {
        ctx->tex2dTable[slot] = [dev newBufferWithLength:needed options:MTLResourceStorageModeShared];
    }
    MTLResourceID *ids = (MTLResourceID *)ctx->tex2dTable[slot].contents;
    MTLResourceID fallback = ctx->defWhite2D.gpuResourceID;
    for (uint32_t i = 0; i < count; i++) {
        id<MTLTexture> t = (i < ctx->tex2dObjs.count) ? ctx->tex2dObjs[i] : nil;
        ids[i] = t ? t.gpuResourceID : fallback;
    }
    ctx->tex2dTableDirty[slot] = NO;
}

void deye_m3_rebuild_tex2d_table(DYE3Context *ctx) {
    if (!ctx) return;
    for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
        deye_m3_rebuild_tex2d_table_slot(ctx, i);
    }
}

void deye_m3_rebuild_parallax_table(DYE3Context *ctx) {
    if (!ctx) return;
    id<MTLDevice> dev = ctx->program->device;
    uint32_t count = (uint32_t)ctx->parallaxCubeObjs.count;
    if (count == 0) count = 1;
    size_t needed = (size_t)count * sizeof(MTLResourceID);
    if (!ctx->parallaxCubeTable || ctx->parallaxCubeTable.length < needed) {
        ctx->parallaxCubeTable = [dev newBufferWithLength:needed options:MTLResourceStorageModeShared];
    }
    MTLResourceID *ids = (MTLResourceID *)ctx->parallaxCubeTable.contents;
    MTLResourceID fallback = ctx->defCube.gpuResourceID;
    for (uint32_t i = 0; i < count; i++) {
        id<MTLTexture> t = (i < ctx->parallaxCubeObjs.count) ? ctx->parallaxCubeObjs[i] : nil;
        ids[i] = t ? t.gpuResourceID : fallback;
    }
    ctx->parallaxTableDirty = NO;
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

void deye_m3_make_defaults(DYE3Context *ctx) {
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

    deye_m3_rebuild_tex2d_table(ctx);
    deye_m3_rebuild_parallax_table(ctx);
}

// -----------------------------------------------------------------------------
// Geometry & Scene Table Uploads
// -----------------------------------------------------------------------------

uint64_t deye_m3_upload_geometry(uint64_t host, const uint8_t *bytes, size_t byte_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || !bytes || byte_len == 0) return 0;
        ctx->geomBuf = m3_upload_private_buffer(ctx, bytes, byte_len);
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

uint64_t deye_m3_upload_batches(uint64_t host, const DeyeM3DrawBatch *batches, size_t count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (ctx->batches) { free(ctx->batches); ctx->batches = NULL; }
        ctx->batchesBuf = nil;
        ctx->batchCount = 0;
        ctx->hizValid = NO;
        if (!batches || count == 0) return 1;
        ctx->batches = (DeyeM3DrawBatch *)malloc(count * sizeof(DeyeM3DrawBatch));
        if (!ctx->batches) return 0;
        memcpy(ctx->batches, batches, count * sizeof(DeyeM3DrawBatch));
        ctx->batchCount = count;
        ctx->batchesBuf = m3_upload_private_buffer(ctx, ctx->batches, count * sizeof(DeyeM3DrawBatch));
        return ctx->batchesBuf ? 1 : 0;
    }
}

uint64_t deye_m3_upload_batch_bounds(uint64_t host, const float *aabb_min_max_6f, size_t batch_count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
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
        if (!aabb_min_max_6f || batch_count == 0) return 1;
        // Pack 6 floats/batch into 2x float4 (32 bytes/batch) for coalesced GPU loads.
        float *packed = (float *)calloc(batch_count * 8u, sizeof(float));
        if (!packed) return 0;
        for (size_t i = 0; i < batch_count; i++) {
            const float *s = aabb_min_max_6f + i * 6u;
            float *d = packed + i * 8u;
            d[0] = s[0]; d[1] = s[1]; d[2] = s[2]; d[3] = 0.0f;
            d[4] = s[3]; d[5] = s[4]; d[6] = s[5]; d[7] = 0.0f;
        }
        ctx->batchBoundsBuf = m3_upload_private_buffer(ctx, packed, batch_count * 32u);
        free(packed);
        if (!ctx->batchBoundsBuf) return 0;
        ctx->batchBoundsCount = batch_count;

        // Build sorted non-skybox map batch order + triple-ringed MTLIndirectCommandBuffers for GPU-driven culling.
        if (ctx->batches && ctx->batchCount >= batch_count) {
            uint32_t counts[DEYE_M3_NUM_STAGES][2];
            memset(counts, 0, sizeof(counts));
            uint32_t total = 0;
            for (size_t i = 0; i < ctx->batchCount; i++) {
                const DeyeM3DrawBatch *b = &ctx->batches[i];
                if ((b->flags & DEYE_M3_BATCH_SKYBOX) != 0u) continue;
                if (b->index_count == 0 || b->instance_count == 0 || b->stage >= DEYE_M3_NUM_STAGES) continue;
                int cull = (b->flags & DEYE_M3_BATCH_DOUBLE_SIDED) ? 1 : 0;
                counts[b->stage][cull] += 1u;
                total += 1u;
            }
            if (total > 0) {
                uint32_t cursor[DEYE_M3_NUM_STAGES][2];
                uint32_t off = 0;
                for (uint32_t st = 0; st < DEYE_M3_NUM_STAGES; st++) {
                    for (int c = 0; c < 2; c++) {
                        ctx->mapStageOffset[st][c] = off;
                        ctx->mapStageCount[st][c] = counts[st][c];
                        cursor[st][c] = off;
                        off += counts[st][c];
                    }
                }
                uint32_t *order = (uint32_t *)malloc((size_t)total * sizeof(uint32_t));
                if (order) {
                    for (size_t i = 0; i < ctx->batchCount; i++) {
                        const DeyeM3DrawBatch *b = &ctx->batches[i];
                        if ((b->flags & DEYE_M3_BATCH_SKYBOX) != 0u) continue;
                        if (b->index_count == 0 || b->instance_count == 0 || b->stage >= DEYE_M3_NUM_STAGES) continue;
                        int cull = (b->flags & DEYE_M3_BATCH_DOUBLE_SIDED) ? 1 : 0;
                        order[cursor[b->stage][cull]++] = (uint32_t)i;
                    }
                    ctx->mapOrderBuf = m3_upload_private_buffer(ctx, order, (size_t)total * sizeof(uint32_t));
                    free(order);
                    if (ctx->mapOrderBuf) {
                        id<MTLDevice> dev = ctx->program->device;
                        MTLIndirectCommandBufferDescriptor *icbd = [MTLIndirectCommandBufferDescriptor new];
                        icbd.commandTypes = MTLIndirectCommandTypeDrawIndexed;
                        icbd.inheritBuffers = YES;
                        icbd.inheritPipelineState = YES;
                        icbd.maxVertexBufferBindCount = 0;
                        icbd.maxFragmentBufferBindCount = 0;
                        BOOL icbOk = YES;
                        for (uint32_t s = 0; s < DEYE_M3_OUTPUT_RING_SIZE; s++) {
                            id<MTLIndirectCommandBuffer> icb = [dev newIndirectCommandBufferWithDescriptor:icbd
                                                                                           maxCommandCount:total
                                                                                                   options:MTLResourceStorageModePrivate];
                            id<MTLBuffer> arg = [dev newBufferWithLength:sizeof(MTLResourceID)
                                                                 options:MTLResourceStorageModeShared];
                            if (!icb || !arg) { icbOk = NO; break; }
                            MTLResourceID rid = icb.gpuResourceID;
                            memcpy(arg.contents, &rid, sizeof(MTLResourceID));
                            ctx->mapIcb[s] = icb;
                            ctx->mapIcbArgBuf[s] = arg;
                        }
                        if (icbOk) {
                            ctx->mapOrderTotal = total;
                        } else {
                            for (uint32_t s = 0; s < DEYE_M3_OUTPUT_RING_SIZE; s++) {
                                ctx->mapIcb[s] = nil;
                                ctx->mapIcbArgBuf[s] = nil;
                            }
                        }
                    }
                }
            }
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
    id<MTLTexture> tex = useHeap ? m3_alloc_heap_tex2d(ctx, td, &onHeap) : [dev newTextureWithDescriptor:td];
    if (outOnHeap) *outOnHeap = onHeap;
    if (!tex) return nil;

    id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
    if (!blit) return nil;
    const uint32_t alignReq = m3_format_align_bytes(format);
    for (size_t m = 0; m < effMipCount; m++) {
        const DeyeM3MipSlice *s = &mips[skip + m];
        if (!s->data || s->byte_len == 0) continue;
        uint32_t mw = s->width ? s->width : ((effW >> m) ? (effW >> m) : 1u);
        uint32_t mh = s->height ? s->height : ((effH >> m) ? (effH >> m) : 1u);
        uint32_t bpr = s->bytes_per_row ? s->bytes_per_row : m3_bytes_per_row_default(format, mw);
        NSUInteger srcOff = 0;
        id<MTLBuffer> stg = m3_stage_or_nocopy(ctx, regionBase, regionLen, s->data, s->byte_len, alignReq, &srcOff);
        if (!stg) return nil;
        [blit copyFromBuffer:stg sourceOffset:srcOff sourceBytesPerRow:bpr sourceBytesPerImage:s->byte_len
                  sourceSize:MTLSizeMake(mw, mh, 1)
                   toTexture:tex destinationSlice:0 destinationLevel:m destinationOrigin:MTLOriginMake(0, 0, 0)];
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
    if (pf == MTLPixelFormatInvalid || !size || !cubeCount || !mipCount || !slices) return nil;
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
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) return nil;

    id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
    if (!blit) return nil;
    const uint32_t alignReq = m3_format_align_bytes(format);
    for (uint32_t c = 0; c < cubeCount; c++) {
        for (uint32_t f = 0; f < 6u; f++) {
            uint32_t dstSlice = c * 6u + f;
            for (uint32_t m = 0; m < mipCount; m++) {
                size_t idx = ((size_t)dstSlice) * (size_t)mipCount + m;
                const DeyeM3MipSlice *s = &slices[idx];
                if (!s->data || s->byte_len == 0) continue;
                uint32_t ms = s->width ? s->width : (size >> m ? size >> m : 1);
                uint32_t bpr = s->bytes_per_row ? s->bytes_per_row : m3_bytes_per_row_default(format, ms);
                NSUInteger srcOff = 0;
                id<MTLBuffer> stg = m3_stage_or_nocopy(ctx, regionBase, regionLen, s->data, s->byte_len, alignReq, &srcOff);
                if (!stg) return nil;
                [blit copyFromBuffer:stg sourceOffset:srcOff sourceBytesPerRow:bpr sourceBytesPerImage:s->byte_len
                          sourceSize:MTLSizeMake(ms, ms, 1)
                           toTexture:tex destinationSlice:dstSlice destinationLevel:m destinationOrigin:MTLOriginMake(0, 0, 0)];
            }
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

static id<MTLTexture> m3_upload_3d(DYE3Context *ctx, uint32_t format,
                                   uint32_t w, uint32_t h, uint32_t d,
                                   const uint8_t *bytes, size_t byteLen) {
    MTLPixelFormat pf = deye_m3_pixel_format(format);
    if (pf == MTLPixelFormatInvalid || !w || !h || !d || !bytes || byteLen == 0) return nil;
    id<MTLDevice> dev = ctx->program->device;
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType3D;
    td.pixelFormat = pf;
    td.width = w; td.height = h; td.depth = d; td.mipmapLevelCount = 1;
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) return nil;
    uint32_t bpr = m3_bytes_per_row_default(format, w);
    uint32_t rows = (format >= DEYE_M3_TEX_BC1_UNORM && format <= DEYE_M3_TEX_BC7_SRGB) ? ((h + 3u) / 4u) : h;
    if (rows == 0) rows = 1;
    uint32_t bpi = bpr * rows;
    id<MTLBuffer> stg = m3_stage_bytes(ctx, bytes, byteLen);
    id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
    if (!stg || !blit) return nil;
    [blit copyFromBuffer:stg sourceOffset:0 sourceBytesPerRow:bpr sourceBytesPerImage:bpi
              sourceSize:MTLSizeMake(w, h, d)
               toTexture:tex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    m3_maybe_flush_uploads(ctx);
    return tex;
}

uint64_t deye_m3_upload_probe_volumes_3d(uint64_t host,
                                         uint32_t irr_format, uint32_t irr_w, uint32_t irr_h, uint32_t irr_d,
                                         const uint8_t *irr_bytes, size_t irr_len,
                                         uint32_t sh_format, uint32_t sh_w, uint32_t sh_h, uint32_t sh_d,
                                         const uint8_t *sh_bytes, size_t sh_len) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (irr_bytes && irr_len > 0) {
            ctx->probeIrradiance3D = m3_upload_3d(ctx, irr_format, irr_w, irr_h, irr_d, irr_bytes, irr_len);
            if (!ctx->probeIrradiance3D) return 0;
        }
        if (sh_bytes && sh_len > 0) {
            ctx->probeShadows3D = m3_upload_3d(ctx, sh_format, sh_w, sh_h, sh_d, sh_bytes, sh_len);
            if (!ctx->probeShadows3D) return 0;
        }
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
            id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
            id<MTLBuffer> stg = m3_stage_bytes(ctx, rgba8_or_r8, voxels);
            id<MTLBlitCommandEncoder> blit = m3_upload_blit(ctx);
            if (!tex || !stg || !blit) return 0;
            [blit copyFromBuffer:stg sourceOffset:0 sourceBytesPerRow:dim sourceBytesPerImage:dim * dim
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

uint64_t deye_m3_upload_texture_2d_buf(uint64_t host, uint32_t slot, uint32_t format,
                                       uint32_t width, uint32_t height,
                                       const uint8_t *bytes, size_t bytes_len,
                                       const DeyeM3MipDesc *mips, size_t mip_count) {
    if (!mips || mip_count == 0 || mip_count > 32u) return 0;
    DeyeM3MipSlice slices[32];
    if (!m3_descs_to_slices(bytes, bytes_len, mips, mip_count, slices)) return 0;
    return m3_upload_texture_2d_impl(host, slot, format, width, height, slices, mip_count, bytes, bytes_len, NO);
}

uint64_t deye_m3_upgrade_texture_2d_buf(uint64_t host, uint32_t slot, uint32_t format,
                                        uint32_t width, uint32_t height,
                                        const uint8_t *bytes, size_t bytes_len,
                                        const DeyeM3MipDesc *mips, size_t mip_count) {
    if (!mips || mip_count == 0 || mip_count > 32u) return 0;
    DeyeM3MipSlice slices[32];
    if (!m3_descs_to_slices(bytes, bytes_len, mips, mip_count, slices)) return 0;
    return m3_upload_texture_2d_impl(host, slot, format, width, height, slices, mip_count, bytes, bytes_len, YES);
}

uint64_t deye_m3_upload_sky_cube_buf(uint64_t host, uint32_t format, uint32_t size, uint32_t mip_count,
                                     const uint8_t *bytes, size_t bytes_len,
                                     const DeyeM3MipDesc *slices, size_t slice_count) {
    if (!slices || mip_count == 0 || slice_count < 6u * (size_t)mip_count) return 0;
    DeyeM3MipSlice stackBuf[192];
    DeyeM3MipSlice *tmp = (slice_count <= 192u) ? stackBuf : (DeyeM3MipSlice *)malloc(slice_count * sizeof(DeyeM3MipSlice));
    if (!tmp) return 0;
    uint64_t ok = m3_descs_to_slices(bytes, bytes_len, slices, slice_count, tmp)
        ? m3_upload_sky_cube_impl(host, format, size, tmp, mip_count, bytes, bytes_len)
        : 0u;
    if (tmp != stackBuf) free(tmp);
    return ok;
}

uint64_t deye_m3_upload_parallax_cube_buf(uint64_t host, uint32_t slot, uint32_t format, uint32_t size, uint32_t mip_count,
                                          const uint8_t *bytes, size_t bytes_len,
                                          const DeyeM3MipDesc *slices, size_t slice_count) {
    if (!slices || mip_count == 0 || slice_count < 6u * (size_t)mip_count) return 0;
    DeyeM3MipSlice stackBuf[192];
    DeyeM3MipSlice *tmp = (slice_count <= 192u) ? stackBuf : (DeyeM3MipSlice *)malloc(slice_count * sizeof(DeyeM3MipSlice));
    if (!tmp) return 0;
    uint64_t ok = m3_descs_to_slices(bytes, bytes_len, slices, slice_count, tmp)
        ? m3_upload_parallax_cube_impl(host, slot, format, size, tmp, mip_count, bytes, bytes_len)
        : 0u;
    if (tmp != stackBuf) free(tmp);
    return ok;
}

uint64_t deye_m3_upload_env_cube_array_buf(uint64_t host, uint32_t format, uint32_t size,
                                           uint32_t cube_count, uint32_t mip_count,
                                           const uint8_t *bytes, size_t bytes_len,
                                           const DeyeM3MipDesc *slices, size_t slice_count) {
    if (!slices || cube_count == 0 || mip_count == 0) return 0;
    if (slice_count < (size_t)cube_count * 6u * (size_t)mip_count) return 0;
    DeyeM3MipSlice stackBuf[192];
    DeyeM3MipSlice *tmp = (slice_count <= 192u) ? stackBuf : (DeyeM3MipSlice *)malloc(slice_count * sizeof(DeyeM3MipSlice));
    if (!tmp) return 0;
    uint64_t ok = m3_descs_to_slices(bytes, bytes_len, slices, slice_count, tmp)
        ? m3_upload_env_cube_array_impl(host, format, size, cube_count, mip_count, tmp, slice_count, bytes, bytes_len)
        : 0u;
    if (tmp != stackBuf) free(tmp);
    return ok;
}

uint64_t deye_m3_upload_flipbook_buf(uint64_t host, uint32_t book_slot, uint32_t format,
                                     uint32_t width, uint32_t height,
                                     const uint8_t *bytes, size_t bytes_len,
                                     const DeyeM3MipDesc *mips, size_t mip_count) {
    if (!mips || mip_count == 0 || mip_count > 32u) return 0;
    DeyeM3MipSlice slices[32];
    if (!m3_descs_to_slices(bytes, bytes_len, mips, mip_count, slices)) return 0;
    return m3_upload_flipbook_impl(host, book_slot, format, width, height, slices, mip_count, bytes, bytes_len);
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

/*
 * From the Deadeye root on macOS 15+ with Metal:
 * work="$(mktemp -d)" && xcrun clang -O2 -std=c23 -fobjc-arc -mmacosx-version-min=15.0 -framework Foundation -framework Metal scripts/test-uploads.m native/metal/m3_upload.m -o "$work/test-uploads" && "$work/test-uploads"
 */
#define DEYE_M3_INTERNAL 1
#import "../native/metal/m3_types.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

// Link the real upload implementation without opening a window or compiling shaders.
@implementation DYE3Mesh
@end
@implementation DYE3Program
@end
@implementation DYE3Context
@end
static DYE3Context *ctx;
DYE3Context *deye_m3_lookup(uint64_t host) { return host == 1 ? ctx : nil; }

enum { Levels = 3, Cubes = 2, Faces = Cubes * 6, Format = DEYE_M3_TEX_RGBA8_UNORM };

static int makeFile(size_t length, int *keepWriter) {
    char path[] = "/tmp/deadeye-upload-XXXXXX";
    int writer = mkstemp(path);
    if (writer < 0) return -1;
    int fd = open(path, O_RDONLY);
    unlink(path);
    uint32_t *words = ftruncate(writer, length) ? MAP_FAILED :
        mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_SHARED, writer, 0);
    if (words == MAP_FAILED || fd < 0) {
        if (words != MAP_FAILED) munmap(words, length);
        if (fd >= 0) close(fd);
        close(writer);
        return -1;
    }
    if (keepWriter) *keepWriter = writer;
    else close(writer);
    // Each word depends on its absolute offset, including the high bits.
    for (size_t i = 0; i < length / 4; ++i) words[i] = (uint32_t)i * 2654435761u + 1u;
    munmap(words, length);
    return fd;
}

static BOOL endUpload(BOOL expectSuccess) {
    if ((deye_m3_end_upload(1) != 0) != expectSuccess) return NO;
    for (unsigned i = 0; i < 4; ++i) {
        if (ctx->noCopyPtr[i] || ctx->noCopyBase[i] || ctx->noCopyLen[i] || ctx->noCopyBuf[i]) return NO;
    }
    return !ctx->packRead && !ctx->zeroCopyUpload && !ctx->noCopyCount && !ctx->uploadCmd &&
        !ctx->lastUploadCmd && !ctx->uploadBlit && !ctx->uploadStaging.count &&
        !ctx->uploadStagingBytes && !ctx->uploadBlitBytes && !ctx->uploadFailed &&
        !ctx->pendingUploads.count && (expectSuccess || !ctx->uploadRing);
}

static BOOL checkMissingCommand(void) {
    // This sub-page slice forces standalone staging before asking the queue
    // for a command. Retry the same upload on the restored queue.
    uint8_t bytes[2048] = {0};
    DeyeM3MipDesc mip = {0, sizeof bytes, 64, 8, 256};
    if (!deye_m3_begin_upload(1, -1, NULL, 0)) return NO;
    id<MTLCommandQueue> queue = ctx->queue;
    ctx->queue = nil;
    BOOL rejected = !deye_m3_upload_texture_2d_buf(1, 0, Format, 64, 8, bytes, sizeof bytes, &mip, 1) &&
        ctx->uploadStaging.count == 1 && ctx->uploadStagingBytes == sizeof bytes;
    ctx->queue = queue;
    // The caller also drains after a failed map. This must be an idle end.
    if (!endUpload(NO) || !rejected || ctx->uploadProfile || !endUpload(YES)) return NO;
    if (!deye_m3_begin_upload(1, -1, NULL, 0)) return NO;
    BOOL ok = deye_m3_upload_texture_2d_buf(1, 0, Format, 64, 8, bytes, sizeof bytes, &mip, 1);
    return endUpload(YES) && ok && endUpload(YES);
}

static BOOL checkEarlyEOF(void) {
    const size_t length = 512 * 512 * 4;
    int writer, fd = makeFile(length, &writer);
    if (fd < 0) return NO;
    const uint8_t *pack = mmap(NULL, length, PROT_READ, MAP_PRIVATE, fd, 0);
    if (pack == MAP_FAILED) { close(writer); close(fd); return NO; }
    DeyeM3MipDesc mip = {0, length, 512, 512, 2048};
    // Queue a deferred read, then force a short read followed by EOF. Never
    // dereference the truncated mapping. The following test reuses this context.
    BOOL queued = deye_m3_begin_upload(1, fd, pack, length) && ctx->packRead &&
        deye_m3_upload_texture_2d_buf(1, 0, Format, 512, 512, pack, length, &mip, 1) &&
        ftruncate(writer, length / 2) == 0;
    BOOL rejected = endUpload(NO);
    // A second begin now sees the truncated size. No end or unmapping of a
    // live upload should be necessary before the next successful begin.
    BOOL refused = !deye_m3_begin_upload(1, fd, pack, length) && !ctx->zeroCopyUpload &&
        !ctx->packRead && !ctx->uploadRing && !ctx->pendingUploads && !ctx->uploadProfile;
    munmap((void *)pack, length);
    close(writer);
    close(fd);
    return queued && rejected && refused;
}

static void readTexture(id<MTLBlitCommandEncoder> blit, id<MTLTexture> tex, id<MTLBuffer> out,
                        size_t base, const DeyeM3MipDesc *d, unsigned faces, unsigned levels) {
    for (unsigned face = 0; face < faces; ++face) {
        for (unsigned level = 0; level < levels; ++level, ++d) {
            [blit copyFromTexture:tex sourceSlice:face sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(d->width, d->height, 1) toBuffer:out
                destinationOffset:base + d->byte_offset destinationBytesPerRow:d->bytes_per_row
         destinationBytesPerImage:d->byte_len];
        }
    }
}

static BOOL checkPixels(const uint8_t *actual, const uint8_t *source, const DeyeM3MipDesc *d, unsigned count) {
    for (unsigned i = 0; i < count; ++i, ++d) {
        for (unsigned y = 0; y < d->height; ++y) {
            size_t off = d->byte_offset + y * d->bytes_per_row;
            if (memcmp(actual + off, source + off, d->width * 4)) {
                fprintf(stderr, "Mismatch at descriptor %u of %u, row %u\n", i, count, y);
                return NO;
            }
        }
    }
    return YES;
}

static BOOL checkMappedFallback(const uint8_t *src) {
    enum { Width = 80, Height = 8, Depth = 3, Stride = 512, Plane = Height * Stride };
    DeyeM3MipDesc flat = {0, Plane, Width, Height, Stride};
    BOOL ok = deye_m3_begin_upload(1, -1, NULL, 0) && !ctx->packRead &&
        deye_m3_upload_texture_2d_buf(1, 0, Format, Width, Height, src, Plane, &flat, 1) &&
        deye_m3_upload_probe_3d(1, 1, Format, Width, Height, Depth, Stride, src + Plane, Plane * Depth);
    if (!endUpload(YES) || !ok) return NO;
    id<MTLBuffer> out = [ctx->program->device newBufferWithLength:Plane * (Depth + 1)
                                                         options:MTLResourceStorageModeShared];
    if (!out) return NO;
    id<MTLCommandBuffer> cmd = [ctx->queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    readTexture(blit, ctx->tex2dObjs[0], out, 0, &flat, 1, 1);
    [blit copyFromTexture:ctx->probeShadows3D sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(Width, Height, Depth) toBuffer:out destinationOffset:Plane
   destinationBytesPerRow:Stride destinationBytesPerImage:Plane];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    // Read the texture and all depth planes as consecutive rows with the same pitch.
    DeyeM3MipDesc rows = {0, Plane * (Depth + 1), Width, Height * (Depth + 1), Stride};
    return cmd.status == MTLCommandBufferStatusCompleted && checkPixels(out.contents, src, &rows, 1);
}

static void fillSource(uint32_t *words, size_t bytes, unsigned tex) {
    for (size_t i = 0; i < bytes / 4; ++i) words[i] = (uint32_t)i * 2654435761u + tex;
}

// The map is already closed and unmapped. Only its staging ring may survive.
static BOOL checkSharedTextures(void) {
    enum { Count = 10, Capacity = 2048 * (2048 * 4 + 256) + Count * 256 };
    if (!ctx->uploadRing) return NO;
    ctx->sharedTexObjs = [NSMutableArray new];
    uint8_t *src = malloc(Capacity);
    if (!src) return NO;
    DeyeM3MipDesc mips[Count];
    BOOL ok = YES;
    for (unsigned i = 0; ok && i < Count; ++i) {
        // Nine 4.25 MiB textures rotate through both slots. One 16.5 MiB
        // texture needs a standalone copy between ordinary uploads.
        unsigned w = i == 4 ? 2048 : 1024, stride = w * 4 + 256;
        mips[i] = (DeyeM3MipDesc){(i + 1) * 256, stride * w, w, w, stride};
        size_t len = mips[i].byte_offset + mips[i].byte_len;
        fillSource((uint32_t *)src, len, i);
        ok = deye_m3_upload_texture_2d_buf(1, DEYE_M3_SHARED_TEX_FLAG | i, Format, w, w, src, len, &mips[i], 1);
        memset(src, 0xa5, len);
    }
    if (!endUpload(YES) || ctx->uploadRing || ctx->pendingUploads || !ok) { free(src); return NO; }
    id<MTLBuffer> out = [ctx->program->device newBufferWithLength:Capacity options:MTLResourceStorageModeShared];
    ok = out != nil;
    for (unsigned i = 0; ok && i < Count; ++i) {
        id<MTLCommandBuffer> cmd = [ctx->queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        readTexture(blit, ctx->sharedTexObjs[i], out, 0, &mips[i], 1, 1);
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        fillSource((uint32_t *)src, mips[i].byte_offset + mips[i].byte_len, i);
        ok = cmd.status == MTLCommandBufferStatusCompleted && checkPixels(out.contents, src, &mips[i], 1);
    }
    free(src);
    return ok;
}

static BOOL check(void) {
    const size_t geomStart = 16384 + 256, geomSize = 48 * 1024 * 1024 + 512;
    const size_t textures = geomStart + geomSize + 4096;
    DeyeM3MipDesc flat[Levels], cube[Faces * Levels];
    size_t offset = 256;
    for (unsigned m = 0; m < Levels; ++m) {
        unsigned w = 1024 >> m, stride = w * 4 + 256;
        flat[m] = (DeyeM3MipDesc){offset, stride * w, w, w, stride};
        offset += stride * w + 4096;
    }
    // Packs store one mip across all faces. The GPU API takes one face across all mips.
    for (unsigned m = 0; m < Levels; ++m) {
        unsigned w = 1024 >> m;
        for (unsigned f = 0; f < Faces; ++f) {
            cube[f * Levels + m] = (DeyeM3MipDesc){offset, w * w * 4, w, w, w * 4};
            offset += w * w * 4;
        }
    }
    // BC7 stores 16 bytes per 4x4 block. One 64 MiB lightmap spans multiple staging slots.
    DeyeM3MipDesc light = {offset, 8192 * 8192, 8192, 8192, 8192 / 4 * 16};
    offset += light.byte_len;
    // Six irradiance slabs per shadow volume. Both have padding after each block row.
    enum { Width = 160, Height = 208, Rows = Height / 4 };
    struct Probe { unsigned format, depth, stride, rowBytes; size_t start; } probes[] = {
        {DEYE_M3_TEX_BC6H_RGB_UFLOAT, 900, 768, 640, 0},
        {DEYE_M3_TEX_BC4_UNORM, 150, 512, 320, 0},
    };
    for (unsigned s = 0; s < 2; ++s) {
        probes[s].start = offset;
        offset += probes[s].stride * Rows * probes[s].depth;
    }
    size_t length = textures + offset;
    int fd = makeFile(length, NULL);
    if (fd < 0) return NO;
    const uint8_t *pack = mmap(NULL, length, PROT_READ, MAP_PRIVATE, fd, 0);
    if (pack == MAP_FAILED) { close(fd); return NO; }
    const uint8_t *src = pack + textures;
    uint8_t external[2048];
    memset(external, 0xa7, sizeof external);
    DeyeM3MipDesc small = {0, sizeof external, 64, 8, 256}, bad = small;
    bad.byte_offset = offset - 1;
    BOOL rejected = deye_m3_begin_upload(1, fd, pack, length) && ctx->packRead &&
        !deye_m3_upload_texture_2d_buf(1, 0, Format, 64, 8, src, offset, &bad, 1);
    if (!endUpload(NO) || !rejected || !checkMappedFallback(src)) {
        munmap((void *)pack, length);
        close(fd);
        return NO;
    }

    BOOL ok = deye_m3_begin_upload(1, fd, pack, length) && ctx->packRead &&
        deye_m3_upload_geometry(1, pack + geomStart, geomSize) &&
        deye_m3_upload_texture_2d_buf(1, 0, Format, 1024, 1024, src, offset, flat, Levels) &&
        deye_m3_upload_texture_2d_buf(1, 1, Format, 64, 8, external, sizeof external, &small, 1) &&
        deye_m3_upload_env_cube_array_buf(1, Format, 1024, Cubes, Levels, src, offset, cube, Faces * Levels) &&
        deye_m3_upload_texture_2d_buf(1, 2, DEYE_M3_TEX_BC7_UNORM, 8192, 8192, src, offset, &light, 1);
    for (unsigned s = 0; ok && s < 2; ++s) {
        struct Probe p = probes[s];
        ok = deye_m3_upload_probe_3d(1, s, p.format, Width, Height, p.depth, p.stride,
                                     src + p.start, p.stride * Rows * p.depth) != 0;
    }
    if (!endUpload(YES) || !ok) { munmap((void *)pack, length); close(fd); return NO; }
    if (close(fd) != 0 || !ctx->uploadRing) { munmap((void *)pack, length); return NO; }
    id<MTLBuffer> out = [ctx->program->device newBufferWithLength:length + sizeof external
                                                         options:MTLResourceStorageModeShared];
    if (!out) { munmap((void *)pack, length); return NO; }
    id<MTLCommandBuffer> cmd = [ctx->queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    [blit copyFromBuffer:ctx->geomBuf sourceOffset:0 toBuffer:out destinationOffset:0 size:geomSize];
    readTexture(blit, ctx->tex2dObjs[0], out, textures, flat, 1, Levels);
    readTexture(blit, ctx->envCubeArray, out, textures, cube, Faces, Levels);
    readTexture(blit, ctx->tex2dObjs[1], out, length, &small, 1, 1);
    readTexture(blit, ctx->tex2dObjs[2], out, textures, &light, 1, 1);
    for (unsigned s = 0; s < 2; ++s) {
        struct Probe p = probes[s];
        id<MTLTexture> tex = s ? ctx->probeShadows3D : ctx->probeIrradiance3D;
        [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(Width, Height, p.depth) toBuffer:out
            destinationOffset:textures + p.start destinationBytesPerRow:p.stride
     destinationBytesPerImage:p.stride * Rows];
    }
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    const uint8_t *bytes = out.contents;
    ok = cmd.status == MTLCommandBufferStatusCompleted && !memcmp(bytes, pack + geomStart, geomSize) &&
        checkPixels(bytes + textures, src, flat, Levels) &&
        checkPixels(bytes + textures, src, cube, Faces * Levels) &&
        !memcmp(bytes + textures + light.byte_offset, src + light.byte_offset, light.byte_len) &&
        checkPixels(bytes + length, external, &small, 1);
    for (unsigned s = 0; ok && s < 2; ++s) {
        struct Probe p = probes[s];
        for (unsigned y = 0; y < Rows * p.depth; ++y) {
            size_t at = p.start + y * p.stride;
            if (memcmp(bytes + textures + at, src + at, p.rowBytes)) {
                fprintf(stderr, "Probe %u mismatch at plane %u, block row %u\n", s, y / Rows, y % Rows);
                ok = NO;
                break;
            }
        }
    }
    munmap((void *)pack, length);
    return ok;
}

int main(void) {
    @autoreleasepool {
        ctx = [DYE3Context new];
        ctx->program = [DYE3Program new];
        ctx->program->device = MTLCreateSystemDefaultDevice();
        ctx->queue = [ctx->program->device newCommandQueue];
        ctx->uploadStaging = [NSMutableArray new];
        ctx->texHeaps = [NSMutableArray new];
        ctx->tex2dObjs = [NSMutableArray new];
        ctx->tex2dStandalone = [NSMutableArray new];
        ctx->defWhite2D = [ctx->program->device newTextureWithDescriptor:
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                              width:1 height:1 mipmapped:NO]];
        BOOL ok;
        @autoreleasepool { ok = ctx->queue && ctx->defWhite2D && checkEarlyEOF() && checkMissingCommand() && check(); }
        if (!ok || !checkSharedTextures()) {
            fprintf(stderr, "Metal upload verification failed\n");
            return 1;
        }
        puts("Metal recovered from a missing command, truncation and invalid descriptors. Geometry, padded mips, cube faces, BC7, probes, external bytes and shared textures matched.");
        return 0;
    }
}

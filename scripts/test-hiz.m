/*
 * From the Deadeye root on macOS 15+ with Metal 3:
 * work="$(mktemp -d)" && xcrun clang -O2 -fobjc-arc -mmacosx-version-min=15.0 -framework Foundation -framework Metal scripts/test-hiz.m -o "$work/test-hiz" && "$work/test-hiz"
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include "../native/metal/m3_types.h"
#include "../native/metal/m3_shaders_fx.h"

enum Pattern { Ascending, Descending, RandomDepth };

static unsigned mipExtent(unsigned size) {
    unsigned n = 1;
    while (n * 2 <= size / 2 && n < 1024) n *= 2;
    return n;
}

static BOOL check(id<MTLCommandQueue> queue, id<MTLComputePipelineState> pipeline,
                  unsigned w, unsigned h, enum Pattern pattern) {
    id<MTLDevice> device = queue.device;
    unsigned ow = mipExtent(w), oh = mipExtent(h);
    unsigned inStride = (w + 63) & ~63u, outStride = (ow + 63) & ~63u; // 256-byte rows
    id<MTLBuffer> input = [device newBufferWithLength:inStride * h * sizeof(float) options:MTLResourceStorageModeShared];
    id<MTLBuffer> output = [device newBufferWithLength:outStride * oh * sizeof(float) options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                 width:w height:h mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> depth = [device newTextureWithDescriptor:desc];
    desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                             width:ow height:oh mipmapped:YES];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
    id<MTLTexture> pyramid = [device newTextureWithDescriptor:desc];
    if (!input || !output || !depth || !pyramid) return NO;

    float *src = input.contents;
    uint32_t seed = 0x12345678u;
    for (unsigned y = 0; y < h; ++y) {
        for (unsigned x = 0; x < w; ++x) {
            float d = (float)(y * w + x) / MAX(1u, w * h - 1);
            if (pattern == Descending) d = 1.0f - d;
            if (pattern == RandomDepth) {
                seed = 1664525u * seed + 1013904223u;
                d = (seed >> 8) * (1.0f / 16777216.0f);
            }
            src[y * inStride + x] = d;
        }
    }

    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    MTLOrigin origin = MTLOriginMake(0, 0, 0);
    [blit copyFromBuffer:input sourceOffset:0 sourceBytesPerRow:inStride * sizeof(float)
     sourceBytesPerImage:input.length sourceSize:MTLSizeMake(w, h, 1)
               toTexture:depth destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    [blit endEncoding];

    id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
    uint32_t meta[4] = {(uint32_t)pyramid.mipmapLevelCount, 0, 0, 0};
    [enc setComputePipelineState:pipeline];
    [enc setBytes:meta length:sizeof(meta) atIndex:0];
    [enc setTexture:depth atIndex:0];
    for (unsigned m = 0; m < 6; ++m) {
        id<MTLTexture> view = [pyramid newTextureViewWithPixelFormat:MTLPixelFormatR32Float
                                                         textureType:MTLTextureType2D
                                                              levels:NSMakeRange(m < meta[0] ? m : 0, 1)
                                                              slices:NSMakeRange(0, 1)];
        if (!view) return NO;
        [enc setTexture:view atIndex:m + 1];
    }
    [enc dispatchThreadgroups:MTLSizeMake((ow + 31) / 32, (oh + 31) / 32, 1)
        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [enc endEncoding];

    blit = [cmd blitCommandEncoder];
    [blit copyFromTexture:pyramid sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:MTLSizeMake(ow, oh, 1)
                 toBuffer:output destinationOffset:0 destinationBytesPerRow:outStride * sizeof(float)
 destinationBytesPerImage:output.length];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted) {
        NSLog(@"Hi-Z dispatch failed %@", cmd.error);
        return NO;
    }

    // Scalar reference visits every source pixel intersecting the output rectangle.
    const float *dst = output.contents;
    for (unsigned y = 0; y < oh; ++y) {
        for (unsigned x = 0; x < ow; ++x) {
            float expected = 1.0f;
            for (unsigned j = y * h / oh; j < ((y + 1) * h + oh - 1) / oh; ++j) {
                for (unsigned i = x * w / ow; i < ((x + 1) * w + ow - 1) / ow; ++i)
                    expected = fminf(expected, src[j * inStride + i]);
            }
            float actual = dst[y * outStride + x];
            if (actual != expected) {
                fprintf(stderr, "Mip 0 (%u,%u) expected %.9g, got %.9g\n", x, y, expected, actual);
                return NO;
            }
        }
    }
    return YES;
}

// Exercise the actual indexed commands, including resets on a reused ICB.
// One pixel per batch, four instance slots per pixel, one row per pass.
static BOOL checkCut(id<MTLCommandQueue> queue, id<MTLLibrary> lib) {
    id<MTLDevice> dev = queue.device;
    NSError *err = nil;
    id<MTLFunction> fn = [lib newFunctionWithName:@"cull_and_encode_icb_cut"];
    if (!fn) { NSLog(@"Missing camera-cut kernel"); return NO; }
    id<MTLComputePipelineState> cull = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (!cull) { NSLog(@"Cannot create cull pipeline %@", err); return NO; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.supportIndirectCommandBuffers = YES;
    pd.vertexFunction = [lib newFunctionWithName:@"marker_vertex"];
    pd.fragmentFunction = [lib newFunctionWithName:@"marker_fragment"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    id<MTLRenderPipelineState> paint = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!paint) { NSLog(@"Cannot create marker pipeline %@", err); return NO; }

    // Reversed depth 1/z. The wall at z=4 has one uncovered texel (8,10).
    // The two boxes at z=64 cover x=17..28 and 4..14. Only the latter
    // touches the hole's tile at mip 3.
    const float bounds[8][2][4] = {
        {{-4,-4,4},          {4,4,4.01f}},            // large cheap wall
        {{-188,172,256},     {-187.9f,172.1f,256.1f}}, // costly detail through hole
        {{-29,36,64},        {-8,56,64.1f}},          // fully covered
        {{-56,36,64},        {-36,56,64.1f}},         // partially visible
        {{2,0,4.002f},       {3,1,4.003f}},           // within depth bias
        {{0},                {0}},                    // unknown bounds
        {{10,1,4},           {11,2,5}},               // outside right plane
        {{0},                {0}},                    // empty command
    };
    const struct { uint32_t flags[4]; const char *expected; } passes[] = {
        {{0,0,0,0}, "11111100"}, // seed the ICB with all in-frustum draws
        {{0,1,0,0}, "10??????"}, // temporary depth keeps the wall but omits the costly detail
        {{1,0,0,0}, "11011100"}, // full cull restores the detail and omits only the covered box
    };
    enum { rows = sizeof(passes) / sizeof(passes[0]) };
    const uint32_t order[8] = {3,1,5,4,7,2,0,6};
    DeyeM3DrawBatch batch[8] = {0};
    for (unsigned i = 0; i < 8; ++i)
        batch[i] = (DeyeM3DrawBatch){.index_count = 3, .first_slot = 4*i, .instance_count = 1};
    const uint16_t indices[12288] = {0,1,2}; // remaining triangles are degenerate
    batch[1].index_count = sizeof(indices) / sizeof(indices[0]);
    batch[1].instance_count = 4;
    batch[7].index_count = 0;
    id<MTLBuffer> geom = [dev newBufferWithBytes:indices length:sizeof(indices) options:MTLResourceStorageModeShared];
    id<MTLBuffer> stats = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    MTLIndirectCommandBufferDescriptor *desc = [MTLIndirectCommandBufferDescriptor new];
    desc.commandTypes = MTLIndirectCommandTypeDrawIndexed;
    desc.inheritBuffers = YES;
    desc.inheritPipelineState = YES;
    id<MTLIndirectCommandBuffer> icb = [dev newIndirectCommandBufferWithDescriptor:desc maxCommandCount:8
                                                                        options:MTLResourceStorageModePrivate];
    if (!icb) return NO;
    MTLResourceID rid = icb.gpuResourceID;
    id<MTLBuffer> arg = [dev newBufferWithBytes:&rid length:sizeof(rid) options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                 width:64 height:64 mipmapped:YES];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> hiz = [dev newTextureWithDescriptor:td];
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:8 height:rows mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    if (!geom || !stats || !arg || !hiz || !target) return NO;
    for (unsigned m = 0; m < hiz.mipmapLevelCount; ++m) {
        unsigned n = 64 >> m;
        float depth[64*64];
        for (unsigned i = 0; i < n*n; ++i) depth[i] = 0.25f;
        depth[(10 >> m)*n + (8 >> m)] = 0;
        [hiz replaceRegion:MTLRegionMake2D(0,0,n,n) mipmapLevel:m withBytes:depth bytesPerRow:n*sizeof(float)];
    }

    struct { // GpuCullUniform, column-major projection (x,y,1,z)
        float vp[16], prev[16], eye[4], planes[6][4];
        uint32_t meta[4], flags[4];
    } u = {.vp = {[0]=1, [5]=1, [11]=1, [14]=1}, .eye = {0,0,0,1},
           .planes = {{1,0,1,0},{-1,0,1,0},{0,1,1,0},{0,-1,1,0},{0,0,0,1},{0,0,1,-1}},
           .meta = {8,64,64,6}};
    memcpy(u.prev, u.vp, sizeof(u.vp));
    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    for (unsigned row = 0; row < rows; ++row) {
        memcpy(u.flags, passes[row].flags, sizeof(u.flags));
        id<MTLComputeCommandEncoder> c = [cmd computeCommandEncoder];
        [c setComputePipelineState:cull];
        [c useResource:icb usage:MTLResourceUsageWrite];
        [c setBytes:&u length:sizeof(u) atIndex:0];
        [c setBytes:order length:sizeof(order) atIndex:1];
        [c setBytes:batch length:sizeof(batch) atIndex:2];
        [c setBytes:bounds length:sizeof(bounds) atIndex:3];
        [c setBuffer:arg offset:0 atIndex:4];
        [c setBuffer:geom offset:0 atIndex:5];
        [c setBuffer:stats offset:0 atIndex:6];
        [c setTexture:hiz atIndex:0];
        [c dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [c endEncoding];

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = target;
        rp.colorAttachments[0].loadAction = row ? MTLLoadActionLoad : MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> r = [cmd renderCommandEncoderWithDescriptor:rp];
        [r setRenderPipelineState:paint];
        [r setViewport:(MTLViewport){0,row,8,1,0,1}];
        [r useResource:geom usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
        [r executeCommandsInBuffer:icb withRange:NSMakeRange(0,8)];
        [r endEncoding];
    }
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted) { NSLog(@"Cut dispatch failed %@", cmd.error); return NO; }
    uint8_t pixels[rows][8];
    [target getBytes:pixels bytesPerRow:8 fromRegion:MTLRegionMake2D(0,0,8,rows) mipmapLevel:0];
    for (unsigned row = 0; row < rows; ++row) {
        for (unsigned i = 0; i < 8; ++i) {
            char want = passes[row].expected[i];
            if (want != '?' && (pixels[row][i] != 0) != (want == '1')) {
                fprintf(stderr, "Cut pass %u batch %u expected %c, got %u\n", row, i, want, pixels[row][i]);
                return NO;
            }
        }
    }
    return YES;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!queue) { fprintf(stderr, "Metal unavailable\n"); return 1; }
        NSMutableString *src = [NSMutableString string];
        for (unsigned i = 0; kM3ShaderFxChunks[i]; ++i)
            [src appendString:[NSString stringWithUTF8String:kM3ShaderFxChunks[i]]];
        [src appendString:@"\nvertex float4 marker_vertex(uint v [[vertex_id]], uint i [[instance_id]]) {\n"
                           "    float x = float(i / 4u) + (v == 1u ? 1.5f : 0.0f);\n"
                           "    return float4(x * 0.25f - 1.0f, v == 2u ? 2.0f : -1.0f, 0.5f, 1.0f);\n"
                           "}\nfragment half4 marker_fragment() { return half4(1.0h); }\n"];
        MTLCompileOptions *opts = [MTLCompileOptions new];
        opts.languageVersion = MTLLanguageVersion3_0;
        opts.mathMode = MTLMathModeFast;
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:src options:opts error:&error];
        id<MTLFunction> fn = [lib newFunctionWithName:@"hiz_spd_top"];
        if (!fn) { NSLog(@"Cannot load hiz_spd_top %@", error); return 1; }
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:fn error:&error];
        if (!pipeline) { NSLog(@"Cannot create Hi-Z pipeline %@", error); return 1; }

        const unsigned sizes[][2] = {{1,1}, {1,257}, {513,1}, {2,3}, {3,2}, {5,7}, {17,31},
                                     {127,65}, {4095,33}, {1439,901}, {1440,900}};
        const char *names[] = {"ascending", "descending", "seeded random"};
        unsigned count = 0;
        for (unsigned i = 0; i < sizeof(sizes) / sizeof(sizes[0]); ++i) {
            for (unsigned pattern = Ascending; pattern <= RandomDepth; ++pattern) {
                @autoreleasepool {
                    if (!check(queue, pipeline, sizes[i][0], sizes[i][1], pattern)) {
                        fprintf(stderr, "Failed %ux%u %s\n", sizes[i][0], sizes[i][1], names[pattern]);
                        return 1;
                    }
                    ++count;
                }
            }
        }
        printf("Hi-Z mip 0 matched the CPU reference for all %u cases\n", count);
        if (!checkCut(queue, lib)) return 1;
        printf("Camera-cut ICB reused across frustum, temporary depth and full cull passes\n");
        return 0;
    }
}

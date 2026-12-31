/*
 * From the Deadeye root on macOS 15+ with Metal 3:
 * work="$(mktemp -d)" && xcrun clang -O2 -fobjc-arc -mmacosx-version-min=15.0 -framework Foundation -framework Metal scripts/test-blend.m -o "$work/test-blend" && "$work/test-blend"
 *
 * Compare raw HDR pixels from the map blend fragment with the same shader
 * forced to shade every fragment, before tone mapping or UI composition.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include "../native/metal/m3_types.h"
#include "../native/metal/m3_shaders_common.h"
#include "../native/metal/m3_shaders_world.h"

enum { Width = 8, Height = 4, Components = Width * Height * 4 };
typedef __fp16 Pixels[Components];
static const float opacity[Width] = {0, 1.0f / 4096, -0.25f, 0.25f, 0, 1, 0.5f, 1.5f};
static const __fp16 background[4] = {0.125f, 0.5f, 2.0f, 0.25f};

static id<MTLLibrary> shaders(id<MTLDevice> device) {
    NSMutableString *src = [NSMutableString string];
    for (const char *const *p = kM3ShaderCommonChunks; *p; ++p) [src appendString:@(*p)];
    for (const char *const *p = kM3ShaderWorldChunks; *p; ++p) [src appendString:@(*p)];
    // One triangle puts transparent and nonzero texels in the same fragment quad.
    [src appendString:
     @"\nvertex Varyings sample_triangle(uint i [[vertex_id]]) {\n"
      "    float2 t = float2((i << 1u) & 2u, i & 2u);\n"
      "    Varyings o = {};\n"
      "    o.clip = float4(t * 2.0f - 1.0f, 0.5f, 1.0f);\n"
      "    o.normal = half3(0,0,1); o.tangent = half4(1,0,0,1);\n"
      "    o.color = half4(1); o.uv = float4(t,t);\n"
      "    return o;\n"
      "}\n"
      "fragment half4 full_lighting(MAP_FRAG_ARGS) {\n"
      "    Shaded sh = shade_map<false>(frame, materials, probe_volumes, slot_lists, env_maps, indoor_lights,\n"
      "       textures, parallax_cubes, res.sky_cube, res.probe_irr, res.probe_sh, res.env_cube_array, res.moving_depth,\n"
      "       res.tex6, res.resolved_depth, res.resolved_normal, res.mat_s, res.clamp_s, res.moving_cmp, in, front, -1.0h, false);\n"
      "    return half4(sh.color, clamp(sh.alpha, 0.0h, 1.0h));\n"
      "}\n"];
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion3_0;
    opts.mathMode = MTLMathModeFast;
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:opts error:&error];
    if (!lib) NSLog(@"Cannot compile map shaders %@", error);
    return lib;
}

static BOOL draw(id<MTLCommandQueue> queue, id<MTLLibrary> lib, NSString *function,
                 unsigned samples, BOOL additive, unsigned kind, Pixels out) {
    id<MTLDevice> device = queue.device;
    MTLRenderPipelineDescriptor *pipeline = [MTLRenderPipelineDescriptor new];
    pipeline.vertexFunction = [lib newFunctionWithName:@"sample_triangle"];
    pipeline.fragmentFunction = [lib newFunctionWithName:function];
    if (!pipeline.vertexFunction || !pipeline.fragmentFunction) {
        NSLog(@"Missing vertex or fragment shader for %@", function);
        return NO;
    }
    pipeline.rasterSampleCount = samples;
    // Match M3BlendAlpha and M3BlendAdditive in m3_apply_blend.
    MTLRenderPipelineColorAttachmentDescriptor *a = pipeline.colorAttachments[0];
    a.pixelFormat = MTLPixelFormatRGBA16Float;
    a.blendingEnabled = YES;
    a.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    a.destinationRGBBlendFactor = additive ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
    a.sourceAlphaBlendFactor = additive ? MTLBlendFactorZero : MTLBlendFactorOne;
    a.destinationAlphaBlendFactor = a.destinationRGBBlendFactor;
    NSError *error = nil;
    id<MTLRenderPipelineState> pso = [device newRenderPipelineStateWithDescriptor:pipeline error:&error];
    if (!pso) { NSLog(@"Cannot create %@ pipeline %@", function, error); return NO; }

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:a.pixelFormat
                                                                                 width:Width height:Height mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> alpha = [device newTextureWithDescriptor:desc];
    if (!alpha) return NO;
    Pixels source;
    for (int i = 0; i < Width * Height; ++i) {
        source[4*i] = 8;
        source[4*i+1] = 2;
        source[4*i+2] = 0.5f;
        source[4*i+3] = opacity[i % Width];
    }
    MTLRegion area = MTLRegionMake2D(0, 0, Width, Height);
    [alpha replaceRegion:area mipmapLevel:0 withBytes:source bytesPerRow:sizeof(source) / Height];
    desc.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> target = [device newTextureWithDescriptor:desc];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor *color = rp.colorAttachments[0];
    color.loadAction = MTLLoadActionClear;
    color.clearColor = MTLClearColorMake(background[0], background[1], background[2], background[3]);
    if (samples == 1) {
        color.texture = target;
        color.storeAction = MTLStoreActionStore;
    } else {
        desc.textureType = MTLTextureType2DMultisample;
        desc.storageMode = MTLStorageModeMemoryless;
        desc.sampleCount = samples;
        color.texture = [device newTextureWithDescriptor:desc];
        color.resolveTexture = target;
        color.storeAction = MTLStoreActionMultisampleResolve;
    }

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.supportArgumentBuffers = YES;
    // WorldRes contains resource IDs. Retain both samplers until the GPU finishes.
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:sd];
    sd.compareFunction = MTLCompareFunctionLess;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> cmp = [device newSamplerStateWithDescriptor:sd];
    if (!target || !sampler || !cmp || !color.texture) return NO;
    // This scene has no sky, shadow map, probes, or post-process inputs.
    MTLResourceID resources[12] = {0};
    resources[9] = resources[10] = sampler.gpuResourceID;
    resources[11] = cmp.gpuResourceID;
    MTLResourceID tex = alpha.gpuResourceID;
    DeyeM3Material mat = {0};
    mat.info[0] = kind;
    mat.tex0[1] = mat.tex0[2] = mat.tex0[3] = DEYE_M3_NONE;
    mat.factor[0] = mat.factor[1] = mat.factor[2] = mat.factor[3] = 1;
    mat.uv[0][0] = mat.uv[1][1] = 1;
    DeyeM3FrameUniform frame = {0};
    frame.eye[2] = 4;
    frame.screen[0] = Width;
    frame.screen[1] = Height;
    frame.sun_dir[2] = frame.sun_dir[3] = 1;
    frame.sun_color[0] = frame.sun_color[1] = frame.sun_color[2] = 1;

    id<MTLBuffer> empty = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    if (!empty) return NO;
    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    if (!enc) return NO;
    [enc setRenderPipelineState:pso];
    [enc setFragmentBytes:&frame length:sizeof(frame) atIndex:0];
    [enc setFragmentBytes:&mat length:sizeof(mat) atIndex:3];
    for (int i = 4; i <= 7; ++i) [enc setFragmentBuffer:empty offset:0 atIndex:i];
    [enc setFragmentBytes:&tex length:sizeof(tex) atIndex:8];
    [enc setFragmentBuffer:empty offset:0 atIndex:9];
    [enc setFragmentBytes:resources length:sizeof(resources) atIndex:10];
    [enc useResource:alpha usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted) { NSLog(@"%@ failed %@", function, cmd.error); return NO; }
    [target getBytes:out bytesPerRow:sizeof(Pixels) / Height fromRegion:area mipmapLevel:0];
    return YES;
}

static BOOL check(id<MTLCommandQueue> queue, id<MTLLibrary> lib, unsigned samples, BOOL additive, unsigned kind) {
    Pixels baseline, updated;
    if (!draw(queue, lib, @"full_lighting", samples, additive, kind, baseline) ||
        !draw(queue, lib, @"map_blend_src_alpha", samples, additive, kind, updated)) {
        fprintf(stderr, "Draw failed at %ux additive=%d kind=%u\n", samples, additive, kind);
        return NO;
    }
    for (int i = 0; i < Width * Height; ++i) {
        const __fp16 *before = baseline + 4*i, *after = updated + 4*i;
        // Check coverage independently of equality. Even 1/4096 must affect
        // the HDR target, while zero and negative opacity must leave it intact.
        BOOL unchanged = memcmp(background, after, sizeof(background)) == 0;
        if (unchanged != (opacity[i % Width] <= 0) || memcmp(before, after, sizeof(background))) {
            fprintf(stderr, "HDR mismatch at %ux additive=%d kind=%u pixel=%d alpha=%g red=%g vs %g\n",
                    samples, additive, kind, i, opacity[i % Width], (double)before[0], (double)after[0]);
            return NO;
        }
        for (int c = 0; c < 4; ++c) {
            if (!isfinite(after[c])) {
                fprintf(stderr, "Nonfinite HDR at %ux additive=%d kind=%u pixel=%d channel=%d\n",
                        samples, additive, kind, i, c);
                return NO;
            }
        }
    }
    printf("HDR matched for %ux additive=%d kind=%u\n", samples, additive, kind);
    return YES;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device || ![device supportsFamily:MTLGPUFamilyMetal3] || ![device supportsTextureSampleCount:4]) {
            fprintf(stderr, "Metal 3 with 4x MSAA unavailable\n");
            return 77;
        }
        id<MTLLibrary> lib = shaders(device);
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!lib || !queue) return 1;
        for (unsigned samples = 1; samples <= 4; samples *= 4) {
            for (int additive = 0; additive <= 1; ++additive) {
                if (!check(queue, lib, samples, additive, 0) || !check(queue, lib, samples, additive, 6))
                    return 1;
            }
        }
    }
    return 0;
}

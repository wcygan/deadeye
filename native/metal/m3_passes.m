// Deadeye Metal 3 — Complete 6-Pass Apple Silicon TBDR Frame Graph:
// 1. Moving Sun Shadows (Depth32Float, dynamic actors/props only)
// 2. Sky + 3D Skybox (memoryless 4x MSAA -> skyBg)
// 3. Depth + OctNormal Prepass (sharpened 4x A2C on High/Ultra)
// 4. Compute MSAA4/1x Resolve + Intel XeGTAO + 5x5 Cross-Bilateral Denoise
// 5. Forward PBR Map (memoryless 4x MSAA -> hardware resolve) + Actors + Viewmodel + Transparent Water/Glass/Effects
// 6. 32^3 Volumetric Smoke Composite + Fire/X-Ray + GPU Auto-Exposure + 4-Level Bloom + CS2 Hable/32^3 LUT Present
#define DEYE_M3_INTERNAL 1
#import "m3_types.h"

#include <QuartzCore/CABase.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#import "m3_pass_profile.h"

typedef struct {
    float dims[4];
    float proj[4];
    float radius[4];
    uint32_t counts[4];
} M3GtaoUniform;

typedef struct {
    float texel[4];
    float a[4];
    float b[4];
    float bloom[4];
    float curve[4];
    float curve2[4];
    float lut[4];
    float pinhole[4];
    float pov[4];
} M3PostUniform;

typedef struct {
    uint32_t offset;
    uint32_t count;
} M3DrawRange;

typedef struct {
    float prev_vp[16];
    float eye[4];
    uint32_t meta[4]; // [draw_count, hiz_w, hiz_h, max_mip]
} M3HizCullUniform;

typedef struct {
    float origin[4];
    float box_min[4];
    float box_max[4];
    float tint[4];
    float blast_meta[4];
    float blast_pos[4][4];
    float blast_params[4][4];
} M3CloudGpu;

typedef struct {
    float inverse_view_proj[16];
    float view_proj[16];
    float eye[4];
    float right[4];
    float up[4];
    float back[4];
    float union_min[4];
    float union_max[4];
    float sun_dir[4];
    float sun_color[4];
    float sky_color[4];
    float screen[4];
    M3CloudGpu clouds[4];
} M3MultiSmokeGpu;

typedef struct {
    float view_proj[16];
    float prev_vp[16];
    float eye[4];
    float planes[6][4];
    uint32_t meta[4]; // [draw_count, hiz_w, hiz_h, max_mip]
    uint32_t flags[4]; // [hiz_enabled, cut_seed, 0, 0]
} M3GpuCullUniform;

typedef enum {
    M3CullFrustum,
    M3CullPreviousDepth,
    M3CullCutSeed,
    M3CullCutDepth,
} M3CullMode;

static void m3_extract_frustum_planes(const float m[16], float planes[6][4]) {
    // Column-major 4x4 matrix m: row r is {m[r], m[4+r], m[8+r], m[12+r]}.
    // Metal NDC clip volume: -w <= x <= w, -w <= y <= w, 0 <= z <= w (reversed-Z).
    float r0[4] = {m[0], m[4], m[8],  m[12]};
    float r1[4] = {m[1], m[5], m[9],  m[13]};
    float r2[4] = {m[2], m[6], m[10], m[14]};
    float r3[4] = {m[3], m[7], m[11], m[15]};
    for (int i = 0; i < 4; i++) {
        planes[0][i] = r3[i] + r0[i]; // left
        planes[1][i] = r3[i] - r0[i]; // right
        planes[2][i] = r3[i] + r1[i]; // bottom
        planes[3][i] = r3[i] - r1[i]; // top
        planes[4][i] = r2[i];         // near (z >= 0)
        planes[5][i] = r3[i] - r2[i]; // far  (z <= w)
    }
    for (int p = 0; p < 6; p++) {
        float len = sqrtf(planes[p][0]*planes[p][0] + planes[p][1]*planes[p][1] + planes[p][2]*planes[p][2]);
        if (len > 1e-6f) {
            float inv = 1.0f / len;
            planes[p][0] *= inv; planes[p][1] *= inv; planes[p][2] *= inv; planes[p][3] *= inv;
        }
    }
}

static void m3_icb_draw_stage(DYE3Context *ctx, id<MTLRenderCommandEncoder> enc, uint32_t slot, uint32_t stage) {
    if (!ctx->mapIcb[slot] || stage >= DEYE_M3_NUM_STAGES) return;
    const MTLCullMode modes[2] = {MTLCullModeBack, MTLCullModeNone};
    for (int c = 0; c < 2; c++) {
        uint32_t cnt = ctx->mapStageCount[stage][c];
        if (cnt == 0) continue;
        uint32_t off = ctx->mapStageOffset[stage][c];
        [enc setCullMode:modes[c]];
        [enc executeCommandsInBuffer:ctx->mapIcb[slot] withRange:NSMakeRange(off, cnt)];
    }
}

static const float kBloomWeights[5] = {0.151096f, 0.151096f, 0.151096f, 0.151096f, 0.395616f};

static inline id<MTLTexture> m3_tex2d_at(DYE3Context *ctx, uint32_t slot, id<MTLTexture> fallback) {
    if (slot == DEYE_M3_NONE) return fallback;
    if ((slot & DEYE_M3_SHARED_TEX_FLAG) != 0u) {
        uint32_t idx = slot & ~DEYE_M3_SHARED_TEX_FLAG;
        if (idx >= ctx->sharedTexObjs.count) return fallback;
        id<MTLTexture> t = ctx->sharedTexObjs[idx];
        return t ? t : fallback;
    }
    if (slot >= ctx->tex2dObjs.count) return fallback;
    id<MTLTexture> t = ctx->tex2dObjs[slot];
    return t ? t : fallback;
}

static void m3_make_bindless_resident(DYE3Context *ctx, id<MTLRenderCommandEncoder> enc) {
    // O(slabs) MTLHeap residency instead of O(1100+) per-texture useResources!
    NSUInteger nh = ctx->texHeaps.count;
    if (nh > 0) {
        id<MTLHeap> __unsafe_unretained stackH[32];
        id<MTLHeap> __unsafe_unretained *harr = (nh <= 32)
            ? stackH
            : (id<MTLHeap> __unsafe_unretained *)malloc(nh * sizeof(id<MTLHeap>));
        for (NSUInteger i = 0; i < nh; i++) harr[i] = ctx->texHeaps[i];
        [enc useHeaps:harr count:nh stages:MTLRenderStageFragment];
        if (harr != stackH) free(harr);
    }
    NSUInteger ns = ctx->tex2dStandalone.count;
    if (ns > 0) {
        id<MTLResource> __unsafe_unretained stackS[64];
        id<MTLResource> __unsafe_unretained *sarr = (ns <= 64)
            ? stackS
            : (id<MTLResource> __unsafe_unretained *)malloc(ns * sizeof(id<MTLResource>));
        for (NSUInteger i = 0; i < ns; i++) sarr[i] = ctx->tex2dStandalone[i];
        [enc useResources:sarr count:ns usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        if (sarr != stackS) free(sarr);
    }
    NSUInteger nc = ctx->parallaxCubeObjs.count;
    if (nc > 0) {
        id<MTLResource> __unsafe_unretained stackC[64];
        for (NSUInteger i = 0; i < nc && i < 64; i++) stackC[i] = ctx->parallaxCubeObjs[i];
        [enc useResources:stackC count:(nc < 64 ? nc : 64) usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
    }
    id<MTLResource> defs[2] = {ctx->defWhite2D, ctx->defCube};
    [enc useResources:defs count:2 usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
}

typedef struct {
    MTLResourceID sky_cube;
    MTLResourceID noise_tex;
    MTLResourceID probe_irr;
    MTLResourceID probe_sh;
    MTLResourceID env_cube_array;
    MTLResourceID moving_depth;
    MTLResourceID tex6;
    MTLResourceID resolved_depth;
    MTLResourceID resolved_normal;
    MTLResourceID mat_s;
    MTLResourceID clamp_s;
    MTLResourceID moving_cmp;
} M3WorldRes;

static void m3_bind_world_common(DYE3Context *ctx, id<MTLRenderCommandEncoder> enc,
                                 const DeyeM3FrameUniform *frame, uint32_t quality, uint32_t ringSlot,
                                 id<MTLTexture> tex6, id<MTLTexture> tex7, id<MTLTexture> tex8) {
    DYE3Program *p = ctx->program;
    [enc setVertexBytes:frame length:sizeof(DeyeM3FrameUniform) atIndex:0];
    [enc setFragmentBytes:frame length:sizeof(DeyeM3FrameUniform) atIndex:0];
    if (ctx->slotsBuf)             [enc setVertexBuffer:ctx->slotsBuf offset:0 atIndex:1];
    if (ctx->geomBuf)              [enc setVertexBuffer:ctx->geomBuf offset:0 atIndex:2];
    [enc setFragmentBuffer:(ctx->materialsBuf ? ctx->materialsBuf : ctx->defZeroBuf) offset:0 atIndex:3];
    [enc setFragmentBuffer:(ctx->probeVolsBuf ? ctx->probeVolsBuf : ctx->defZeroBuf) offset:0 atIndex:4];
    [enc setFragmentBuffer:(ctx->slotListsBuf ? ctx->slotListsBuf : ctx->defZeroBuf) offset:0 atIndex:5];
    [enc setFragmentBuffer:(ctx->envMapsBuf ? ctx->envMapsBuf : ctx->defZeroBuf) offset:0 atIndex:6];
    [enc setFragmentBuffer:(ctx->indoorLightsBuf ? ctx->indoorLightsBuf : ctx->defZeroBuf) offset:0 atIndex:7];
    [enc setFragmentBuffer:(ctx->tex2dTable[ringSlot] ? ctx->tex2dTable[ringSlot] : ctx->defZeroBuf) offset:0 atIndex:8];
    [enc setFragmentBuffer:(ctx->parallaxCubeTable ? ctx->parallaxCubeTable : ctx->defZeroBuf) offset:0 atIndex:9];

    id<MTLTexture> t0 = ctx->skyCube ? ctx->skyCube : ctx->defCube;
    id<MTLTexture> t1 = ctx->fireNoise2D ? ctx->fireNoise2D : ctx->defNoise2D;
    id<MTLTexture> t2 = ctx->probeIrradiance3D ? ctx->probeIrradiance3D : ctx->defVol3D;
    id<MTLTexture> t3 = ctx->probeShadows3D ? ctx->probeShadows3D : ctx->defVol3D;
    id<MTLTexture> t4 = ctx->envCubeArray ? ctx->envCubeArray : ctx->defCubeArray;
    id<MTLTexture> t5 = ctx->movingShadowDepth ? ctx->movingShadowDepth : ctx->defDepth2D;
    id<MTLTexture> t6 = tex6 ? tex6 : ctx->defWhite2D;
    id<MTLTexture> t7 = tex7 ? tex7 : ctx->defDepth2D;
    id<MTLTexture> t8 = tex8 ? tex8 : ctx->defFlatNormal2D;

    int anisoIdx = (quality == DEYE_M3_QUALITY_LOW) ? 0 : ((quality == DEYE_M3_QUALITY_MEDIUM) ? 1 : 2);
    M3WorldRes wres = {
        .sky_cube        = t0.gpuResourceID,
        .noise_tex       = t1.gpuResourceID,
        .probe_irr       = t2.gpuResourceID,
        .probe_sh        = t3.gpuResourceID,
        .env_cube_array  = t4.gpuResourceID,
        .moving_depth    = t5.gpuResourceID,
        .tex6            = t6.gpuResourceID,
        .resolved_depth  = t7.gpuResourceID,
        .resolved_normal = t8.gpuResourceID,
        .mat_s           = p->matSampler[anisoIdx].gpuResourceID,
        .clamp_s         = p->clampLinearSampler.gpuResourceID,
        .moving_cmp      = p->shadowCompareSampler.gpuResourceID,
    };
    [enc setFragmentBytes:&wres length:sizeof(wres) atIndex:10];
    id<MTLResource> wtex[9] = {t0, t1, t2, t3, t4, t5, t6, t7, t8};
    [enc useResources:wtex count:9 usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
    m3_make_bindless_resident(ctx, enc);
}

static inline BOOL m3_bucket_push(uint32_t **buf, size_t *count, size_t *cap, uint32_t val) {
    if (*count >= *cap) {
        size_t nc = (*cap > 0) ? (*cap * 2u) : 128u;
        uint32_t *nb = (uint32_t *)realloc(*buf, nc * sizeof(uint32_t));
        if (!nb) return NO;
        *buf = nb;
        *cap = nc;
    }
    (*buf)[(*count)++] = val;
    return YES;
}

static inline float m3_clamp01(float v) {
    if (!(v > 0.0f)) return 0.0f;
    return (v < 1.0f) ? v : 1.0f;
}

void deye_m3_set_pov_fx(uint64_t host, float flash_alpha, float scope_amount, float scope_zoom_blur) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return;
        ctx->povFlashAlpha    = m3_clamp01(flash_alpha);
        ctx->povScopeAmount   = m3_clamp01(scope_amount);
        ctx->povScopeZoomBlur = m3_clamp01(scope_zoom_blur);
    }
}

typedef void (*M3DrawIndexedFn)(id, SEL, MTLPrimitiveType, NSUInteger, MTLIndexType, id<MTLBuffer>, NSUInteger, NSUInteger, NSInteger, NSUInteger);
typedef void (*M3DrawIndexedIndirectFn)(id, SEL, MTLPrimitiveType, MTLIndexType, id<MTLBuffer>, NSUInteger, id<MTLBuffer>, NSUInteger);

static void m3_draw_bucket_direct(DYE3Context *ctx, id<MTLRenderCommandEncoder> enc,
                                  const uint32_t *indices, size_t count, MTLCullMode cullMode) {
    if (!indices || count == 0 || !ctx->geomBuf || !ctx->batches) return;
    [enc setCullMode:cullMode];
    SEL sel = @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:);
    M3DrawIndexedFn drawFn = (M3DrawIndexedFn)[(NSObject *)enc methodForSelector:sel];
    id<MTLBuffer> geomBuf = ctx->geomBuf;
    const DeyeM3DrawBatch *batches = ctx->batches;
    for (size_t i = 0; i < count; i++) {
        const DeyeM3DrawBatch *b = &batches[indices[i]];
        if (b->index_count == 0 || b->instance_count == 0) continue;
        MTLIndexType it = (b->index_type == DEYE_M3_INDEX_U16) ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32;
        drawFn(enc, sel, MTLPrimitiveTypeTriangle, b->index_count, it, geomBuf,
               b->index_offset_bytes, b->instance_count, 0, b->first_slot);
    }
}

static void m3_draw_bucket_indirect(DYE3Context *ctx, id<MTLRenderCommandEncoder> enc,
                                    id<MTLBuffer> indirectBuf, const uint32_t *indices,
                                    uint32_t offset, uint32_t count, MTLCullMode cullMode) {
    if (!indices || count == 0 || !ctx->geomBuf || !ctx->batches || !indirectBuf) return;
    [enc setCullMode:cullMode];
    SEL sel = @selector(drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:indirectBufferOffset:);
    M3DrawIndexedIndirectFn drawFn = (M3DrawIndexedIndirectFn)[(NSObject *)enc methodForSelector:sel];
    id<MTLBuffer> geomBuf = ctx->geomBuf;
    const DeyeM3DrawBatch *batches = ctx->batches;
    for (uint32_t i = 0; i < count; i++) {
        const DeyeM3DrawBatch *b = &batches[indices[i]];
        MTLIndexType it = (b->index_type == DEYE_M3_INDEX_U16) ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32;
        drawFn(enc, sel, MTLPrimitiveTypeTriangle, it, geomBuf, 0,
               indirectBuf, (NSUInteger)(offset + i) * 20u);
    }
}

static void m3_draw_stage_cull(DYE3Context *ctx, id<MTLRenderCommandEncoder> enc,
                               id<MTLBuffer> indirectBuf,
                               const M3DrawRange ranges[2],
                               uint32_t * const buckets[2], const size_t counts[2]) {
    const MTLCullMode modes[2] = {MTLCullModeBack, MTLCullModeNone};
    if (indirectBuf) {
        for (int c = 0; c < 2; c++) {
            if (ranges[c].count == 0) continue;
            m3_draw_bucket_indirect(ctx, enc, indirectBuf, buckets[c], ranges[c].offset, ranges[c].count, modes[c]);
        }
    } else {
        for (int c = 0; c < 2; c++) {
            if (counts[c] == 0) continue;
            m3_draw_bucket_direct(ctx, enc, buckets[c], counts[c], modes[c]);
        }
    }
}

static void m3_dispatch_2d(id<MTLComputeCommandEncoder> comp, uint32_t w, uint32_t h, uint32_t tgW, uint32_t tgH) {
    MTLSize tg = MTLSizeMake(tgW, tgH, 1);
    MTLSize grid = MTLSizeMake((w + tgW - 1u) / tgW, (h + tgH - 1u) / tgH, 1);
    [comp dispatchThreadgroups:grid threadsPerThreadgroup:tg];
}

static BOOL m3_encode_gpu_cull(DYE3Context *ctx, id<MTLCommandBuffer> cmd, DYE3PassProfile *profile,
                               const DeyeM3FrameUniform *wf, uint32_t slot, M3CullMode mode) {
    DYE3Program *p = ctx->program;
    M3GpuCullUniform gu;
    memcpy(gu.view_proj, wf->view_proj, 64);
    memcpy(gu.prev_vp, mode == M3CullPreviousDepth ? ctx->prevViewProj : wf->view_proj, 64);
    gu.eye[0] = wf->eye[0]; gu.eye[1] = wf->eye[1]; gu.eye[2] = wf->eye[2]; gu.eye[3] = 1.0f;
    m3_extract_frustum_planes(wf->view_proj, gu.planes);
    gu.meta[0] = ctx->mapOrderTotal;
    gu.meta[1] = ctx->hizW;
    gu.meta[2] = ctx->hizH;
    gu.meta[3] = (ctx->hizMipCount > 0u) ? (ctx->hizMipCount - 1u) : 0u;
    gu.flags[0] = mode == M3CullPreviousDepth || mode == M3CullCutDepth;
    gu.flags[1] = mode == M3CullCutSeed;
    gu.flags[2] = 0u;
    gu.flags[3] = 0u;

    id<MTLComputeCommandEncoder> comp = m3_compute_pass(cmd, profile, "cull_icb");
    if (!comp) return NO;
    [comp setComputePipelineState:p->cullAndEncodeIcbPipe];
    [comp useResource:ctx->mapIcb[slot] usage:MTLResourceUsageWrite];
    [comp setBytes:&gu length:sizeof(gu) atIndex:0];
    [comp setBuffer:ctx->mapOrderBuf offset:0 atIndex:1];
    [comp setBuffer:ctx->batchesBuf offset:0 atIndex:2];
    [comp setBuffer:ctx->batchBoundsBuf offset:0 atIndex:3];
    [comp setBuffer:ctx->mapIcbArgBuf[slot] offset:0 atIndex:4];
    [comp setBuffer:ctx->geomBuf offset:0 atIndex:5];
    [comp setBuffer:ctx->hizStatsBuf[slot] offset:0 atIndex:6];
    [comp setTexture:ctx->hizPyramid ?: ctx->defWhite2D atIndex:0];
    const uint32_t tg = 64u;
    [comp dispatchThreadgroups:MTLSizeMake((ctx->mapOrderTotal + tg - 1u) / tg, 1, 1)
         threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
    [comp endEncoding];
    return YES;
}

static BOOL m3_encode_hiz_cull(DYE3Context *ctx, id<MTLCommandBuffer> cmd, DYE3PassProfile *profile,
                               const DeyeM3FrameUniform *wf, const float cullVP[16],
                               uint32_t slot, uint32_t totalWorldDraws, id<MTLBuffer> visBuf) {
    DYE3Program *p = ctx->program;
    M3HizCullUniform hu;
    memcpy(hu.prev_vp, cullVP, 64);
    hu.eye[0] = wf->eye[0]; hu.eye[1] = wf->eye[1]; hu.eye[2] = wf->eye[2]; hu.eye[3] = 1.0f;
    hu.meta[0] = totalWorldDraws;
    hu.meta[1] = ctx->hizW;
    hu.meta[2] = ctx->hizH;
    hu.meta[3] = (ctx->hizMipCount > 0u) ? (ctx->hizMipCount - 1u) : 0u;
    id<MTLComputeCommandEncoder> comp = m3_compute_pass(cmd, profile, "cull_indirect");
    if (!comp) return NO;
    [comp setComputePipelineState:p->hizCullBatchesPipe];
    [comp setBytes:&hu length:sizeof(hu) atIndex:0];
    [comp setBuffer:visBuf offset:0 atIndex:1];
    [comp setBuffer:ctx->batchesBuf offset:0 atIndex:2];
    [comp setBuffer:ctx->batchBoundsBuf offset:0 atIndex:3];
    [comp setBuffer:ctx->dynIndirectArgs[slot] offset:0 atIndex:4];
    [comp setBuffer:ctx->hizStatsBuf[slot] offset:0 atIndex:5];
    [comp setTexture:ctx->hizPyramid atIndex:0];
    const uint32_t tg = 64u;
    [comp dispatchThreadgroups:MTLSizeMake((totalWorldDraws + tg - 1u) / tg, 1, 1)
         threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
    [comp endEncoding];
    return YES;
}

// Temporary opaque depth only. The prepass or forward pass clears depth again.
static BOOL m3_encode_cut_depth_pass(DYE3Context *ctx, id<MTLCommandBuffer> cmd, DYE3PassProfile *profile,
                                     const DeyeM3FrameUniform *wf, uint32_t slot, int msaaIdx,
                                     BOOL gpuDriven, const M3DrawRange stageOpaque[2]) {
    DYE3Program *p = ctx->program;
    if (!p->depthOnlyPipe[msaaIdx] || !ctx->slotsBuf || !ctx->geomBuf) return NO;
    MTLRenderPassDescriptor *dp = [MTLRenderPassDescriptor renderPassDescriptor];
    if (msaaIdx == 1) {
        if (!ctx->skyDepthMsaa || !ctx->hizDepth1x) return NO;
        dp.depthAttachment.texture = ctx->skyDepthMsaa;
        dp.depthAttachment.resolveTexture = ctx->hizDepth1x;
        dp.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterMin;
        dp.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
    } else {
        if (!ctx->msaaDepth) return NO;
        dp.depthAttachment.texture = ctx->msaaDepth;
        dp.depthAttachment.storeAction = MTLStoreActionStore;
    }
    dp.depthAttachment.loadAction = MTLLoadActionClear;
    dp.depthAttachment.clearDepth = 0.0;

    id<MTLRenderCommandEncoder> enc = m3_render_pass(cmd, dp, profile, "cut_depth");
    if (!enc) return NO;
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc setDepthStencilState:p->dsReversedGreaterWrite];
    [enc setRenderPipelineState:p->depthOnlyPipe[msaaIdx]];
    [enc setVertexBytes:wf length:sizeof(DeyeM3FrameUniform) atIndex:0];
    [enc setVertexBuffer:ctx->slotsBuf offset:0 atIndex:1];
    [enc setVertexBuffer:ctx->geomBuf offset:0 atIndex:2];
    if (gpuDriven) {
        [enc useResource:ctx->mapIcb[slot] usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
        [enc useResource:ctx->geomBuf usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
        m3_icb_draw_stage(ctx, enc, slot, DEYE_M3_STAGE_OPAQUE);
    } else {
        m3_draw_stage_cull(ctx, enc, nil, stageOpaque,
                           ctx->stageBuckets[DEYE_M3_STAGE_OPAQUE],
                           ctx->stageBucketCount[DEYE_M3_STAGE_OPAQUE]);
    }
    [enc endEncoding];
    return YES;
}

static BOOL m3_build_hiz_pyramid(DYE3Context *ctx, id<MTLCommandBuffer> cmd, DYE3PassProfile *profile, id<MTLTexture> srcDepthTex, int mode) {
    // mode: 0 = R32Float 1x, 1 = Depth32Float 1x (hizDepth1x / msaaDepth 1x), 2 = Depth32Float MSAA4
    if (!ctx->hizPyramid || !srcDepthTex || !ctx->hizMipCount || ctx->hizMipCount > 12u) return NO;
    for (uint32_t m = 0; m < ctx->hizMipCount; ++m) {
        if (!ctx->hizMipViews[m]) return NO;
    }
    DYE3Program *p = ctx->program;
    const BOOL spd = mode == 1 && ctx->hizMipCount <= 11u && p->hizSpdTopPipe && p->hizSpdTailPipe;
    id<MTLComputePipelineState> first = mode == 2 ? p->hizBuildMip0Msaa4Pipe :
                                        mode == 1 ? p->hizBuildMip0Depth1xPipe : p->hizBuildMip01xPipe;
    if (!spd && (!first || !p->hizDownsamplePipe)) return NO;
    id<MTLComputeCommandEncoder> comp = m3_compute_pass(cmd, profile, "hiz");
    if (!comp) return NO;
    // 2-pass SPD path for Depth32Float 1x when mipCount <= 11 (collapses 11 barriers -> 2!).
    if (spd) {
        uint32_t meta[4] = {ctx->hizMipCount, 0u, 0u, 0u};
        [comp setComputePipelineState:p->hizSpdTopPipe];
        [comp setBytes:meta length:sizeof(meta) atIndex:0];
        [comp setTexture:srcDepthTex atIndex:0];
        for (uint32_t m = 0; m < 6u; m++) {
            [comp setTexture:m < ctx->hizMipCount ? ctx->hizMipViews[m] : ctx->hizMipViews[0] atIndex:1 + m];
        }
        MTLSize tg = MTLSizeMake(16, 16, 1);
        MTLSize grid = MTLSizeMake((ctx->hizW + 31u) / 32u, (ctx->hizH + 31u) / 32u, 1);
        [comp dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        if (ctx->hizMipCount > 6u) {
            [comp setComputePipelineState:p->hizSpdTailPipe];
            [comp setBytes:meta length:sizeof(meta) atIndex:0];
            [comp setTexture:ctx->hizMipViews[5] atIndex:0];
            for (uint32_t m = 6u; m < 11u; m++) {
                [comp setTexture:m < ctx->hizMipCount ? ctx->hizMipViews[m] : ctx->hizMipViews[5] atIndex:1 + (m - 6u)];
            }
            [comp dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:tg];
        }
        [comp endEncoding];
        return YES;
    }
    [comp setComputePipelineState:first];
    [comp setTexture:srcDepthTex atIndex:0];
    [comp setTexture:ctx->hizMipViews[0] atIndex:1];
    m3_dispatch_2d(comp, ctx->hizW, ctx->hizH, 8, 8);

    [comp setComputePipelineState:p->hizDownsamplePipe];
    uint32_t mw = ctx->hizW, mh = ctx->hizH;
    for (uint32_t m = 1u; m < ctx->hizMipCount; m++) {
        mw = (mw > 1u) ? (mw >> 1u) : 1u;
        mh = (mh > 1u) ? (mh >> 1u) : 1u;
        [comp setTexture:ctx->hizMipViews[m - 1u] atIndex:0];
        [comp setTexture:ctx->hizMipViews[m] atIndex:1];
        m3_dispatch_2d(comp, mw, mh, 8, 8);
    }
    [comp endEncoding];
    return YES;
}

static void m3_draw_fire_and_post_smoke(DYE3Context *ctx, id<MTLCommandBuffer> cmd, DYE3PassProfile *profile,
                                        id<MTLTexture> colorTarget, id<MTLTexture> sceneDepth1x,
                                        id<MTLTexture> smokeDepthTex,
                                        const DeyeM3DrawParams *params, uint32_t ringSlot) {
    const BOOL hasFire = (params->fire_patch_count > 0 && params->fire_patches) ||
                         (params->fire_sprite_count > 0 && params->fire_sprites);
    const BOOL hasDT   = (params->trails_depth_tested_count > 0 && params->trails_depth_tested);
    const BOOL hasXray = (params->xray_vertex_count > 0 && params->xray_meshes);
    if (!hasFire && !hasDT && !hasXray) return;

    DYE3Program *p = ctx->program;
    id<MTLDevice> dev = p->device;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = colorTarget;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = m3_render_pass(cmd, rp, profile, "fire_overlay");
    if (!enc) return;
    [enc setCullMode:MTLCullModeNone];

    if (hasFire) {
        [enc setVertexBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
        [enc setFragmentBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
        [enc setFragmentTexture:(ctx->fireNoise2D ? ctx->fireNoise2D : ctx->defNoise2D) atIndex:0];
        [enc setFragmentTexture:(ctx->firePalette2D ? ctx->firePalette2D : ctx->defPalette2D) atIndex:1];
        for (uint32_t b = 0; b < DEYE_M3_MAX_FLIPBOOKS; b++) {
            [enc setFragmentTexture:(ctx->flipbooks[b] ? ctx->flipbooks[b] : ctx->defBlack2D) atIndex:2 + b];
        }
        [enc setFragmentTexture:(sceneDepth1x ? sceneDepth1x : ctx->defDepth2D) atIndex:10];
        [enc setFragmentTexture:(smokeDepthTex ? smokeDepthTex : ctx->defBlack2D) atIndex:11];
        [enc setFragmentSamplerState:p->repeatLinearSampler atIndex:0];
        [enc setFragmentSamplerState:p->clampLinearSampler atIndex:1];

        if (params->fire_patch_count > 0 && params->fire_patches) {
            id<MTLBuffer> pb = deye_m3_upload_ring_buf(dev, &ctx->dynFirePatches[ringSlot],
                                                       params->fire_patches, params->fire_patch_count * sizeof(DeyeM3FirePatch));
            if (pb) {
                [enc setRenderPipelineState:p->firePatchPipe];
                [enc setVertexBuffer:pb offset:0 atIndex:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:params->fire_patch_count];
            }
        }
        if (params->fire_sprite_count > 0 && params->fire_sprites) {
            id<MTLBuffer> sb = deye_m3_upload_ring_buf(dev, &ctx->dynFireSprites[ringSlot],
                                                       params->fire_sprites, params->fire_sprite_count * sizeof(DeyeM3FireSprite));
            if (sb) {
                [enc setRenderPipelineState:p->fireSpritePipe];
                [enc setVertexBuffer:sb offset:0 atIndex:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:params->fire_sprite_count];
            }
        }
    }

    if (hasDT) {
        id<MTLBuffer> tb = deye_m3_upload_ring_buf(dev, &ctx->dynTrailsDT[ringSlot],
                                                   params->trails_depth_tested, params->trails_depth_tested_count * sizeof(DeyeM3TrailVertex));
        if (tb) {
            [enc setRenderPipelineState:p->trailDepthPipe];
            [enc setVertexBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
            [enc setVertexBuffer:tb offset:0 atIndex:1];
            [enc setFragmentBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
            [enc setFragmentTexture:(sceneDepth1x ? sceneDepth1x : ctx->defDepth2D) atIndex:0];
            [enc setFragmentTexture:(smokeDepthTex ? smokeDepthTex : ctx->defBlack2D) atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:params->trails_depth_tested_count];
        }
    }

    if (hasXray) {
        id<MTLBuffer> xb = deye_m3_upload_ring_buf(dev, &ctx->dynXray[ringSlot],
                                                   params->xray_meshes, params->xray_vertex_count * sizeof(DeyeM3TrailVertex));
        if (xb) {
            [enc setRenderPipelineState:p->xrayPipe];
            [enc setVertexBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
            [enc setVertexBuffer:xb offset:0 atIndex:1];
            [enc setFragmentBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
            [enc setFragmentTexture:(sceneDepth1x ? sceneDepth1x : ctx->defDepth2D) atIndex:0];
            [enc setFragmentTexture:(smokeDepthTex ? smokeDepthTex : ctx->defBlack2D) atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:params->xray_vertex_count];
        }
    }
    [enc endEncoding];
}

uint64_t deye_m3_begin(uint64_t host, const DeyeM3DrawParams *params) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || !params || !params->width_px || !params->height_px) return 0;
        if (params->width_px > 4096 || params->height_px > 4096) return 0;

        const double tStart = CACurrentMediaTime();
        const uint32_t w = params->width_px;
        const uint32_t h = params->height_px;
        const uint32_t quality = (params->quality <= DEYE_M3_QUALITY_ULTRA) ? params->quality : DEYE_M3_QUALITY_ULTRA;
        const BOOL hasSkybox = (params->flags & DEYE_M3_DRAW_HAS_SKYBOX) != 0 &&
                               params->visible_sky_batches && params->visible_sky_batch_count > 0;
        const BOOL hasShadow = (params->flags & DEYE_M3_DRAW_HAS_MOVING_SHADOW) != 0;
        const BOOL hasViewmodel = (params->flags & DEYE_M3_DRAW_HAS_VIEWMODEL) != 0;
        const BOOL hasSmoke = (params->flags & DEYE_M3_DRAW_HAS_SMOKE) != 0 && params->smoke_frame.cloud_count > 0;
        // High tier uses Apple Silicon TBDR hardware HSR + memoryless 4x MSAA directly (skips redundant prepass).
        // Medium (1x) and Ultra (4x) run the depth+normal prepass + Intel XeGTAO.
        const BOOL runPrepass = (quality == DEYE_M3_QUALITY_MEDIUM || quality == DEYE_M3_QUALITY_ULTRA) &&
                                ((params->flags & DEYE_M3_DRAW_SKIP_AO) == 0);
        const BOOL runAo = runPrepass;
        const int msaaIdx = (quality >= DEYE_M3_QUALITY_HIGH) ? 1 : 0;

        if (!deye_m3_ensure_targets(ctx, w, h, quality, hasSkybox, hasShadow)) return 0;

        // Advance output ring slot; wait ONLY if this slot from 3 frames ago is still in flight.
        const uint32_t slot = ctx->currentSlot;
        ctx->currentSlot = (slot + 1u) % DEYE_M3_OUTPUT_RING_SIZE;
        ctx->activeSlot = slot;
        if (ctx->slotCmd[slot] && ctx->slotFence[slot] > 0 && ctx->ringEvent.signaledValue < ctx->slotFence[slot]) {
            [ctx->slotCmd[slot] waitUntilCompleted];
        }
        if (ctx->slotCmd[slot].status == MTLCommandBufferStatusError) ctx->hizValid = NO;
        ctx->slotCmd[slot] = nil;
        // Release textures retired when this slot was last active (guaranteed unused now!).
        if (ctx->retiredTex[slot].count > 0) [ctx->retiredTex[slot] removeAllObjects];

        // Flush any queued map/texture upload blits asynchronously on the same queue (FIFO before frame, zero CPU stall).
        deye_m3_flush_uploads(ctx, NO);
        if (ctx->tex2dTableDirty[slot] && !deye_m3_rebuild_tex2d_table_slot(ctx, slot)) return 0;
        if (ctx->parallaxTableDirty && !deye_m3_rebuild_parallax_table(ctx)) return 0;

        DYE3Program *p = ctx->program;
        id<MTLDevice> dev = p->device;
        id<MTLCommandBuffer> cmd = [ctx->queue commandBuffer];
        if (!cmd) return 0;
        DYE3PassProfile *profile = m3_pass_profile(ctx, slot, YES);

        // Upload dynamic per-frame buffers into this ring slot (zero stall across frames).
        id<MTLBuffer> bonesBuf = (params->bones && params->bone_matrix_count > 0)
            ? deye_m3_upload_ring_buf(dev, &ctx->dynBones[slot], params->bones, params->bone_matrix_count * 64u)
            : nil;
        id<MTLBuffer> playersBuf = (params->players && params->player_count > 0)
            ? deye_m3_upload_ring_buf(dev, &ctx->dynPlayers[slot], params->players, params->player_count * sizeof(DeyeM3PlayerInstance))
            : nil;
        id<MTLBuffer> propsBuf = (params->props && params->prop_count > 0)
            ? deye_m3_upload_ring_buf(dev, &ctx->dynProps[slot], params->props, params->prop_count * sizeof(DeyeM3PropInstance))
            : nil;

        // Build patched world frame uniform with authoritative quality flags and prepass indicator.
        DeyeM3FrameUniform wf = params->world_frame;
        if (wf.quality_flags[0] == 0u && quality != DEYE_M3_QUALITY_LOW) {
            wf.quality_flags[0] = deye_m3_quality_shader_flags(quality);
        }
        wf.quality_flags[2] = runPrepass ? 1u : 0u;
        wf.screen[0] = (float)w;
        wf.screen[1] = (float)h;

        // Pre-bucket visible batches by [stage][cull] and run prev-frame GPU Hi-Z occlusion culling when bounds uploaded.
        M3DrawRange stageRanges[DEYE_M3_NUM_STAGES][2];
        M3DrawRange skyRanges[4][2];
        memset(stageRanges, 0, sizeof(stageRanges));
        memset(skyRanges, 0, sizeof(skyRanges));

        for (uint32_t s = 0; s < DEYE_M3_NUM_STAGES; s++) {
            ctx->stageBucketCount[s][0] = 0;
            ctx->stageBucketCount[s][1] = 0;
        }
        for (uint32_t s = 0; s < 4u; s++) {
            ctx->skyBucketCount[s][0] = 0;
            ctx->skyBucketCount[s][1] = 0;
        }
        const BOOL gpuDriven = (params->flags & DEYE_M3_DRAW_GPU_DRIVEN) != 0u;
        // The caller omits the CPU visibility list in this mode. Never
        // present an empty map as a successful fallback.
        if (gpuDriven && (!ctx->mapOrderTotal || !ctx->mapOrderBuf || !ctx->batchesBuf ||
            !ctx->batchBoundsBuf || !ctx->mapIcb[slot] || !ctx->mapIcbArgBuf[slot] ||
            !p->cullAndEncodeIcbPipe)) return 0;

        const size_t visCount = (!gpuDriven && params->visible_batches && ctx->batches) ? params->visible_batch_count : 0;
        const size_t skyVisCount = (hasSkybox && params->visible_sky_batches && ctx->batches) ? params->visible_sky_batch_count : 0;
        if (visCount > 0) {
            for (size_t i = 0; i < visCount; i++) {
                uint32_t bi = params->visible_batches[i];
                if (bi >= ctx->batchCount) continue;
                const DeyeM3DrawBatch *b = &ctx->batches[bi];
                if (b->index_count == 0 || b->instance_count == 0) continue;
                uint32_t st = b->stage;
                if (st < DEYE_M3_NUM_STAGES) {
                    int cull = (b->flags & DEYE_M3_BATCH_DOUBLE_SIDED) ? 1 : 0;
                    if (!m3_bucket_push(&ctx->stageBuckets[st][cull], &ctx->stageBucketCount[st][cull],
                                        &ctx->stageBucketCap[st][cull], bi)) return 0;
                }
            }
        }
        if (skyVisCount > 0) {
            for (size_t i = 0; i < skyVisCount; i++) {
                uint32_t bi = params->visible_sky_batches[i];
                if (bi >= ctx->batchCount) continue;
                const DeyeM3DrawBatch *b = &ctx->batches[bi];
                if (b->index_count == 0 || b->instance_count == 0) continue;
                uint32_t st = b->stage;
                if (st < 4u) {
                    int cull = (b->flags & DEYE_M3_BATCH_DOUBLE_SIDED) ? 1 : 0;
                    if (!m3_bucket_push(&ctx->skyBuckets[st][cull], &ctx->skyBucketCount[st][cull],
                                        &ctx->skyBucketCap[st][cull], bi)) return 0;
                }
            }
        }
        BOOL hasWaterOrGlass = gpuDriven
            ? ((params->flags & DEYE_M3_DRAW_HAS_WATER_GLASS) != 0u &&
               (ctx->mapStageCount[DEYE_M3_STAGE_WATER][0] + ctx->mapStageCount[DEYE_M3_STAGE_WATER][1] +
                ctx->mapStageCount[DEYE_M3_STAGE_GLASS][0] + ctx->mapStageCount[DEYE_M3_STAGE_GLASS][1]) > 0u)
            : ((ctx->stageBucketCount[DEYE_M3_STAGE_WATER][0] + ctx->stageBucketCount[DEYE_M3_STAGE_WATER][1] +
                ctx->stageBucketCount[DEYE_M3_STAGE_GLASS][0] + ctx->stageBucketCount[DEYE_M3_STAGE_GLASS][1]) > 0);
        BOOL hasEffects = gpuDriven
            ? ((params->flags & DEYE_M3_DRAW_HAS_EFFECTS) != 0u &&
               (ctx->mapStageCount[DEYE_M3_STAGE_EFFECTS][0] + ctx->mapStageCount[DEYE_M3_STAGE_EFFECTS][1] +
                ctx->mapStageCount[DEYE_M3_STAGE_EFFECTS_ADDITIVE][0] + ctx->mapStageCount[DEYE_M3_STAGE_EFFECTS_ADDITIVE][1]) > 0u)
            : ((ctx->stageBucketCount[DEYE_M3_STAGE_EFFECTS][0] + ctx->stageBucketCount[DEYE_M3_STAGE_EFFECTS][1] +
                ctx->stageBucketCount[DEYE_M3_STAGE_EFFECTS_ADDITIVE][0] + ctx->stageBucketCount[DEYE_M3_STAGE_EFFECTS_ADDITIVE][1]) > 0);

        // Prev-frame GPU Hi-Z occlusion culling (auto-disabled on frame 0 / map switch / camera teleport > 1.5 m).
        const BOOL hasHizBounds = (ctx->batchBoundsBuf != nil && ctx->batchesBuf != nil &&
                                   ctx->batchBoundsCount >= ctx->batchCount && ctx->hizPyramid != nil);
        // Extract current camera forward (-Z row of view matrix: col-major [2, 6, 10]).
        float curFwd[3] = {-wf.view[2], -wf.view[6], -wf.view[10]};
        float fLen = sqrtf(curFwd[0]*curFwd[0] + curFwd[1]*curFwd[1] + curFwd[2]*curFwd[2]);
        if (fLen > 1e-4f) { curFwd[0] /= fLen; curFwd[1] /= fLen; curFwd[2] /= fLen; }
        float dx = wf.eye[0] - ctx->prevEye[0];
        float dy = wf.eye[1] - ctx->prevEye[1];
        float dz = wf.eye[2] - ctx->prevEye[2];
        float camDistSq = dx*dx + dy*dy + dz*dz;
        float fwdDot = curFwd[0]*ctx->prevForward[0] + curFwd[1]*ctx->prevForward[1] + curFwd[2]*ctx->prevForward[2];
        const BOOL hizActive = hasHizBounds && ctx->hizValid && (camDistSq <= 1.5f * 1.5f) && (fwdDot >= 0.92f);
        const BOOL cutDepthReady = (ctx->slotsBuf != nil && ctx->geomBuf != nil && ctx->batches != nil &&
                                    p->depthOnlyPipe[msaaIdx] != nil &&
                                    ((msaaIdx == 1 && ctx->skyDepthMsaa != nil && ctx->hizDepth1x != nil) ||
                                     (msaaIdx == 0 && ctx->msaaDepth != nil)));
        const BOOL cutHasOpaque = gpuDriven
            ? ((ctx->mapStageCount[DEYE_M3_STAGE_OPAQUE][0] + ctx->mapStageCount[DEYE_M3_STAGE_OPAQUE][1]) > 0u)
            : ((ctx->stageBucketCount[DEYE_M3_STAGE_OPAQUE][0] + ctx->stageBucketCount[DEYE_M3_STAGE_OPAQUE][1]) > 0u);
        BOOL cutFrameHiz = hasHizBounds && !hizActive && cutDepthReady && cutHasOpaque;
        BOOL cutSeedReady = !gpuDriven;

        id<MTLBuffer> hizIndirectBuf = nil;
        id<MTLBuffer> cutVisBuf = nil;
        uint32_t cutTotalWorldDraws = 0;
        // This slot's previous command has finished. Never zero a counter
        // that a different in-flight slot could still be incrementing.
        memset(ctx->hizStatsBuf[slot].contents, 0, 16);
        if (gpuDriven) {
            if (cutFrameHiz) {
                cutSeedReady = m3_encode_gpu_cull(ctx, cmd, profile, &wf, slot, M3CullCutSeed);
            } else if (!m3_encode_gpu_cull(ctx, cmd, profile, &wf, slot, hizActive ? M3CullPreviousDepth : M3CullFrustum)) {
                return 0;
            }
        } else if (hizActive || cutFrameHiz) {
            uint32_t totalWorldDraws = 0;
            for (uint32_t s = 0; s < DEYE_M3_NUM_STAGES; s++) {
                for (int c = 0; c < 2; c++) {
                    uint32_t cnt = (uint32_t)ctx->stageBucketCount[s][c];
                    stageRanges[s][c] = (M3DrawRange){totalWorldDraws, cnt};
                    totalWorldDraws += cnt;
                }
            }
            if (totalWorldDraws > 0) {
                if (totalWorldDraws > ctx->hizVisScratchCap) {
                    size_t nc = ctx->hizVisScratchCap ? ctx->hizVisScratchCap * 2u : 1024u;
                    while (nc < totalWorldDraws) nc *= 2u;
                    uint32_t *nb = (uint32_t *)realloc(ctx->hizVisScratch, nc * sizeof(uint32_t));
                    if (nb) { ctx->hizVisScratch = nb; ctx->hizVisScratchCap = nc; }
                }
                if (ctx->hizVisScratch && totalWorldDraws <= ctx->hizVisScratchCap) {
                    for (uint32_t s = 0; s < DEYE_M3_NUM_STAGES; s++) {
                        for (int c = 0; c < 2; c++) {
                            if (stageRanges[s][c].count > 0) {
                                memcpy(ctx->hizVisScratch + stageRanges[s][c].offset,
                                       ctx->stageBuckets[s][c],
                                       stageRanges[s][c].count * sizeof(uint32_t));
                            }
                        }
                    }
                    id<MTLBuffer> visBuf = deye_m3_upload_ring_buf(dev, &ctx->dynHizVis[slot],
                                                                   ctx->hizVisScratch,
                                                                   (size_t)totalWorldDraws * sizeof(uint32_t));
                    size_t argsBytes = (size_t)totalWorldDraws * 20u;
                    if (!ctx->dynIndirectArgs[slot] || ctx->dynIndirectArgs[slot].length < argsBytes) {
                        size_t cap = argsBytes < 4096u ? 4096u : argsBytes * 2u;
                        ctx->dynIndirectArgs[slot] = [dev newBufferWithLength:cap options:MTLResourceStorageModePrivate];
                    }
                    if (visBuf && ctx->dynIndirectArgs[slot]) {
                        if (hizActive) {
                            if (m3_encode_hiz_cull(ctx, cmd, profile, &wf, ctx->prevViewProj, slot, totalWorldDraws, visBuf))
                                hizIndirectBuf = ctx->dynIndirectArgs[slot];
                        } else {
                            cutVisBuf = visBuf;
                            cutTotalWorldDraws = totalWorldDraws;
                        }
                    } else {
                        cutFrameHiz = NO;
                    }
                } else {
                    cutFrameHiz = NO;
                }
            } else {
                cutFrameHiz = NO;
            }
        }

        // =====================================================================
        // PASS 1: Moving Sun Shadows (Depth32Float, dynamic actors/props only)
        // =====================================================================
        if (hasShadow && ((playersBuf && bonesBuf) || propsBuf)) {
            MTLRenderPassDescriptor *sp = [MTLRenderPassDescriptor renderPassDescriptor];
            sp.depthAttachment.texture = ctx->movingShadowDepth;
            sp.depthAttachment.loadAction = MTLLoadActionClear;
            sp.depthAttachment.storeAction = MTLStoreActionStore;
            sp.depthAttachment.clearDepth = 1.0;
            id<MTLRenderCommandEncoder> enc = m3_render_pass(cmd, sp, profile, "shadow");
            [enc setDepthStencilState:p->dsShadowLessWrite];
            [enc setFrontFacingWinding:MTLWindingCounterClockwise];
            [enc setCullMode:MTLCullModeBack];
            [enc setVertexBytes:params->moving_shadow_clip length:64 atIndex:0];

            if (playersBuf && bonesBuf) {
                [enc setRenderPipelineState:p->shadowPlayerPipe];
                [enc setVertexBuffer:bonesBuf offset:0 atIndex:2];
                [enc setVertexBuffer:playersBuf offset:0 atIndex:3];
                for (size_t i = 0; i < params->player_count; i++) {
                    if (!params->players[i].cast_shadow) continue;
                    DYE3Mesh *m = ctx->skinnedMeshes[@(params->players[i].mesh_id)];
                    if (!m) continue;
                    uint32_t pidx = (uint32_t)i;
                    [enc setVertexBuffer:m->vertices offset:0 atIndex:1];
                    [enc setVertexBytes:&pidx length:4 atIndex:4];
                    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:m->indexCount
                                     indexType:MTLIndexTypeUInt32 indexBuffer:m->indices indexBufferOffset:0];
                }
            }
            if (propsBuf) {
                [enc setRenderPipelineState:p->shadowPropPipe];
                [enc setVertexBuffer:propsBuf offset:0 atIndex:2];
                for (size_t i = 0; i < params->prop_count; i++) {
                    if (!params->props[i].cast_shadow) continue;
                    DYE3Mesh *m = ctx->propMeshes[@(params->props[i].mesh_id)];
                    if (!m) continue;
                    uint32_t pidx = (uint32_t)i;
                    [enc setVertexBuffer:m->vertices offset:0 atIndex:1];
                    [enc setVertexBytes:&pidx length:4 atIndex:3];
                    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:m->indexCount
                                     indexType:MTLIndexTypeUInt32 indexBuffer:m->indices indexBufferOffset:0];
                }
            }
            [enc endEncoding];
        }

        // =====================================================================
        // PASS 2 (Optional): Sky + 3D Skybox into skyBg (Half-res 1x when > 1280x720!)
        // =====================================================================
        if (hasSkybox && ctx->skyBg) {
            const uint32_t skyW = (uint32_t)ctx->skyBg.width;
            const uint32_t skyH = (uint32_t)ctx->skyBg.height;
            const BOOL halfSky = (skyW < w || skyH < h) && ctx->skyDepthHalf != nil;
            const int skyMsaaIdx = halfSky ? 0 : msaaIdx;
            DeyeM3FrameUniform sf = params->skybox_frame;
            sf.quality_flags[0] = wf.quality_flags[0] & ~(DEYE_M3_Q_AO);
            sf.quality_flags[2] = 0u;
            sf.screen[0] = (float)skyW;
            sf.screen[1] = (float)skyH;

            MTLRenderPassDescriptor *skp = [MTLRenderPassDescriptor renderPassDescriptor];
            if (!halfSky && msaaIdx == 1) {
                skp.colorAttachments[0].texture = ctx->hdrMsaa;
                skp.colorAttachments[0].resolveTexture = ctx->skyBg;
                skp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
            } else {
                skp.colorAttachments[0].texture = ctx->skyBg;
                skp.colorAttachments[0].storeAction = MTLStoreActionStore;
            }
            skp.colorAttachments[0].loadAction = MTLLoadActionClear;
            skp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
            skp.depthAttachment.texture = halfSky ? ctx->skyDepthHalf : ctx->skyDepthMsaa;
            skp.depthAttachment.loadAction = MTLLoadActionClear;
            skp.depthAttachment.storeAction = MTLStoreActionDontCare;
            skp.depthAttachment.clearDepth = 0.0;

            id<MTLRenderCommandEncoder> enc = m3_render_pass(cmd, skp, profile, "sky");
            [enc setFrontFacingWinding:MTLWindingCounterClockwise];
            [enc setDepthStencilState:p->dsNone];
            [enc setCullMode:MTLCullModeNone];
            [enc setRenderPipelineState:p->skyPipe[skyMsaaIdx]];
            [enc setVertexBytes:&sf length:sizeof(sf) atIndex:0];
            [enc setFragmentBytes:&sf length:sizeof(sf) atIndex:0];
            [enc setFragmentTexture:(ctx->skyCube ? ctx->skyCube : ctx->defCube) atIndex:0];
            [enc setFragmentSamplerState:p->clampLinearSampler atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

            if (ctx->batches && ctx->geomBuf && ctx->slotsBuf && ctx->materialsBuf) {
                m3_bind_world_common(ctx, enc, &sf, quality, slot, ctx->defWhite2D, ctx->defDepth2D, ctx->defFlatNormal2D);
                for (uint32_t stage = 0; stage < 4u; stage++) {
                    if (ctx->skyBucketCount[stage][0] + ctx->skyBucketCount[stage][1] == 0) continue;
                    [enc setRenderPipelineState:p->mapPipe[skyMsaaIdx][stage]];
                    [enc setDepthStencilState:(stage < 2u) ? p->dsReversedGreaterWrite : p->dsReversedGreaterNoWrite];
                    m3_draw_stage_cull(ctx, enc, nil, skyRanges[stage], ctx->skyBuckets[stage], ctx->skyBucketCount[stage]);
                }
            }
            [enc endEncoding];
        }

        // =====================================================================
        // PASS 2b (Camera Cut / Frame 0): Conservative Depth-Only Two-Phase Hi-Z
        // =====================================================================
        // Sky has finished using the memoryless depth target. Never execute
        // the temporary occluder list in a normal render pass, even on error.
        id<MTLTexture> sceneDepth1x = (msaaIdx == 1) ? ctx->hizDepth1x : ctx->msaaDepth;
        if (cutFrameHiz) {
            const BOOL haveDepth = cutSeedReady && sceneDepth1x &&
                m3_encode_cut_depth_pass(ctx, cmd, profile, &wf, slot, msaaIdx, gpuDriven, stageRanges[DEYE_M3_STAGE_OPAQUE]) &&
                m3_build_hiz_pyramid(ctx, cmd, profile, sceneDepth1x, 1);
            if (gpuDriven) {
                // Rebuild every ICB entry. Without usable depth, frustum culling alone is safe.
                if (!m3_encode_gpu_cull(ctx, cmd, profile, &wf, slot, haveDepth ? M3CullCutDepth : M3CullFrustum))
                    return 0;
            } else if (haveDepth && cutVisBuf && cutTotalWorldDraws > 0 &&
                       m3_encode_hiz_cull(ctx, cmd, profile, &wf, wf.view_proj, slot, cutTotalWorldDraws, cutVisBuf)) {
                hizIndirectBuf = ctx->dynIndirectArgs[slot];
            }
        }

        // =====================================================================
        // PASS 3: Depth + Octahedral View-Normal Prepass (Medium/Ultra)
        // =====================================================================
        if (runPrepass) {
            MTLRenderPassDescriptor *pp = [MTLRenderPassDescriptor renderPassDescriptor];
            pp.colorAttachments[0].texture = ctx->msaaNormal;
            pp.colorAttachments[0].loadAction = MTLLoadActionClear;
            pp.colorAttachments[0].storeAction = MTLStoreActionStore;
            pp.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.5, 0.0, 0.0);
            pp.depthAttachment.texture = ctx->msaaDepth;
            pp.depthAttachment.loadAction = MTLLoadActionClear;
            if (msaaIdx == 1 && ctx->hizDepth1x) {
                pp.depthAttachment.resolveTexture = ctx->hizDepth1x;
                // Reversed-Z (Near=1, Far=0): Pass 4 resolve_msaa4 picks the
                // nearest sample (max depth) for resolvedNormal; keep Max here
                // so XeGTAO depth and normal match at MSAA edges. Pass 5 later
                // resolves Min into hizDepth1x before m3_build_hiz_pyramid.
                pp.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterMax;
                pp.depthAttachment.storeAction = MTLStoreActionStoreAndMultisampleResolve;
            } else {
                pp.depthAttachment.storeAction = MTLStoreActionStore;
            }
            pp.depthAttachment.clearDepth = 0.0;

            id<MTLRenderCommandEncoder> enc = m3_render_pass(cmd, pp, profile, "prepass");
            if (!enc) return 0;
            [enc setFrontFacingWinding:MTLWindingCounterClockwise];
            [enc setDepthStencilState:p->dsReversedGreaterWrite];
            if (ctx->batches && ctx->geomBuf && ctx->slotsBuf && ctx->materialsBuf) {
                const size_t nOp = gpuDriven
                    ? (ctx->mapStageCount[DEYE_M3_STAGE_OPAQUE][0] + ctx->mapStageCount[DEYE_M3_STAGE_OPAQUE][1])
                    : (ctx->stageBucketCount[DEYE_M3_STAGE_OPAQUE][0] + ctx->stageBucketCount[DEYE_M3_STAGE_OPAQUE][1]);
                const size_t nMk = gpuDriven
                    ? (ctx->mapStageCount[DEYE_M3_STAGE_MASK][0] + ctx->mapStageCount[DEYE_M3_STAGE_MASK][1])
                    : (ctx->stageBucketCount[DEYE_M3_STAGE_MASK][0] + ctx->stageBucketCount[DEYE_M3_STAGE_MASK][1]);
                if (nOp > 0 || nMk > 0) {
                    m3_bind_world_common(ctx, enc, &wf, quality, slot, ctx->defWhite2D, ctx->defDepth2D, ctx->defFlatNormal2D);
                    if (gpuDriven) {
                        [enc useResource:ctx->mapIcb[slot] usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                        [enc useResource:ctx->geomBuf usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                    }
                    if (nOp > 0) {
                        [enc setRenderPipelineState:p->prepassPipe[msaaIdx][0][0]];
                        if (gpuDriven) m3_icb_draw_stage(ctx, enc, slot, DEYE_M3_STAGE_OPAQUE);
                        else m3_draw_stage_cull(ctx, enc, hizIndirectBuf, stageRanges[DEYE_M3_STAGE_OPAQUE],
                                                ctx->stageBuckets[DEYE_M3_STAGE_OPAQUE], ctx->stageBucketCount[DEYE_M3_STAGE_OPAQUE]);
                    }
                    if (nMk > 0) {
                        int a2c = (msaaIdx == 1 && (wf.quality_flags[0] & DEYE_M3_Q_A2C) != 0u) ? 1 : 0;
                        [enc setRenderPipelineState:p->prepassPipe[msaaIdx][1][a2c]];
                        if (gpuDriven) m3_icb_draw_stage(ctx, enc, slot, DEYE_M3_STAGE_MASK);
                        else m3_draw_stage_cull(ctx, enc, hizIndirectBuf, stageRanges[DEYE_M3_STAGE_MASK],
                                                ctx->stageBuckets[DEYE_M3_STAGE_MASK], ctx->stageBucketCount[DEYE_M3_STAGE_MASK]);
                    }
                }
            }
            [enc endEncoding];

            // =================================================================
            // PASS 4: Compute Normal Resolve + Intel XeGTAO + Cross-Bilateral Denoise
            // =================================================================
            id<MTLComputeCommandEncoder> comp = m3_compute_pass(cmd, profile, "gtao");
            [comp setComputePipelineState:(msaaIdx == 1) ? p->resolveMsaa4Pipe : p->resolve1xPipe];
            [comp setTexture:ctx->msaaDepth atIndex:0];
            [comp setTexture:ctx->msaaNormal atIndex:1];
            [comp setTexture:ctx->resolvedNormal atIndex:3];
            m3_dispatch_2d(comp, w, h, 8, 8);

            if (runAo) {
                const uint32_t aoW = (uint32_t)ctx->aoRaw.width;
                const uint32_t aoH = (uint32_t)ctx->aoRaw.height;
                const uint32_t scale = (aoW < w) ? 2u : 1u;
                const uint32_t slices = (quality == DEYE_M3_QUALITY_ULTRA) ? 4u : ((quality == DEYE_M3_QUALITY_HIGH) ? 3u : 2u);
                const uint32_t steps  = (quality == DEYE_M3_QUALITY_ULTRA) ? 6u : ((quality == DEYE_M3_QUALITY_HIGH) ? 5u : 4u);
                const float radiusM   = (quality == DEYE_M3_QUALITY_ULTRA) ? 1.45f : ((quality == DEYE_M3_QUALITY_HIGH) ? 1.25f : 1.15f);
                const float aoPower   = (quality == DEYE_M3_QUALITY_ULTRA) ? 1.35f : ((quality == DEYE_M3_QUALITY_HIGH) ? 1.25f : 1.15f);
                const float aspect = (float)w / (float)h;
                const float tanHalfY = 0.75f;
                M3GtaoUniform gp = {
                    .dims   = {(float)w, (float)h, (float)aoW, (float)aoH},
                    .proj   = {tanHalfY * aspect, tanHalfY, wf.screen[2] > 0.0f ? wf.screen[2] : 0.1016f, wf.screen[3] > 0.0f ? wf.screen[3] : 762.0f},
                    .radius = {radiusM, aoPower, radiusM * 0.25f, radiusM},
                    .counts = {slices, steps, scale, 0u},
                };
                [comp setComputePipelineState:p->gtaoMainPipe];
                [comp setBytes:&gp length:sizeof(gp) atIndex:0];
                [comp setTexture:(sceneDepth1x ? sceneDepth1x : ctx->defDepth2D) atIndex:0];
                [comp setTexture:ctx->resolvedNormal atIndex:1];
                [comp setTexture:ctx->aoRaw atIndex:2];
                m3_dispatch_2d(comp, aoW, aoH, 8, 8);

                [comp setComputePipelineState:p->gtaoDenoisePipe];
                [comp setBytes:&gp length:sizeof(gp) atIndex:0];
                [comp setTexture:ctx->aoRaw atIndex:0];
                [comp setTexture:ctx->resolvedNormal atIndex:1];
                [comp setTexture:ctx->aoDenoised atIndex:2];
                m3_dispatch_2d(comp, aoW, aoH, 8, 8);
            }
            [comp endEncoding];
        }

        // =====================================================================
        // PASS 5: Forward PBR Map + Actors + Props + Viewmodel (TBDR Memoryless 4x MSAA!)
        // =====================================================================
        const BOOL needDepthAfterForward = hasWaterOrGlass || hasEffects || hasSmoke ||
                                           (params->fire_patch_count > 0) || (params->fire_sprite_count > 0) ||
                                           (params->trails_depth_tested_count > 0) || (params->xray_vertex_count > 0);
        // Hardware 4x MSAA depth resolve directly into 1x hizDepth1x (Depth32Float) — ZERO compute resolve pass!
        const BOOL hwResolvePass5 = (msaaIdx == 1 && ctx->hizDepth1x != nil &&
                                     (needDepthAfterForward || hasHizBounds));
        const BOOL useMemorylessDepth = (!runPrepass && msaaIdx == 1 && ctx->skyDepthMsaa != nil);
        const BOOL needDepthStore = (msaaIdx == 0 && (needDepthAfterForward || hasHizBounds || runPrepass));

        {
            MTLRenderPassDescriptor *fp = [MTLRenderPassDescriptor renderPassDescriptor];
            if (msaaIdx == 1) {
                fp.colorAttachments[0].texture = ctx->hdrMsaa; // MTLStorageModeMemoryless!
                fp.colorAttachments[0].resolveTexture = ctx->sceneResolved;
                fp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
            } else {
                fp.colorAttachments[0].texture = ctx->sceneResolved;
                fp.colorAttachments[0].storeAction = MTLStoreActionStore;
            }
            fp.colorAttachments[0].loadAction = MTLLoadActionClear;
            fp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            fp.depthAttachment.texture = useMemorylessDepth ? ctx->skyDepthMsaa : ctx->msaaDepth;
            fp.depthAttachment.loadAction = runPrepass ? MTLLoadActionLoad : MTLLoadActionClear;
            if (hwResolvePass5) {
                fp.depthAttachment.resolveTexture = ctx->hizDepth1x;
                // Reversed-Z (Near=1, Far=0): Min selects the farthest sample across
                // 4x MSAA so Pass 5->Hi-Z never falsely culls geometry behind edges/A2C.
                fp.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterMin;
                fp.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
            } else {
                fp.depthAttachment.storeAction = needDepthStore ? MTLStoreActionStore : MTLStoreActionDontCare;
            }
            fp.depthAttachment.clearDepth = 0.0;

            id<MTLRenderCommandEncoder> enc = m3_render_pass(cmd, fp, profile, "forward");
            if (!enc) return 0;
            [enc setFrontFacingWinding:MTLWindingCounterClockwise];

            // 5a. Forward PBR Map Opaque & Mask FIRST (invariant Equal-Z zero overdraw when prepass ran;
            //     Apple Silicon TBDR hardware HSR when High/Low skips prepass).
            BOOL worldBound = NO;
            if (ctx->batches && ctx->geomBuf && ctx->slotsBuf && ctx->materialsBuf) {
                const size_t nOp = gpuDriven
                    ? (ctx->mapStageCount[0][0] + ctx->mapStageCount[0][1])
                    : (ctx->stageBucketCount[0][0] + ctx->stageBucketCount[0][1]);
                const size_t nMk = gpuDriven
                    ? (ctx->mapStageCount[1][0] + ctx->mapStageCount[1][1])
                    : (ctx->stageBucketCount[1][0] + ctx->stageBucketCount[1][1]);
                const size_t nBl = gpuDriven
                    ? (ctx->mapStageCount[2][0] + ctx->mapStageCount[2][1])
                    : (ctx->stageBucketCount[2][0] + ctx->stageBucketCount[2][1]);
                const size_t nAd = gpuDriven
                    ? (ctx->mapStageCount[3][0] + ctx->mapStageCount[3][1])
                    : (ctx->stageBucketCount[3][0] + ctx->stageBucketCount[3][1]);
                if ((nOp + nMk + nBl + nAd) > 0) {
                    m3_bind_world_common(ctx, enc, &wf, quality, slot,
                                         (runAo && ctx->aoDenoised) ? ctx->aoDenoised : ctx->defWhite2D,
                                         ctx->defDepth2D,
                                         ctx->resolvedNormal ? ctx->resolvedNormal : ctx->defFlatNormal2D);
                    worldBound = YES;
                    if (gpuDriven) {
                        [enc useResource:ctx->mapIcb[slot] usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                        [enc useResource:ctx->geomBuf usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                    }
                    if (nOp > 0) {
                        const BOOL useDirectOpaque = !runPrepass && msaaIdx == 1 && wf.quality_flags[1] == 0u && p->mapOpaqueDirectPipe;
                        [enc setRenderPipelineState:useDirectOpaque ? p->mapOpaqueDirectPipe : p->mapPipe[msaaIdx][0]];
                        [enc setDepthStencilState:runPrepass ? p->dsReversedEqualNoWrite : p->dsReversedGreaterWrite];
                        if (gpuDriven) m3_icb_draw_stage(ctx, enc, slot, 0);
                        else m3_draw_stage_cull(ctx, enc, hizIndirectBuf, stageRanges[0], ctx->stageBuckets[0], ctx->stageBucketCount[0]);
                    }
                    if (nMk > 0) {
                        BOOL useDirectA2C = (!runPrepass && msaaIdx == 1 && (wf.quality_flags[0] & DEYE_M3_Q_A2C) != 0u);
                        [enc setRenderPipelineState:useDirectA2C ? p->mapMaskA2CPipe : p->mapPipe[msaaIdx][1]];
                        [enc setDepthStencilState:runPrepass ? p->dsReversedEqualNoWrite : p->dsReversedGreaterWrite];
                        if (gpuDriven) m3_icb_draw_stage(ctx, enc, slot, 1);
                        else m3_draw_stage_cull(ctx, enc, hizIndirectBuf, stageRanges[1], ctx->stageBuckets[1], ctx->stageBucketCount[1]);
                    }
                }
            }

            // 5b. Sky background AFTER Opaque & Mask (Equal-Z at 0.0 -> shades ONLY uncovered sky samples!).
            [enc setDepthStencilState:p->dsReversedZeroEqualNoWrite];
            [enc setCullMode:MTLCullModeNone];
            if (hasSkybox && ctx->skyBg) {
                [enc setRenderPipelineState:p->skyBlitPipe[msaaIdx]];
                [enc setFragmentTexture:ctx->skyBg atIndex:6];
                [enc setFragmentSamplerState:p->clampLinearSampler atIndex:1];
            } else {
                [enc setRenderPipelineState:p->skyPipe[msaaIdx]];
                [enc setVertexBytes:&wf length:sizeof(wf) atIndex:0];
                [enc setFragmentBytes:&wf length:sizeof(wf) atIndex:0];
                [enc setFragmentTexture:(ctx->skyCube ? ctx->skyCube : ctx->defCube) atIndex:0];
                [enc setFragmentSamplerState:p->clampLinearSampler atIndex:1];
            }
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

            // 5b2. Forward PBR Blend & Additive stages over Opaque + Sky.
            const size_t nBlend = gpuDriven
                ? (ctx->mapStageCount[2][0] + ctx->mapStageCount[2][1] + ctx->mapStageCount[3][0] + ctx->mapStageCount[3][1])
                : (ctx->stageBucketCount[2][0] + ctx->stageBucketCount[2][1] + ctx->stageBucketCount[3][0] + ctx->stageBucketCount[3][1]);
            if (worldBound && nBlend > 0) {
                [enc setDepthStencilState:p->dsReversedGreaterNoWrite];
                for (uint32_t stage = 2u; stage < 4u; stage++) {
                    size_t scnt = gpuDriven
                        ? (ctx->mapStageCount[stage][0] + ctx->mapStageCount[stage][1])
                        : (ctx->stageBucketCount[stage][0] + ctx->stageBucketCount[stage][1]);
                    if (scnt == 0) continue;
                    [enc setRenderPipelineState:p->mapPipe[msaaIdx][stage]];
                    if (gpuDriven) m3_icb_draw_stage(ctx, enc, slot, stage);
                    else m3_draw_stage_cull(ctx, enc, hizIndirectBuf, stageRanges[stage], ctx->stageBuckets[stage], ctx->stageBucketCount[stage]);
                }
            }

            // 5c. Skinned CS2 Agents + Ground Contact Shadows.
            if (playersBuf && bonesBuf) {
                [enc setDepthStencilState:p->dsReversedGreaterWrite];
                [enc setCullMode:MTLCullModeBack];
                [enc setRenderPipelineState:p->playerPipe[msaaIdx]];
                [enc setVertexBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                [enc setVertexBuffer:bonesBuf offset:0 atIndex:2];
                [enc setVertexBuffer:playersBuf offset:0 atIndex:3];
                [enc setFragmentBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                [enc setFragmentBuffer:playersBuf offset:0 atIndex:3];
                [enc setFragmentTexture:(ctx->probeIrradiance3D ? ctx->probeIrradiance3D : ctx->defVol3D) atIndex:1];
                [enc setFragmentTexture:(ctx->probeShadows3D ? ctx->probeShadows3D : ctx->defVol3D) atIndex:2];
                [enc setFragmentSamplerState:p->repeatLinearSampler atIndex:0];
                [enc setFragmentSamplerState:p->clampLinearSampler atIndex:1];
                for (size_t i = 0; i < params->player_count; i++) {
                    DYE3Mesh *m = ctx->skinnedMeshes[@(params->players[i].mesh_id)];
                    if (!m) continue;
                    uint32_t pidx = (uint32_t)i;
                    [enc setVertexBuffer:m->vertices offset:0 atIndex:1];
                    [enc setVertexBytes:&pidx length:4 atIndex:4];
                    [enc setFragmentTexture:m3_tex2d_at(ctx, params->players[i].texture_id, ctx->defWhite2D) atIndex:0];
                    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:m->indexCount
                                     indexType:MTLIndexTypeUInt32 indexBuffer:m->indices indexBufferOffset:0];
                }

                // Ground contact shadows under feet.
                [enc setDepthStencilState:p->dsReversedGreaterNoWrite];
                [enc setCullMode:MTLCullModeNone];
                [enc setRenderPipelineState:p->playerGroundPipe[msaaIdx]];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:params->player_count];
            }

            // 5d. Rigid Props (Grenades, Dropped Weapons, Bomb).
            if (propsBuf) {
                [enc setDepthStencilState:p->dsReversedGreaterWrite];
                [enc setCullMode:MTLCullModeBack];
                [enc setRenderPipelineState:p->propPipe[msaaIdx]];
                [enc setVertexBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                [enc setVertexBuffer:propsBuf offset:0 atIndex:2];
                [enc setFragmentBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                [enc setFragmentSamplerState:p->repeatLinearSampler atIndex:0];
                for (size_t i = 0; i < params->prop_count; i++) {
                    DYE3Mesh *m = ctx->propMeshes[@(params->props[i].mesh_id)];
                    if (!m) continue;
                    uint32_t pidx = (uint32_t)i;
                    [enc setVertexBuffer:m->vertices offset:0 atIndex:1];
                    [enc setVertexBytes:&pidx length:4 atIndex:3];
                    [enc setFragmentTexture:m3_tex2d_at(ctx, params->props[i].texture_id, ctx->defWhite2D) atIndex:0];
                    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:m->indexCount
                                     indexType:MTLIndexTypeUInt32 indexBuffer:m->indices indexBufferOffset:0];
                }
            }

            // 5e. Trails, Glows, Replay Cues (in-scene depth-tested).
            if (params->trails && params->trail_vertex_count > 0) {
                id<MTLBuffer> tb = deye_m3_upload_ring_buf(dev, &ctx->dynTrails[slot],
                                                           params->trails, params->trail_vertex_count * sizeof(DeyeM3TrailVertex));
                if (tb) {
                    [enc setDepthStencilState:p->dsReversedGreaterNoWrite];
                    [enc setCullMode:MTLCullModeNone];
                    [enc setRenderPipelineState:p->trailPipe[msaaIdx]];
                    [enc setVertexBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                    [enc setVertexBuffer:tb offset:0 atIndex:1];
                    [enc setFragmentBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:params->trail_vertex_count];
                }
            }
            if (params->glows && params->glow_count > 0) {
                id<MTLBuffer> gb = deye_m3_upload_ring_buf(dev, &ctx->dynGlows[slot],
                                                           params->glows, params->glow_count * sizeof(DeyeM3GlowInstance));
                if (gb) {
                    [enc setDepthStencilState:p->dsReversedGreaterNoWrite];
                    [enc setCullMode:MTLCullModeNone];
                    [enc setRenderPipelineState:p->glowPipe[msaaIdx]];
                    [enc setVertexBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                    [enc setVertexBuffer:gb offset:0 atIndex:1];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:params->glow_count];
                }
            }
            if (params->replay_cues && params->replay_cue_count > 0) {
                id<MTLBuffer> rb = deye_m3_upload_ring_buf(dev, &ctx->dynReplay[slot],
                                                           params->replay_cues, params->replay_cue_count * sizeof(DeyeM3GlowInstance));
                if (rb) {
                    [enc setDepthStencilState:p->dsReversedGreaterNoWrite];
                    [enc setCullMode:MTLCullModeNone];
                    [enc setRenderPipelineState:p->replayPipe[msaaIdx]];
                    [enc setVertexBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                    [enc setVertexBuffer:rb offset:0 atIndex:1];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:params->replay_cue_count];
                }
            }

            // 5f. First-Person Viewmodel (compressed near half reversed-Z [0.5, 1.0]).
            if (hasViewmodel && bonesBuf) {
                DYE3Mesh *vm = ctx->skinnedMeshes[@(params->vm_mesh_id)];
                if (vm) {
                    [enc setDepthStencilState:p->dsReversedGreaterWrite];
                    [enc setCullMode:MTLCullModeBack];
                    [enc setRenderPipelineState:p->viewmodelPipe[msaaIdx]];
                    [enc setVertexBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                    [enc setVertexBuffer:vm->vertices offset:0 atIndex:1];
                    [enc setVertexBuffer:bonesBuf offset:0 atIndex:2];
                    [enc setVertexBytes:&params->vm_params length:sizeof(DeyeM3ViewmodelParams) atIndex:3];
                    [enc setVertexBytes:&params->vm_bone_offset length:4 atIndex:4];
                    [enc setFragmentBytes:&params->throw_frame length:sizeof(DeyeM3ThrowFrame) atIndex:0];
                    [enc setFragmentBytes:&params->vm_params length:sizeof(DeyeM3ViewmodelParams) atIndex:3];
                    DeyeM3Finish fin;
                    if (params->flags & DEYE_M3_DRAW_HAS_VM_FINISH) fin = params->vm_finish;
                    else memset(&fin, 0, sizeof(fin));
                    [enc setFragmentBytes:&fin length:sizeof(fin) atIndex:4];
                    [enc setFragmentTexture:m3_tex2d_at(ctx, params->vm_texture_id, ctx->defWhite2D) atIndex:0];
                    for (uint32_t k = 0; k < 9u; k++) {
                        [enc setFragmentTexture:m3_tex2d_at(ctx, params->vm_extra_tex[k], ctx->defWhite2D) atIndex:1 + k];
                    }
                    [enc setFragmentTexture:(ctx->skyCube ? ctx->skyCube : ctx->defCube) atIndex:10];
                    [enc setFragmentTexture:(ctx->envCubeArray ? ctx->envCubeArray : ctx->defCubeArray) atIndex:11];
                    [enc setFragmentTexture:(ctx->probeIrradiance3D ? ctx->probeIrradiance3D : ctx->defVol3D) atIndex:12];
                    [enc setFragmentTexture:(ctx->probeShadows3D ? ctx->probeShadows3D : ctx->defVol3D) atIndex:13];
                    [enc setFragmentSamplerState:p->repeatLinearSampler atIndex:0];
                    [enc setFragmentSamplerState:p->clampLinearSampler atIndex:1];
                    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:vm->indexCount
                                     indexType:MTLIndexTypeUInt32 indexBuffer:vm->indices indexBufferOffset:0];
                }
            }
            [enc endEncoding];
        }

        // Build Hi-Z min-depth pyramid for NEXT frame's GPU occlusion culling (only when batch bounds uploaded!).
        const BOOL nextHizValid = hasHizBounds && sceneDepth1x && m3_build_hiz_pyramid(ctx, cmd, profile, sceneDepth1x, 1);

        // 5g. Single-sample Transparent & Refractive Pass (Water, Glass, Effects).
        if ((hasWaterOrGlass || hasEffects) && ctx->batches && (gpuDriven || params->visible_batches) && ctx->geomBuf) {
            if (hasWaterOrGlass && ((wf.quality_flags[0] & (DEYE_M3_Q_WATER | DEYE_M3_Q_GLASS)) != 0u)) {
                id<MTLBlitCommandEncoder> blit = m3_blit_pass(cmd, profile, "scene_copy");
                [blit copyFromTexture:ctx->sceneResolved sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(w, h, 1)
                            toTexture:ctx->sceneScratch destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [blit endEncoding];
            }
            MTLRenderPassDescriptor *tp = [MTLRenderPassDescriptor renderPassDescriptor];
            tp.colorAttachments[0].texture = ctx->sceneResolved;
            tp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            tp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = m3_render_pass(cmd, tp, profile, "transparent");
            [enc setFrontFacingWinding:MTLWindingCounterClockwise];
            m3_bind_world_common(ctx, enc, &wf, quality, slot, ctx->sceneScratch,
                                 sceneDepth1x ? sceneDepth1x : ctx->defDepth2D,
                                 (runAo && ctx->aoDenoised) ? ctx->aoDenoised : ctx->defWhite2D);
            if (gpuDriven) {
                [enc useResource:ctx->mapIcb[slot] usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                [enc useResource:ctx->geomBuf usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
            }

            const uint32_t tStages[4] = {DEYE_M3_STAGE_WATER, DEYE_M3_STAGE_GLASS, DEYE_M3_STAGE_EFFECTS, DEYE_M3_STAGE_EFFECTS_ADDITIVE};
            id<MTLRenderPipelineState> tPipes[4] = {p->waterPipe, p->glassPipe, p->effectsPipe, p->effectsAdditivePipe};
            for (int si = 0; si < 4; si++) {
                uint32_t st = tStages[si];
                size_t scnt = gpuDriven
                    ? (ctx->mapStageCount[st][0] + ctx->mapStageCount[st][1])
                    : (ctx->stageBucketCount[st][0] + ctx->stageBucketCount[st][1]);
                if (scnt == 0) continue;
                [enc setRenderPipelineState:tPipes[si]];
                if (gpuDriven) m3_icb_draw_stage(ctx, enc, slot, st);
                else m3_draw_stage_cull(ctx, enc, hizIndirectBuf, stageRanges[st], ctx->stageBuckets[st], ctx->stageBucketCount[st]);
            }
            [enc endEncoding];
        }

        // =====================================================================
        // PASS 6: 32^3 Volumetric Smoke Composite + Post-Smoke Fire/X-Ray + Post
        // =====================================================================
        // Transparency has finished reading the opaque copy in sceneScratch.
        // Both smoke paths read sceneResolved and fully overwrite sceneScratch.
        // Without smoke, post-processing stays on sceneResolved.
        id<MTLTexture> postSrc = ctx->sceneResolved;
        if (hasSmoke) {
            M3MultiSmokeGpu sg;
            memset(&sg, 0, sizeof(sg));
            memcpy(sg.inverse_view_proj, params->smoke_frame.inverse_view_proj, 64);
            memcpy(sg.view_proj, params->smoke_frame.view_proj, 64);
            memcpy(sg.eye, params->smoke_frame.eye, 16);
            uint32_t ccount = params->smoke_frame.cloud_count;
            if (ccount > DEYE_M3_MAX_SMOKE_CLOUDS) ccount = DEYE_M3_MAX_SMOKE_CLOUDS;
            sg.eye[3] = (float)ccount;
            memcpy(sg.right, params->smoke_frame.right, 16);
            memcpy(sg.up, params->smoke_frame.up, 16);
            memcpy(sg.back, params->smoke_frame.back, 16);
            memcpy(sg.union_min, params->smoke_frame.union_min, 16);
            memcpy(sg.union_max, params->smoke_frame.union_max, 16);
            memcpy(sg.sun_dir, params->smoke_frame.sun_dir, 16);
            memcpy(sg.sun_color, params->smoke_frame.sun_color, 16);
            memcpy(sg.sky_color, params->smoke_frame.sky_color, 16);
            sg.screen[0] = (float)w;
            sg.screen[1] = (float)h;
            for (uint32_t ci = 0; ci < ccount; ci++) {
                const DeyeM3SmokeCloud *sc = &params->smoke_frame.clouds[ci];
                memcpy(&sg.clouds[ci], sc, sizeof(M3CloudGpu));
            }
            // If caller left union box zeroed, compute union from active clouds.
            if (sg.union_max[0] <= sg.union_min[0] && ccount > 0) {
                for (int a = 0; a < 3; a++) {
                    sg.union_min[a] = sg.clouds[0].box_min[a];
                    sg.union_max[a] = sg.clouds[0].box_max[a];
                }
                for (uint32_t ci = 1; ci < ccount; ci++) {
                    for (int a = 0; a < 3; a++) {
                        if (sg.clouds[ci].box_min[a] < sg.union_min[a]) sg.union_min[a] = sg.clouds[ci].box_min[a];
                        if (sg.clouds[ci].box_max[a] > sg.union_max[a]) sg.union_max[a] = sg.clouds[ci].box_max[a];
                    }
                }
            }

            const BOOL useHalfSmoke = (w > 1280u || h > 720u) && ctx->smokeHalfColor && ctx->smokeHalfDepth &&
                                      p->smokeSingleHalfPipe && p->smokeMultiHalfPipe && p->smokeUpsamplePipe;
            if (useHalfSmoke) {
                sg.screen[0] = (float)ctx->smokeHalfW;
                sg.screen[1] = (float)ctx->smokeHalfH;
                sg.screen[2] = (float)w;
                sg.screen[3] = (float)h;
                MTLRenderPassDescriptor *hp = [MTLRenderPassDescriptor renderPassDescriptor];
                hp.colorAttachments[0].texture = ctx->smokeHalfColor;
                hp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                hp.colorAttachments[0].storeAction = MTLStoreActionStore;
                hp.colorAttachments[1].texture = ctx->smokeHalfDepth;
                hp.colorAttachments[1].loadAction = MTLLoadActionDontCare;
                hp.colorAttachments[1].storeAction = MTLStoreActionStore;

                id<MTLRenderCommandEncoder> enc = m3_render_pass(cmd, hp, profile, "smoke_half");
                [enc setRenderPipelineState:(ccount > 1u) ? p->smokeMultiHalfPipe : p->smokeSingleHalfPipe];
                [enc setFragmentBytes:&sg length:sizeof(sg) atIndex:0];
                [enc setFragmentTexture:ctx->sceneResolved atIndex:0];
                [enc setFragmentTexture:(sceneDepth1x ? sceneDepth1x : ctx->defDepth2D) atIndex:1];
                [enc setFragmentTexture:(ctx->smokeNoise3D ? ctx->smokeNoise3D : ctx->defSmokeNoise3D) atIndex:2];
                for (uint32_t ci = 0; ci < 4u; ci++) {
                    id<MTLTexture> vt = ctx->defVol3D;
                    id<MTLTexture> mt = ctx->defVol3D;
                    if (ci < ccount) {
                        uint32_t vid = params->smoke_frame.clouds[ci].volume_id;
                        uint32_t mid = params->smoke_frame.clouds[ci].blast_mask_id;
                        if (vid < DEYE_M3_MAX_SMOKE_SLOTS && ctx->smokeVolumes[vid]) vt = ctx->smokeVolumes[vid];
                        if (mid < DEYE_M3_MAX_SMOKE_SLOTS && ctx->smokeMasks[mid]) mt = ctx->smokeMasks[mid];
                    }
                    [enc setFragmentTexture:vt atIndex:3 + ci];
                    [enc setFragmentTexture:mt atIndex:7 + ci];
                }
                [enc setFragmentSamplerState:p->clampLinearSampler atIndex:0];
                [enc setFragmentSamplerState:p->repeatLinearSampler atIndex:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];

                MTLRenderPassDescriptor *up = [MTLRenderPassDescriptor renderPassDescriptor];
                up.colorAttachments[0].texture = ctx->sceneScratch;
                up.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                up.colorAttachments[0].storeAction = MTLStoreActionStore;
                up.colorAttachments[1].texture = ctx->smokeDepth;
                up.colorAttachments[1].loadAction = MTLLoadActionDontCare;
                up.colorAttachments[1].storeAction = MTLStoreActionStore;

                id<MTLRenderCommandEncoder> uenc = m3_render_pass(cmd, up, profile, "smoke_upsample");
                [uenc setRenderPipelineState:p->smokeUpsamplePipe];
                [uenc setFragmentTexture:ctx->sceneResolved atIndex:0];
                [uenc setFragmentTexture:(sceneDepth1x ? sceneDepth1x : ctx->defDepth2D) atIndex:1];
                [uenc setFragmentTexture:ctx->smokeHalfColor atIndex:2];
                [uenc setFragmentTexture:ctx->smokeHalfDepth atIndex:3];
                [uenc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [uenc endEncoding];
            } else {
                MTLRenderPassDescriptor *smp = [MTLRenderPassDescriptor renderPassDescriptor];
                smp.colorAttachments[0].texture = ctx->sceneScratch;
                smp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                smp.colorAttachments[0].storeAction = MTLStoreActionStore;
                smp.colorAttachments[1].texture = ctx->smokeDepth;
                smp.colorAttachments[1].loadAction = MTLLoadActionClear;
                smp.colorAttachments[1].storeAction = MTLStoreActionStore;
                smp.colorAttachments[1].clearColor = MTLClearColorMake(0, 0, 0, 0);

                id<MTLRenderCommandEncoder> enc = m3_render_pass(cmd, smp, profile, "smoke_full");
                [enc setRenderPipelineState:(ccount > 1u) ? p->smokeMultiPipe : p->smokeSinglePipe];
                [enc setFragmentBytes:&sg length:sizeof(sg) atIndex:0];
                [enc setFragmentTexture:ctx->sceneResolved atIndex:0];
                [enc setFragmentTexture:(sceneDepth1x ? sceneDepth1x : ctx->defDepth2D) atIndex:1];
                [enc setFragmentTexture:(ctx->smokeNoise3D ? ctx->smokeNoise3D : ctx->defSmokeNoise3D) atIndex:2];
                for (uint32_t ci = 0; ci < 4u; ci++) {
                    id<MTLTexture> vt = ctx->defVol3D;
                    id<MTLTexture> mt = ctx->defVol3D;
                    if (ci < ccount) {
                        uint32_t vid = params->smoke_frame.clouds[ci].volume_id;
                        uint32_t mid = params->smoke_frame.clouds[ci].blast_mask_id;
                        if (vid < DEYE_M3_MAX_SMOKE_SLOTS && ctx->smokeVolumes[vid]) vt = ctx->smokeVolumes[vid];
                        if (mid < DEYE_M3_MAX_SMOKE_SLOTS && ctx->smokeMasks[mid]) mt = ctx->smokeMasks[mid];
                    }
                    [enc setFragmentTexture:vt atIndex:3 + ci];
                    [enc setFragmentTexture:mt atIndex:7 + ci];
                }
                [enc setFragmentSamplerState:p->clampLinearSampler atIndex:0];
                [enc setFragmentSamplerState:p->repeatLinearSampler atIndex:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
            }

            postSrc = ctx->sceneScratch;
            m3_draw_fire_and_post_smoke(ctx, cmd, profile, postSrc, sceneDepth1x, ctx->smokeDepth, params, slot);
        } else {
            m3_draw_fire_and_post_smoke(ctx, cmd, profile, postSrc, sceneDepth1x, ctx->defBlack2D, params, slot);
        }

        // 6b. GPU Auto-Exposure + 4-Level Compute Bloom (single compute pass).
        DeyeM3PostLook look = params->post_look;
        // Provide sane CS2 default Hable curve if caller left curve zeroed.
        if (look.curve2[1] == 0.0f || look.curve2[3] == 0.0f) {
            look.adapt[0] = 0.0f; look.adapt[1] = 1.0f; look.adapt[2] = 1.0f; look.adapt[3] = 1.0f;
            look.curve[0] = 0.22f; look.curve[1] = 0.30f; look.curve[2] = 0.10f; look.curve[3] = 0.20f;
            look.curve2[0] = 0.01f; look.curve2[1] = 0.30f; look.curve2[2] = 11.2f; look.curve2[3] = 1.0f / 0.8588f;
        }
        const BOOL adapts = (look.adapt[0] > 0.0f);
        const BOOL hasBloom = (look.bloom_params[3] > 0.5f && look.bloom_params[0] > 0.0f && look.bloom_params[2] > 0.0f);

        M3PostUniform pp;
        memset(&pp, 0, sizeof(pp));
        pp.texel[0] = 1.0f / (float)w;
        pp.texel[1] = 1.0f / (float)h;
        pp.texel[2] = (float)w;
        pp.texel[3] = (float)h;
        memcpy(pp.b, look.adapt, 16);
        memcpy(pp.bloom, look.bloom_mix, 16);
        memcpy(pp.curve, look.curve, 16);
        memcpy(pp.curve2, look.curve2, 16);
        memcpy(pp.lut, look.lut, 16);
        pp.lut[3] = hasBloom ? 1.0f : 0.0f;
        const float nearM = (wf.screen[2] > 0.0f) ? wf.screen[2] : 0.1016f;
        const float farM  = (wf.screen[3] > nearM) ? wf.screen[3] : 762.0f;
        const float revD15m = ((nearM * farM) / 15.0f - nearM) / (farM - nearM);
        const BOOL hasValidDepth = (sceneDepth1x != nil) && (runPrepass || hwResolvePass5 || needDepthStore);
        pp.pinhole[0] = (revD15m > 0.0f) ? revD15m : 0.00664f;
        pp.pinhole[1] = hasValidDepth ? 1.0f : 0.0f;
        pp.pov[0] = ctx->povFlashAlpha;
        pp.pov[1] = ctx->povScopeAmount;
        pp.pov[2] = ctx->povScopeZoomBlur;
        pp.pov[3] = (float)w / (float)h;

        if (!adapts) {
            // Seed exposure texture to 1.0 via clear pass (zero CPU stall).
            MTLRenderPassDescriptor *ep = [MTLRenderPassDescriptor renderPassDescriptor];
            ep.colorAttachments[0].texture = ctx->postExposure;
            ep.colorAttachments[0].loadAction = MTLLoadActionClear;
            ep.colorAttachments[0].storeAction = MTLStoreActionStore;
            ep.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
            id<MTLRenderCommandEncoder> clr = m3_render_pass(cmd, ep, profile, "exposure_clear");
            [clr endEncoding];
        }

        if (adapts || hasBloom) {
            id<MTLComputeCommandEncoder> comp = m3_compute_pass(cmd, profile, "exposure_bloom");
            [comp setSamplerState:p->clampLinearSampler atIndex:0];

            // Quarter-res bloom-mip auto-exposure: when both adapts && hasBloom, downsample postSrc ONCE
            // into quarter-res bloomScratch[0] (16x smaller!) so post_luminance never re-reads 41.5 MB full-res HDR!
            BOOL usedQuarterDownsample = NO;
            if (adapts && hasBloom) {
                M3PostUniform qp = pp;
                qp.texel[0] = 1.0f / (float)w;
                qp.texel[1] = 1.0f / (float)h;
                [comp setComputePipelineState:p->postDownsampleQuarterPipe];
                [comp setBytes:&qp length:sizeof(qp) atIndex:0];
                [comp setTexture:postSrc atIndex:0];
                [comp setTexture:ctx->bloomScratch[0] atIndex:3];
                m3_dispatch_2d(comp, ctx->bloomW[0], ctx->bloomH[0], 8, 8);
                usedQuarterDownsample = YES;
            }

            if (adapts) {
                [comp setComputePipelineState:p->postExposureFusedPipe];
                [comp setBytes:&pp length:sizeof(pp) atIndex:0];
                [comp setTexture:(usedQuarterDownsample ? ctx->bloomScratch[0] : postSrc) atIndex:0];
                [comp setTexture:ctx->postExposure atIndex:3];
                [comp dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            }

            if (hasBloom) {
                M3PostUniform tp = pp;
                tp.texel[0] = 1.0f / (float)w;
                tp.texel[1] = 1.0f / (float)h;
                tp.a[0] = -look.bloom_params[1] / look.bloom_params[2];
                tp.a[1] =  1.0f / look.bloom_params[2];
                tp.a[2] =  look.bloom_params[0];
                tp.a[3] =  look.adapt[3];

                if (usedQuarterDownsample) {
                    [comp setComputePipelineState:p->postThresholdQuarterPipe];
                    [comp setBytes:&tp length:sizeof(tp) atIndex:0];
                    [comp setTexture:ctx->bloomScratch[0] atIndex:0];
                    [comp setTexture:ctx->postExposure atIndex:2];
                    [comp setTexture:ctx->bloomLevel[0] atIndex:3];
                    m3_dispatch_2d(comp, ctx->bloomW[0], ctx->bloomH[0], 8, 8);
                } else {
                    [comp setComputePipelineState:p->postThresholdPipe];
                    [comp setBytes:&tp length:sizeof(tp) atIndex:0];
                    [comp setTexture:postSrc atIndex:0];
                    [comp setTexture:ctx->postExposure atIndex:2];
                    [comp setTexture:ctx->bloomLevel[0] atIndex:3];
                    m3_dispatch_2d(comp, ctx->bloomW[0], ctx->bloomH[0], 8, 8);
                }

                // 3-dispatch 13-tap Karis/Jimenez downsample pyramid (replaces 12 copy+blur dispatches!).
                [comp setComputePipelineState:p->postDownsampleBloomPipe];
                for (int i = 1; i < 4; i++) {
                    M3PostUniform dp = pp;
                    dp.texel[0] = 1.0f / (float)ctx->bloomW[i - 1];
                    dp.texel[1] = 1.0f / (float)ctx->bloomH[i - 1];
                    [comp setBytes:&dp length:sizeof(dp) atIndex:0];
                    [comp setTexture:ctx->bloomLevel[i - 1] atIndex:0];
                    [comp setTexture:ctx->bloomLevel[i] atIndex:3];
                    m3_dispatch_2d(comp, ctx->bloomW[i], ctx->bloomH[i], 8, 8);
                }

                [comp setComputePipelineState:p->postCombinePipe];
                for (int i = 3; i >= 1; i--) {
                    M3PostUniform cp = pp;
                    cp.texel[0] = 1.0f / (float)ctx->bloomW[i];
                    cp.texel[1] = 1.0f / (float)ctx->bloomH[i];
                    cp.a[0] = kBloomWeights[i];
                    cp.a[1] = (i == 3) ? kBloomWeights[4] : 1.0f;
                    id<MTLTexture> lower = (i == 3) ? ctx->bloomLevel[i] : ctx->bloomScratch[i];
                    [comp setBytes:&cp length:sizeof(cp) atIndex:0];
                    [comp setTexture:ctx->bloomLevel[i - 1] atIndex:0];
                    [comp setTexture:lower atIndex:1];
                    [comp setTexture:ctx->bloomScratch[i - 1] atIndex:3];
                    m3_dispatch_2d(comp, ctx->bloomW[i - 1], ctx->bloomH[i - 1], 8, 8);
                }
            }
            [comp endEncoding];
        }

        // 6c. Final CS2 Present Pass into outputRing[slot] (BGRA8Unorm_sRGB).
        MTLRenderPassDescriptor *prp = [MTLRenderPassDescriptor renderPassDescriptor];
        prp.colorAttachments[0].texture = ctx->outputRing[slot];
        prp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        prp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> pres = m3_render_pass(cmd, prp, profile, "present");
        if (!pres) return 0;
        [pres setRenderPipelineState:p->postPresentPipe];
        [pres setFragmentBytes:&pp length:sizeof(pp) atIndex:0];
        [pres setFragmentTexture:postSrc atIndex:0];
        [pres setFragmentTexture:(hasBloom ? ctx->bloomScratch[0] : ctx->defBlack2D) atIndex:1];
        [pres setFragmentTexture:ctx->postExposure atIndex:2];
        [pres setFragmentTexture:(ctx->lut3D ? ctx->lut3D : ctx->defLut3D) atIndex:3];
        [pres setFragmentTexture:(hasValidDepth && sceneDepth1x ? sceneDepth1x : ctx->defDepth2D) atIndex:4];
        [pres setFragmentSamplerState:p->clampLinearSampler atIndex:0];
        [pres drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [pres endEncoding];

        // Keep the previous camera and pyramid paired if encoding aborts.
        ctx->hizValid = nextHizValid;
        if (ctx->hizValid) {
            memcpy(ctx->prevViewProj, wf.view_proj, 64);
            ctx->prevEye[0] = wf.eye[0]; ctx->prevEye[1] = wf.eye[1]; ctx->prevEye[2] = wf.eye[2];
            ctx->prevForward[0] = curFwd[0]; ctx->prevForward[1] = curFwd[1]; ctx->prevForward[2] = curFwd[2];
        }

        // Signal shared event for ring synchronization & commit asynchronously.
        ctx->nextFence += 1u;
        ctx->slotFence[slot] = ctx->nextFence;
        ctx->slotCmd[slot] = cmd;
        [cmd encodeSignalEvent:ctx->ringEvent value:ctx->nextFence];
        ctx->lastCpuEncodeMs = (CACurrentMediaTime() - tStart) * 1000.0;
        ctx->pendingCmd = cmd;
        [cmd commit];
        return 1;
    }
}

uint64_t deye_m3_finish(uint64_t host) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        id<MTLCommandBuffer> waitCmd = ctx->pendingCmd ? ctx->pendingCmd : ctx->slotCmd[ctx->activeSlot];
        if (waitCmd) {
            [waitCmd waitUntilCompleted];
            MTLCommandBufferStatus st = waitCmd.status;
            // Read only at the existing completion boundary. No separate
            // synchronization or texture readback is needed for telemetry.
            const uint32_t *counts = ctx->hizStatsBuf[ctx->activeSlot].contents;
            ctx->lastHizCulled = st == MTLCommandBufferStatusCompleted ? counts[0] : 0;
            ctx->lastHizTested = st == MTLCommandBufferStatusCompleted ? counts[1] : 0;
            ctx->lastGpuMs = 0.0;
            ctx->lastGpuStartNs = 0;
            if (st == MTLCommandBufferStatusCompleted) {
                double a = waitCmd.GPUStartTime;
                double b = waitCmd.GPUEndTime;
                if (a > 0.0 && b > a) {
                    ctx->lastGpuMs = (b - a) * 1000.0;
                    ctx->lastGpuStartNs = (uint64_t)(a * 1e9);
                }
            }
            if (st == MTLCommandBufferStatusCompleted) m3_report_passes(ctx);
            if (ctx->pendingCmd == waitCmd) ctx->pendingCmd = nil;
            if (ctx->slotCmd[ctx->activeSlot] == waitCmd) ctx->slotCmd[ctx->activeSlot] = nil;
            if (st != MTLCommandBufferStatusCompleted) {
                ctx->hizValid = NO;
                return 0;
            }
        }
        id<MTLTexture> out = ctx->outputRing[ctx->activeSlot];
        return out ? (uint64_t)(uintptr_t)(__bridge void *)out : 0;
    }
}

uint64_t deye_m3_draw(uint64_t host, const DeyeM3DrawParams *params) {
    if (!deye_m3_begin(host, params)) return 0;
    return deye_m3_finish(host);
}

// -----------------------------------------------------------------------------
// Pointer-Free Per-Frame Staging + Staged Draw (Blood FFI)
// -----------------------------------------------------------------------------

static BOOL m3_copy_stage(void **dstPtr, size_t *dstCount, size_t *dstCap,
                          const void *src, size_t count, size_t elemSize) {
    *dstCount = 0;
    if (count == 0) return YES;
    if (!src || elemSize == 0 || count > (SIZE_MAX / elemSize)) return NO;
    if (count > *dstCap) {
        size_t newCap = (*dstCap > 0) ? (*dstCap * 2u) : 64u;
        if (newCap < count) newCap = count;
        void *nb = realloc(*dstPtr, newCap * elemSize);
        if (!nb) return NO;
        *dstPtr = nb;
        *dstCap = newCap;
    }
    memcpy(*dstPtr, src, count * elemSize);
    *dstCount = count;
    return YES;
}

uint64_t deye_m3_stage_batches(uint64_t host,
                               const uint32_t *visible_batches, size_t visible_batch_count,
                               const uint32_t *visible_sky_batches, size_t visible_sky_batch_count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (!m3_copy_stage((void **)&ctx->stageVisBatches, &ctx->stageVisBatchCount, &ctx->stageVisBatchCap,
                           visible_batches, visible_batch_count, sizeof(uint32_t))) return 0;
        if (!m3_copy_stage((void **)&ctx->stageVisSkyBatches, &ctx->stageVisSkyBatchCount, &ctx->stageVisSkyBatchCap,
                           visible_sky_batches, visible_sky_batch_count, sizeof(uint32_t))) return 0;
        return 1;
    }
}

uint64_t deye_m3_stage_actors(uint64_t host,
                              const DeyeM3PlayerInstance *players, size_t player_count,
                              const float *bones, size_t bone_matrix_count,
                              const DeyeM3PropInstance *props, size_t prop_count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (!m3_copy_stage((void **)&ctx->stagePlayers, &ctx->stagePlayerCount, &ctx->stagePlayerCap,
                           players, player_count, sizeof(DeyeM3PlayerInstance))) return 0;
        if (!m3_copy_stage((void **)&ctx->stageBones, &ctx->stageBoneCount, &ctx->stageBoneCap,
                           bones, bone_matrix_count, 16u * sizeof(float))) return 0;
        if (!m3_copy_stage((void **)&ctx->stageProps, &ctx->stagePropCount, &ctx->stagePropCap,
                           props, prop_count, sizeof(DeyeM3PropInstance))) return 0;
        return 1;
    }
}

uint64_t deye_m3_stage_trails(uint64_t host,
                              const DeyeM3TrailVertex *trails, size_t trail_count,
                              const DeyeM3TrailVertex *trails_dt, size_t trails_dt_count,
                              const DeyeM3TrailVertex *xray, size_t xray_count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (!m3_copy_stage((void **)&ctx->stageTrails, &ctx->stageTrailCount, &ctx->stageTrailCap,
                           trails, trail_count, sizeof(DeyeM3TrailVertex))) return 0;
        if (!m3_copy_stage((void **)&ctx->stageTrailsDT, &ctx->stageTrailsDTCount, &ctx->stageTrailsDTCap,
                           trails_dt, trails_dt_count, sizeof(DeyeM3TrailVertex))) return 0;
        if (!m3_copy_stage((void **)&ctx->stageXray, &ctx->stageXrayCount, &ctx->stageXrayCap,
                           xray, xray_count, sizeof(DeyeM3TrailVertex))) return 0;
        return 1;
    }
}

uint64_t deye_m3_stage_fx(uint64_t host,
                          const DeyeM3GlowInstance *glows, size_t glow_count,
                          const DeyeM3GlowInstance *cues, size_t cue_count,
                          const DeyeM3FirePatch *patches, size_t patch_count,
                          const DeyeM3FireSprite *sprites, size_t sprite_count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return 0;
        if (!m3_copy_stage((void **)&ctx->stageGlows, &ctx->stageGlowCount, &ctx->stageGlowCap,
                           glows, glow_count, sizeof(DeyeM3GlowInstance))) return 0;
        if (!m3_copy_stage((void **)&ctx->stageCues, &ctx->stageCueCount, &ctx->stageCueCap,
                           cues, cue_count, sizeof(DeyeM3GlowInstance))) return 0;
        if (!m3_copy_stage((void **)&ctx->stagePatches, &ctx->stagePatchCount, &ctx->stagePatchCap,
                           patches, patch_count, sizeof(DeyeM3FirePatch))) return 0;
        if (!m3_copy_stage((void **)&ctx->stageSprites, &ctx->stageSpriteCount, &ctx->stageSpriteCap,
                           sprites, sprite_count, sizeof(DeyeM3FireSprite))) return 0;
        return 1;
    }
}

static void m3_assemble_staged(DYE3Context *ctx, const DeyeM3FrameConfig *cfg, DeyeM3DrawParams *out) {
    memset(out, 0, sizeof(*out));
    memcpy(out, cfg, sizeof(DeyeM3FrameConfig));
    out->visible_batches           = ctx->stageVisBatches;
    out->visible_batch_count       = ctx->stageVisBatchCount;
    out->visible_sky_batches       = ctx->stageVisSkyBatches;
    out->visible_sky_batch_count   = ctx->stageVisSkyBatchCount;
    out->players                   = ctx->stagePlayers;
    out->player_count              = ctx->stagePlayerCount;
    out->bones                     = ctx->stageBones;
    out->bone_matrix_count         = ctx->stageBoneCount;
    out->props                     = ctx->stageProps;
    out->prop_count                = ctx->stagePropCount;
    out->trails                    = ctx->stageTrails;
    out->trail_vertex_count        = ctx->stageTrailCount;
    out->trails_depth_tested       = ctx->stageTrailsDT;
    out->trails_depth_tested_count = ctx->stageTrailsDTCount;
    out->xray_meshes               = ctx->stageXray;
    out->xray_vertex_count         = ctx->stageXrayCount;
    out->glows                     = ctx->stageGlows;
    out->glow_count                = ctx->stageGlowCount;
    out->replay_cues               = ctx->stageCues;
    out->replay_cue_count          = ctx->stageCueCount;
    out->fire_patches              = ctx->stagePatches;
    out->fire_patch_count          = ctx->stagePatchCount;
    out->fire_sprites              = ctx->stageSprites;
    out->fire_sprite_count         = ctx->stageSpriteCount;
}

uint64_t deye_m3_begin_staged(uint64_t host, const DeyeM3FrameConfig *cfg) {
    DYE3Context *ctx = deye_m3_lookup(host);
    if (!ctx || !cfg) return 0;
    DeyeM3DrawParams params;
    m3_assemble_staged(ctx, cfg, &params);
    return deye_m3_begin(host, &params);
}

uint64_t deye_m3_draw_staged(uint64_t host, const DeyeM3FrameConfig *cfg) {
    if (!deye_m3_begin_staged(host, cfg)) return 0;
    return deye_m3_finish(host);
}

// Blood UI and the world renderer both use the default Metal device.
// Its allocation counter also covers a radar-only window with no 3D context.
uint64_t deye_m3_device_bytes(void) {
    static id<MTLDevice> device;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ device = MTLCreateSystemDefaultDevice(); });
    return device.currentAllocatedSize;
}

uint64_t deye_m3_last_timings(uint64_t host, DeyeM3Timings *out_timings) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || !out_timings) return 0;
        out_timings->cpu_encode_ms  = ctx->lastCpuEncodeMs;
        out_timings->gpu_ms         = ctx->lastGpuMs;
        out_timings->gpu_start_ns   = ctx->lastGpuStartNs;
        out_timings->archive_hit    = ctx->program->archiveHit ? 1u : 0u;
        out_timings->pipeline_count = ctx->program->pipelineCount;
        out_timings->hiz_culled = ctx->lastHizCulled;
        out_timings->hiz_tested = ctx->lastHizTested;
        return 1;
    }
}

uint64_t deye_m3_readback_bgra8(uint64_t host, uint8_t *dst_bgra, size_t dst_len,
                                uint32_t *out_w, uint32_t *out_h) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || !dst_bgra) return 0;
        if (ctx->pendingCmd) {
            [ctx->pendingCmd waitUntilCompleted];
            ctx->pendingCmd = nil;
        }
        id<MTLTexture> out = ctx->outputRing[ctx->activeSlot];
        if (!out) return 0;
        uint32_t w = (uint32_t)out.width, h = (uint32_t)out.height;
        size_t needed = (size_t)w * (size_t)h * 4u;
        if (dst_len < needed) return 0;
        id<MTLBuffer> stg = [ctx->program->device newBufferWithLength:needed options:MTLResourceStorageModeShared];
        if (!stg) return 0;
        id<MTLCommandBuffer> cmd = [ctx->queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit copyFromTexture:out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(w, h, 1)
                     toBuffer:stg destinationOffset:0 destinationBytesPerRow:w * 4u destinationBytesPerImage:needed];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.status != MTLCommandBufferStatusCompleted) return 0;
        memcpy(dst_bgra, stg.contents, needed);
        if (out_w) *out_w = w;
        if (out_h) *out_h = h;
        return 1;
    }
}

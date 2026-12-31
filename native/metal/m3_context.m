// Deadeye Metal 3 — Device, Queue, MTLBinaryArchive Disk Cache, Pipelines,
// Samplers, 3-Slot Output Ring + MTLSharedEvent, and TBDR Memoryless Targets.
#define DEYE_M3_INTERNAL 1
#import "m3_types.h"
#import "m3_shaders_common.h"
#import "m3_shaders_world.h"
#import "m3_shaders_fx.h"
#import "m3_shaders_post.h"

#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

@implementation DYE3Mesh
@end

@implementation DYE3MapAssets
@end

@implementation DYE3Program
@end

@implementation DYE3Context
- (void)dealloc {
    free(hizVisScratch);      hizVisScratch = NULL;
    free(stageVisBatches);    stageVisBatches = NULL;
    free(stageVisSkyBatches); stageVisSkyBatches = NULL;
    free(stagePlayers);       stagePlayers = NULL;
    free(stageBones);         stageBones = NULL;
    free(stageProps);         stageProps = NULL;
    free(stageTrails);        stageTrails = NULL;
    free(stageTrailsDT);      stageTrailsDT = NULL;
    free(stageXray);          stageXray = NULL;
    free(stageGlows);         stageGlows = NULL;
    free(stageCues);          stageCues = NULL;
    free(stagePatches);       stagePatches = NULL;
    free(stageSprites);       stageSprites = NULL;
    for (uint32_t i = 0; i < DEYE_M3_NUM_STAGES; i++) {
        free(stageBuckets[i][0]); stageBuckets[i][0] = NULL;
        free(stageBuckets[i][1]); stageBuckets[i][1] = NULL;
    }
    for (uint32_t i = 0; i < 4u; i++) {
        free(skyBuckets[i][0]); skyBuckets[i][0] = NULL;
        free(skyBuckets[i][1]); skyBuckets[i][1] = NULL;
    }
}
@end

static NSMutableDictionary<NSNumber *, DYE3Context *> *gContexts = nil;
static DYE3Program *gSharedProgram = nil;

static NSString *m3_join_chunks(const char * const *chunksA, const char * const *chunksB) {
    NSMutableString *s = [NSMutableString stringWithCapacity:65536];
    if (chunksA) {
        for (size_t i = 0; chunksA[i] != NULL; i++) {
            [s appendString:[NSString stringWithUTF8String:chunksA[i]]];
        }
    }
    if (chunksB) {
        for (size_t i = 0; chunksB[i] != NULL; i++) {
            [s appendString:[NSString stringWithUTF8String:chunksB[i]]];
        }
    }
    return s;
}

static NSURL *m3_archive_url(const char *cacheDir, size_t cacheDirLen) {
    NSString *dir = nil;
    if (cacheDir && cacheDirLen > 0) {
        dir = [[NSString alloc] initWithBytes:cacheDir length:cacheDirLen encoding:NSUTF8StringEncoding];
    }
    if (!dir || dir.length == 0) {
        dir = NSTemporaryDirectory();
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"deadeye-m3-v12.metallib"];
    return [NSURL fileURLWithPath:path];
}

static id<MTLLibrary> m3_try_load_prebuilt_lib(id<MTLDevice> dev, NSURL *archiveURL) {
    NSMutableArray<NSURL *> *candidates = [NSMutableArray arrayWithCapacity:2];
    if (archiveURL) {
        NSString *dir = archiveURL.URLByDeletingLastPathComponent.path;
        if (dir.length > 0) {
            [candidates addObject:[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"deadeye-m3-prebuilt.metallib"]]];
        }
    }
    NSURL *bundleUrl = [[NSBundle mainBundle] URLForResource:@"deadeye-m3" withExtension:@"metallib"];
    if (bundleUrl) [candidates addObject:bundleUrl];

    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSURL *url in candidates) {
        if (![fm fileExistsAtPath:url.path]) continue;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithURL:url error:&err];
        if (!lib) continue;
        // Verify prebuilt library contains all 3 shader modules (world + fx + post).
        if ([lib newFunctionWithName:@"map_opaque"] &&
            [lib newFunctionWithName:@"map_opaque_direct"] &&
            [lib newFunctionWithName:@"map_blend_src_alpha"] &&
            [lib newFunctionWithName:@"cull_and_encode_icb_cut"] &&
            [lib newFunctionWithName:@"hiz_spd_top"] &&
            [lib newFunctionWithName:@"smoke_upsample_composite"] &&
            [lib newFunctionWithName:@"post_exposure_fused"] &&
            [lib newFunctionWithName:@"post_downsample_bloom"] &&
            [lib newFunctionWithName:@"post_present_fragment"]) {
            return lib;
        }
    }
    return nil;
}

typedef enum {
    M3BlendNone = 0,
    M3BlendAlpha,
    M3BlendAdditive,
    M3BlendPremul,
} M3BlendMode;

static void m3_apply_blend(MTLRenderPipelineColorAttachmentDescriptor *att, M3BlendMode mode) {
    if (mode == M3BlendNone) {
        att.blendingEnabled = NO;
        return;
    }
    att.blendingEnabled = YES;
    att.rgbBlendOperation = MTLBlendOperationAdd;
    att.alphaBlendOperation = MTLBlendOperationAdd;
    if (mode == M3BlendAlpha) {
        att.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        att.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        att.sourceAlphaBlendFactor = MTLBlendFactorOne;
        att.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    } else if (mode == M3BlendAdditive) {
        att.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        att.destinationRGBBlendFactor = MTLBlendFactorOne;
        att.sourceAlphaBlendFactor = MTLBlendFactorZero;
        att.destinationAlphaBlendFactor = MTLBlendFactorOne;
    } else { // M3BlendPremul
        att.sourceRGBBlendFactor = MTLBlendFactorOne;
        att.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        att.sourceAlphaBlendFactor = MTLBlendFactorOne;
        att.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    }
}

static id<MTLRenderPipelineState> m3_make_rpso_ex(
    id<MTLDevice> dev, id<MTLLibrary> lib, id<MTLBinaryArchive> archive, BOOL *archiveDirty,
    _Atomic uint32_t *counter, NSString *label, NSString *vsName, NSString *fsName,
    MTLPixelFormat color0, MTLPixelFormat color1, MTLPixelFormat depthFmt,
    NSUInteger samples, BOOL a2c, BOOL alphaToOne, BOOL supportIcb, M3BlendMode blend) {
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.label = label;
    desc.vertexFunction = [lib newFunctionWithName:vsName];
    if (!desc.vertexFunction) {
        NSLog(@"Deadeye M3: missing vertex function %@", vsName);
        return nil;
    }
    if (fsName) {
        desc.fragmentFunction = [lib newFunctionWithName:fsName];
        if (!desc.fragmentFunction) {
            NSLog(@"Deadeye M3: missing fragment function %@", fsName);
            return nil;
        }
    }
    if (color0 != MTLPixelFormatInvalid) {
        desc.colorAttachments[0].pixelFormat = color0;
        m3_apply_blend(desc.colorAttachments[0], blend);
    }
    if (color1 != MTLPixelFormatInvalid) {
        desc.colorAttachments[1].pixelFormat = color1;
        desc.colorAttachments[1].blendingEnabled = NO;
    }
    desc.depthAttachmentPixelFormat = depthFmt;
    desc.rasterSampleCount = samples;
    desc.alphaToCoverageEnabled = a2c;
    desc.alphaToOneEnabled = alphaToOne;
    desc.supportIndirectCommandBuffers = supportIcb;
    if (archive) {
        desc.binaryArchives = @[archive];
    }
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
    if (!pso) {
        NSLog(@"Deadeye M3: failed RPSO %@: %@", label, err);
        return nil;
    }
    if (archive && archiveDirty && *archiveDirty) {
        @synchronized (archive) {
            [archive addRenderPipelineFunctionsWithDescriptor:desc error:nil];
        }
    }
    if (counter) atomic_fetch_add_explicit(counter, 1u, memory_order_relaxed);
    return pso;
}

static id<MTLRenderPipelineState> m3_make_rpso(
    id<MTLDevice> dev, id<MTLLibrary> lib, id<MTLBinaryArchive> archive, BOOL *archiveDirty,
    _Atomic uint32_t *counter, NSString *label, NSString *vsName, NSString *fsName,
    MTLPixelFormat color0, MTLPixelFormat color1, MTLPixelFormat depthFmt,
    NSUInteger samples, BOOL a2c, M3BlendMode blend) {
    return m3_make_rpso_ex(dev, lib, archive, archiveDirty, counter, label, vsName, fsName,
                           color0, color1, depthFmt, samples, a2c, NO, NO, blend);
}

static id<MTLComputePipelineState> m3_make_cpso(
    id<MTLDevice> dev, id<MTLLibrary> lib, id<MTLBinaryArchive> archive, BOOL *archiveDirty,
    _Atomic uint32_t *counter, NSString *fnName) {
    id<MTLFunction> fn = [lib newFunctionWithName:fnName];
    if (!fn) {
        NSLog(@"Deadeye M3: missing compute function %@", fnName);
        return nil;
    }
    MTLComputePipelineDescriptor *desc = [MTLComputePipelineDescriptor new];
    desc.label = fnName;
    desc.computeFunction = fn;
    if (archive) {
        desc.binaryArchives = @[archive];
    }
    NSError *err = nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithDescriptor:desc
                                                                         options:MTLPipelineOptionNone
                                                                      reflection:nil
                                                                           error:&err];
    if (!pso) {
        NSLog(@"Deadeye M3: failed CPSO %@: %@", fnName, err);
        return nil;
    }
    if (archive && archiveDirty && *archiveDirty) {
        @synchronized (archive) {
            [archive addComputePipelineFunctionsWithDescriptor:desc error:nil];
        }
    }
    if (counter) atomic_fetch_add_explicit(counter, 1u, memory_order_relaxed);
    return pso;
}

static id<MTLLibrary> m3_compile_lib(id<MTLDevice> dev, NSString *src, NSString *tag) {
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion3_0;
    if (@available(macOS 15.0, *)) {
        opts.mathMode = MTLMathModeFast;
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        opts.fastMathEnabled = YES;
#pragma clang diagnostic pop
    }
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:opts error:&err];
    if (!lib) {
        NSLog(@"Deadeye M3: failed compiling %@ MSL library: %@", tag, err);
    }
    return lib;
}

static DYE3Program *m3_compile_program(NSURL *archiveURL) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) {
        NSLog(@"Deadeye M3: no Metal device");
        return nil;
    }
    __block id<MTLLibrary> worldLib = nil;
    __block id<MTLLibrary> fxLib    = nil;
    __block id<MTLLibrary> postLib  = nil;

    // Fast path: load precompiled deadeye-m3-prebuilt.metallib / bundle metallib (< 2 ms init!).
    id<MTLLibrary> prebuilt = m3_try_load_prebuilt_lib(dev, archiveURL);
    if (prebuilt) {
        worldLib = prebuilt;
        fxLib = prebuilt;
        postLib = prebuilt;
    } else {
        NSString *worldSrc = m3_join_chunks(kM3ShaderCommonChunks, kM3ShaderWorldChunks);
        NSString *fxSrc    = m3_join_chunks(kM3ShaderFxChunks, NULL);
        NSString *postSrc  = m3_join_chunks(kM3ShaderPostChunks, NULL);

        dispatch_group_t grp = dispatch_group_create();
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        dispatch_group_async(grp, q, ^{ @autoreleasepool { worldLib = m3_compile_lib(dev, worldSrc, @"world"); } });
        dispatch_group_async(grp, q, ^{ @autoreleasepool { fxLib    = m3_compile_lib(dev, fxSrc, @"fx"); } });
        dispatch_group_async(grp, q, ^{ @autoreleasepool { postLib  = m3_compile_lib(dev, postSrc, @"post"); } });
        dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
    }
    if (!worldLib || !fxLib || !postLib) return nil;

    // Load or create MTLBinaryArchive for warm-start PSO caching.
    BOOL loadedFromDisk = NO;
    BOOL archiveDirty = YES;
    id<MTLBinaryArchive> archive = nil;
    if (archiveURL) {
        MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
        if ([[NSFileManager defaultManager] fileExistsAtPath:archiveURL.path]) {
            ad.url = archiveURL;
            NSError *aerr = nil;
            archive = [dev newBinaryArchiveWithDescriptor:ad error:&aerr];
            if (archive) {
                loadedFromDisk = YES;
                archiveDirty = NO;
            }
        }
        if (!archive) {
            ad.url = nil;
            archive = [dev newBinaryArchiveWithDescriptor:ad error:nil];
            archiveDirty = (archive != nil);
        }
    }

    DYE3Program *p = [DYE3Program new];
    p->device = dev;
    p->archiveHit = loadedFromDisk;
    p->pipelineCount = 0;

    const MTLPixelFormat HDR = MTLPixelFormatRGBA16Float;
    const MTLPixelFormat DEPTH = MTLPixelFormatDepth32Float;
    const MTLPixelFormat NORM = MTLPixelFormatRGBA8Unorm;
    const MTLPixelFormat OUT = MTLPixelFormatBGRA8Unorm_sRGB;

    _Atomic uint32_t pipeCount = 0;
    _Atomic uint32_t *pipeCountPtr = &pipeCount;
    BOOL *dirtyPtr = &archiveDirty;
    dispatch_group_t psoGrp = dispatch_group_create();
    dispatch_queue_t psoQ = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);

    // Parallel P-core PSO compilation: disjoint field groups avoid contention.
    for (int m = 0; m < 2; m++) {
        dispatch_group_async(psoGrp, psoQ, ^{
            @autoreleasepool {
                NSUInteger sc = (m == 0) ? 1 : 4;
                p->skyPipe[m] = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                             @"sky", @"sky_vertex", @"sky_fragment", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, M3BlendNone);
                p->skyBlitPipe[m] = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                 @"sky_blit", @"sky_vertex", @"sky_blit_fragment", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, M3BlendNone);
                p->prepassPipe[m][0][0] = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                          @"prepass_opaque", @"map_vertex", @"prepass_opaque", NORM, MTLPixelFormatInvalid, DEPTH, sc, NO, NO, YES, M3BlendNone);
                p->prepassPipe[m][1][0] = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                          @"prepass_mask", @"map_vertex", @"prepass_mask", NORM, MTLPixelFormatInvalid, DEPTH, sc, NO, NO, YES, M3BlendNone);
                p->prepassPipe[m][1][1] = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                          @"prepass_mask_a2c", @"map_vertex", @"prepass_mask", NORM, MTLPixelFormatInvalid, DEPTH, sc, (sc > 1), NO, YES, M3BlendNone);
                p->prepassPipe[m][0][1] = p->prepassPipe[m][0][0];

                p->depthOnlyPipe[m] = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                      @"depth_only_opaque", @"map_vertex", nil,
                                                      MTLPixelFormatInvalid, MTLPixelFormatInvalid, DEPTH, sc, NO, NO, YES, M3BlendNone);

                p->mapPipe[m][0] = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                   @"map_opaque", @"map_vertex", @"map_opaque", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, NO, YES, M3BlendNone);
                p->mapPipe[m][1] = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                   @"map_mask", @"map_vertex", @"map_mask", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, NO, YES, M3BlendNone);
                p->mapPipe[m][2] = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                   @"map_blend", @"map_vertex", @"map_blend_src_alpha", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, NO, YES, M3BlendAlpha);
                p->mapPipe[m][3] = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                   @"map_additive", @"map_vertex", @"map_blend_src_alpha", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, NO, YES, M3BlendAdditive);

                p->playerPipe[m] = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                @"player", @"player_vertex", @"player_fragment", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, M3BlendNone);
                p->playerGroundPipe[m] = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                      @"player_ground", @"player_ground_vertex", @"player_ground_fragment", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, M3BlendAlpha);
                p->propPipe[m] = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                              @"prop", @"prop_vertex", @"prop_fragment", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, M3BlendNone);
                p->viewmodelPipe[m] = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                   @"viewmodel", @"viewmodel_vertex", @"viewmodel_fragment", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, M3BlendNone);
                p->trailPipe[m] = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                               @"trail", @"trail_vertex", @"trail_fragment", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, M3BlendAlpha);
                p->glowPipe[m] = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                              @"glow", @"glow_vertex", @"glow_fragment", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, M3BlendAdditive);
                p->replayPipe[m] = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                @"replay", @"replay_vertex", @"replay_fragment", HDR, MTLPixelFormatInvalid, DEPTH, sc, NO, M3BlendPremul);
            }
        });
    }

    dispatch_group_async(psoGrp, psoQ, ^{
        @autoreleasepool {
            p->mapOpaqueDirectPipe = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                      @"map_opaque_direct", @"map_vertex", @"map_opaque_direct", HDR, MTLPixelFormatInvalid, DEPTH, 4, NO, NO, YES, M3BlendNone);

            // 4x MSAA mask with alpha-to-coverage + alphaToOne (for High TBDR HSR without prepass).
            p->mapMaskA2CPipe = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                @"map_mask_a2c", @"map_vertex", @"map_mask", HDR, MTLPixelFormatInvalid, DEPTH, 4, YES, YES, YES, M3BlendNone);

            // 1x post-opaque transparent, refractive, fire, and X-ray pipelines (depth tested via resolved_depth in shader).
            p->waterPipe = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                           @"water", @"map_vertex", @"water_fragment", HDR, MTLPixelFormatInvalid, MTLPixelFormatInvalid, 1, NO, NO, YES, M3BlendAlpha);
            p->glassPipe = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                           @"glass", @"map_vertex", @"glass_fragment", HDR, MTLPixelFormatInvalid, MTLPixelFormatInvalid, 1, NO, NO, YES, M3BlendAlpha);
            p->effectsPipe = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                             @"effects", @"map_vertex", @"effects_fragment", HDR, MTLPixelFormatInvalid, MTLPixelFormatInvalid, 1, NO, NO, YES, M3BlendAlpha);
            p->effectsAdditivePipe = m3_make_rpso_ex(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                                     @"effects_add", @"map_vertex", @"effects_fragment", HDR, MTLPixelFormatInvalid, MTLPixelFormatInvalid, 1, NO, NO, YES, M3BlendAdditive);
            p->trailDepthPipe = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                             @"trail_dt", @"trail_vertex", @"trail_depth_tested_fragment", HDR, MTLPixelFormatInvalid, MTLPixelFormatInvalid, 1, NO, M3BlendAlpha);
            p->xrayPipe = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                       @"xray", @"trail_vertex", @"trail_xray_fragment", HDR, MTLPixelFormatInvalid, MTLPixelFormatInvalid, 1, NO, M3BlendAlpha);
            p->firePatchPipe = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                            @"fire_patch", @"patch_vertex", @"fire_patch_fragment", HDR, MTLPixelFormatInvalid, MTLPixelFormatInvalid, 1, NO, M3BlendPremul);
            p->fireSpritePipe = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                             @"fire_sprite", @"sprite_vertex", @"fire_sprite_fragment", HDR, MTLPixelFormatInvalid, MTLPixelFormatInvalid, 1, NO, M3BlendPremul);

            // Moving sun shadow casters (depth-only).
            p->shadowPlayerPipe = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                               @"shadow_player", @"shadow_player_vertex", nil, MTLPixelFormatInvalid, MTLPixelFormatInvalid, DEPTH, 1, NO, M3BlendNone);
            p->shadowPropPipe = m3_make_rpso(dev, worldLib, archive, dirtyPtr, pipeCountPtr,
                                             @"shadow_prop", @"shadow_prop_vertex", nil, MTLPixelFormatInvalid, MTLPixelFormatInvalid, DEPTH, 1, NO, M3BlendNone);
        }
    });

    dispatch_group_async(psoGrp, psoQ, ^{
        @autoreleasepool {
            // Compute Resolve, Hi-Z Occlusion Culling, GPU-driven ICB, & Intel XeGTAO.
            p->resolveMsaa4Pipe       = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"resolve_msaa4");
            p->resolve1xPipe          = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"resolve_1x");
            p->hizBuildMip0Msaa4Pipe  = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"hiz_build_mip0_msaa4");
            p->hizBuildMip01xPipe     = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"hiz_build_mip0_1x");
            p->hizBuildMip0Depth1xPipe = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"hiz_build_mip0_depth1x");
            p->hizDownsamplePipe      = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"hiz_downsample");
            p->hizSpdTopPipe          = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"hiz_spd_top");
            p->hizSpdTailPipe         = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"hiz_spd_tail");
            p->hizCullBatchesPipe     = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"hiz_cull_batches");
            p->cullAndEncodeIcbPipe   = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"cull_and_encode_icb_cut");
            p->gtaoMainPipe           = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"gtao_main");
            p->gtaoDenoisePipe        = m3_make_cpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr, @"gtao_denoise");

            // 32^3 Volumetric Smoke Composite (HDR + R32Float smoke_depth MRT).
            p->smokeSinglePipe = m3_make_rpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr,
                                              @"smoke_single", @"smoke_fullscreen_vertex", @"smoke_single_fragment", HDR, MTLPixelFormatR32Float, MTLPixelFormatInvalid, 1, NO, M3BlendNone);
            p->smokeMultiPipe  = m3_make_rpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr,
                                              @"smoke_multi", @"smoke_fullscreen_vertex", @"smoke_multi_fragment", HDR, MTLPixelFormatR32Float, MTLPixelFormatInvalid, 1, NO, M3BlendNone);
            p->smokeSingleHalfPipe = m3_make_rpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr,
                                                  @"smoke_single_half", @"smoke_fullscreen_vertex", @"smoke_single_half_fragment", HDR, MTLPixelFormatRG32Float, MTLPixelFormatInvalid, 1, NO, M3BlendNone);
            p->smokeMultiHalfPipe  = m3_make_rpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr,
                                                  @"smoke_multi_half", @"smoke_fullscreen_vertex", @"smoke_multi_half_fragment", HDR, MTLPixelFormatRG32Float, MTLPixelFormatInvalid, 1, NO, M3BlendNone);
            p->smokeUpsamplePipe   = m3_make_rpso(dev, fxLib, archive, dirtyPtr, pipeCountPtr,
                                                  @"smoke_upsample", @"smoke_fullscreen_vertex", @"smoke_upsample_composite", HDR, MTLPixelFormatR32Float, MTLPixelFormatInvalid, 1, NO, M3BlendNone);
        }
    });

    dispatch_group_async(psoGrp, psoQ, ^{
        @autoreleasepool {
            // Post-processing compute + final present.
            p->postExposureFusedPipe     = m3_make_cpso(dev, postLib, archive, dirtyPtr, pipeCountPtr, @"post_exposure_fused");
            p->postDownsampleQuarterPipe = m3_make_cpso(dev, postLib, archive, dirtyPtr, pipeCountPtr, @"post_downsample_quarter");
            p->postDownsampleBloomPipe   = m3_make_cpso(dev, postLib, archive, dirtyPtr, pipeCountPtr, @"post_downsample_bloom");
            p->postThresholdQuarterPipe  = m3_make_cpso(dev, postLib, archive, dirtyPtr, pipeCountPtr, @"post_threshold_quarter");
            p->postThresholdPipe         = m3_make_cpso(dev, postLib, archive, dirtyPtr, pipeCountPtr, @"post_threshold");
            p->postBlurPipe              = m3_make_cpso(dev, postLib, archive, dirtyPtr, pipeCountPtr, @"post_blur");
            p->postCopyPipe              = m3_make_cpso(dev, postLib, archive, dirtyPtr, pipeCountPtr, @"post_copy");
            p->postCombinePipe           = m3_make_cpso(dev, postLib, archive, dirtyPtr, pipeCountPtr, @"post_combine");
            p->postPresentPipe           = m3_make_rpso(dev, postLib, archive, dirtyPtr, pipeCountPtr,
                                                        @"post_present", @"post_fullscreen_vertex", @"post_present_fragment", OUT, MTLPixelFormatInvalid, MTLPixelFormatInvalid, 1, NO, M3BlendNone);
        }
    });

    dispatch_group_wait(psoGrp, DISPATCH_TIME_FOREVER);
    p->pipelineCount = atomic_load_explicit(pipeCountPtr, memory_order_relaxed);

    // Validate all required pipelines compiled cleanly.
    if (!p->skyPipe[0] || !p->skyPipe[1] || !p->mapPipe[0][0] || !p->mapPipe[1][0] || !p->mapMaskA2CPipe ||
        !p->mapPipe[0][2] || !p->mapPipe[1][2] || !p->mapPipe[0][3] || !p->mapPipe[1][3] ||
        !p->waterPipe || !p->glassPipe || !p->effectsPipe || !p->shadowPlayerPipe ||
        !p->resolveMsaa4Pipe || !p->hizBuildMip0Msaa4Pipe || !p->hizBuildMip0Depth1xPipe ||
        !p->hizSpdTopPipe || !p->hizSpdTailPipe || !p->hizCullBatchesPipe || !p->cullAndEncodeIcbPipe ||
        !p->gtaoMainPipe ||
        !p->smokeSinglePipe || !p->smokeMultiPipe || !p->smokeSingleHalfPipe || !p->smokeMultiHalfPipe ||
        !p->smokeUpsamplePipe || !p->postExposureFusedPipe || !p->postDownsampleQuarterPipe ||
        !p->postDownsampleBloomPipe || !p->postPresentPipe) {
        return nil;
    }

    // Serialize binary archive on cache miss so subsequent launches load in ~10-20 ms.
    if (archive && archiveDirty && archiveURL) {
        NSError *serErr = nil;
        if (![archive serializeToURL:archiveURL error:&serErr]) {
            NSLog(@"Deadeye M3: binary archive save skipped: %@", serErr);
        }
    }

    // Depth-stencil states (reversed-Z: near=1.0, far=0.0).
    MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
    ds.depthCompareFunction = MTLCompareFunctionGreaterEqual;
    ds.depthWriteEnabled = YES;
    p->dsReversedGreaterWrite = [dev newDepthStencilStateWithDescriptor:ds];

    ds.depthCompareFunction = MTLCompareFunctionEqual;
    ds.depthWriteEnabled = NO;
    p->dsReversedEqualNoWrite = [dev newDepthStencilStateWithDescriptor:ds];
    p->dsReversedZeroEqualNoWrite = p->dsReversedEqualNoWrite;

    ds.depthCompareFunction = MTLCompareFunctionGreaterEqual;
    ds.depthWriteEnabled = NO;
    p->dsReversedGreaterNoWrite = [dev newDepthStencilStateWithDescriptor:ds];

    ds.depthCompareFunction = MTLCompareFunctionLess;
    ds.depthWriteEnabled = YES;
    p->dsShadowLessWrite = [dev newDepthStencilStateWithDescriptor:ds];

    ds.depthCompareFunction = MTLCompareFunctionAlways;
    ds.depthWriteEnabled = NO;
    p->dsNone = [dev newDepthStencilStateWithDescriptor:ds];

    // Samplers (aniso 4, 8, 16; linear clamp; linear repeat; shadow compare).
    const NSUInteger anisos[3] = {4, 8, 16};
    for (int i = 0; i < 3; i++) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.mipFilter = MTLSamplerMipFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeRepeat;
        sd.tAddressMode = MTLSamplerAddressModeRepeat;
        sd.rAddressMode = MTLSamplerAddressModeRepeat;
        sd.maxAnisotropy = anisos[i];
        sd.supportArgumentBuffers = YES;
        p->matSampler[i] = [dev newSamplerStateWithDescriptor:sd];
    }
    {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.mipFilter = MTLSamplerMipFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.rAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = YES;
        p->clampLinearSampler = [dev newSamplerStateWithDescriptor:sd];

        sd.sAddressMode = MTLSamplerAddressModeRepeat;
        sd.tAddressMode = MTLSamplerAddressModeRepeat;
        sd.rAddressMode = MTLSamplerAddressModeRepeat;
        sd.supportArgumentBuffers = YES;
        p->repeatLinearSampler = [dev newSamplerStateWithDescriptor:sd];
    }
    {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.mipFilter = MTLSamplerMipFilterNotMipmapped;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.compareFunction = MTLCompareFunctionLessEqual;
        sd.supportArgumentBuffers = YES;
        p->shadowCompareSampler = [dev newSamplerStateWithDescriptor:sd];
    }
    return p;
}

static DYE3Program *m3_shared_program(const char *cacheDir, size_t cacheDirLen) {
    NSURL *url = m3_archive_url(cacheDir, cacheDirLen);
    @synchronized (DYE3Program.class) {
        if (!gSharedProgram) {
            gSharedProgram = m3_compile_program(url);
        }
        return gSharedProgram;
    }
}

uint32_t deye_m3_quality_shader_flags(uint32_t quality) {
    switch (quality) {
        case DEYE_M3_QUALITY_LOW:
            return 0u;
        case DEYE_M3_QUALITY_MEDIUM:
            return DEYE_M3_Q_AO | DEYE_M3_Q_SPECULAR_AO | DEYE_M3_Q_FOLIAGE_SSS |
                   DEYE_M3_Q_WETNESS | DEYE_M3_Q_WATER | DEYE_M3_Q_GLASS |
                   DEYE_M3_Q_PARALLAX | DEYE_M3_Q_INDOOR_CUBEMAPS | DEYE_M3_Q_DETAIL_TEX;
        case DEYE_M3_QUALITY_HIGH:
            return DEYE_M3_Q_AO | DEYE_M3_Q_SPECULAR_AO | DEYE_M3_Q_FOLIAGE_SSS |
                   DEYE_M3_Q_WETNESS | DEYE_M3_Q_WATER | DEYE_M3_Q_GLASS |
                   DEYE_M3_Q_A2C | DEYE_M3_Q_PARALLAX | DEYE_M3_Q_INDOOR_CUBEMAPS |
                   DEYE_M3_Q_INDOOR_LIGHTS | DEYE_M3_Q_DETAIL_TEX;
        default: // ULTRA
            return DEYE_M3_Q_AO | DEYE_M3_Q_AO_MULTI_BOUNCE | DEYE_M3_Q_SPECULAR_AO |
                   DEYE_M3_Q_FOLIAGE_SSS | DEYE_M3_Q_WETNESS | DEYE_M3_Q_WATER |
                   DEYE_M3_Q_GLASS | DEYE_M3_Q_A2C | DEYE_M3_Q_PARALLAX |
                   DEYE_M3_Q_INDOOR_CUBEMAPS | DEYE_M3_Q_INDOOR_LIGHTS | DEYE_M3_Q_DETAIL_TEX;
    }
}

static id<MTLTexture> m3_tex2d(id<MTLDevice> dev, uint32_t w, uint32_t h, MTLPixelFormat fmt,
                               NSUInteger samples, MTLStorageMode storage, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w > 0 ? w : 1
                                                                                 height:h > 0 ? h : 1
                                                                              mipmapped:NO];
    td.textureType = (samples > 1) ? MTLTextureType2DMultisample : MTLTextureType2D;
    td.sampleCount = samples;
    td.storageMode = storage;
    td.usage = usage;
    return [dev newTextureWithDescriptor:td];
}

BOOL deye_m3_ensure_targets(DYE3Context *ctx, uint32_t w, uint32_t h, uint32_t quality, BOOL needSkybox, BOOL needShadow) {
    if (!ctx || !w || !h || w > 4096 || h > 4096) return NO;
    id<MTLDevice> dev = ctx->program->device;
    const NSUInteger samples = (quality >= DEYE_M3_QUALITY_HIGH) ? 4 : 1;
    // Use half-res AO on Medium or Retina (>1920x1200) so 2880x1800 runs AO at full logical 1440x900 (4x faster).
    const BOOL halfResAo = (quality == DEYE_M3_QUALITY_MEDIUM) || (w > 1920u || h > 1200u);
    const uint32_t aoW = halfResAo ? (w / 2 > 0 ? w / 2 : 1) : w;
    const uint32_t aoH = halfResAo ? (h / 2 > 0 ? h / 2 : 1) : h;

    const BOOL sizeOrQualityChanged = (ctx->targetW != w || ctx->targetH != h || ctx->targetQuality != quality || !ctx->sceneResolved);
    if (sizeOrQualityChanged) {
        // Wait for any in-flight work before reallocating shared ring targets.
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
            if (ctx->slotCmd[i]) {
                [ctx->slotCmd[i] waitUntilCompleted];
                ctx->slotCmd[i] = nil;
            }
        }
        ctx->pendingCmd = nil;
        ctx->targetW = w;
        ctx->targetH = h;
        ctx->targetQuality = quality;

        // 3-slot BGRA8Unorm_sRGB output ring (zero per-frame texture alloc!).
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
            ctx->outputRing[i] = m3_tex2d(dev, w, h, MTLPixelFormatBGRA8Unorm_sRGB, 1,
                                          MTLStorageModePrivate,
                                          MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            ctx->slotFence[i] = 0;
            if (!ctx->outputRing[i]) return NO;
        }
        ctx->currentSlot = 0;
        ctx->activeSlot = 0;

        // TBDR Memoryless 4x MSAA HDR color & sky depth (0 bytes DRAM!).
        if (samples > 1) {
            ctx->hdrMsaa = m3_tex2d(dev, w, h, MTLPixelFormatRGBA16Float, samples,
                                    MTLStorageModeMemoryless, MTLTextureUsageRenderTarget);
            ctx->skyDepthMsaa = m3_tex2d(dev, w, h, MTLPixelFormatDepth32Float, samples,
                                         MTLStorageModeMemoryless, MTLTextureUsageRenderTarget);
        } else {
            ctx->hdrMsaa = nil;
            ctx->skyDepthMsaa = m3_tex2d(dev, w, h, MTLPixelFormatDepth32Float, 1,
                                         MTLStorageModeMemoryless, MTLTextureUsageRenderTarget);
        }

        // Depth target (Private for prepass/1x) and optional prepass normal/AO targets.
        // High (4x MSAA without prepass) renders depth in MTLStorageModeMemoryless SRAM and
        // resolves 1x directly to hizDepth1x via hardware MTLMultisampleDepthResolveFilter!
        const BOOL allocPrepass = (quality == DEYE_M3_QUALITY_MEDIUM || quality == DEYE_M3_QUALITY_ULTRA);
        if (allocPrepass || samples == 1) {
            ctx->msaaDepth = m3_tex2d(dev, w, h, MTLPixelFormatDepth32Float, samples,
                                      MTLStorageModePrivate,
                                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        } else {
            ctx->msaaDepth = nil;
        }
        if (allocPrepass) {
            ctx->msaaNormal = m3_tex2d(dev, w, h, MTLPixelFormatRGBA8Unorm, samples,
                                       MTLStorageModePrivate,
                                       MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        } else {
            ctx->msaaNormal = nil;
        }

        const MTLTextureUsage rwUsage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const MTLTextureUsage rtReadUsage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        const MTLTextureUsage rtRwUsage = rtReadUsage | MTLTextureUsageShaderWrite;

        if (allocPrepass) {
            ctx->resolvedNormal = m3_tex2d(dev, w, h, MTLPixelFormatRGBA16Float, 1, MTLStorageModePrivate, rwUsage);
            ctx->aoRaw          = m3_tex2d(dev, aoW, aoH, MTLPixelFormatRGBA16Float, 1, MTLStorageModePrivate, rwUsage);
            ctx->aoDenoised     = m3_tex2d(dev, aoW, aoH, MTLPixelFormatRGBA16Float, 1, MTLStorageModePrivate, rwUsage);
        } else {
            ctx->resolvedNormal = nil;
            ctx->aoRaw          = nil;
            ctx->aoDenoised     = nil;
        }
        ctx->sceneResolved  = m3_tex2d(dev, w, h, MTLPixelFormatRGBA16Float, 1, MTLStorageModePrivate, rtReadUsage);
        ctx->sceneScratch   = m3_tex2d(dev, w, h, MTLPixelFormatRGBA16Float, 1, MTLStorageModePrivate, rtReadUsage);
        ctx->smokeDepth     = m3_tex2d(dev, w, h, MTLPixelFormatR32Float, 1, MTLStorageModePrivate, rtReadUsage);
        if (w > 1280u || h > 720u) {
            ctx->smokeHalfW = (w + 1u) / 2u;
            ctx->smokeHalfH = (h + 1u) / 2u;
            ctx->smokeHalfColor = m3_tex2d(dev, ctx->smokeHalfW, ctx->smokeHalfH, MTLPixelFormatRGBA16Float, 1, MTLStorageModePrivate, rtReadUsage);
            ctx->smokeHalfDepth = m3_tex2d(dev, ctx->smokeHalfW, ctx->smokeHalfH, MTLPixelFormatRG32Float, 1, MTLStorageModePrivate, rtReadUsage);
        } else {
            ctx->smokeHalfW = 0;
            ctx->smokeHalfH = 0;
            ctx->smokeHalfColor = nil;
            ctx->smokeHalfDepth = nil;
        }
        ctx->skyBg          = nil;
        ctx->skyDepthHalf   = nil;
        ctx->movingShadowDepth = nil;
        ctx->movingShadowSize  = 0u;

        // Post-processing exposure (1x1) & 4-level bloom pyramid (RG11B10Float on Apple7+ = 2x less BW).
        if (!ctx->postExposure) {
            ctx->postExposure = m3_tex2d(dev, 1, 1, MTLPixelFormatRGBA16Float, 1, MTLStorageModePrivate, rtRwUsage);
        }
        MTLPixelFormat bloomFmt = [dev supportsFamily:MTLGPUFamilyApple7]
            ? MTLPixelFormatRG11B10Float
            : MTLPixelFormatRGBA16Float;
        uint32_t bw = (w / 4 > 0) ? (w / 4) : 1;
        uint32_t bh = (h / 4 > 0) ? (h / 4) : 1;
        for (int i = 0; i < 4; i++) {
            ctx->bloomW[i] = bw;
            ctx->bloomH[i] = bh;
            ctx->bloomLevel[i]   = m3_tex2d(dev, bw, bh, bloomFmt, 1, MTLStorageModePrivate, rwUsage);
            ctx->bloomScratch[i] = m3_tex2d(dev, bw, bh, bloomFmt, 1, MTLStorageModePrivate, rwUsage);
            bw = (bw / 2 > 0) ? (bw / 2) : 1;
            bh = (bh / 2 > 0) ? (bh / 2) : 1;
        }

        // Reversed-Z Hi-Z min-depth pyramid (power-of-two <= half-res, R32Float).
        uint32_t hw = 1u, hh = 1u;
        while ((hw << 1u) <= (w / 2u) && hw < 1024u) hw <<= 1u;
        while ((hh << 1u) <= (h / 2u) && hh < 1024u) hh <<= 1u;
        uint32_t mips = 1u;
        uint32_t tmp = (hw > hh) ? hw : hh;
        while (tmp > 1u && mips < 12u) { tmp >>= 1u; mips++; }
        MTLTextureDescriptor *htd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                       width:hw height:hh mipmapped:YES];
        htd.mipmapLevelCount = mips;
        htd.storageMode = MTLStorageModePrivate;
        htd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        ctx->hizPyramid = [dev newTextureWithDescriptor:htd];
        ctx->hizDepth1x = (samples > 1)
            ? m3_tex2d(dev, w, h, MTLPixelFormatDepth32Float, 1, MTLStorageModePrivate,
                       MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)
            : nil;
        ctx->hizW = hw;
        ctx->hizH = hh;
        ctx->hizMipCount = ctx->hizPyramid ? mips : 0u;
        ctx->hizValid = NO;
        for (uint32_t m = 0; m < 12u; m++) {
            if (ctx->hizPyramid && m < mips) {
                ctx->hizMipViews[m] = [ctx->hizPyramid newTextureViewWithPixelFormat:MTLPixelFormatR32Float
                                                                        textureType:MTLTextureType2D
                                                                             levels:NSMakeRange(m, 1)
                                                                             slices:NSMakeRange(0, 1)];
            } else {
                ctx->hizMipViews[m] = nil;
            }
        }
    }

    const BOOL halfSky = (w > 1280u || h > 720u);
    const uint32_t skyW = halfSky ? ((w + 1u) / 2u) : w;
    const uint32_t skyH = halfSky ? ((h + 1u) / 2u) : h;
    if (needSkybox && (!ctx->skyBg || ctx->skyBg.width != skyW || ctx->skyBg.height != skyH)) {
        ctx->skyBg = m3_tex2d(dev, skyW, skyH, MTLPixelFormatRGBA16Float, 1, MTLStorageModePrivate,
                              MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        if (halfSky) {
            ctx->skyDepthHalf = m3_tex2d(dev, skyW, skyH, MTLPixelFormatDepth32Float, 1,
                                         MTLStorageModeMemoryless, MTLTextureUsageRenderTarget);
        } else {
            ctx->skyDepthHalf = nil;
        }
    }

    const uint32_t qualityShadow = (quality == DEYE_M3_QUALITY_ULTRA ? 2048u : (quality == DEYE_M3_QUALITY_HIGH ? 1536u : (quality == DEYE_M3_QUALITY_MEDIUM ? 1536u : 1024u)));
    const uint32_t desiredShadow = needShadow
        ? qualityShadow
        : (ctx->movingShadowSize > 1u ? ctx->movingShadowSize : 1u);
    if (!ctx->movingShadowDepth || ctx->movingShadowSize != desiredShadow) {
        ctx->movingShadowSize = desiredShadow;
        ctx->movingShadowDepth = m3_tex2d(dev, desiredShadow, desiredShadow, MTLPixelFormatDepth32Float, 1,
                                          MTLStorageModePrivate,
                                          MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    }
    return ctx->sceneResolved != nil && (ctx->msaaDepth != nil || ctx->skyDepthMsaa != nil);
}

DYE3Context *deye_m3_lookup(uint64_t host) {
    if (!host) return nil;
    @synchronized ([DYE3Context class]) {
        return gContexts ? gContexts[@(host)] : nil;
    }
}

// Only advise pages intersecting a selected asset, never the whole VM pack.
// The caller owns the mapping and decodes it regardless of the hint's result.
void deye_m3_prefetch(const uint8_t *data, size_t len) {
    const size_t page = (size_t)getpagesize();
    const size_t chunk = 8u * 1024u * 1024u;
    if (!data || !len || len > 256u * 1024u * 1024u || !page || chunk % page) return;
    uintptr_t base = (uintptr_t)data;
    const size_t prefix = base % page;
    base -= prefix;
    size_t remaining = ((prefix + len + page - 1) / page) * page;
    while (remaining) {
        size_t n = remaining < chunk ? remaining : chunk;
        if (madvise((void *)base, n, MADV_WILLNEED) != 0) break;
        base += n;
        remaining -= n;
    }
}

// Empty label starts a span. All labels are fixed byte literals in render3d.
// The upload worker and parallel decode tasks use the same host clock.
uint64_t deye_m3_map_stage(uint64_t start_ns, const uint8_t *label, size_t len) {
    static dispatch_once_t once;
    static BOOL enabled;
    dispatch_once(&once, ^{
        const char *flag = getenv("DEADEYE_METAL_UPLOADS");
        enabled = flag && !strcmp(flag, "1");
    });
    if (!enabled) return 0;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (start_ns && label && len && len <= 48) {
        fprintf(stderr, "DEADEYE_MAP_STAGE {\"stage\":\"%.*s\",\"start_ns\":%llu,\"end_ns\":%llu}\n",
                (int)len, (const char *)label, (unsigned long long)start_ns, (unsigned long long)now);
    }
    return now;
}

void deye_m3_warm(const char *cache_dir, size_t cache_dir_len) {
    @autoreleasepool {
        NSString *copy = (cache_dir && cache_dir_len > 0)
            ? [[NSString alloc] initWithBytes:cache_dir length:cache_dir_len encoding:NSUTF8StringEncoding]
            : nil;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                const char *utf8 = copy ? copy.UTF8String : NULL;
                (void)m3_shared_program(utf8, utf8 ? strlen(utf8) : 0);
            }
        });
    }
}

uint64_t deye_m3_create(uint64_t host, const char *cache_dir, size_t cache_dir_len) {
    @autoreleasepool {
        if (!host) return 0;
        DYE3Program *prog = m3_shared_program(cache_dir, cache_dir_len);
        if (!prog) return 0;
        DYE3Context *ctx = [DYE3Context new];
        ctx->program = prog;
        ctx->queue = [prog->device newCommandQueue];
        ctx->ringEvent = [prog->device newSharedEvent];
        ctx->nextFence = 0;
        if (!ctx->queue || !ctx->ringEvent) return 0;
        ctx->skinnedMeshes = [NSMutableDictionary new];
        ctx->propMeshes = [NSMutableDictionary new];
        ctx->mapCache = [NSMutableDictionary new];
        ctx->tex2dObjs = [NSMutableArray new];
        ctx->sharedTexObjs = [NSMutableArray new];
        ctx->texHeaps = [NSMutableArray new];
        ctx->tex2dStandalone = [NSMutableArray new];
        ctx->parallaxCubeObjs = [NSMutableArray new];
        ctx->uploadStaging = [NSMutableArray new];
        ctx->uploadStagingBytes = 0;
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
            ctx->tex2dTableDirty[i] = YES;
            ctx->retiredTex[i] = [NSMutableArray new];
            ctx->hizStatsBuf[i] = [prog->device newBufferWithLength:16 options:MTLResourceStorageModeShared];
            if (!ctx->hizStatsBuf[i]) return 0;
        }
        ctx->parallaxTableDirty = YES;
        ctx->defZeroBuf = [prog->device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        if (!ctx->defZeroBuf.contents || !deye_m3_make_defaults(ctx)) return 0;
        memset(ctx->defZeroBuf.contents, 0, 256);
        @synchronized ([DYE3Context class]) {
            if (!gContexts) gContexts = [NSMutableDictionary new];
            gContexts[@(host)] = ctx;
        }
        return 1;
    }
}

static size_t m3_estimate_map_vram(DYE3Context *ctx) {
    size_t total = 0;
    if (ctx->geomBuf) total += ctx->geomBuf.allocatedSize;
    if (ctx->slotsBuf) total += ctx->slotsBuf.allocatedSize;
    if (ctx->materialsBuf) total += ctx->materialsBuf.allocatedSize;
    if (ctx->probeVolsBuf) total += ctx->probeVolsBuf.allocatedSize;
    if (ctx->envMapsBuf) total += ctx->envMapsBuf.allocatedSize;
    if (ctx->indoorLightsBuf) total += ctx->indoorLightsBuf.allocatedSize;
    if (ctx->slotListsBuf) total += ctx->slotListsBuf.allocatedSize;
    if (ctx->batchesBuf) total += ctx->batchesBuf.allocatedSize;
    if (ctx->batchBoundsBuf) total += ctx->batchBoundsBuf.allocatedSize;
    if (ctx->mapOrderBuf) total += ctx->mapOrderBuf.allocatedSize;
    for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
        total += ctx->mapIcb[i].allocatedSize + ctx->mapIcbArgBuf[i].allocatedSize;
    }
    for (id<MTLHeap> h in ctx->texHeaps) total += h.size;
    for (id<MTLTexture> t in ctx->tex2dStandalone) total += t.allocatedSize;
    for (id<MTLTexture> t in ctx->parallaxCubeObjs) total += t.allocatedSize;
    if (ctx->skyCube) total += ctx->skyCube.allocatedSize;
    if (ctx->envCubeArray) total += ctx->envCubeArray.allocatedSize;
    if (ctx->probeIrradiance3D) total += ctx->probeIrradiance3D.allocatedSize;
    if (ctx->probeShadows3D) total += ctx->probeShadows3D.allocatedSize;
    if (ctx->lut3D) total += ctx->lut3D.allocatedSize;
    return total;
}

static void m3_trim_map_cache(DYE3Context *ctx, uint64_t budget, uint64_t keep) {
    while (ctx->mapCache.count) {
        uint64_t bytes = 0, oldest = UINT64_MAX;
        NSNumber *victim = nil;
        for (NSNumber *key in ctx->mapCache) {
            DYE3MapAssets *map = ctx->mapCache[key];
            bytes += map->estimatedVramBytes;
            if (key.unsignedLongLongValue != keep && map->lastUsedSeq < oldest) {
                oldest = map->lastUsedSeq;
                victim = key;
            }
        }
        if (!victim || (ctx->mapCache.count <= 3 && bytes <= budget)) break;
        [ctx->mapCache removeObjectForKey:victim];
    }
}

// On a miss, reserve the incoming pack size before upload. After upload use
// the actual map allocation, including heap padding and shared-pack textures.
// Only inactive maps are candidates. Zero any evicted keys in the CPU mirror.
void deye_m3_trim_cached_maps(uint64_t host, uint64_t budget, uint64_t incoming,
                              uint64_t *keys, size_t count) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return;
        for (NSNumber *key in ctx->mapCache.allKeys) {
            size_t i = 0;
            while (i < count && keys[i] != key.unsignedLongLongValue) i++;
            if (i == count) [ctx->mapCache removeObjectForKey:key];
        }
        if (!incoming) incoming = m3_estimate_map_vram(ctx);
        m3_trim_map_cache(ctx, budget > incoming ? budget - incoming : 0, 0);
        for (size_t i = 0; i < count; i++) {
            if (!ctx->mapCache[@(keys[i])]) keys[i] = 0;
        }
    }
}

void deye_m3_cache_current_map(uint64_t host, uint64_t map_key) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || map_key == 0 || !ctx->geomBuf) return;
        deye_m3_flush_uploads(ctx, YES);

        DYE3MapAssets *a = [DYE3MapAssets new];
        a->mapKey = map_key;
        a->lastUsedSeq = ++ctx->mapCacheSeq;
        a->estimatedVramBytes = m3_estimate_map_vram(ctx);
        a->maxTexDimUsed = ctx->maxTexDim;
        a->geomBuf = ctx->geomBuf;
        a->slotsBuf = ctx->slotsBuf;
        a->materialsBuf = ctx->materialsBuf;
        a->probeVolsBuf = ctx->probeVolsBuf;
        a->envMapsBuf = ctx->envMapsBuf;
        a->indoorLightsBuf = ctx->indoorLightsBuf;
        a->slotListsBuf = ctx->slotListsBuf;
        a->batchesBuf = ctx->batchesBuf;
        a->batchBoundsBuf = ctx->batchBoundsBuf;
        a->mapOrderBuf = ctx->mapOrderBuf;
        memcpy(a->mapStageOffset, ctx->mapStageOffset, sizeof(a->mapStageOffset));
        memcpy(a->mapStageCount, ctx->mapStageCount, sizeof(a->mapStageCount));
        a->mapOrderTotal = ctx->mapOrderTotal;
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
            a->mapIcb[i] = ctx->mapIcb[i];
            a->mapIcbArgBuf[i] = ctx->mapIcbArgBuf[i];
        }
        a->batchData = ctx->batchData;
        a->batchCount = ctx->batchCount;
        a->batchBoundsCount = ctx->batchBoundsCount;
        a->tex2dObjs = [ctx->tex2dObjs mutableCopy];
        a->texHeaps = [ctx->texHeaps mutableCopy];
        a->tex2dStandalone = [ctx->tex2dStandalone mutableCopy];
        a->tex2dCapacity = ctx->tex2dCapacity;
        a->parallaxCubeObjs = [ctx->parallaxCubeObjs mutableCopy];
        a->skyCube = ctx->skyCube;
        a->envCubeArray = ctx->envCubeArray;
        a->probeIrradiance3D = ctx->probeIrradiance3D;
        a->probeShadows3D = ctx->probeShadows3D;
        a->lut3D = ctx->lut3D;

        ctx->mapCache[@(map_key)] = a;

        // Keep the just-stashed map available for immediate reactivation.
        m3_trim_map_cache(ctx, (uint64_t)6 * 1024 * 1024 * 1024, map_key);
    }
}

uint64_t deye_m3_activate_cached_map(uint64_t host, uint64_t map_key) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx || map_key == 0) return 0;
        DYE3MapAssets *a = ctx->mapCache[@(map_key)];
        if (!a || a->maxTexDimUsed != ctx->maxTexDim) return 0;
        // A cached Blood world may skip CPU visibility entirely. Refuse a
        // partial snapshot before replacing any of the active map's resources.
        if (a->batchCount && (!a->batchesBuf || !a->batchData.bytes ||
            a->batchData.length / sizeof(DeyeM3DrawBatch) != a->batchCount)) return 0;
        if (a->mapOrderTotal) {
            if (!a->mapOrderBuf || !a->batchBoundsBuf || a->batchBoundsCount != a->batchCount ||
                a->mapOrderTotal > a->batchCount) return 0;
            for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
                if (!a->mapIcb[i] || !a->mapIcbArgBuf[i]) return 0;
            }
        }

        deye_m3_flush_uploads(ctx, YES);
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
            if (ctx->slotCmd[i]) {
                [ctx->slotCmd[i] waitUntilCompleted];
                ctx->slotCmd[i] = nil;
            }
            [ctx->retiredTex[i] removeAllObjects];
        }
        ctx->pendingCmd = nil;

        ctx->geomBuf = a->geomBuf;
        ctx->slotsBuf = a->slotsBuf;
        ctx->materialsBuf = a->materialsBuf;
        ctx->probeVolsBuf = a->probeVolsBuf;
        ctx->envMapsBuf = a->envMapsBuf;
        ctx->indoorLightsBuf = a->indoorLightsBuf;
        ctx->slotListsBuf = a->slotListsBuf;
        ctx->batchesBuf = a->batchesBuf;
        ctx->batchBoundsBuf = a->batchBoundsBuf;
        ctx->mapOrderBuf = a->mapOrderBuf;
        memcpy(ctx->mapStageOffset, a->mapStageOffset, sizeof(ctx->mapStageOffset));
        memcpy(ctx->mapStageCount, a->mapStageCount, sizeof(ctx->mapStageCount));
        ctx->mapOrderTotal = a->mapOrderTotal;
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
            ctx->mapIcb[i] = a->mapIcb[i];
            ctx->mapIcbArgBuf[i] = a->mapIcbArgBuf[i];
        }
        ctx->batchData = a->batchData;
        ctx->batches = ctx->batchData.bytes;
        ctx->batchCount = a->batchCount;
        ctx->batchBoundsCount = a->batchBoundsCount;
        ctx->tex2dObjs = [a->tex2dObjs mutableCopy];
        ctx->texHeaps = [a->texHeaps mutableCopy];
        ctx->tex2dStandalone = [a->tex2dStandalone mutableCopy];
        ctx->tex2dCapacity = a->tex2dCapacity;
        ctx->parallaxCubeObjs = [a->parallaxCubeObjs mutableCopy];
        ctx->skyCube = a->skyCube;
        ctx->envCubeArray = a->envCubeArray;
        ctx->probeIrradiance3D = a->probeIrradiance3D;
        ctx->probeShadows3D = a->probeShadows3D;
        ctx->lut3D = a->lut3D;
        ctx->hizValid = NO;
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) ctx->tex2dTableDirty[i] = YES;
        ctx->parallaxTableDirty = YES;
        a->lastUsedSeq = ++ctx->mapCacheSeq;
        return 1;
    }
}

void deye_m3_reset_map(uint64_t host) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (!ctx) return;
        deye_m3_flush_uploads(ctx, YES);
        for (uint32_t i = 0; i < 4u; i++) {
            ctx->noCopyPtr[i] = NULL;
            ctx->noCopyLen[i] = 0;
            ctx->noCopyBase[i] = 0;
            ctx->noCopyBuf[i] = nil;
        }
        ctx->noCopyCount = 0;
        ctx->zeroCopyUpload = NO;
        for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
            if (ctx->slotCmd[i]) {
                [ctx->slotCmd[i] waitUntilCompleted];
                ctx->slotCmd[i] = nil;
            }
            [ctx->retiredTex[i] removeAllObjects];
            ctx->tex2dTable[i] = nil;
            ctx->tex2dTableDirty[i] = YES;
        }
        ctx->pendingCmd = nil;
        ctx->geomBuf = nil;
        ctx->slotsBuf = nil;
        ctx->materialsBuf = nil;
        ctx->probeVolsBuf = nil;
        ctx->envMapsBuf = nil;
        ctx->indoorLightsBuf = nil;
        ctx->slotListsBuf = nil;
        ctx->batchesBuf = nil;
        deye_m3_clear_batch_bounds(ctx);
        ctx->batches = NULL;
        ctx->batchData = nil;
        ctx->batchCount = 0;
        ctx->stageVisBatchCount = 0;
        ctx->stageVisSkyBatchCount = 0;
        ctx->stagePlayerCount = 0;
        ctx->stageBoneCount = 0;
        ctx->stagePropCount = 0;
        ctx->stageTrailCount = 0;
        ctx->stageTrailsDTCount = 0;
        ctx->stageXrayCount = 0;
        ctx->stageGlowCount = 0;
        ctx->stageCueCount = 0;
        ctx->stagePatchCount = 0;
        ctx->stageSpriteCount = 0;
        // Allocate fresh arrays so cached DYE3MapAssets snapshots remain untouched!
        ctx->tex2dObjs = [NSMutableArray new];
        ctx->tex2dStandalone = [NSMutableArray new];
        ctx->texHeaps = [NSMutableArray new];
        ctx->tex2dCapacity = 0;
        ctx->parallaxCubeObjs = [NSMutableArray new];
        ctx->parallaxCubeTable = nil;
        ctx->parallaxTableDirty = YES;
        ctx->skyCube = nil;
        ctx->envCubeArray = nil;
        ctx->probeIrradiance3D = nil;
        ctx->probeShadows3D = nil;
        ctx->lut3D = nil;
        // Reset also runs on failed uploads. Leave the resource tables dirty
        // and allocate only the slot a future frame actually needs.
    }
}

void deye_m3_release(uint64_t host) {
    @autoreleasepool {
        DYE3Context *ctx = deye_m3_lookup(host);
        if (ctx) {
            deye_m3_flush_uploads(ctx, YES);
            for (uint32_t i = 0; i < 4u; i++) ctx->noCopyBuf[i] = nil;
            ctx->noCopyCount = 0;
            ctx->zeroCopyUpload = NO;
            for (uint32_t i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
                if (ctx->slotCmd[i]) {
                    [ctx->slotCmd[i] waitUntilCompleted];
                    ctx->slotCmd[i] = nil;
                }
                [ctx->retiredTex[i] removeAllObjects];
            }
            [ctx->mapCache removeAllObjects];
            [ctx->sharedTexObjs removeAllObjects];
            ctx->pendingCmd = nil;
        }
        @synchronized ([DYE3Context class]) {
            [gContexts removeObjectForKey:@(host)];
        }
    }
}

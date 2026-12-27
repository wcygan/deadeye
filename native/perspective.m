// Metal command encoding only. Blood owns projection, materials, scene data,
// camera controls and the decision to display a frame. Only immutable
// pipeline state is shared with an optional background compilation.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

@interface DYEProgram : NSObject {
@public
    id<MTLDevice> device;
    id<MTLRenderPipelineState> world, objects, light, shadow;
    id<MTLDepthStencilState> test;
}
@end
@implementation DYEProgram
@end

@interface DYEPass : NSObject {
@public
    DYEProgram *program;
    id<MTLCommandQueue> queue;
    id<MTLBuffer> vertices, indices, dynamic;
    id<MTLTexture> surface, depth, displayed, sunlight;
}
@end
@implementation DYEPass
@end

static NSMutableDictionary<NSNumber *, DYEPass *> *passes;

static id<MTLRenderPipelineState> pipeline(id<MTLDevice> device, id<MTLLibrary> lib,
                                         NSString *vertex, NSString *fragment, BOOL geometry) {
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:vertex];
    if (fragment) {
        desc.fragmentFunction = [lib newFunctionWithName:fragment];
        if (!desc.fragmentFunction) return nil;
        desc.colorAttachments[0].pixelFormat = geometry ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm_sRGB;
    }
    if (!desc.vertexFunction) return nil;
    if (geometry) desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    NSError *error = nil;
    id<MTLRenderPipelineState> p = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!p) NSLog(@"Deadeye could not prepare %@. %@", vertex, error);
    return p;
}

static DYEProgram *compile(NSString *text) {
    DYEProgram *p = [DYEProgram new];
    p->device = MTLCreateSystemDefaultDevice();
    if (!p->device) return nil;
    NSError *error = nil;
    id<MTLLibrary> lib = [p->device newLibraryWithSource:text options:nil error:&error];
    if (!lib) { NSLog(@"Deadeye could not compile perspective shaders. %@", error); return nil; }
    p->shadow = pipeline(p->device, lib, @"caster", nil, YES);
    p->world = pipeline(p->device, lib, @"world", @"geometry", YES);
    p->objects = pipeline(p->device, lib, @"objects", @"geometry", YES);
    p->light = pipeline(p->device, lib, @"full_screen", @"light", NO);
    MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
    ds.depthCompareFunction = MTLCompareFunctionLess;
    ds.depthWriteEnabled = YES;
    p->test = [p->device newDepthStencilStateWithDescriptor:ds];
    if (!p->shadow || !p->world || !p->objects || !p->light || !p->test) return nil;
    return p;
}

static NSString *shader_source(const char *source, size_t length) {
    if (!source || !length) return nil;
    return [[NSString alloc] initWithBytes:source length:length encoding:NSUTF8StringEncoding];
}

static DYEProgram *shared_program(NSString *source) {
    if (!source) return nil;
    // One immutable shader library per process. A failed warmup can be retried.
    static DYEProgram *cached;
    @synchronized (DYEProgram.class) {
        if (!cached) cached = compile(source);
        return cached;
    }
}

void deye_warm(const char *source, size_t length) {
    @autoreleasepool {
        // Copy the borrowed text before returning to Blood. The background
        // task has no callbacks, host handles, per-window state or map data.
        NSString *text = shader_source(source, length);
        if (!text) return;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool { (void)shared_program(text); }
        });
    }
}

uint64_t deye_install(uint64_t host, const char *source, size_t length,
                      const float *xyz, size_t points, const uint32_t *tris, size_t count) {
    @autoreleasepool {
        [passes removeObjectForKey:@(host)];
        if (!host || !points || !count || !length || !source || !xyz || !tris) return 0;
        DYEPass *pass = [DYEPass new];
        pass->program = shared_program(shader_source(source, length));
        if (!pass->program) return 0;
        id<MTLDevice> device = pass->program->device;
        pass->queue = [device newCommandQueue];
        if (!pass->queue || points > device.maxBufferLength / 12 || count > device.maxBufferLength / 12) return 0;
        pass->vertices = [device newBufferWithBytes:xyz length:points * 12 options:MTLResourceStorageModeShared];
        pass->indices = [device newBufferWithBytes:tris length:count * 12 options:MTLResourceStorageModeShared];
        if (!pass->vertices || !pass->indices) return 0;
        if (!passes) passes = [NSMutableDictionary new];
        passes[@(host)] = pass;
        return 1;
    }
}

static id<MTLTexture> target(id<MTLDevice> device, uint32_t w, uint32_t h, MTLPixelFormat format) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [device newTextureWithDescriptor:td];
}

// All slice lengths are counts of float4s. Input slices are borrowed for this call only.
// The retained result stays live through Window.bind_external. Never write back into
// a published texture since the UI may still be presenting an earlier frame.
uint64_t deye_draw(uint64_t host, uint32_t w, uint32_t h,
                   const float *params, size_t vectors,
                   const float *geo, size_t n,
                   const float *zones, size_t count) {
    @autoreleasepool {
        DYEPass *p = passes[@(host)];
        if (!p || !w || !h || w > 4096 || h > 4096 || !params || vectors != 5 ||
            n > p->program->device.maxBufferLength / 16 || n % 3 || (n && !geo) ||
            count > 128 || params[15] != (float)count || (count && !zones)) return 0;
        if (!p->depth || p->surface.width != w || p->surface.height != h) {
            p->surface = target(p->program->device, w, h, MTLPixelFormatRGBA16Float);
            p->depth = target(p->program->device, w, h, MTLPixelFormatDepth32Float);
            if (!p->surface || !p->depth) return 0;
        }
        if (n) {
            if (n * 16 > p->dynamic.length) {
                p->dynamic = [p->program->device newBufferWithLength:n * 16 options:MTLResourceStorageModeShared];
            }
            if (!p->dynamic) return 0;
            memcpy(p->dynamic.contents, geo, n * 16);
        }
        id<MTLTexture> output = target(p->program->device, w, h, MTLPixelFormatBGRA8Unorm_sRGB);
        id<MTLCommandBuffer> cmd = [p->queue commandBuffer];
        if (!cmd || !output) return 0;
        if (!p->sunlight) {
            p->sunlight = target(p->program->device, 2048, 2048, MTLPixelFormatDepth32Float);
            if (!p->sunlight) return 0;
        }
        MTLRenderPassDescriptor *s = [MTLRenderPassDescriptor renderPassDescriptor];
        s.depthAttachment.texture = p->sunlight;
        s.depthAttachment.loadAction = MTLLoadActionClear;
        s.depthAttachment.storeAction = MTLStoreActionStore;
        s.depthAttachment.clearDepth = 1;
        id<MTLRenderCommandEncoder> cast = [cmd renderCommandEncoderWithDescriptor:s];
        if (!cast) return 0;
        [cast setDepthStencilState:p->program->test];
        [cast setDepthBias:.001 slopeScale:1.0 clamp:.001];
        [cast setRenderPipelineState:p->program->shadow];
        [cast setVertexBytes:params length:vectors * 16 atIndex:1];
        [cast setVertexBuffer:p->vertices offset:0 atIndex:0];
        uint32_t stride = 3;
        [cast setVertexBytes:&stride length:4 atIndex:2];
        [cast drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:p->indices.length / 4
                          indexType:MTLIndexTypeUInt32 indexBuffer:p->indices indexBufferOffset:0];
        if (n) {
            [cast setVertexBuffer:p->dynamic offset:0 atIndex:0];
            stride = 4;
            [cast setVertexBytes:&stride length:4 atIndex:2];
            [cast drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:n];
        }
        [cast endEncoding];

        MTLRenderPassDescriptor *g = [MTLRenderPassDescriptor renderPassDescriptor];
        g.colorAttachments[0].texture = p->surface;
        g.colorAttachments[0].loadAction = MTLLoadActionClear;
        g.colorAttachments[0].storeAction = MTLStoreActionStore;
        g.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        g.depthAttachment.texture = p->depth;
        g.depthAttachment.loadAction = MTLLoadActionClear;
        g.depthAttachment.storeAction = MTLStoreActionDontCare;
        g.depthAttachment.clearDepth = 1;
        id<MTLRenderCommandEncoder> draw = [cmd renderCommandEncoderWithDescriptor:g];
        if (!draw) return 0;
        [draw setDepthStencilState:p->program->test];
        [draw setRenderPipelineState:p->program->world];
        [draw setVertexBytes:params length:vectors * 16 atIndex:1];
        [draw setVertexBuffer:p->vertices offset:0 atIndex:0];
        [draw drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:p->indices.length / 4
                          indexType:MTLIndexTypeUInt32 indexBuffer:p->indices indexBufferOffset:0];
        if (n) {
            [draw setRenderPipelineState:p->program->objects];
            [draw setVertexBuffer:p->dynamic offset:0 atIndex:0];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:n];
        }
        [draw endEncoding];

        MTLRenderPassDescriptor *l = [MTLRenderPassDescriptor renderPassDescriptor];
        l.colorAttachments[0].texture = output;
        l.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        l.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> shade = [cmd renderCommandEncoderWithDescriptor:l];
        if (!shade) return 0;
        [shade setRenderPipelineState:p->program->light];
        [shade setFragmentTexture:p->surface atIndex:0];
        [shade setFragmentTexture:p->sunlight atIndex:1];
        [shade setFragmentBytes:params length:vectors * 16 atIndex:0];
        [shade setFragmentBytes:count ? zones : params length:count ? count * 16 : 16 atIndex:1];
        [shade drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [shade endEncoding];
        [cmd commit];
        // Separate queues. The UI may sample this texture as soon as we return.
        [cmd waitUntilCompleted];
        if (cmd.status != MTLCommandBufferStatusCompleted) return 0;
        p->displayed = output;
        return (uint64_t)(uintptr_t)(__bridge void *)output;
    }
}

void deye_release(uint64_t host) {
    @autoreleasepool { [passes removeObjectForKey:@(host)]; }
}

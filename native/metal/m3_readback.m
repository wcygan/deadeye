// Offline profiling only. Read the final UI composite, including overlays,
// using the public Blood UI post-pass hook.
#define DEYE_M3_INTERNAL 1
#import "m3_types.h"
#include <string.h>

typedef void (*DeyePostPass)(void *, void *, void *, void *, uint32_t, uint32_t, float);
extern void blood_mac_set_post_pass(uint64_t host, DeyePostPass fn, void *context);

@interface DeyeReadback : NSObject
@property(nonatomic, strong) id<MTLCommandBuffer> transfer;
@property(nonatomic, strong) id<MTLCommandBuffer> composite;
@property(nonatomic, strong) id<MTLBuffer> buffer;
@property(nonatomic) uint64_t host;
@property(nonatomic) BOOL acquireQueue;
@property(nonatomic, strong) DYE3Context *world;
@property(nonatomic, strong) id<MTLCommandQueue> originalQueue;
@end
@implementation DeyeReadback
@end

// The headless window and its post pass are synchronous on the UI thread.
// Retain only GPU resources, never a borrowed Blood pointer.
static void capture_target(void *context, void *device, void *command, void *target,
                           uint32_t width, uint32_t height, float scale) {
    // Use the actual composite texture and its command queue for readback.
    (void)device;
    (void)width;
    (void)height;
    (void)scale;
    DeyeReadback *r = (__bridge DeyeReadback *)context;
    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command;
    id<MTLTexture> tex = (__bridge id<MTLTexture>)target;
    r.transfer = nil;
    r.composite = nil;
    if (r.acquireQueue) {
        // A single empty UI pass lets the renderer use one queue from the
        // first world draw onward. Finish asset uploads on the old queue.
        r.acquireQueue = NO;
        DYE3Context *ctx = deye_m3_lookup(r.host);
        if (ctx && !ctx->pendingCmd && ctx->queue.device == cb.commandQueue.device) {
            deye_m3_flush_uploads(ctx, YES);
            r.originalQueue = ctx->queue;
            r.world = ctx;
            ctx->queue = cb.commandQueue;
        }
        return;
    }
    if (!tex || tex.pixelFormat != MTLPixelFormatBGRA8Unorm_sRGB || tex.framebufferOnly) return;
    NSUInteger stride = tex.width * 4;
    if (!stride || !tex.height || tex.height > SIZE_MAX / stride) return;
    const NSUInteger bytes = stride * tex.height;
    if (!r.buffer || r.buffer.length != bytes) {
        r.buffer = [tex.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    }
    if (!r.buffer) return;
    id<MTLCommandBuffer> transfer = [cb.commandQueue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [transfer blitCommandEncoder];
    if (!blit) return;
    [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(tex.width, tex.height, 1) toBuffer:r.buffer
        destinationOffset:0 destinationBytesPerRow:stride destinationBytesPerImage:bytes];
    [blit endEncoding];
    // Reserve the UI command's place on this queue before submitting its
    // dependent blit. Blood UI still owns and commits the composite.
    if (cb.status == MTLCommandBufferStatusNotEnqueued) [cb enqueue];
    [transfer commit];
    r.composite = cb;
    r.transfer = transfer;
}

uint64_t deye_readback_open(uint64_t host, uint64_t acquire_queue) {
    if (!host) return 0;
    DeyeReadback *r = [DeyeReadback new];
    r.host = host;
    r.acquireQueue = acquire_queue != 0;
    blood_mac_set_post_pass(host, capture_target, (__bridge void *)r);
    return (uint64_t)(uintptr_t)(__bridge_retained void *)r;
}

void deye_readback_close(uint64_t token) {
    if (!token) return;
    DeyeReadback *r = (__bridge_transfer DeyeReadback *)(void *)(uintptr_t)token;
    blood_mac_set_post_pass(r.host, NULL, NULL);
    if (r.transfer) [r.transfer waitUntilCompleted];
    DYE3Context *ctx = r.world;
    if (ctx) {
        // Also drain a frame abandoned before the UI could present it.
        if (ctx->pendingCmd) {
            if (deye_m3_lookup(r.host) == ctx) (void)deye_m3_finish(r.host);
            else [ctx->pendingCmd waitUntilCompleted];
        }
        deye_m3_flush_uploads(ctx, YES);
        ctx->queue = r.originalQueue;
    }
}

// On a shared queue, tracked texture hazards order world writes before UI
// reads. Otherwise finish the world command before exposing its texture.
uint64_t deye_readback_world(uint64_t host, uint64_t token) {
    DeyeReadback *r = (__bridge DeyeReadback *)(void *)(uintptr_t)token;
    DYE3Context *ctx = r.world;
    if (!ctx || host != r.host || ctx != deye_m3_lookup(host) ||
        ctx->pendingCmd.commandQueue != ctx->queue) {
        return deye_m3_finish(host);
    }
    return (uint64_t)(uintptr_t)(__bridge void *)ctx->outputRing[ctx->activeSlot];
}

// Same uptime clock as the CPU spans. Read timestamps only for commands
// known to be complete, without adding a fence or a wait for profiling.
typedef struct {
    uint64_t ui_start_ns, ui_device_ns;
    uint64_t readback_start_ns, readback_device_ns;
} DeyeReadbackTimings;
_Static_assert(sizeof(DeyeReadbackTimings) == 32, "readback timing ABI");

static void command_interval(id<MTLCommandBuffer> cmd, uint64_t *start, uint64_t *duration) {
    double a = cmd.GPUStartTime;
    double b = cmd.GPUEndTime;
    if (a > 0.0 && b > a) {
        *start = (uint64_t)(a * 1e9);
        *duration = (uint64_t)((b - a) * 1e9);
    }
}

// Always transfer every BGRA byte to a CPU-readable buffer. Tests can
// additionally copy those bytes into Blood for comparison with read_pixels.
uint64_t deye_readback_complete(uint64_t token, uint64_t bytes, uint8_t *copy, size_t cap,
                                DeyeReadbackTimings *timings) {
    @autoreleasepool {
        if (!token || !timings) return 0;
        *timings = (DeyeReadbackTimings){0};
        DeyeReadback *r = (__bridge DeyeReadback *)(void *)(uintptr_t)token;
        id<MTLCommandBuffer> cb = r.transfer;
        id<MTLCommandBuffer> composite = r.composite;
        r.transfer = nil;
        r.composite = nil;
        if (!cb) return 0;
        [cb waitUntilCompleted];
        if (!bytes || r.buffer.length != bytes || (cap && (!copy || cap != bytes))) return 0;
        if (cb.status != MTLCommandBufferStatusCompleted ||
            composite.status != MTLCommandBufferStatusCompleted) return 0;
        DYE3Context *ctx = r.world;
        if (ctx) {
            if (ctx->queue != composite.commandQueue) return 0;
            if (ctx->pendingCmd && !deye_m3_finish(r.host)) return 0;
        }
        command_interval(composite, &timings->ui_start_ns, &timings->ui_device_ns);
        command_interval(cb, &timings->readback_start_ns, &timings->readback_device_ns);
        if (!r.buffer.contents) return 0;
        if (cap) memcpy(copy, r.buffer.contents, bytes);
        return bytes;
    }
}

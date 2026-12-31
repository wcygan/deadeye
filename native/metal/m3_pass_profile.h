// Private to m3_passes.m. DEADEYE_METAL_PASSES=1 enables diagnostic output
// at the existing completion boundary. Never wait just to read a counter.
#import <objc/runtime.h>
#include <stdio.h>

enum { M3_MAX_STAGES = 48 };
typedef struct {
    const char *pass, *kind;
    uint64_t start, end;
} M3Stage;

@interface DYE3PassProfile : NSObject {
@public
    id<MTLCounterSampleBuffer> buffer;
    MTLTimestamp cpuStart, gpuStart;
    NSUInteger count, skipped;
    M3Stage stages[M3_MAX_STAGES];
}
@end
@implementation DYE3PassProfile
@end

// Keep a shared sample buffer per output slot. Its lifetime and reuse follow
// the existing command ring, even if a frame was abandoned before finish.
static DYE3PassProfile *m3_pass_profile(DYE3Context *ctx, uint32_t slot, BOOL begin) {
    static dispatch_once_t once;
    static BOOL enabled;
    static char keys[DEYE_M3_OUTPUT_RING_SIZE];
    dispatch_once(&once, ^{
        const char *flag = getenv("DEADEYE_METAL_PASSES");
        enabled = flag && !strcmp(flag, "1");
    });
    if (!enabled) return nil;
    DYE3PassProfile *p = objc_getAssociatedObject(ctx, &keys[slot]);
    if (!begin) return p && p->buffer ? p : nil;
    id<MTLDevice> device = ctx->program->device;
    if (!p) {
        p = [DYE3PassProfile new];
        objc_setAssociatedObject(ctx, &keys[slot], p, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ([device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
            for (id<MTLCounterSet> set in device.counterSets) {
                if (![set.name isEqualToString:MTLCommonCounterSetTimestamp]) continue;
                MTLCounterSampleBufferDescriptor *d = [MTLCounterSampleBufferDescriptor new];
                d.counterSet = set;
                d.sampleCount = M3_MAX_STAGES * 2;
                d.storageMode = MTLStorageModeShared;
                p->buffer = [device newCounterSampleBufferWithDescriptor:d error:nil];
                break;
            }
        }
        if (!p->buffer) fprintf(stderr, "DEADEYE_METAL_PASSES {\"available\":0}\n");
    }
    if (!p->buffer) return nil;
    p->count = p->skipped = 0;
    [device sampleTimestamps:&p->cpuStart gpuTimestamp:&p->gpuStart];
    return p;
}

static id<MTLRenderCommandEncoder> m3_render_pass(id<MTLCommandBuffer> cmd, MTLRenderPassDescriptor *d,
                                                 DYE3PassProfile *p, const char *name) {
    if (p && p->count + 2 <= M3_MAX_STAGES) {
        NSUInteger n = p->count * 2;
        MTLRenderPassSampleBufferAttachmentDescriptor *a = d.sampleBufferAttachments[0];
        a.sampleBuffer = p->buffer;
        a.startOfVertexSampleIndex = n;
        a.endOfVertexSampleIndex = n + 1;
        a.startOfFragmentSampleIndex = n + 2;
        a.endOfFragmentSampleIndex = n + 3;
        p->stages[p->count++] = (M3Stage){name, "vertex", 0, 0};
        p->stages[p->count++] = (M3Stage){name, "fragment", 0, 0};
    } else if (p) p->skipped += 2;
    return [cmd renderCommandEncoderWithDescriptor:d];
}

static id<MTLComputeCommandEncoder> m3_compute_pass(id<MTLCommandBuffer> cmd, DYE3PassProfile *p, const char *name) {
    if (!p) return [cmd computeCommandEncoder];
    if (p->count == M3_MAX_STAGES) { p->skipped++; return [cmd computeCommandEncoder]; }
    MTLComputePassDescriptor *d = [MTLComputePassDescriptor computePassDescriptor];
    MTLComputePassSampleBufferAttachmentDescriptor *a = d.sampleBufferAttachments[0];
    a.sampleBuffer = p->buffer;
    a.startOfEncoderSampleIndex = p->count * 2;
    a.endOfEncoderSampleIndex = p->count * 2 + 1;
    p->stages[p->count++] = (M3Stage){name, "compute", 0, 0};
    return [cmd computeCommandEncoderWithDescriptor:d];
}

static id<MTLBlitCommandEncoder> m3_blit_pass(id<MTLCommandBuffer> cmd, DYE3PassProfile *p, const char *name) {
    if (!p) return [cmd blitCommandEncoder];
    if (p->count == M3_MAX_STAGES) { p->skipped++; return [cmd blitCommandEncoder]; }
    MTLBlitPassDescriptor *d = [MTLBlitPassDescriptor blitPassDescriptor];
    MTLBlitPassSampleBufferAttachmentDescriptor *a = d.sampleBufferAttachments[0];
    a.sampleBuffer = p->buffer;
    a.startOfEncoderSampleIndex = p->count * 2;
    a.endOfEncoderSampleIndex = p->count * 2 + 1;
    p->stages[p->count++] = (M3Stage){name, "blit", 0, 0};
    return [cmd blitCommandEncoderWithDescriptor:d];
}

static void m3_report_passes(DYE3Context *ctx) {
    DYE3PassProfile *p = m3_pass_profile(ctx, ctx->activeSlot, NO);
    if (!p || !p->count) return;
    // Calibrate Metal's timestamp counters to the host nanosecond timeline.
    MTLTimestamp cpuEnd, gpuEnd;
    [p->buffer.device sampleTimestamps:&cpuEnd gpuTimestamp:&gpuEnd];
    NSData *data = [p->buffer resolveCounterRange:NSMakeRange(0, p->count * 2)];
    const MTLCounterResultTimestamp *samples = data.bytes;
    if (data.length != p->count * 2 * sizeof(*samples) || gpuEnd <= p->gpuStart || cpuEnd <= p->cpuStart) {
        fprintf(stderr, "DEADEYE_METAL_PASSES {\"available\":0}\n");
        return;
    }
    double scale = (double)(cpuEnd - p->cpuStart) / (gpuEnd - p->gpuStart);
    // Sort by hardware start, not encoder order. Different stages can execute
    // simultaneously, so merge intervals to measure coverage without double counting.
    NSUInteger valid = 0;
    for (NSUInteger i = 0; i < p->count; i++) {
        uint64_t a = samples[2*i].timestamp, b = samples[2*i + 1].timestamp;
        if (!a || b < a || b == MTLCounterErrorValue) continue;
        M3Stage s = p->stages[i];
        s.start = a;
        s.end = b;
        NSUInteger j = valid++;
        while (j && p->stages[j-1].start > a) {
            p->stages[j] = p->stages[j-1];
            j--;
        }
        p->stages[j] = s;
    }
    uint64_t origin = valid ? p->stages[0].start : 0, end = origin, covered = 0, total = 0;
    flockfile(stderr);
    fprintf(stderr, "DEADEYE_METAL_PASSES {\"frame\":%llu,\"gpu_ns\":%.0f,\"invalid\":%lu,\"stages\":[",
            (unsigned long long)ctx->nextFence, ctx->lastGpuMs * 1e6, (unsigned long)(p->count + p->skipped - valid));
    for (NSUInteger i = 0; i < valid; i++) {
        M3Stage s = p->stages[i];
        if (s.end > end) {
            covered += s.end - MAX(end, s.start);
            end = s.end;
        }
        total += s.end - s.start;
        fprintf(stderr, "%s[\"%s\",\"%s\",%.0f,%.0f]", i ? "," : "", s.pass, s.kind,
                (s.start - origin) * scale, (s.end - s.start) * scale);
    }
    fprintf(stderr, "],\"span_ns\":%.0f,\"covered_ns\":%.0f,\"overlap_ns\":%.0f}\n",
            (end - origin) * scale, covered * scale, (total - covered) * scale);
    funlockfile(stderr);
    p->count = 0;
}

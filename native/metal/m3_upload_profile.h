// Private to m3_upload.m. Report at the two existing end_upload boundaries.
// Map covers mapped geometry and textures. Other includes the CPU work between
// that boundary and the final scene table / shared asset upload.
#include <mach/mach.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <time.h>

typedef struct {
    uint64_t attempts, failures, requestedBytes, wrappedBytes, ns;
} M3UploadWrap;

@interface DYE3UploadCommand : NSObject {
@public
    uint64_t commit, gpuStart, gpuEnd, payloadBytes;
    MTLCommandBufferStatus status;
    atomic_bool ready;
}
@end
@implementation DYE3UploadCommand
@end

@interface DYE3UploadProfile : NSObject {
@public
    BOOL map, inGeometry;
    uint64_t start, commitNs, waitNs, geometryNs, geometryBytes, copyNs;
    uint64_t copiedBytes, copiedCalls, singleBytes, singleCalls, regionBytes, regionCalls;
    uint64_t textureNs, textureCount, texture2DCount, textureBytes, textureFailures;
    uint64_t deviceStart, footprintStart;
    uint64_t readBlock, readCalls, readNs, readBytes, readPayload, readFailures, reuseWaitNs, stagingPeak;
    BOOL readFailed;
    M3UploadWrap geometry, region, slice;
    NSMutableArray<DYE3UploadCommand *> *commands;
}
@end
@implementation DYE3UploadProfile
@end

static uint64_t m3_upload_now(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static uint64_t m3_upload_footprint(void) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV1_COUNT) return 0;
    return vm.phys_footprint;
}

static void m3_begin_upload_profile(DYE3Context *ctx, BOOL map) {
    static dispatch_once_t once;
    static BOOL enabled;
    dispatch_once(&once, ^{
        const char *flag = getenv("DEADEYE_METAL_UPLOADS");
        enabled = flag && !strcmp(flag, "1");
    });
    if (!enabled) return;
    DYE3UploadProfile *p = [DYE3UploadProfile new];
    ctx->uploadProfile = p;
    p->map = map;
    p->commands = [NSMutableArray new];
    p->deviceStart = ctx->program->device.currentAllocatedSize;
    p->footprintStart = m3_upload_footprint();
    p->start = m3_upload_now();
}

static void m3_record_upload_wrap(M3UploadWrap *s, uint64_t start, size_t requested, id<MTLBuffer> buf) {
    s->ns += m3_upload_now() - start;
    s->attempts++;
    s->requestedBytes += requested;
    if (buf) s->wrappedBytes += buf.length;
    else s->failures++;
}

static void m3_record_upload_texture(DYE3UploadProfile *p, uint64_t start, id<MTLTexture> texture) {
    p->textureNs += m3_upload_now() - start;
    if (!texture) { p->textureFailures++; return; }
    p->textureCount++;
    if (texture.textureType == MTLTextureType2D) p->texture2DCount++;
    p->textureBytes += texture.allocatedSize;
}

static void m3_profile_upload_commit(DYE3UploadProfile *p, id<MTLCommandBuffer> cmd, size_t payloadBytes) {
    // Keep only the sample alive. Never retain completed commands or their staging.
    DYE3UploadCommand *sample = [DYE3UploadCommand new];
    sample->payloadBytes = payloadBytes;
    atomic_init(&sample->ready, false);
    [p->commands addObject:sample];
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        sample->status = cb.status;
        sample->gpuStart = (uint64_t)(cb.GPUStartTime * 1e9);
        sample->gpuEnd = (uint64_t)(cb.GPUEndTime * 1e9);
        atomic_store_explicit(&sample->ready, true, memory_order_release);
    }];
    sample->commit = m3_upload_now();
    [cmd commit];
    p->commitNs += m3_upload_now() - sample->commit;
}

static NSDictionary *m3_wrap_stats(M3UploadWrap s) {
    return @{@"attempts": @(s.attempts), @"failures": @(s.failures), @"requested_bytes": @(s.requestedBytes),
             @"wrapped_bytes": @(s.wrappedBytes), @"wall_ns": @(s.ns)};
}

static void m3_end_upload_profile(DYE3Context *ctx, BOOL failedUpload) {
    DYE3UploadProfile *p = ctx->uploadProfile;
    uint64_t wall = m3_upload_now() - p->start;
    ctx->uploadProfile = nil;
    id<MTLDevice> dev = ctx->program->device;
    uint64_t deviceEnd = dev.currentAllocatedSize, footprintEnd = m3_upload_footprint();
    uint64_t size = 0, used = 0, allocated = 0;
    for (id<MTLHeap> h in ctx->texHeaps) {
        size += h.size;
        used += h.usedSize;
        allocated += h.currentAllocatedSize;
    }
    uint64_t failed = 0, pending = 0, gpuNs = 0;
    NSMutableArray *commands = [NSMutableArray new];
    for (DYE3UploadCommand *c in p->commands) {
        uint64_t start = 0, end = 0;
        int status = -1;
        if (atomic_load_explicit(&c->ready, memory_order_acquire)) {
            status = (int)c->status;
            if (c->status != MTLCommandBufferStatusCompleted) failed++;
            if (c->gpuStart >= p->start && c->gpuEnd > c->gpuStart) {
                start = c->gpuStart - p->start;
                end = c->gpuEnd - p->start;
                gpuNs += end - start;
            }
        } else pending++;
        [commands addObject:@{@"commit_ns": @(c->commit - p->start), @"status": @(status), @"payload_bytes": @(c->payloadBytes),
                              @"gpu_start_ns": @(start), @"gpu_end_ns": @(end)}];
    }
    DYE3UploadCommand *first = p->commands.firstObject;
    NSDictionary *report = @{
        @"scope": p->map ? @"map" : @"other", @"wall_ns": @(wall),
        @"read_block_bytes": @(p->readBlock), @"read_calls": @(p->readCalls), @"read_ns": @(p->readNs),
        @"read_staging_peak_bytes": @(p->stagingPeak),
        @"read_bytes": @(p->readBytes), @"read_payload_bytes": @(p->readPayload), @"read_failures": @(p->readFailures),
        @"read_failed": @(p->readFailed), @"reuse_wait_ns": @(p->reuseWaitNs),
        @"geometry_ns": @(p->geometryNs), @"geometry_bytes": @(p->geometryBytes),
        @"geometry_wrap": m3_wrap_stats(p->geometry), @"region_wrap": m3_wrap_stats(p->region),
        @"slice_wrap": m3_wrap_stats(p->slice), @"max_buffer_bytes": @(dev.maxBufferLength),
        @"copied_bytes": @(p->copiedBytes), @"copied_calls": @(p->copiedCalls), @"copy_ns": @(p->copyNs),
        @"single_bytes": @(p->singleBytes), @"single_calls": @(p->singleCalls),
        @"region_bytes": @(p->regionBytes), @"region_calls": @(p->regionCalls),
        @"texture_ns": @(p->textureNs), @"texture_count": @(p->textureCount),
        @"texture_2d_count": @(p->texture2DCount), @"texture_bytes": @(p->textureBytes),
        @"texture_failures": @(p->textureFailures), @"heap_count": @(ctx->texHeaps.count),
        @"heap_size_bytes": @(size), @"heap_used_bytes": @(used), @"heap_allocated_bytes": @(allocated),
        @"standalone_2d_count": @(ctx->tex2dStandalone.count),
        @"device_start_bytes": @(p->deviceStart), @"device_end_bytes": @(deviceEnd),
        @"footprint_start_bytes": @(p->footprintStart), @"footprint_end_bytes": @(footprintEnd),
        @"pipeline_count": @(ctx->program->pipelineCount), @"archive_hit": @(ctx->program->archiveHit),
        @"first_commit_ns": @(first ? first->commit - p->start : 0),
        @"commit_ns": @(p->commitNs), @"wait_ns": @(p->waitNs), @"gpu_sum_ns": @(gpuNs),
        @"upload_failed": @(failedUpload), @"failed": @(failed), @"pending": @(pending), @"commands": commands
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:report options:0 error:NULL];
    if (json) fprintf(stderr, "DEADEYE_METAL_UPLOADS %.*s\n", (int)json.length, (const char *)json.bytes);
    if (p->map && !failedUpload) m3_begin_upload_profile(ctx, NO);
}

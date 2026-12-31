// Exercise real uploads without opening a window or compiling a shader. Include
// the context to substitute its shared program only in this test executable.
#import "../native/metal/m3_context.m"
#include <fcntl.h>

typedef enum { Normal, RejectICB, RejectArgument, RejectShared, RejectPrivate, RejectOrder } Failure;

@interface TestDevice : NSObject {
@public
    id<MTLDevice> device;
    Failure fail;
    unsigned icbs, buffers;
}
@end

@implementation TestDevice
- (id)forwardingTargetForSelector:(SEL)selector {
    return device;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    buffers++;
    if (options == MTLResourceStorageModePrivate &&
        (fail == RejectPrivate || (fail == RejectOrder && length == 2 * sizeof(uint32_t)))) return nil;
    if (options == MTLResourceStorageModeShared &&
        (fail == RejectShared || (fail == RejectArgument && icbs == 2 && length == sizeof(MTLResourceID)))) return nil;
    return [device newBufferWithLength:length options:options];
}
- (id<MTLIndirectCommandBuffer>)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)desc
                                                       maxCommandCount:(NSUInteger)count
                                                               options:(MTLResourceOptions)options {
    icbs++;
    if (fail == RejectICB && icbs == 2) return nil;
    return [device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:count options:options];
}
@end

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "Metal recovery failed at line %d: %s\n", __LINE__, #condition); return NO; \
} } while (0)

static BOOL check(TestDevice *test) {
    gSharedProgram = [DYE3Program new];
    gSharedProgram->device = (id)test;
    // The synthetic program only prepares resources. No shader is dispatched.
    gSharedProgram->cullAndEncodeIcbPipe = (id)test->device;
    CHECK(deye_m3_create(1, NULL, 0));
    DYE3Context *ctx = deye_m3_lookup(1);
    deye_m3_reset_map(1);
    DeyeM3DrawBatch batches[] = {
        {.index_count = 3, .instance_count = 1},
        {.index_count = 6, .instance_count = 1, .flags = DEYE_M3_BATCH_DOUBLE_SIDED},
    };
    float bounds[12] = {0};
    // Leave a direct upload ring for the following scene tables just as
    // the small-memory path does after a successful geometry upload.
    char path[] = "/tmp/deadeye-bounds-XXXXXX";
    int writer = mkstemp(path);
    CHECK(writer >= 0);
    int fd = open(path, O_RDONLY);
    unlink(path);
    ssize_t written = write(writer, bounds, sizeof bounds);
    close(writer);
    CHECK(fd >= 0 && written == sizeof bounds);
    CHECK(deye_m3_begin_upload(1, fd, (const uint8_t *)bounds, sizeof bounds));
    CHECK(deye_m3_upload_geometry(1, (const uint8_t *)bounds, sizeof bounds));
    CHECK(deye_m3_end_upload(1) && ctx->uploadRing);
    close(fd);
    CHECK(deye_m3_upload_batches(1, batches, 2));
    test->fail = RejectPrivate;
    CHECK(!deye_m3_upload_batch_bounds(1, bounds, 2) && !ctx->uploadFailed);
    test->fail = RejectOrder;
    CHECK(!deye_m3_upload_batch_bounds(1, bounds, 2) && !ctx->uploadFailed);
    CHECK(!ctx->batchBoundsBuf && !ctx->mapOrderBuf && !ctx->mapOrderTotal);
    CHECK(deye_m3_end_upload(1) && !ctx->uploadRing);
    for (Failure fail = RejectICB; fail <= RejectArgument; fail++) {
        test->icbs = 0;
        test->fail = fail;
        // Returning false is what tells Blood to supply the full CPU list.
        CHECK(!deye_m3_upload_batch_bounds(1, bounds, 2));
        CHECK(test->icbs == 2 && !ctx->mapOrderTotal && ctx->batchCount == 2);
        CHECK(ctx->batches && !memcmp(ctx->batches, batches, sizeof batches));
        for (unsigned i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
            CHECK(!ctx->mapIcb[i] && !ctx->mapIcbArgBuf[i]);
        }
    }
    test->fail = Normal;
    deye_m3_cache_current_map(1, 6);
    deye_m3_reset_map(1);
    CHECK(deye_m3_activate_cached_map(1, 6) && !ctx->mapOrderTotal && ctx->batchCount == 2);
    CHECK(!deye_m3_upload_batch_bounds(1, bounds, 1));
    CHECK(!deye_m3_upload_batch_bounds(1, NULL, 0));
    CHECK(deye_m3_upload_batch_bounds(1, bounds, 2) && ctx->mapOrderTotal == 2);
    CHECK(ctx->mapStageCount[0][0] == 1 && ctx->mapStageCount[0][1] == 1 && ctx->mapStageOffset[0][1] == 1);
    deye_m3_cache_current_map(1, 7);
    DYE3MapAssets *snapshot = ctx->mapCache[@7];
    CHECK(snapshot && snapshot->batchCount == 2);
    size_t expected = ctx->geomBuf.allocatedSize + ctx->batchesBuf.allocatedSize +
                      ctx->batchBoundsBuf.allocatedSize + ctx->mapOrderBuf.allocatedSize;
    for (unsigned i = 0; i < DEYE_M3_OUTPUT_RING_SIZE; i++) {
        expected += ctx->mapIcb[i].allocatedSize + ctx->mapIcbArgBuf[i].allocatedSize;
    }
    CHECK(snapshot->estimatedVramBytes == expected);
    const DeyeM3DrawBatch *original = ctx->batches;
    unsigned buffers = test->buffers;
    deye_m3_reset_map(1);
    CHECK(!ctx->batches && test->buffers == buffers);
    CHECK(deye_m3_activate_cached_map(1, 6));
    id<MTLBuffer> prior = ctx->geomBuf;
    NSData *data = snapshot->batchData;
    snapshot->batchData = nil;
    CHECK(!deye_m3_activate_cached_map(1, 7) && ctx->geomBuf == prior && !ctx->mapOrderTotal);
    snapshot->batchData = data;
    data = nil;
    id<MTLBuffer> arg = snapshot->mapIcbArgBuf[1];
    snapshot->mapIcbArgBuf[1] = nil;
    CHECK(!deye_m3_activate_cached_map(1, 7) && ctx->geomBuf == prior && !ctx->mapOrderTotal);
    snapshot->mapIcbArgBuf[1] = arg;
    CHECK(deye_m3_activate_cached_map(1, 7));
    [ctx->mapCache removeAllObjects];
    snapshot = nil;
    CHECK(ctx->batches == original && !memcmp(ctx->batches, batches, sizeof batches));
    test->fail = RejectShared;
    CHECK(!deye_m3_rebuild_tex2d_table_slot(ctx, 0));
    CHECK(!deye_m3_rebuild_parallax_table(ctx));
    CHECK(ctx->tex2dTableDirty[0] && ctx->parallaxTableDirty);
    test->fail = Normal;
    CHECK(deye_m3_rebuild_tex2d_table_slot(ctx, 0));
    CHECK(deye_m3_rebuild_parallax_table(ctx));
    CHECK(!ctx->tex2dTableDirty[0] && !ctx->parallaxTableDirty);
    CHECK(ctx->tex2dTable[0] && ctx->parallaxCubeTable);
    DeyeM3DrawBatch sky = {.index_count = 3, .instance_count = 1, .flags = DEYE_M3_BATCH_SKYBOX};
    CHECK(deye_m3_upload_batches(1, &sky, 1) && !ctx->mapOrderTotal);
    CHECK(!deye_m3_upload_batch_bounds(1, bounds, 1));
    deye_m3_reset_map(1);
    CHECK(!deye_m3_upload_batches(1, batches, SIZE_MAX));
    test->fail = RejectPrivate;
    CHECK(!deye_m3_upload_batches(1, batches, 2));
    CHECK(!ctx->batches && !ctx->batchesBuf && !ctx->batchCount);
    return YES;
}

int main(void) {
    @autoreleasepool {
        TestDevice *test = [TestDevice new];
        test->device = MTLCreateSystemDefaultDevice();
        BOOL ok = test->device && check(test);
        deye_m3_release(1);
        if (!ok) return 1;
        puts("Metal recovery: CPU fallback, cache integrity, texture retries passed");
        return 0;
    }
}

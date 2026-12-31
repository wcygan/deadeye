// Build via scripts/test-vulkan.sh. Use the private host table with a fake
// dispatch rather than creating a device or loading the Vulkan runtime.
#include "../native/vulkan/vk_context.c"
#include <assert.h>

static DeyeVkContext ctx;
static DeyeVkDevice dev;
static uint8_t staging[512], source[80];
static unsigned submits, waits, idle_calls, copies, destroyed, updates, rewrites;
static unsigned last_transfer_batch;
static bool fail_drain;
static uintptr_t images;
static enum { OK, RESET, BEGIN, END, SUBMIT, WAIT, ALLOC } failure;

static VkResult reset_pool(VkDevice, VkCommandPool, VkCommandPoolResetFlags) {
    assert(!ctx.upload_pending);
    return failure == RESET ? VK_ERROR_OUT_OF_HOST_MEMORY : VK_SUCCESS;
}

static VkResult begin_cmd(VkCommandBuffer, const VkCommandBufferBeginInfo *) {
    return failure == BEGIN ? VK_ERROR_OUT_OF_HOST_MEMORY : VK_SUCCESS;
}

static VkResult end_cmd(VkCommandBuffer) {
    return failure == END ? VK_ERROR_OUT_OF_HOST_MEMORY : VK_SUCCESS;
}

static VkResult submit(VkQueue, uint32_t n, const VkSubmitInfo2 *info, VkFence) {
    submits++;
    assert(n == 1 && info->signalSemaphoreInfoCount == 1);
    assert(info->pSignalSemaphoreInfos[0].value == ctx.upload_fence + 1);
    assert(info->pSignalSemaphoreInfos[0].stageMask == VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
    return failure == SUBMIT ? VK_ERROR_OUT_OF_DEVICE_MEMORY : VK_SUCCESS;
}

static VkResult wait_fence(VkDevice, const VkSemaphoreWaitInfo *info, uint64_t) {
    assert(ctx.upload_pending && *info->pValues == ctx.upload_fence);
    waits++;
    return failure == WAIT ? VK_ERROR_DEVICE_LOST : VK_SUCCESS;
}

static VkResult idle(VkDevice) {
    idle_calls++;
    return fail_drain ? VK_ERROR_DEVICE_LOST : VK_SUCCESS;
}

static void barrier(VkCommandBuffer, const VkDependencyInfo *info) {
    if (!info->imageMemoryBarrierCount) return;
    const VkImageMemoryBarrier2 *b = info->pImageMemoryBarriers;
    if (b->newLayout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL) last_transfer_batch = submits;
    if (b->oldLayout == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL && b->newLayout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL) {
        assert(b->srcStageMask & VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT);
        assert(b->dstAccessMask & VK_ACCESS_2_TRANSFER_WRITE_BIT);
        rewrites++;
    }
}

static VkResult create(VkDevice, const VkImageCreateInfo *, const VkAllocationCallbacks *, VkImage *out) {
    if (failure == ALLOC) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    *out = (VkImage)++images;
    return VK_SUCCESS;
}

static void requirements(VkDevice, VkImage, VkMemoryRequirements *req) {
    *req = (VkMemoryRequirements){.size = 16, .alignment = 16, .memoryTypeBits = 1};
}

static VkResult bind_image(VkDevice, VkImage, VkDeviceMemory, VkDeviceSize) { return VK_SUCCESS; }

static VkResult create_buffer(VkDevice, const VkBufferCreateInfo *ci, const VkAllocationCallbacks *, VkBuffer *out) {
    *out = (VkBuffer)(uintptr_t)ci->size;
    return VK_SUCCESS;
}

static void buffer_requirements(VkDevice, VkBuffer buffer, VkMemoryRequirements *req) {
    *req = (VkMemoryRequirements){.size = (uintptr_t)buffer, .alignment = 16, .memoryTypeBits = 1};
}

static VkResult bind_buffer(VkDevice, VkBuffer, VkDeviceMemory, VkDeviceSize) { return VK_SUCCESS; }
static void destroy_buffer(VkDevice, VkBuffer, const VkAllocationCallbacks *) {}

static void copy_buffer(VkCommandBuffer, VkBuffer, VkBuffer dest, uint32_t n, const VkBufferCopy *copy) {
    assert(n == 1 && copy->dstOffset + copy->size <= (uintptr_t)dest);
}

static VkResult view(VkDevice, const VkImageViewCreateInfo *ci, const VkAllocationCallbacks *, VkImageView *out) {
    *out = (VkImageView)ci->image;
    return VK_SUCCESS;
}

static void destroy_view(VkDevice, VkImageView, const VkAllocationCallbacks *) {}

static void destroy(VkDevice, VkImage, const VkAllocationCallbacks *) {
    destroyed++;
}

static void update(VkDevice, uint32_t n, const VkWriteDescriptorSet *w, uint32_t, const void *) {
    assert(!ctx.upload_pending && waits > 0 && n == 1 && w->descriptorCount == 1);
    assert(w->dstArrayElement == 0 && w->pImageInfo->imageView == (VkImageView)images);
    updates++;
}

static void copy_image(VkCommandBuffer, VkBuffer, VkImage, VkImageLayout layout, uint32_t n, const VkBufferImageCopy *r) {
    assert(n == 1 && layout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
    if (r->imageExtent.width == 4) {
        // A 4x4 BC1 block with an extra padded block on each row.
        assert(r->imageExtent.height == 4 && r->bufferRowLength == 8);
        assert(r->imageOffset.z == (int32_t)(copies * 2));
        assert(r->imageExtent.depth == (copies == 2 ? 1u : 2u));
        assert(r->bufferOffset == 0);
        assert(!memcmp(staging, source + copies * 32, r->imageExtent.depth * 16));
    }
    copies++;
}

static void read_image(VkCommandBuffer, VkImage, VkImageLayout, VkBuffer, uint32_t, const VkBufferImageCopy *) {}

static void setup(void) {
    dev = (DeyeVkDevice){.max_bindless_2d = 8, .vk = {
        .ResetCommandPool = reset_pool, .BeginCommandBuffer = begin_cmd, .EndCommandBuffer = end_cmd,
        .QueueSubmit2 = submit, .WaitSemaphores = wait_fence, .DeviceWaitIdle = idle,
        .CmdPipelineBarrier2 = barrier, .CmdCopyBufferToImage = copy_image, .CmdCopyImageToBuffer = read_image,
        .CreateImage = create, .GetImageMemoryRequirements = requirements, .BindImageMemory = bind_image,
        .CreateBuffer = create_buffer, .GetBufferMemoryRequirements = buffer_requirements, .BindBufferMemory = bind_buffer,
        .DestroyBuffer = destroy_buffer, .CmdCopyBuffer = copy_buffer,
        .CreateImageView = view, .DestroyImageView = destroy_view, .DestroyImage = destroy,
        .UpdateDescriptorSets = update,
    }};
    dev.mem_props.memoryTypeCount = 1;
    dev.mem_props.memoryTypes[0].propertyFlags = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    memset(&ctx, 0, sizeof(ctx));
    ctx.host_id = 1;
    ctx.dev = &dev;
    ctx.bindless_set = (VkDescriptorSet)1;
    ctx.upload_staging.size = 32;
    ctx.upload_staging.mapped = staging;
    ctx.map_slab_count = ctx.persist_slab_count = 1;
    ctx.map_slabs[0].size = ctx.persist_slabs[0].size = 4096;
    g_contexts[0] = &ctx;
    failure = OK;
    submits = waits = idle_calls = copies = destroyed = updates = rewrites = last_transfer_batch = 0;
    fail_drain = false;
    images = 0;
}

static void check_submissions(void) {
    for (int err = RESET; err <= WAIT; err++) {
        setup();
        failure = err;
        assert(deye_m3_begin_upload(1, -1, NULL, 0) == (err > BEGIN));
        assert(!deye_m3_end_upload(1));
        assert(submits == (err >= SUBMIT) && waits == (err == WAIT));
        assert(ctx.upload_fence == (err == WAIT) && idle_calls == (err == WAIT));
        assert(!ctx.upload_recording && !ctx.explicit_upload_batch);
    }
    setup();
    assert(deye_m3_begin_upload(1, -1, NULL, 0));
    assert(deye_vk_flush_uploads(&ctx, false) && !waits && ctx.upload_pending);
    assert(deye_m3_end_upload(1) && waits == 1 && !ctx.upload_pending);
    setup();
    failure = ALLOC;
    assert(!deye_vk_make_defaults(&ctx));
    assert(deye_m3_begin_upload(1, -1, NULL, 0));
    DeyeM3MipDesc mip = {.byte_len = 4, .width = 1, .height = 1, .bytes_per_row = 4};
    assert(!deye_m3_upload_texture_2d_buf(1, 0, DEYE_M3_TEX_RGBA8_UNORM, 1, 1, source, 4, &mip, 1));
    assert(!deye_m3_end_upload(1) && !submits && !waits);
    deye_m3_reset_map(1);
    failure = OK;
    assert(deye_m3_begin_upload(1, -1, NULL, 0));
    assert(!ctx.upload_failed && ctx.upload_recording);
}

static void check_volumes(void) {
    for (size_t i = 0; i < sizeof(source); i++) source[i] = (uint8_t)i;
    for (int fail = 0; fail < 2; fail++) {
        setup();
        assert(deye_m3_begin_upload(1, -1, NULL, 0));
        assert(!deye_m3_upload_probe_3d(1, 0, DEYE_M3_TEX_BC1_UNORM, 4, 4, 5, 16, source, 79));
        assert(!images);
        failure = fail ? SUBMIT : OK;
        assert(deye_m3_upload_probe_3d(1, 0, DEYE_M3_TEX_BC1_UNORM, 4, 4, 5, 16, source, 80) == !fail);
        assert(deye_m3_end_upload(1) == !fail);
        if (fail) assert(copies == 1 && submits == 1 && !waits && destroyed == 1);
        else assert(copies == 3 && submits == 3 && waits == 3 && !destroyed);
    }
}

static void check_runtime_smoke(void) {
    for (int err = RESET; err <= SUBMIT; err++) {
        setup();
        ctx.smoke_volumes[0].view = (VkImageView)99;
        failure = err;
        bool recorded = err >= END;
        assert(deye_m3_upload_smoke_volume_3d(1, 1, 1, source, 4) == recorded);
        if (recorded) {
            assert(deye_m3_upload_smoke_mask_3d(1, 0, 1, source, 4));
            assert(!deye_vk_flush_uploads(&ctx, false));
        }
        failure = OK;
        // Neither image in a discarded command buffer can be sampled. The
        // next draw must get past the same flush without resetting the map.
        assert(deye_vk_flush_uploads(&ctx, false));
        assert(!ctx.smoke_volumes[1].view && !ctx.smoke_masks[0].view);
        assert(deye_vk_smoke_view(&ctx, 1) == (VkImageView)99);
        assert(!ctx.upload_fence && !waits);
        assert(deye_m3_upload_smoke_volume_3d(1, 1, 1, source, 4));
        assert(deye_m3_upload_smoke_mask_3d(1, 0, 1, source, 4));
        assert(deye_vk_flush_uploads(&ctx, false));
        assert(ctx.upload_fence == 1 && ctx.smoke_volumes[1].view && ctx.smoke_masks[0].view);
        assert(deye_vk_smoke_view(&ctx, 1) == ctx.smoke_volumes[1].view);
        unsigned retired = destroyed;
        assert(deye_m3_upload_smoke_volume_3d(1, 1, 1, source, 4));
        assert(deye_m3_upload_smoke_mask_3d(1, 0, 1, source, 4));
        assert(waits == 1 && rewrites == 2 && destroyed == retired);
        assert(deye_vk_flush_uploads(&ctx, false));
        failure = WAIT;
        assert(!deye_m3_upload_smoke_mask_3d(1, 0, 1, source, 4));
        failure = OK;
        assert(!ctx.upload_pending && deye_vk_flush_uploads(&ctx, false));
        assert(deye_m3_upload_smoke_mask_3d(1, 0, 1, source, 4));
        assert(deye_vk_flush_uploads(&ctx, false));
    }
    // Never invalidate views while the driver cannot confirm completion.
    setup();
    assert(deye_m3_upload_smoke_volume_3d(1, 15, 1, source, 4));
    assert(deye_m3_upload_smoke_mask_3d(1, 15, 1, source, 4));
    fail_drain = true;
    failure = SUBMIT;
    assert(!deye_vk_flush_uploads(&ctx, false) && ctx.upload_failed && !destroyed);
    fail_drain = false;
    failure = OK;
    deye_m3_reset_map(1);
    assert(!ctx.upload_failed && !ctx.smoke_writes && destroyed == 2);
    // Volume zero and explicit batches must propagate failure to map setup.
    setup();
    assert(deye_m3_upload_smoke_volume_3d(1, 0, 1, source, 4));
    failure = SUBMIT;
    assert(!deye_m3_end_upload(1) && ctx.upload_failed);
    setup();
    assert(deye_m3_begin_upload(1, -1, NULL, 0));
    assert(deye_m3_upload_smoke_volume_3d(1, 1, 1, source, 4));
    failure = SUBMIT;
    assert(!deye_m3_end_upload(1));
    failure = OK;
    assert(!deye_vk_flush_uploads(&ctx, false));
    // Readbacks use the same command buffer but don't belong to a map load.
    setup();
    ctx.output_ring[0] = (DeyeVkImage){.image = (VkImage)1, .width = 1, .height = 1,
                                       .layout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    ctx.readback_buf = (DeyeVkBuffer){.mapped = source, .size = 4};
    failure = WAIT;
    assert(!deye_m3_readback_bgra8(1, staging, 4, NULL, NULL));
    failure = OK;
    assert(deye_vk_flush_uploads(&ctx, false));
    assert(deye_m3_readback_bgra8(1, staging, 4, NULL, NULL));
}

static bool upload_weapon(bool eyes) {
    const uint32_t indices[3] = {0, 1, 2};
    if (eyes) {
        DeyeM3SkinnedVertex verts[3] = {0};
        if (!deye_m3_upload_skinned_mesh(1, 1, verts, 3, indices, 3)) return false;
    } else {
        DeyeM3PropVertex verts[3] = {0};
        if (!deye_m3_upload_prop_mesh(1, 1, verts, 3, indices, 3)) return false;
    }
    DeyeM3MipDesc mip = {.byte_len = 16, .width = 2, .height = 2, .bytes_per_row = 8};
    return deye_m3_upload_texture_2d_buf(1, DEYE_M3_SHARED_TEX_FLAG, DEYE_M3_TEX_RGBA8_UNORM,
                                         2, 2, source, 16, &mip, 1);
}

static void check_mixed_uploads(void) {
    // Held props can precede smoke. The Eyes viewmodel can arrive afterward.
    for (int smoke_first = 0; smoke_first <= 1; smoke_first++) {
        for (int fail_submit = 0; fail_submit <= 2; fail_submit++) {
            setup();
            ctx.upload_staging.size = sizeof(staging);
            if (smoke_first) assert(deye_m3_upload_smoke_volume_3d(1, 1, 1, source, 4));
            else assert(upload_weapon(false));
            assert(!submits);
            if (fail_submit == 1) failure = SUBMIT;
            bool second = smoke_first ? upload_weapon(true) : deye_m3_upload_smoke_volume_3d(1, 1, 1, source, 4);
            assert(second == (fail_submit != 1));
            assert(submits == 1 && waits == (fail_submit != 1));
            if (fail_submit != 1) {
                assert(!!ctx.smoke_writes == !smoke_first);
                if (fail_submit == 2) failure = SUBMIT;
                assert(deye_vk_flush_uploads(&ctx, false) == !fail_submit);
                assert(submits == 2 && waits == 1);
            }
            bool lost_weapon = fail_submit == (smoke_first ? 2 : 1);
            assert(ctx.upload_failed == lost_weapon);
            assert(deye_vk_flush_uploads(&ctx, false) == !lost_weapon);
            if (fail_submit) assert(ctx.upload_fence == (uint64_t)(fail_submit - 1));
            free(ctx.shared_tex_slots);
        }
    }

    // Smoke fills the ring and starts another recording. A texture's first
    // image barrier must start in a separate recording, before its staging copy.
    setup();
    assert(deye_m3_upload_smoke_volume_3d(1, 1, 2, source, 32));
    assert(deye_m3_upload_smoke_mask_3d(1, 0, 1, source, 4));
    assert(submits == 1 && waits == 1 && ctx.smoke_writes == (1u << DEYE_VK_MAX_SMOKE_SLOTS));
    DeyeM3MipDesc mip = {.byte_len = 16, .width = 2, .height = 2, .bytes_per_row = 8};
    assert(deye_m3_upload_texture_2d_buf(1, DEYE_M3_SHARED_TEX_FLAG, DEYE_M3_TEX_RGBA8_UNORM,
                                         2, 2, source, 16, &mip, 1));
    assert(submits == 2 && waits == 2 && last_transfer_batch == 2 && !ctx.smoke_writes);
    failure = SUBMIT;
    assert(!deye_vk_flush_uploads(&ctx, false) && ctx.upload_failed && waits == 2);
    free(ctx.shared_tex_slots);

    // Starting smoke or a standalone upgrade cannot clear a failure to retire
    // an earlier mandatory upload, even when the safety drain succeeds.
    for (int upgrade = 0; upgrade <= 1; upgrade++) {
        setup();
        assert(deye_m3_upload_texture_2d_buf(1, 0, DEYE_M3_TEX_RGBA8_UNORM, 2, 2, source, 16, &mip, 1));
        assert(deye_vk_flush_uploads(&ctx, false));
        failure = WAIT;
        if (upgrade) assert(!deye_m3_upgrade_texture_2d_buf(1, 0, DEYE_M3_TEX_RGBA8_UNORM, 2, 2, source, 16, &mip, 1));
        else assert(!deye_m3_upload_smoke_volume_3d(1, 1, 1, source, 4));
        assert(ctx.upload_failed && !ctx.upload_pending && idle_calls == 1);
        free(ctx.tex2d_slots);
    }
}

static void check_upgrades(void) {
    setup();
    DeyeM3MipDesc mip = {.byte_len = 16, .width = 2, .height = 2, .bytes_per_row = 8};
    DeyeVkImage old = {.image = (VkImage)99, .view = (VkImageView)99, .export_fd = -1};
    ctx.tex2d_slots = &old;
    ctx.tex2d_capacity = 1;
    for (int i = 0; i < 4; i++) {
        failure = i == 1 ? ALLOC : i == 2 ? SUBMIT : OK;
        mip.byte_len = i == 0 ? 15 : 16;
        assert(deye_m3_upgrade_texture_2d_buf(1, 0, DEYE_M3_TEX_RGBA8_UNORM, 2, 2, source, 16, &mip, 1) == (i == 3));
        if (i < 3) assert(old.image == (VkImage)99 && !updates && !waits);
    }
    assert(old.image == (VkImage)images && updates == 1 && waits == 1 && destroyed == 2);
    assert(deye_m3_upload_texture_2d_buf(1, DEYE_M3_SHARED_TEX_FLAG, DEYE_M3_TEX_RGBA8_UNORM, 2, 2, source, 16, &mip, 1));
    assert(deye_vk_flush_uploads(&ctx, false) && ctx.upload_pending && ctx.persist_slabs[0].used == 16);
    assert(deye_m3_begin_upload(1, -1, NULL, 0) && waits == 2 && !ctx.upload_pending);
    assert(deye_m3_end_upload(1));
    free(ctx.shared_tex_slots);
}

int main(void) {
    setup();
    uint64_t keys[] = {1, 2};
    deye_m3_cache_current_map(1, 1);
    assert(!deye_m3_activate_cached_map(1, 1));
    deye_m3_trim_cached_maps(1, 1, 0, keys, 2);
    assert(!keys[0] && !keys[1]);
    float bounds[6] = {0};
    assert(!deye_m3_upload_batch_bounds(1, bounds, 1));
    check_submissions();
    check_volumes();
    check_runtime_smoke();
    check_mixed_uploads();
    check_upgrades();
    puts("Passed Vulkan fallbacks, submission failures, mixed uploads, smoke recovery, pitched staging and texture ownership.");
}

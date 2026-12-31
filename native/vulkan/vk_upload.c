// Deadeye Vulkan 1.3 — Batched Transfer Command Buffer & Persistent 64 MB Staging Ring
// Uploads map geometry, slots, materials, batches, probes, env_maps, indoor lights,
// native BC1..BC7/BC6H/RGBA8/RGBA16F/R32F textures + all mips (respecting max_tex_dim
// mip-0 skip!), sky/parallax/env cubemaps, 3D volumes/LUT/smoke, fire flipbooks,
// skinned & prop meshes, and updates Set 0 bindless descriptors in one batch.
#define DEYE_VK_INTERNAL 1
#include "vk_types.h"

#include <stdlib.h>
#include <string.h>

// -----------------------------------------------------------------------------
// Native Vulkan Pixel Formats & Block Pitch Helpers
// -----------------------------------------------------------------------------

VkFormat deye_vk_pixel_format(uint32_t fmt) {
    switch (fmt) {
        case DEYE_M3_TEX_RGBA8_UNORM:     return VK_FORMAT_R8G8B8A8_UNORM;
        case DEYE_M3_TEX_RGBA8_SRGB:      return VK_FORMAT_R8G8B8A8_SRGB;
        case DEYE_M3_TEX_BC1_UNORM:       return VK_FORMAT_BC1_RGBA_UNORM_BLOCK;
        case DEYE_M3_TEX_BC1_SRGB:        return VK_FORMAT_BC1_RGBA_SRGB_BLOCK;
        case DEYE_M3_TEX_BC3_UNORM:       return VK_FORMAT_BC3_UNORM_BLOCK;
        case DEYE_M3_TEX_BC3_SRGB:        return VK_FORMAT_BC3_SRGB_BLOCK;
        case DEYE_M3_TEX_BC4_UNORM:       return VK_FORMAT_BC4_UNORM_BLOCK;
        case DEYE_M3_TEX_BC5_UNORM:       return VK_FORMAT_BC5_UNORM_BLOCK;
        case DEYE_M3_TEX_BC6H_RGB_UFLOAT: return VK_FORMAT_BC6H_UFLOAT_BLOCK;
        case DEYE_M3_TEX_BC6H_RGB_FLOAT:  return VK_FORMAT_BC6H_SFLOAT_BLOCK;
        case DEYE_M3_TEX_BC7_UNORM:       return VK_FORMAT_BC7_UNORM_BLOCK;
        case DEYE_M3_TEX_BC7_SRGB:        return VK_FORMAT_BC7_SRGB_BLOCK;
        case DEYE_M3_TEX_RGBA16_FLOAT:    return VK_FORMAT_R16G16B16A16_SFLOAT;
        case DEYE_M3_TEX_R32_FLOAT:       return VK_FORMAT_R32_SFLOAT;
        default:                          return VK_FORMAT_UNDEFINED;
    }
}

bool deye_vk_format_is_bc(uint32_t fmt) {
    return fmt >= DEYE_M3_TEX_BC1_UNORM && fmt <= DEYE_M3_TEX_BC7_SRGB;
}

static uint32_t vk_texel_block_bytes(uint32_t fmt) {
    switch (fmt) {
        case DEYE_M3_TEX_BC1_UNORM:
        case DEYE_M3_TEX_BC1_SRGB:
        case DEYE_M3_TEX_BC4_UNORM:
            return 8u;
        case DEYE_M3_TEX_BC3_UNORM:
        case DEYE_M3_TEX_BC3_SRGB:
        case DEYE_M3_TEX_BC5_UNORM:
        case DEYE_M3_TEX_BC6H_RGB_UFLOAT:
        case DEYE_M3_TEX_BC6H_RGB_FLOAT:
        case DEYE_M3_TEX_BC7_UNORM:
        case DEYE_M3_TEX_BC7_SRGB:
            return 16u;
        case DEYE_M3_TEX_RGBA16_FLOAT:
            return 8u;
        default:
            return 4u;
    }
}

uint32_t deye_vk_bytes_per_row_default(uint32_t fmt, uint32_t width) {
    if (deye_vk_format_is_bc(fmt)) {
        uint32_t blocks = (width + 3u) / 4u;
        if (blocks == 0) blocks = 1u;
        return blocks * vk_texel_block_bytes(fmt);
    }
    return width * vk_texel_block_bytes(fmt);
}

// -----------------------------------------------------------------------------
// Persistent 64 MB Staging Ring & Batched Upload Command Buffer
// -----------------------------------------------------------------------------

// Call only after older draws have retired.
void deye_vk_discard_smoke(DeyeVkContext *ctx) {
    for (uint32_t i = 0; i < DEYE_VK_MAX_SMOKE_SLOTS; i++) {
        if (ctx->smoke_writes & (1u << i)) deye_vk_destroy_image(ctx->dev, &ctx->smoke_volumes[i]);
        if (ctx->smoke_writes & (1u << (DEYE_VK_MAX_SMOKE_SLOTS + i))) deye_vk_destroy_image(ctx->dev, &ctx->smoke_masks[i]);
    }
    ctx->smoke_writes = 0;
}

// Blood observes transfer failures at end_upload, including failures during
// an intermediate staging-ring flush. Never submit an abandoned recording.
static bool vk_upload_error(DeyeVkContext *ctx) {
    ctx->upload_recording = false;
    ctx->upload_failed = true;
    if (ctx->smoke_writes && !ctx->explicit_upload_batch && !ctx->upload_pending) {
        // A discarded runtime batch may contain several slots Blood already
        // accepted. Retire older draws before dropping their views so later
        // frames use the fallback instead of sampling uninitialized images.
        if (ctx->dev->vk.DeviceWaitIdle(ctx->dev->device) != VK_SUCCESS) return false;
        deye_vk_discard_smoke(ctx);
        ctx->upload_failed = false;
    }
    return false;
}

static bool vk_wait_upload(DeyeVkContext *ctx) {
    if (!ctx->upload_pending) return true;
    VkSemaphoreWaitInfo wi = {
        .sType = VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO,
        .semaphoreCount = 1,
        .pSemaphores = &ctx->upload_sem,
        .pValues = &ctx->upload_fence,
    };
    DeyeVkDevice *d = ctx->dev;
    bool waited = d->vk.WaitSemaphores(d->device, &wi, UINT64_MAX) == VK_SUCCESS;
    if (!waited) {
        // Callers may release failed uploads. Drain the queue before cleanup.
        if (d->vk.DeviceWaitIdle(d->device) != VK_SUCCESS) return vk_upload_error(ctx);
    }
    ctx->upload_pending = false;
    ctx->upload_staging_head = 0;
    bool runtime = ctx->smoke_writes != 0;
    ctx->smoke_writes = 0;
    if (!waited && !runtime) return vk_upload_error(ctx);
    return waited;
}

static bool vk_upload_begin_cmd(DeyeVkContext *ctx, bool runtime_smoke) {
    if (ctx->upload_failed) return false;
    // Smoke can fall back after a discarded recording. Meshes and textures
    // cannot. Keep one failure policy per recording, in either upload order.
    if (ctx->upload_recording) {
        if (runtime_smoke == (ctx->smoke_writes != 0)) return true;
        if (!deye_vk_flush_uploads(ctx, true)) return false;
    }
    // The asynchronous draw flush shares this command pool and staging ring.
    if (!vk_wait_upload(ctx)) return false;
    DeyeVkDevice *d = ctx->dev;
    VkCommandBufferBeginInfo bi = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    if (d->vk.ResetCommandPool(d->device, ctx->upload_cmd_pool, 0) != VK_SUCCESS ||
        d->vk.BeginCommandBuffer(ctx->upload_cmd, &bi) != VK_SUCCESS) {
        // Only the new, empty smoke recording can fail independently. Never
        // clear an error inherited from a preceding submission or wait.
        return runtime_smoke ? false : vk_upload_error(ctx);
    }
    ctx->upload_recording = true;
    ctx->upload_staging_head = 0;
    return true;
}

bool deye_vk_flush_uploads(DeyeVkContext *ctx, bool wait_for_completion) {
    if (!ctx || ctx->upload_failed) return false;
    if (!ctx->upload_recording) return !wait_for_completion || vk_wait_upload(ctx);
    DeyeVkDevice *d = ctx->dev;

    // Memory barrier ensuring all transfer writes are visible to graphics & compute shaders.
    VkMemoryBarrier2 mb = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
        .srcStageMask = VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
        .srcAccessMask = VK_ACCESS_2_TRANSFER_WRITE_BIT,
        .dstStageMask = VK_PIPELINE_STAGE_2_ALL_GRAPHICS_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        .dstAccessMask = VK_ACCESS_2_SHADER_READ_BIT | VK_ACCESS_2_INDEX_READ_BIT | VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT,
    };
    VkDependencyInfo dep = {
        .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
        .memoryBarrierCount = 1,
        .pMemoryBarriers = &mb,
    };
    d->vk.CmdPipelineBarrier2(ctx->upload_cmd, &dep);
    if (d->vk.EndCommandBuffer(ctx->upload_cmd) != VK_SUCCESS) return vk_upload_error(ctx);
    ctx->upload_recording = false;

    VkCommandBufferSubmitInfo cbsi = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
        .commandBuffer = ctx->upload_cmd,
    };
    VkSemaphoreSubmitInfo sig = {
        .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
        .semaphore = ctx->upload_sem,
        .value = ctx->upload_fence + 1u,
        .stageMask = VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
    };
    VkSubmitInfo2 si = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
        .commandBufferInfoCount = 1,
        .pCommandBufferInfos = &cbsi,
        .signalSemaphoreInfoCount = 1,
        .pSignalSemaphoreInfos = &sig,
    };
    if (d->vk.QueueSubmit2(d->gfx_queue, 1, &si, VK_NULL_HANDLE) != VK_SUCCESS) return vk_upload_error(ctx);
    ctx->upload_fence = sig.value;
    ctx->upload_pending = true;
    return !wait_for_completion || vk_wait_upload(ctx);
}

static bool vk_stage_alloc(DeyeVkContext *ctx, VkDeviceSize bytes, bool runtime_smoke, VkDeviceSize *out_off) {
    if (!vk_upload_begin_cmd(ctx, runtime_smoke)) return false;
    if (!bytes || bytes > ctx->upload_staging.size) return vk_upload_error(ctx);
    const VkDeviceSize align = 16u;
    VkDeviceSize off = (ctx->upload_staging_head + align - 1u) & ~(align - 1u);
    if (off + bytes > ctx->upload_staging.size) {
        if (!deye_vk_flush_uploads(ctx, true) || !vk_upload_begin_cmd(ctx, runtime_smoke)) return false;
        off = 0;
    }
    ctx->upload_staging_head = off + bytes;
    *out_off = off;
    return true;
}

static bool vk_upload_device_buffer(DeyeVkContext *ctx, const void *src, size_t byte_len,
                                    VkBufferUsageFlags usage, bool persistent_slab, DeyeVkBuffer *out) {
    if (!ctx || !src || byte_len == 0) return false;
    DeyeVkDevice *d = ctx->dev;
    if (!deye_vk_alloc_buffer(ctx, byte_len, usage | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                              VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
                              persistent_slab, false, out)) {
        return false;
    }

    // Stream in chunks up to DEYE_VK_STAGING_RING_BYTES so even >64 MB Inferno geometry uploads cleanly.
    const uint8_t *ptr = (const uint8_t *)src;
    size_t remaining = byte_len;
    size_t dst_off = 0;
    while (remaining > 0) {
        size_t chunk = (remaining > ctx->upload_staging.size) ? (size_t)ctx->upload_staging.size : remaining;
        VkDeviceSize stg_off = 0;
        if (!vk_stage_alloc(ctx, chunk, false, &stg_off)) {
            deye_vk_destroy_buffer(d, out);
            return false;
        }
        memcpy((uint8_t *)ctx->upload_staging.mapped + stg_off, ptr, chunk);
        VkBufferCopy cp = {.srcOffset = stg_off, .dstOffset = dst_off, .size = chunk};
        d->vk.CmdCopyBuffer(ctx->upload_cmd, ctx->upload_staging.buffer, out->buffer, 1, &cp);
        ptr += chunk;
        dst_off += chunk;
        remaining -= chunk;
    }
    return true;
}

uint64_t deye_m3_begin_upload(uint64_t host, int32_t fd, const uint8_t *pack, size_t pack_len) {
    (void)fd; (void)pack; (void)pack_len;
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || ctx->explicit_upload_batch) return 0;
    if (!vk_upload_begin_cmd(ctx, false)) return 0;
    ctx->explicit_upload_batch = true;
    return 1;
}

uint64_t deye_m3_end_upload(uint64_t host) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    ctx->explicit_upload_batch = false;
    return deye_vk_flush_uploads(ctx, true) && deye_vk_sync_bindless_descriptors(ctx);
}

// -----------------------------------------------------------------------------
// Bindless Descriptor Synchronization (Set 0)
// -----------------------------------------------------------------------------

bool deye_vk_sync_bindless_descriptors(DeyeVkContext *ctx) {
    if (!ctx || !ctx->dev || !ctx->bindless_set) return false;
    DeyeVkDevice *d = ctx->dev;

    if (ctx->tex2d_dirty && ctx->def_white_2d.view) {
        uint32_t count = ctx->tex2d_capacity;
        if (count == 0) count = 1;
        if (count > d->max_bindless_2d) count = d->max_bindless_2d;
        VkDescriptorImageInfo *infos = (VkDescriptorImageInfo *)malloc(count * sizeof(VkDescriptorImageInfo));
        if (infos) {
            for (uint32_t i = 0; i < count; i++) {
                VkImageView v = (ctx->tex2d_slots && i < ctx->tex2d_capacity && ctx->tex2d_slots[i].view)
                    ? ctx->tex2d_slots[i].view
                    : ctx->def_white_2d.view;
                infos[i] = (VkDescriptorImageInfo){
                    .imageView = v,
                    .imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                };
            }
            VkWriteDescriptorSet w = {
                .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                .dstSet = ctx->bindless_set,
                .dstBinding = 0,
                .dstArrayElement = 0,
                .descriptorCount = count,
                .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
                .pImageInfo = infos,
            };
            d->vk.UpdateDescriptorSets(d->device, 1, &w, 0, NULL);
            free(infos);
        } else return false;
        ctx->tex2d_dirty = false;
    }

    if (ctx->parallax_dirty && ctx->def_cube.view) {
        VkDescriptorImageInfo infos[DEYE_VK_MAX_PARALLAX_CUBES];
        for (uint32_t i = 0; i < DEYE_VK_MAX_PARALLAX_CUBES; i++) {
            infos[i] = (VkDescriptorImageInfo){
                .imageView = ctx->parallax_cubes[i].view ? ctx->parallax_cubes[i].view : ctx->def_cube.view,
                .imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
            };
        }
        VkWriteDescriptorSet w = {
            .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = ctx->bindless_set,
            .dstBinding = 1,
            .dstArrayElement = 0,
            .descriptorCount = DEYE_VK_MAX_PARALLAX_CUBES,
            .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
            .pImageInfo = infos,
        };
        d->vk.UpdateDescriptorSets(d->device, 1, &w, 0, NULL);
        ctx->parallax_dirty = false;
    }
    return !ctx->tex2d_dirty && !ctx->parallax_dirty;
}

// -----------------------------------------------------------------------------
// Image Upload Helpers (2D, Cube, CubeArray, 3D)
// -----------------------------------------------------------------------------

static bool vk_upload_2d_image(DeyeVkContext *ctx, uint32_t format, uint32_t width, uint32_t height,
                               const DeyeM3MipSlice *mips, size_t mip_count,
                               bool persistent_slab, bool allow_mip_cap, DeyeVkImage *out) {
    VkFormat vf = deye_vk_pixel_format(format);
    if (vf == VK_FORMAT_UNDEFINED || !width || !height || !mips || mip_count == 0 || mip_count > 32) return false;

    // Respect max_tex_dim (e.g. 1024 on Low/Medium -> skip mip 0 of 2048^2 BC7 textures = 4x VRAM savings!).
    // Never downcap single-mip textures, lightmaps (R16F/BC6H/R32F), or when max_tex_dim == 0.
    size_t first_mip = 0;
    if (allow_mip_cap && ctx->max_tex_dim > 0 && mip_count > 1 &&
        format != DEYE_M3_TEX_BC6H_RGB_UFLOAT && format != DEYE_M3_TEX_BC6H_RGB_FLOAT &&
        format != DEYE_M3_TEX_RGBA16_FLOAT && format != DEYE_M3_TEX_R32_FLOAT) {
        while (first_mip + 1u < mip_count) {
            uint32_t mw = mips[first_mip].width ? mips[first_mip].width : (width >> first_mip ? width >> first_mip : 1u);
            uint32_t mh = mips[first_mip].height ? mips[first_mip].height : (height >> first_mip ? height >> first_mip : 1u);
            if (mw <= ctx->max_tex_dim && mh <= ctx->max_tex_dim) break;
            first_mip++;
        }
    }

    uint32_t base_w = mips[first_mip].width ? mips[first_mip].width : (width >> first_mip ? width >> first_mip : 1u);
    uint32_t base_h = mips[first_mip].height ? mips[first_mip].height : (height >> first_mip ? height >> first_mip : 1u);
    uint32_t levels = (uint32_t)(mip_count - first_mip);
    const bool is_bc = deye_vk_format_is_bc(format);
    const uint32_t blk_bytes = vk_texel_block_bytes(format);
    const uint32_t block = is_bc ? 4u : 1u;
    // Validate before recording a barrier referencing the destination. An
    // invalid upgrade must neither submit a partial image nor retire its slot.
    for (uint32_t m = 0; m < levels; m++) {
        const DeyeM3MipSlice *s = &mips[first_mip + m];
        uint32_t mw = base_w >> m ? base_w >> m : 1u;
        uint32_t mh = base_h >> m ? base_h >> m : 1u;
        uint64_t min_row = ((uint64_t)mw + block - 1u) / block * blk_bytes;
        uint64_t rows = ((uint64_t)mh + block - 1u) / block;
        uint64_t pitch = s->bytes_per_row ? s->bytes_per_row : min_row;
        if (!s->data || (s->width && s->width != mw) || (s->height && s->height != mh) ||
            pitch < min_row || pitch > UINT32_MAX || pitch % blk_bytes ||
            (rows - 1u) * pitch + min_row > s->byte_len || s->byte_len > ctx->upload_staging.size) return false;
    }

    VkImageCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .imageType = VK_IMAGE_TYPE_2D,
        .format = vf,
        .extent = {base_w, base_h, 1u},
        .mipLevels = levels,
        .arrayLayers = 1,
        .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };
    if (!deye_vk_alloc_image(ctx, &ci, VK_IMAGE_VIEW_TYPE_2D, VK_IMAGE_ASPECT_COLOR_BIT,
                             persistent_slab, false, false, out)) {
        return false;
    }

    if (!vk_upload_begin_cmd(ctx, false)) {
        deye_vk_destroy_image(ctx->dev, out);
        return false;
    }
    deye_vk_transition_image(&ctx->dev->vk, ctx->upload_cmd, out, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                             VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT);

    for (uint32_t m = 0; m < levels; m++) {
        const DeyeM3MipSlice *s = &mips[first_mip + m];
        uint32_t mw = s->width ? s->width : (base_w >> m ? base_w >> m : 1u);
        uint32_t mh = s->height ? s->height : (base_h >> m ? base_h >> m : 1u);
        uint32_t bpr = s->bytes_per_row ? s->bytes_per_row : deye_vk_bytes_per_row_default(format, mw);
        uint32_t row_texels = is_bc ? ((bpr / blk_bytes) * 4u) : (bpr / blk_bytes);
        if (row_texels < mw) row_texels = mw;

        VkDeviceSize stg_off = 0;
        if (!vk_stage_alloc(ctx, s->byte_len, false, &stg_off)) {
            deye_vk_destroy_image(ctx->dev, out);
            return false;
        }
        memcpy((uint8_t *)ctx->upload_staging.mapped + stg_off, s->data, s->byte_len);

        VkBufferImageCopy bic = {
            .bufferOffset = stg_off,
            .bufferRowLength = row_texels,
            .bufferImageHeight = 0,
            .imageSubresource = {
                .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT,
                .mipLevel = m,
                .baseArrayLayer = 0,
                .layerCount = 1,
            },
            .imageExtent = {mw, mh, 1u},
        };
        ctx->dev->vk.CmdCopyBufferToImage(ctx->upload_cmd, ctx->upload_staging.buffer, out->image,
                                          VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bic);
    }

    deye_vk_transition_image(&ctx->dev->vk, ctx->upload_cmd, out, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                             VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
                             VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    return true;
}

static bool vk_upload_cube_image(DeyeVkContext *ctx, uint32_t format, uint32_t size,
                                 uint32_t cube_count, uint32_t mip_count,
                                 const DeyeM3MipSlice *slices, size_t total_slices,
                                 bool is_array, bool persistent_slab, DeyeVkImage *out) {
    VkFormat vf = deye_vk_pixel_format(format);
    if (vf == VK_FORMAT_UNDEFINED || !size || !cube_count || !mip_count || !slices) return false;
    if (total_slices < (size_t)cube_count * 6u * (size_t)mip_count) return false;

    VkImageCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .flags = VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT,
        .imageType = VK_IMAGE_TYPE_2D,
        .format = vf,
        .extent = {size, size, 1u},
        .mipLevels = mip_count,
        .arrayLayers = cube_count * 6u,
        .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };
    VkImageViewType vt = is_array ? VK_IMAGE_VIEW_TYPE_CUBE_ARRAY : VK_IMAGE_VIEW_TYPE_CUBE;
    if (!deye_vk_alloc_image(ctx, &ci, vt, VK_IMAGE_ASPECT_COLOR_BIT, persistent_slab, false, false, out)) {
        return false;
    }

    if (!vk_upload_begin_cmd(ctx, false)) {
        deye_vk_destroy_image(ctx->dev, out);
        return false;
    }
    deye_vk_transition_image(&ctx->dev->vk, ctx->upload_cmd, out, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                             VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT);

    const bool is_bc = deye_vk_format_is_bc(format);
    const uint32_t blk_bytes = vk_texel_block_bytes(format);
    for (uint32_t c = 0; c < cube_count; c++) {
        for (uint32_t f = 0; f < 6u; f++) {
            uint32_t layer = c * 6u + f;
            for (uint32_t m = 0; m < mip_count; m++) {
                const DeyeM3MipSlice *s = &slices[(size_t)layer * (size_t)mip_count + m];
                if (!s->data || s->byte_len == 0) continue;
                uint32_t ms = s->width ? s->width : (size >> m ? size >> m : 1u);
                uint32_t bpr = s->bytes_per_row ? s->bytes_per_row : deye_vk_bytes_per_row_default(format, ms);
                uint32_t row_texels = is_bc ? ((bpr / blk_bytes) * 4u) : (bpr / blk_bytes);
                if (row_texels < ms) row_texels = ms;

                VkDeviceSize stg_off = 0;
                if (!vk_stage_alloc(ctx, s->byte_len, false, &stg_off)) {
                    deye_vk_destroy_image(ctx->dev, out);
                    return false;
                }
                memcpy((uint8_t *)ctx->upload_staging.mapped + stg_off, s->data, s->byte_len);

                VkBufferImageCopy bic = {
                    .bufferOffset = stg_off,
                    .bufferRowLength = row_texels,
                    .imageSubresource = {
                        .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT,
                        .mipLevel = m,
                        .baseArrayLayer = layer,
                        .layerCount = 1,
                    },
                    .imageExtent = {ms, ms, 1u},
                };
                ctx->dev->vk.CmdCopyBufferToImage(ctx->upload_cmd, ctx->upload_staging.buffer, out->image,
                                                  VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bic);
            }
        }
    }

    deye_vk_transition_image(&ctx->dev->vk, ctx->upload_cmd, out, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                             VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    return true;
}

static bool vk_upload_3d_rows(DeyeVkContext *ctx, VkFormat vf, uint32_t w, uint32_t h, uint32_t d_sz,
                              const uint8_t *bytes, size_t byte_len, uint32_t row_texels,
                              bool persistent_slab, bool runtime_smoke, DeyeVkImage *out) {
    if (vf == VK_FORMAT_UNDEFINED || !w || !h || !d_sz || !bytes || byte_len == 0 || byte_len % d_sz) return false;
    VkImageCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .imageType = VK_IMAGE_TYPE_3D,
        .format = vf,
        .extent = {w, h, d_sz},
        .mipLevels = 1,
        .arrayLayers = 1,
        .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };
    // Recycled smoke slots can still be sampled by older draws. Update the
    // same image behind its read -> transfer barrier instead of freeing it.
    const bool reuse = out->image != VK_NULL_HANDLE;
    if (reuse && (out->width != w || out->height != h || out->depth != d_sz || out->format != vf)) return false;
    if (!reuse && !deye_vk_alloc_image(ctx, &ci, VK_IMAGE_VIEW_TYPE_3D, VK_IMAGE_ASPECT_COLOR_BIT,
                                       persistent_slab, false, false, out)) {
        return false;
    }

    // Large volumes can exceed the staging ring. Split at depth boundaries
    // so the source row pitch and compressed block layout stay unchanged.
    const size_t slice_bytes = byte_len / d_sz;
    if (!slice_bytes || slice_bytes > ctx->upload_staging.size) {
        if (!reuse) deye_vk_destroy_image(ctx->dev, out);
        return false;
    }
    const VkDeviceSize capacity = ctx->upload_staging.size / slice_bytes;
    for (uint32_t z = 0; z < d_sz; ) {
        uint32_t count = d_sz - z;
        if (count > capacity) count = (uint32_t)capacity;
        const size_t chunk = slice_bytes * count;
        VkDeviceSize stg_off = 0;
        if (!vk_stage_alloc(ctx, chunk, runtime_smoke, &stg_off)) {
            if (!reuse) deye_vk_destroy_image(ctx->dev, out);
            return false;
        }
        memcpy((uint8_t *)ctx->upload_staging.mapped + stg_off, bytes + z * slice_bytes, chunk);
        if (!z) {
            deye_vk_transition_image(&ctx->dev->vk, ctx->upload_cmd, out, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                                     VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT);
        }
        VkBufferImageCopy bic = {
            .bufferOffset = stg_off,
            .bufferRowLength = row_texels,
            .imageSubresource = {.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .mipLevel = 0, .baseArrayLayer = 0, .layerCount = 1},
            .imageOffset = {0, 0, (int32_t)z},
            .imageExtent = {w, h, count},
        };
        ctx->dev->vk.CmdCopyBufferToImage(ctx->upload_cmd, ctx->upload_staging.buffer, out->image,
                                          VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bic);
        z += count;
    }
    deye_vk_transition_image(&ctx->dev->vk, ctx->upload_cmd, out, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                             VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    return true;
}

static bool vk_upload_3d_image(DeyeVkContext *ctx, VkFormat vf, uint32_t w, uint32_t h, uint32_t d_sz,
                               const uint8_t *bytes, size_t byte_len, bool persistent_slab, DeyeVkImage *out) {
    return vk_upload_3d_rows(ctx, vf, w, h, d_sz, bytes, byte_len, 0, persistent_slab, false, out);
}

// -----------------------------------------------------------------------------
// Default Fallback Textures & Dummy SSBO (Zero Null Bindings)
// -----------------------------------------------------------------------------

bool deye_vk_make_defaults(DeyeVkContext *ctx) {
    const uint8_t white[4] = {255, 255, 255, 255};
    const uint8_t black[4] = {0, 0, 0, 0};
    const uint8_t flat_n[4] = {128, 128, 255, 255};
    const uint8_t sky_px[4] = {168, 194, 219, 255};

    DeyeM3MipSlice s_w = {white, 4, 1, 1, 1, 4, 4};
    DeyeM3MipSlice s_b = {black, 4, 1, 1, 1, 4, 4};
    DeyeM3MipSlice s_n = {flat_n, 4, 1, 1, 1, 4, 4};
    if (!vk_upload_2d_image(ctx, DEYE_M3_TEX_RGBA8_UNORM, 1, 1, &s_w, 1, true, false, &ctx->def_white_2d)) return false;
    if (!vk_upload_2d_image(ctx, DEYE_M3_TEX_RGBA8_UNORM, 1, 1, &s_b, 1, true, false, &ctx->def_black_2d)) return false;
    if (!vk_upload_2d_image(ctx, DEYE_M3_TEX_RGBA8_UNORM, 1, 1, &s_n, 1, true, false, &ctx->def_flat_normal_2d)) return false;
    if (!vk_upload_2d_image(ctx, DEYE_M3_TEX_RGBA8_UNORM, 1, 1, &s_n, 1, true, false, &ctx->def_noise_2d)) return false;
    if (!vk_upload_2d_image(ctx, DEYE_M3_TEX_RGBA8_UNORM, 1, 1, &s_w, 1, true, false, &ctx->def_palette_2d)) return false;

    DeyeM3MipSlice cube_s[6];
    DeyeM3MipSlice cube_b[6];
    for (int f = 0; f < 6; f++) {
        cube_s[f] = (DeyeM3MipSlice){sky_px, 4, 1, 1, 1, 4, 4};
        cube_b[f] = (DeyeM3MipSlice){black, 4, 1, 1, 1, 4, 4};
    }
    if (!vk_upload_cube_image(ctx, DEYE_M3_TEX_RGBA8_UNORM, 1, 1, 1, cube_s, 6, false, true, &ctx->def_cube)) return false;
    if (!vk_upload_cube_image(ctx, DEYE_M3_TEX_RGBA8_UNORM, 1, 1, 1, cube_b, 6, true, true, &ctx->def_cube_array)) return false;
    if (!vk_upload_3d_image(ctx, VK_FORMAT_R8G8B8A8_UNORM, 1, 1, 1, black, 4, true, &ctx->def_vol_3d)) return false;
    if (!vk_upload_3d_image(ctx, VK_FORMAT_R8G8B8A8_UNORM, 1, 1, 1, flat_n, 4, true, &ctx->def_smoke_noise_3d)) return false;

    uint8_t lut2[2 * 2 * 2 * 4];
    for (uint32_t z = 0; z < 2; z++) {
        for (uint32_t y = 0; y < 2; y++) {
            for (uint32_t x = 0; x < 2; x++) {
                size_t o = ((z * 2u + y) * 2u + x) * 4u;
                lut2[o + 0] = (uint8_t)(x * 255u);
                lut2[o + 1] = (uint8_t)(y * 255u);
                lut2[o + 2] = (uint8_t)(z * 255u);
                lut2[o + 3] = 255u;
            }
        }
    }
    if (!vk_upload_3d_image(ctx, VK_FORMAT_R8G8B8A8_UNORM, 2, 2, 2, lut2, sizeof(lut2), true, &ctx->def_lut_3d)) return false;

    uint8_t zero_block[1024];
    memset(zero_block, 0, sizeof(zero_block));
    if (!vk_upload_device_buffer(ctx, zero_block, sizeof(zero_block),
                                  VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT | VK_BUFFER_USAGE_INDEX_BUFFER_BIT,
                                  true, &ctx->dummy_ssbo)) return false;

    if (!deye_vk_flush_uploads(ctx, true)) return false;
    ctx->tex2d_dirty = true;
    ctx->parallax_dirty = true;
    return deye_vk_sync_bindless_descriptors(ctx);
}

// -----------------------------------------------------------------------------
// Geometry & Scene Tables Public ABI
// -----------------------------------------------------------------------------

uint64_t deye_m3_upload_geometry(uint64_t host, const uint8_t *bytes, size_t byte_len) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || !bytes || byte_len == 0) return 0;
    deye_vk_destroy_buffer(ctx->dev, &ctx->geom_buf);
    return vk_upload_device_buffer(ctx, bytes, byte_len,
                                   VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_INDEX_BUFFER_BIT,
                                   false, &ctx->geom_buf) ? 1u : 0u;
}

uint64_t deye_m3_upload_slots(uint64_t host, const DeyeM3Slot *slots, size_t count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || !slots || count == 0) return 0;
    deye_vk_destroy_buffer(ctx->dev, &ctx->slots_buf);
    return vk_upload_device_buffer(ctx, slots, count * sizeof(DeyeM3Slot),
                                   VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, false, &ctx->slots_buf) ? 1u : 0u;
}

uint64_t deye_m3_upload_materials(uint64_t host, const DeyeM3Material *mats, size_t count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || !mats || count == 0) return 0;
    deye_vk_destroy_buffer(ctx->dev, &ctx->materials_buf);
    return vk_upload_device_buffer(ctx, mats, count * sizeof(DeyeM3Material),
                                   VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, false, &ctx->materials_buf) ? 1u : 0u;
}

uint64_t deye_m3_upload_batches(uint64_t host, const DeyeM3DrawBatch *batches, size_t count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    free(ctx->batches);
    ctx->batches = NULL;
    ctx->batch_count = 0;
    if (!batches || count == 0) return 1u;
    ctx->batches = (DeyeM3DrawBatch *)malloc(count * sizeof(DeyeM3DrawBatch));
    if (!ctx->batches) return 0;
    memcpy(ctx->batches, batches, count * sizeof(DeyeM3DrawBatch));
    ctx->batch_count = count;
    return 1u;
}

uint64_t deye_m3_upload_batch_bounds(uint64_t host, const float *aabb_min_max_6f, size_t batch_count) {
    // Vulkan draws Blood's visible batch list. A nonzero return would allow
    // Blood to omit the CPU list and require Metal-style GPU culling.
    (void)host; (void)aabb_min_max_6f; (void)batch_count;
    return 0;
}

uint64_t deye_m3_upload_probes(uint64_t host, const DeyeM3ProbeVolume *vols, size_t count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    if (!vols || count == 0) return 1u;
    deye_vk_destroy_buffer(ctx->dev, &ctx->probe_vols_buf);
    return vk_upload_device_buffer(ctx, vols, count * sizeof(DeyeM3ProbeVolume),
                                   VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, false, &ctx->probe_vols_buf) ? 1u : 0u;
}

uint64_t deye_m3_upload_env_maps(uint64_t host, const DeyeM3EnvMapVolume *vols, size_t count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    if (!vols || count == 0) return 1u;
    deye_vk_destroy_buffer(ctx->dev, &ctx->env_maps_buf);
    return vk_upload_device_buffer(ctx, vols, count * sizeof(DeyeM3EnvMapVolume),
                                   VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, false, &ctx->env_maps_buf) ? 1u : 0u;
}

uint64_t deye_m3_upload_indoor_lights(uint64_t host, const DeyeM3IndoorLight *lights, size_t count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    if (!lights || count == 0) return 1u;
    deye_vk_destroy_buffer(ctx->dev, &ctx->indoor_lights_buf);
    return vk_upload_device_buffer(ctx, lights, count * sizeof(DeyeM3IndoorLight),
                                   VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, false, &ctx->indoor_lights_buf) ? 1u : 0u;
}

uint64_t deye_m3_upload_slot_lists(uint64_t host, const uint32_t *indices, size_t count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    if (!indices || count == 0) return 1u;
    deye_vk_destroy_buffer(ctx->dev, &ctx->slot_lists_buf);
    return vk_upload_device_buffer(ctx, indices, count * sizeof(uint32_t),
                                   VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, false, &ctx->slot_lists_buf) ? 1u : 0u;
}

// -----------------------------------------------------------------------------
// Bindless 2D, Cube, 3D, Fire, and Flipbook Texture Public ABI
// -----------------------------------------------------------------------------

static bool vk_ensure_tex2d_capacity(DeyeVkContext *ctx, uint32_t cap) {
    if (cap > ctx->dev->max_bindless_2d) return false;
    if (cap <= ctx->tex2d_capacity) return true;
    DeyeVkImage *n = (DeyeVkImage *)realloc(ctx->tex2d_slots, cap * sizeof(DeyeVkImage));
    if (!n) return false;
    memset(&n[ctx->tex2d_capacity], 0, (cap - ctx->tex2d_capacity) * sizeof(DeyeVkImage));
    for (uint32_t i = ctx->tex2d_capacity; i < cap; i++) n[i].export_fd = -1;
    ctx->tex2d_slots = n;
    ctx->tex2d_capacity = cap;
    ctx->tex2d_dirty = true;
    return true;
}

uint64_t deye_m3_reserve_textures(uint64_t host, uint32_t capacity) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    return vk_ensure_tex2d_capacity(ctx, capacity) ? 1u : 0u;
}

static bool vk_ensure_shared_tex_capacity(DeyeVkContext *ctx, uint32_t cap) {
    if (cap > 65536u) return false;
    if (cap <= ctx->shared_tex_capacity) return true;
    DeyeVkImage *n = (DeyeVkImage *)realloc(ctx->shared_tex_slots, cap * sizeof(DeyeVkImage));
    if (!n) return false;
    memset(&n[ctx->shared_tex_capacity], 0, (cap - ctx->shared_tex_capacity) * sizeof(DeyeVkImage));
    for (uint32_t i = ctx->shared_tex_capacity; i < cap; i++) n[i].export_fd = -1;
    ctx->shared_tex_slots = n;
    ctx->shared_tex_capacity = cap;
    return true;
}

uint64_t deye_m3_upload_texture_2d(uint64_t host, uint32_t slot, uint32_t format,
                                   uint32_t width, uint32_t height,
                                   const DeyeM3MipSlice *mips, size_t mip_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || slot == DEYE_M3_NONE) return 0;
    if ((slot & DEYE_M3_SHARED_TEX_FLAG) != 0u) {
        uint32_t idx = slot & ~DEYE_M3_SHARED_TEX_FLAG;
        if (!vk_ensure_shared_tex_capacity(ctx, idx + 1u)) return 0;
        deye_vk_destroy_image(ctx->dev, &ctx->shared_tex_slots[idx]);
        // Shared texture slots outlive the map slabs reclaimed by reset_map.
        return vk_upload_2d_image(ctx, format, width, height, mips, mip_count, true, false, &ctx->shared_tex_slots[idx]) ? 1u : 0u;
    }
    if (slot >= ctx->dev->max_bindless_2d) return 0;
    if (!vk_ensure_tex2d_capacity(ctx, slot + 1u)) return 0;
    deye_vk_destroy_image(ctx->dev, &ctx->tex2d_slots[slot]);
    if (!vk_upload_2d_image(ctx, format, width, height, mips, mip_count, false, true, &ctx->tex2d_slots[slot])) {
        return 0;
    }
    ctx->tex2d_dirty = true;
    return 1u;
}

uint64_t deye_m3_upload_sky_cube(uint64_t host, uint32_t format, uint32_t size,
                                 const DeyeM3MipSlice *faces_and_mips, size_t mip_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || mip_count == 0) return 0;
    deye_vk_destroy_image(ctx->dev, &ctx->sky_cube);
    return vk_upload_cube_image(ctx, format, size, 1, (uint32_t)mip_count,
                                faces_and_mips, 6u * mip_count, false, false, &ctx->sky_cube) ? 1u : 0u;
}

uint64_t deye_m3_upload_parallax_cube(uint64_t host, uint32_t slot, uint32_t format, uint32_t size,
                                      const DeyeM3MipSlice *faces_and_mips, size_t mip_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || slot >= DEYE_VK_MAX_PARALLAX_CUBES || mip_count == 0) return 0;
    deye_vk_destroy_image(ctx->dev, &ctx->parallax_cubes[slot]);
    if (!vk_upload_cube_image(ctx, format, size, 1, (uint32_t)mip_count,
                              faces_and_mips, 6u * mip_count, false, false, &ctx->parallax_cubes[slot])) {
        return 0;
    }
    ctx->parallax_dirty = true;
    return 1u;
}

uint64_t deye_m3_upload_env_cube_array(uint64_t host, uint32_t format, uint32_t size,
                                       uint32_t cube_count, uint32_t mip_count,
                                       const DeyeM3MipSlice *slices, size_t total_slice_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || cube_count == 0 || mip_count == 0) return 0;
    deye_vk_destroy_image(ctx->dev, &ctx->env_cube_array);
    return vk_upload_cube_image(ctx, format, size, cube_count, mip_count,
                                slices, total_slice_count, true, false, &ctx->env_cube_array) ? 1u : 0u;
}

uint64_t deye_m3_upload_probe_3d(uint64_t host, uint32_t shadow, uint32_t format,
                                 uint32_t width, uint32_t height, uint32_t depth, uint32_t bytes_per_row,
                                 const uint8_t *bytes, size_t byte_len) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    const uint32_t block = deye_vk_format_is_bc(format) ? 4u : 1u;
    const uint32_t block_bytes = vk_texel_block_bytes(format);
    if (!ctx || shadow > 1 || !width || !height || !depth || !bytes || !bytes_per_row ||
        width % block || height % block || bytes_per_row % block_bytes) return 0;
    const uint32_t row_texels = bytes_per_row / block_bytes * block;
    const uint64_t rows = (uint64_t)(height / block) * depth;
    if (row_texels < width || byte_len % bytes_per_row || byte_len / bytes_per_row != rows) return 0;
    DeyeVkImage *out = shadow ? &ctx->probe_shadows_3d : &ctx->probe_irradiance_3d;
    deye_vk_destroy_image(ctx->dev, out);
    return vk_upload_3d_rows(ctx, deye_vk_pixel_format(format), width, height, depth,
                             bytes, byte_len, row_texels, false, false, out) ? 1u : 0u;
}

uint64_t deye_m3_upload_lut_3d(uint64_t host, uint32_t dim, const uint8_t *rgba8, size_t byte_len) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || dim < 2 || dim > 64 || !rgba8 || byte_len < (size_t)dim * dim * dim * 4u) return 0;
    deye_vk_destroy_image(ctx->dev, &ctx->lut_3d);
    return vk_upload_3d_image(ctx, VK_FORMAT_R8G8B8A8_UNORM, dim, dim, dim,
                              rgba8, (size_t)dim * dim * dim * 4u, false, &ctx->lut_3d) ? 1u : 0u;
}

uint64_t deye_m3_upload_smoke_noise_3d(uint64_t host, uint32_t dim, const uint8_t *rgba8_or_r8, size_t byte_len) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || dim == 0 || !rgba8_or_r8 || byte_len == 0) return 0;
    size_t voxels = (size_t)dim * dim * dim;
    deye_vk_destroy_image(ctx->dev, &ctx->smoke_noise_3d);
    if (byte_len >= voxels * 4u) {
        return vk_upload_3d_image(ctx, VK_FORMAT_R8G8B8A8_UNORM, dim, dim, dim,
                                  rgba8_or_r8, voxels * 4u, true, &ctx->smoke_noise_3d) ? 1u : 0u;
    }
    if (byte_len >= voxels) {
        return vk_upload_3d_image(ctx, VK_FORMAT_R8_UNORM, dim, dim, dim,
                                  rgba8_or_r8, voxels, true, &ctx->smoke_noise_3d) ? 1u : 0u;
    }
    return 0;
}

static bool vk_upload_smoke(DeyeVkContext *ctx, DeyeVkImage *slot, uint32_t bit,
                            uint32_t dim, const uint8_t *rgba8, size_t byte_len) {
    const bool runtime = bit && !ctx->explicit_upload_batch;
    if (ctx->upload_failed) return false;
    // Each runtime grid fits in the staging ring. Never publish half a slot.
    if (runtime && byte_len > ctx->upload_staging.size) return false;
    bool ok = vk_upload_3d_rows(ctx, VK_FORMAT_R8G8B8A8_UNORM, dim, dim, dim,
                                rgba8, byte_len, 0, true, runtime, slot);
    if (ok && runtime) ctx->smoke_writes |= bit;
    return ok;
}

uint64_t deye_m3_upload_smoke_volume_3d(uint64_t host, uint32_t volume_id, uint32_t dim,
                                        const uint8_t *rgba8, size_t byte_len) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || volume_id >= DEYE_VK_MAX_SMOKE_SLOTS || dim == 0 || !rgba8 || byte_len < (size_t)dim * dim * dim * 4u) return 0;
    // Volume zero is the map's default. It belongs to map preparation.
    return vk_upload_smoke(ctx, &ctx->smoke_volumes[volume_id], volume_id ? 1u << volume_id : 0,
                           dim, rgba8, (size_t)dim * dim * dim * 4u);
}

uint64_t deye_m3_upload_smoke_mask_3d(uint64_t host, uint32_t mask_id, uint32_t dim,
                                      const uint8_t *rgba8, size_t byte_len) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || mask_id >= DEYE_VK_MAX_SMOKE_SLOTS || dim == 0 || !rgba8 || byte_len < (size_t)dim * dim * dim * 4u) return 0;
    return vk_upload_smoke(ctx, &ctx->smoke_masks[mask_id], 1u << (DEYE_VK_MAX_SMOKE_SLOTS + mask_id),
                           dim, rgba8, (size_t)dim * dim * dim * 4u);
}

uint64_t deye_m3_upload_fire_assets(uint64_t host,
                                    uint32_t noise_w, uint32_t noise_h, const uint8_t *noise_rgba8, size_t noise_len,
                                    uint32_t pal_w, uint32_t pal_h, const uint8_t *pal_rgba8, size_t pal_len) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    if (noise_rgba8 && noise_len > 0) {
        deye_vk_destroy_image(ctx->dev, &ctx->fire_noise_2d);
        DeyeM3MipSlice s = {noise_rgba8, noise_len, noise_w, noise_h, 1, noise_w * 4u, 0};
        if (!vk_upload_2d_image(ctx, DEYE_M3_TEX_RGBA8_UNORM, noise_w, noise_h, &s, 1, true, false, &ctx->fire_noise_2d)) return 0;
    }
    if (pal_rgba8 && pal_len > 0) {
        deye_vk_destroy_image(ctx->dev, &ctx->fire_palette_2d);
        DeyeM3MipSlice s = {pal_rgba8, pal_len, pal_w, pal_h, 1, pal_w * 4u, 0};
        if (!vk_upload_2d_image(ctx, DEYE_M3_TEX_RGBA8_UNORM, pal_w, pal_h, &s, 1, true, false, &ctx->fire_palette_2d)) return 0;
    }
    return 1u;
}

uint64_t deye_m3_upload_flipbook(uint64_t host, uint32_t book_slot, uint32_t format,
                                 uint32_t width, uint32_t height,
                                 const DeyeM3MipSlice *mips, size_t mip_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || book_slot >= DEYE_VK_MAX_FLIPBOOKS) return 0;
    deye_vk_destroy_image(ctx->dev, &ctx->flipbooks[book_slot]);
    return vk_upload_2d_image(ctx, format, width, height, mips, mip_count, true, false, &ctx->flipbooks[book_slot]) ? 1u : 0u;
}

// -----------------------------------------------------------------------------
// Pointer-Free Slice-Based Texture Uploaders (Blood FFI)
// -----------------------------------------------------------------------------

static bool vk_descs_to_slices(const uint8_t *bytes, size_t bytes_len,
                               const DeyeM3MipDesc *descs, size_t count,
                               DeyeM3MipSlice *out_slices) {
    if (!descs || count == 0 || (!bytes && bytes_len > 0)) return false;
    for (size_t i = 0; i < count; i++) {
        const DeyeM3MipDesc *d = &descs[i];
        if (d->byte_offset > bytes_len || (size_t)d->byte_len > bytes_len - (size_t)d->byte_offset) {
            return false;
        }
        out_slices[i].data = (d->byte_len > 0 && bytes) ? (bytes + d->byte_offset) : NULL;
        out_slices[i].byte_len = d->byte_len;
        out_slices[i].width = d->width;
        out_slices[i].height = d->height;
        out_slices[i].depth = 1u;
        out_slices[i].bytes_per_row = d->bytes_per_row;
        out_slices[i].bytes_per_image = 0u;
    }
    return true;
}

// Individual texture results are optional to Blood. Its enclosing map batch
// must still report a failed allocation or invalid transfer at end_upload.
static uint64_t vk_texture_error(uint64_t host) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (ctx && ctx->explicit_upload_batch) vk_upload_error(ctx);
    return 0;
}

uint64_t deye_m3_upload_texture_2d_buf(uint64_t host, uint32_t slot, uint32_t format,
                                       uint32_t width, uint32_t height,
                                       const uint8_t *bytes, size_t bytes_len,
                                       const DeyeM3MipDesc *mips, size_t mip_count) {
    if (!mips || mip_count == 0 || mip_count > 32u) return vk_texture_error(host);
    DeyeM3MipSlice slices[32];
    if (!vk_descs_to_slices(bytes, bytes_len, mips, mip_count, slices)) return vk_texture_error(host);
    return deye_m3_upload_texture_2d(host, slot, format, width, height, slices, mip_count) ? 1u : vk_texture_error(host);
}

uint64_t deye_m3_upgrade_texture_2d_buf(uint64_t host, uint32_t slot, uint32_t format,
                                        uint32_t width, uint32_t height,
                                        const uint8_t *bytes, size_t bytes_len,
                                        const DeyeM3MipDesc *mips, size_t mip_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || ctx->explicit_upload_batch || ctx->upload_recording || ctx->upload_failed ||
        !ctx->bindless_set || slot >= ctx->tex2d_capacity || !ctx->tex2d_slots[slot].image ||
        !mips || !mip_count || mip_count > 32u) return 0;
    DeyeM3MipSlice slices[32];
    if (!vk_descs_to_slices(bytes, bytes_len, mips, mip_count, slices)) return 0;

    // Upgrades are synchronous on Vulkan. The ALL_COMMANDS signal retires
    // prior draws on this same queue before replacing their descriptor.
    if (!vk_wait_upload(ctx)) return 0;
    DeyeVkImage next = {.export_fd = -1};
    if (!vk_upload_2d_image(ctx, format, width, height, slices, mip_count, false, true, &next) ||
        !deye_vk_flush_uploads(ctx, true)) {
        deye_vk_destroy_image(ctx->dev, &next);
        // A failed standalone submit didn't modify the placeholder.
        if (!ctx->upload_pending) ctx->upload_failed = false;
        return 0;
    }
    VkDescriptorImageInfo info = {.imageView = next.view, .imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkWriteDescriptorSet w = {
        .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ctx->bindless_set,
        .dstBinding = 0, .dstArrayElement = slot, .descriptorCount = 1,
        .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .pImageInfo = &info,
    };
    ctx->dev->vk.UpdateDescriptorSets(ctx->dev->device, 1, &w, 0, NULL);
    deye_vk_destroy_image(ctx->dev, &ctx->tex2d_slots[slot]);
    ctx->tex2d_slots[slot] = next;
    return 1;
}

uint64_t deye_m3_upload_sky_cube_buf(uint64_t host, uint32_t format, uint32_t size, uint32_t mip_count,
                                     const uint8_t *bytes, size_t bytes_len,
                                     const DeyeM3MipDesc *slices, size_t slice_count) {
    if (!slices || !mip_count || mip_count > 32u || slice_count < 6u * (size_t)mip_count ||
        slice_count > SIZE_MAX / sizeof(DeyeM3MipSlice)) return vk_texture_error(host);
    DeyeM3MipSlice stack_buf[192];
    DeyeM3MipSlice *tmp = (slice_count <= 192u) ? stack_buf : (DeyeM3MipSlice *)malloc(slice_count * sizeof(DeyeM3MipSlice));
    if (!tmp) return vk_texture_error(host);
    uint64_t ok = vk_descs_to_slices(bytes, bytes_len, slices, slice_count, tmp)
        ? deye_m3_upload_sky_cube(host, format, size, tmp, mip_count)
        : 0u;
    if (tmp != stack_buf) free(tmp);
    return ok ? ok : vk_texture_error(host);
}

uint64_t deye_m3_upload_parallax_cube_buf(uint64_t host, uint32_t slot, uint32_t format, uint32_t size, uint32_t mip_count,
                                          const uint8_t *bytes, size_t bytes_len,
                                          const DeyeM3MipDesc *slices, size_t slice_count) {
    if (!slices || !mip_count || mip_count > 32u || slice_count < 6u * (size_t)mip_count ||
        slice_count > SIZE_MAX / sizeof(DeyeM3MipSlice)) return vk_texture_error(host);
    DeyeM3MipSlice stack_buf[192];
    DeyeM3MipSlice *tmp = (slice_count <= 192u) ? stack_buf : (DeyeM3MipSlice *)malloc(slice_count * sizeof(DeyeM3MipSlice));
    if (!tmp) return vk_texture_error(host);
    uint64_t ok = vk_descs_to_slices(bytes, bytes_len, slices, slice_count, tmp)
        ? deye_m3_upload_parallax_cube(host, slot, format, size, tmp, mip_count)
        : 0u;
    if (tmp != stack_buf) free(tmp);
    return ok ? ok : vk_texture_error(host);
}

uint64_t deye_m3_upload_env_cube_array_buf(uint64_t host, uint32_t format, uint32_t size,
                                           uint32_t cube_count, uint32_t mip_count,
                                           const uint8_t *bytes, size_t bytes_len,
                                           const DeyeM3MipDesc *slices, size_t slice_count) {
    if (!slices || !cube_count || cube_count > UINT32_MAX / 6u || !mip_count || mip_count > 32u ||
        slice_count > SIZE_MAX / sizeof(DeyeM3MipSlice)) return vk_texture_error(host);
    if (slice_count < (size_t)cube_count * 6u * (size_t)mip_count) return vk_texture_error(host);
    DeyeM3MipSlice stack_buf[192];
    DeyeM3MipSlice *tmp = (slice_count <= 192u) ? stack_buf : (DeyeM3MipSlice *)malloc(slice_count * sizeof(DeyeM3MipSlice));
    if (!tmp) return vk_texture_error(host);
    uint64_t ok = vk_descs_to_slices(bytes, bytes_len, slices, slice_count, tmp)
        ? deye_m3_upload_env_cube_array(host, format, size, cube_count, mip_count, tmp, slice_count)
        : 0u;
    if (tmp != stack_buf) free(tmp);
    return ok ? ok : vk_texture_error(host);
}

uint64_t deye_m3_upload_flipbook_buf(uint64_t host, uint32_t book_slot, uint32_t format,
                                     uint32_t width, uint32_t height,
                                     const uint8_t *bytes, size_t bytes_len,
                                     const DeyeM3MipDesc *mips, size_t mip_count) {
    if (!mips || mip_count == 0 || mip_count > 32u) return 0;
    DeyeM3MipSlice slices[32];
    if (!vk_descs_to_slices(bytes, bytes_len, mips, mip_count, slices)) return 0;
    return deye_m3_upload_flipbook(host, book_slot, format, width, height, slices, mip_count);
}

// -----------------------------------------------------------------------------
// Skinned & Rigid Prop Meshes
// -----------------------------------------------------------------------------

static DeyeVkMesh *vk_find_or_alloc_mesh(DeyeVkMesh *table, uint32_t mesh_id) {
    DeyeVkMesh *free_slot = NULL;
    for (uint32_t i = 0; i < DEYE_VK_MAX_MESHES; i++) {
        if (table[i].active && table[i].mesh_id == mesh_id) return &table[i];
        if (!table[i].active && !free_slot) free_slot = &table[i];
    }
    return free_slot;
}

uint64_t deye_m3_upload_skinned_mesh(uint64_t host, uint32_t mesh_id,
                                     const DeyeM3SkinnedVertex *verts, size_t vert_count,
                                     const uint32_t *indices, size_t index_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || !verts || !vert_count || !indices || !index_count) return 0;
    DeyeVkMesh *m = vk_find_or_alloc_mesh(ctx->skinned_meshes, mesh_id);
    if (!m) return 0;
    deye_vk_destroy_buffer(ctx->dev, &m->vertices);
    deye_vk_destroy_buffer(ctx->dev, &m->indices);
    if (!vk_upload_device_buffer(ctx, verts, vert_count * sizeof(DeyeM3SkinnedVertex),
                                 VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, true, &m->vertices) ||
        !vk_upload_device_buffer(ctx, indices, index_count * sizeof(uint32_t),
                                 VK_BUFFER_USAGE_INDEX_BUFFER_BIT, true, &m->indices)) {
        deye_vk_destroy_buffer(ctx->dev, &m->vertices);
        deye_vk_destroy_buffer(ctx->dev, &m->indices);
        m->active = false;
        return 0;
    }
    m->mesh_id = mesh_id;
    m->vertex_count = (uint32_t)vert_count;
    m->index_count = (uint32_t)index_count;
    m->active = true;
    return 1u;
}

uint64_t deye_m3_upload_prop_mesh(uint64_t host, uint32_t mesh_id,
                                  const DeyeM3PropVertex *verts, size_t vert_count,
                                  const uint32_t *indices, size_t index_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || !verts || !vert_count || !indices || !index_count) return 0;
    DeyeVkMesh *m = vk_find_or_alloc_mesh(ctx->prop_meshes, mesh_id);
    if (!m) return 0;
    deye_vk_destroy_buffer(ctx->dev, &m->vertices);
    deye_vk_destroy_buffer(ctx->dev, &m->indices);
    if (!vk_upload_device_buffer(ctx, verts, vert_count * sizeof(DeyeM3PropVertex),
                                 VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, true, &m->vertices) ||
        !vk_upload_device_buffer(ctx, indices, index_count * sizeof(uint32_t),
                                 VK_BUFFER_USAGE_INDEX_BUFFER_BIT, true, &m->indices)) {
        deye_vk_destroy_buffer(ctx->dev, &m->vertices);
        deye_vk_destroy_buffer(ctx->dev, &m->indices);
        m->active = false;
        return 0;
    }
    m->mesh_id = mesh_id;
    m->vertex_count = (uint32_t)vert_count;
    m->index_count = (uint32_t)index_count;
    m->active = true;
    return 1u;
}

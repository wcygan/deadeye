// Deadeye Vulkan 1.3 — Complete Nvidia-Optimized 6-Pass Dynamic-Rendering Frame Graph:
// 1. Moving Sun Shadows (D32_SFLOAT, dynamic actors/props only)
// 2. Sky + 3D Skybox (4x MSAA inline dynamic-rendering resolve -> sky_bg)
// 3. Early-Z Depth + Octahedral View-Normal Prepass (Hi-Z + vkCmdDrawIndexedIndirectCount)
// 4. Compute MSAA4/1x Resolve + Intel XeGTAO + 13-tap Cross-Bilateral Denoise
// 5. Forward PBR Map (all 8 CS2 material kinds) + Sky + Agents + Viewmodel + Transparent Water/Glass/Effects
// 6. 32^3 Volumetric Smoke Composite + Fire/X-Ray + 64x36 Auto-Exposure + 4-Level Bloom +
//    CS2 Hable/32^3 LUT/Flash/Scope/Pinhole-Safe Present into 3-slot BGRA8_SRGB Ring
#define DEYE_VK_INTERNAL 1
#include "vk_types.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

// -----------------------------------------------------------------------------
// GPU Uniform Structs Matching GLSL 4.60 Shaders 1:1
// -----------------------------------------------------------------------------

typedef struct VkGtaoUniform {
    float dims[4];
    float proj[4];
    float radius[4];
    uint32_t counts[4];
} VkGtaoUniform;

typedef struct VkPostUniform {
    float texel[4];
    float a[4];
    float b[4];
    float bloom[4];
    float curve[4];
    float curve2[4];
    float lut[4];
    float pov_fx[4];   // [flash_alpha, scope_amount, scope_zoom_blur, aspect]
} VkPostUniform;

typedef struct VkCloudGpu {
    float origin[4];
    float box_min[4];
    float box_max[4];
    float tint[4];
    float blast_meta[4];
    float blast_pos[4][4];
    float blast_params[4][4];
} VkCloudGpu;

typedef struct VkMultiSmokeGpu {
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
    VkCloudGpu clouds[4];
} VkMultiSmokeGpu;

static const float kVkBloomWeights[5] = {0.151096f, 0.151096f, 0.151096f, 0.151096f, 0.395616f};

// -----------------------------------------------------------------------------
// Small Helpers (Lookups, Viewports, Arena Upload, Descriptor Builders)
// -----------------------------------------------------------------------------

static inline VkImageView vk_tex2d_view(const DeyeVkContext *ctx, uint32_t slot, VkImageView fallback) {
    if (slot == DEYE_M3_NONE) return fallback;
    if ((slot & DEYE_M3_SHARED_TEX_FLAG) != 0u) {
        uint32_t idx = slot & ~DEYE_M3_SHARED_TEX_FLAG;
        if (!ctx->shared_tex_slots || idx >= ctx->shared_tex_capacity) return fallback;
        return ctx->shared_tex_slots[idx].view ? ctx->shared_tex_slots[idx].view : fallback;
    }
    if (!ctx->tex2d_slots || slot >= ctx->tex2d_capacity) return fallback;
    return ctx->tex2d_slots[slot].view ? ctx->tex2d_slots[slot].view : fallback;
}

static inline const DeyeVkMesh *vk_find_mesh(const DeyeVkMesh *table, uint32_t mesh_id) {
    for (uint32_t i = 0; i < DEYE_VK_MAX_MESHES; i++) {
        if (table[i].active && table[i].mesh_id == mesh_id) return &table[i];
    }
    return NULL;
}

static void vk_set_viewport_flipped(const DeyeVkDispatch *vk, VkCommandBuffer cmd, uint32_t w, uint32_t h) {
    // Negative viewport height (Vulkan 1.1+ maintenance1 core): clip +Y maps to top of
    // framebuffer (gl_FragCoord.y=0) and VK_FRONT_FACE_COUNTER_CLOCKWISE matches Metal 1:1.
    VkViewport vp = {
        .x = 0.0f,
        .y = (float)h,
        .width = (float)w,
        .height = -(float)h,
        .minDepth = 0.0f,
        .maxDepth = 1.0f,
    };
    VkRect2D sc = {{0, 0}, {w, h}};
    vk->CmdSetViewport(cmd, 0, 1, &vp);
    vk->CmdSetScissor(cmd, 0, 1, &sc);
    vk->CmdSetFrontFace(cmd, VK_FRONT_FACE_COUNTER_CLOCKWISE);
}

static void vk_set_depth_state(const DeyeVkDispatch *vk, VkCommandBuffer cmd,
                               bool test, bool write, VkCompareOp op) {
    vk->CmdSetDepthTestEnable(cmd, test ? VK_TRUE : VK_FALSE);
    vk->CmdSetDepthWriteEnable(cmd, write ? VK_TRUE : VK_FALSE);
    vk->CmdSetDepthCompareOp(cmd, op);
}

static bool vk_arena_copy(DeyeVkContext *ctx, uint32_t slot, const void *src, VkDeviceSize bytes,
                          VkDescriptorBufferInfo *out_info) {
    if (!src || bytes == 0) {
        out_info->buffer = ctx->dummy_ssbo.buffer;
        out_info->offset = 0;
        out_info->range = ctx->dummy_ssbo.size;
        return true;
    }
    VkDeviceSize off = 0;
    VkBuffer buf = VK_NULL_HANDLE;
    void *dst = deye_vk_arena_alloc(ctx, slot, bytes, &off, &buf);
    if (!dst) return false;
    memcpy(dst, src, (size_t)bytes);
    out_info->buffer = buf;
    out_info->offset = off;
    out_info->range = bytes;
    return true;
}

static inline void vk_bucket_push(uint32_t **buf, size_t *count, size_t *cap, uint32_t val) {
    if (*count >= *cap) {
        size_t nc = (*cap > 0) ? (*cap * 2u) : 128u;
        uint32_t *nb = (uint32_t *)realloc(*buf, nc * sizeof(uint32_t));
        if (!nb) return;
        *buf = nb;
        *cap = nc;
    }
    (*buf)[(*count)++] = val;
}

static VkDescriptorSet vk_build_world_set(DeyeVkContext *ctx, uint32_t slot,
                                          const DeyeM3FrameUniform *frame,
                                          VkImageView tex6, VkImageView tex7, VkImageView tex8) {
    DeyeVkDevice *d = ctx->dev;
    VkDescriptorSet ds = deye_vk_alloc_frame_set(ctx, slot, d->world_set_layout);
    if (!ds) return VK_NULL_HANDLE;

    VkDescriptorBufferInfo ubo_info;
    if (!vk_arena_copy(ctx, slot, frame, sizeof(*frame), &ubo_info)) return VK_NULL_HANDLE;

    VkDescriptorBufferInfo ssbos[7] = {
        {ctx->slots_buf.buffer ? ctx->slots_buf.buffer : ctx->dummy_ssbo.buffer, 0, VK_WHOLE_SIZE},
        {ctx->geom_buf.buffer ? ctx->geom_buf.buffer : ctx->dummy_ssbo.buffer, 0, VK_WHOLE_SIZE},
        {ctx->materials_buf.buffer ? ctx->materials_buf.buffer : ctx->dummy_ssbo.buffer, 0, VK_WHOLE_SIZE},
        {ctx->probe_vols_buf.buffer ? ctx->probe_vols_buf.buffer : ctx->dummy_ssbo.buffer, 0, VK_WHOLE_SIZE},
        {ctx->slot_lists_buf.buffer ? ctx->slot_lists_buf.buffer : ctx->dummy_ssbo.buffer, 0, VK_WHOLE_SIZE},
        {ctx->env_maps_buf.buffer ? ctx->env_maps_buf.buffer : ctx->dummy_ssbo.buffer, 0, VK_WHOLE_SIZE},
        {ctx->indoor_lights_buf.buffer ? ctx->indoor_lights_buf.buffer : ctx->dummy_ssbo.buffer, 0, VK_WHOLE_SIZE},
    };

    VkDescriptorImageInfo imgs[9] = {
        {VK_NULL_HANDLE, ctx->sky_cube.view ? ctx->sky_cube.view : ctx->def_cube.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL},
        {VK_NULL_HANDLE, ctx->fire_noise_2d.view ? ctx->fire_noise_2d.view : ctx->def_noise_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL},
        {VK_NULL_HANDLE, ctx->probe_irradiance_3d.view ? ctx->probe_irradiance_3d.view : ctx->def_vol_3d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL},
        {VK_NULL_HANDLE, ctx->probe_shadows_3d.view ? ctx->probe_shadows_3d.view : ctx->def_vol_3d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL},
        {VK_NULL_HANDLE, ctx->env_cube_array.view ? ctx->env_cube_array.view : ctx->def_cube_array.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL},
        {VK_NULL_HANDLE, ctx->moving_shadow_depth.view ? ctx->moving_shadow_depth.view : ctx->def_black_2d.view, VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL},
        {VK_NULL_HANDLE, tex6 ? tex6 : ctx->def_white_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL},
        {VK_NULL_HANDLE, tex7 ? tex7 : ctx->def_black_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL},
        {VK_NULL_HANDLE, tex8 ? tex8 : ctx->def_flat_normal_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL},
    };

    VkWriteDescriptorSet writes[17];
    writes[0] = (VkWriteDescriptorSet){
        .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = ds, .dstBinding = 0, .descriptorCount = 1,
        .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = &ubo_info,
    };
    for (uint32_t i = 0; i < 7u; i++) {
        writes[1 + i] = (VkWriteDescriptorSet){
            .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = ds, .dstBinding = 1 + i, .descriptorCount = 1,
            .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &ssbos[i],
        };
    }
    for (uint32_t i = 0; i < 9u; i++) {
        writes[8 + i] = (VkWriteDescriptorSet){
            .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = ds, .dstBinding = 8 + i, .descriptorCount = 1,
            .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, .pImageInfo = &imgs[i],
        };
    }
    d->vk.UpdateDescriptorSets(d->device, 17, writes, 0, NULL);
    return ds;
}

static VkDescriptorSet vk_build_actor_set(DeyeVkContext *ctx, uint32_t slot,
                                          const VkDescriptorBufferInfo *ubo0,
                                          const VkDescriptorBufferInfo *ssbo1,
                                          const VkDescriptorBufferInfo *ssbo2,
                                          const VkDescriptorBufferInfo *ssbo3,
                                          const VkDescriptorBufferInfo *ubo4,
                                          const VkDescriptorBufferInfo *ubo5,
                                          VkImageView tex0, VkImageView tex1,
                                          const VkImageView extra9[9], VkImageView aux) {
    DeyeVkDevice *d = ctx->dev;
    VkDescriptorSet ds = deye_vk_alloc_frame_set(ctx, slot, d->actor_set_layout);
    if (!ds) return VK_NULL_HANDLE;

    VkDescriptorBufferInfo dummy_b = {ctx->dummy_ssbo.buffer, 0, ctx->dummy_ssbo.size};
    VkDescriptorImageInfo img0 = {VK_NULL_HANDLE, tex0 ? tex0 : ctx->def_white_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo img1 = {VK_NULL_HANDLE, tex1 ? tex1 : ctx->def_black_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo img8[9];
    for (int k = 0; k < 9; k++) {
        VkImageView v = (extra9 && extra9[k]) ? extra9[k] : ctx->def_white_2d.view;
        img8[k] = (VkDescriptorImageInfo){VK_NULL_HANDLE, v, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    }
    VkDescriptorImageInfo img9 = {VK_NULL_HANDLE, aux ? aux : ctx->def_black_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo img10 = {VK_NULL_HANDLE, ctx->sky_cube.view ? ctx->sky_cube.view : ctx->def_cube.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo img11 = {VK_NULL_HANDLE, ctx->env_cube_array.view ? ctx->env_cube_array.view : ctx->def_cube_array.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo img12 = {VK_NULL_HANDLE, ctx->probe_irradiance_3d.view ? ctx->probe_irradiance_3d.view : ctx->def_vol_3d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo img13 = {VK_NULL_HANDLE, ctx->probe_shadows_3d.view ? ctx->probe_shadows_3d.view : ctx->def_vol_3d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};

    VkWriteDescriptorSet w[14] = {
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 0,  .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = ubo0 ? ubo0 : &dummy_b},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 1,  .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = ssbo1 ? ssbo1 : &dummy_b},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 2,  .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = ssbo2 ? ssbo2 : &dummy_b},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 3,  .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = ssbo3 ? ssbo3 : &dummy_b},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 4,  .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = ubo4 ? ubo4 : &dummy_b},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 5,  .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = ubo5 ? ubo5 : &dummy_b},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 6,  .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &img0},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 7,  .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &img1},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 8,  .descriptorCount = 9, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = img8},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 9,  .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &img9},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 10, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &img10},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 11, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &img11},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 12, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &img12},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 13, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &img13},
    };
    d->vk.UpdateDescriptorSets(d->device, 14, w, 0, NULL);
    return ds;
}

static VkDescriptorSet vk_build_fx_set(DeyeVkContext *ctx, uint32_t slot,
                                       const VkDescriptorBufferInfo *ubo0,
                                       VkImageView in0, VkImageLayout in0_layout,
                                       VkImageView in1, VkImageLayout in1_layout,
                                       VkImageView out0, VkImageView out1,
                                       VkImageView smoke_noise,
                                       const VkImageView vols[4], const VkImageView masks[4]) {
    DeyeVkDevice *d = ctx->dev;
    VkDescriptorSet ds = deye_vk_alloc_frame_set(ctx, slot, d->fx_set_layout);
    if (!ds) return VK_NULL_HANDLE;

    VkDescriptorBufferInfo dummy_b = {ctx->dummy_ssbo.buffer, 0, ctx->dummy_ssbo.size};
    VkDescriptorImageInfo i1 = {VK_NULL_HANDLE, in0 ? in0 : ctx->def_black_2d.view, in0_layout};
    VkDescriptorImageInfo i2 = {VK_NULL_HANDLE, in1 ? in1 : ctx->def_black_2d.view, in1_layout};
    VkDescriptorImageInfo o3 = {VK_NULL_HANDLE, out0 ? out0 : ctx->resolved_depth.view, VK_IMAGE_LAYOUT_GENERAL};
    VkDescriptorImageInfo o4 = {VK_NULL_HANDLE, out1 ? out1 : ctx->resolved_normal.view, VK_IMAGE_LAYOUT_GENERAL};
    VkDescriptorImageInfo sn = {VK_NULL_HANDLE, smoke_noise ? smoke_noise : ctx->def_smoke_noise_3d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo v4[4], m4[4];
    for (int i = 0; i < 4; i++) {
        v4[i] = (VkDescriptorImageInfo){VK_NULL_HANDLE, (vols && vols[i]) ? vols[i] : ctx->def_vol_3d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
        m4[i] = (VkDescriptorImageInfo){VK_NULL_HANDLE, (masks && masks[i]) ? masks[i] : ctx->def_vol_3d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    }

    VkWriteDescriptorSet w[8] = {
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 0, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = ubo0 ? ubo0 : &dummy_b},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 1, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &i1},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 2, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &i2},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 3, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,  .pImageInfo = &o3},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 4, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,  .pImageInfo = &o4},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 5, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &sn},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 6, .descriptorCount = 4, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = v4},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 7, .descriptorCount = 4, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = m4},
    };
    d->vk.UpdateDescriptorSets(d->device, 8, w, 0, NULL);
    return ds;
}

static VkDescriptorSet vk_build_post_set(DeyeVkContext *ctx, uint32_t slot,
                                         const VkDescriptorBufferInfo *ubo0,
                                         VkImageView input, VkImageView lower,
                                         VkImageView exposure, VkImageView lut,
                                         VkImageView depth, VkImageView output_storage) {
    DeyeVkDevice *d = ctx->dev;
    VkDescriptorSet ds = deye_vk_alloc_frame_set(ctx, slot, d->post_set_layout);
    if (!ds) return VK_NULL_HANDLE;

    VkDescriptorBufferInfo dummy_b = {ctx->dummy_ssbo.buffer, 0, ctx->dummy_ssbo.size};
    VkDescriptorImageInfo i1 = {VK_NULL_HANDLE, input ? input : ctx->def_black_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo i2 = {VK_NULL_HANDLE, lower ? lower : ctx->def_black_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo i3 = {VK_NULL_HANDLE, exposure ? exposure : ctx->post_exposure.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo i4 = {VK_NULL_HANDLE, lut ? lut : ctx->def_lut_3d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo i5 = {VK_NULL_HANDLE, depth ? depth : ctx->def_black_2d.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    VkDescriptorImageInfo o6 = {VK_NULL_HANDLE, output_storage ? output_storage : ctx->post_luma.view, VK_IMAGE_LAYOUT_GENERAL};

    VkWriteDescriptorSet w[7] = {
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 0, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = ubo0 ? ubo0 : &dummy_b},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 1, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &i1},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 2, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &i2},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 3, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &i3},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 4, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &i4},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 5, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  .pImageInfo = &i5},
        {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .dstBinding = 6, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,  .pImageInfo = &o6},
    };
    d->vk.UpdateDescriptorSets(d->device, 7, w, 0, NULL);
    return ds;
}

// -----------------------------------------------------------------------------
// Nvidia Multi-Draw Indirect Helper (Grouped by IndexType x CullMode)
// -----------------------------------------------------------------------------

static void vk_draw_bucket(DeyeVkContext *ctx, uint32_t slot, VkCommandBuffer cmd,
                           const uint32_t *indices, size_t count) {
    if (!indices || count == 0 || !ctx->geom_buf.buffer || !ctx->batches) return;
    DeyeVkDevice *d = ctx->dev;
    const DeyeVkDispatch *vk = &d->vk;

    // Fast Nvidia MDI path: group draws into 4 sub-streams [index_type 0..1][cull 0..1]
    // so 2,500+ map draw batches become <= 4 vkCmdDrawIndexedIndirectCount calls!
    if (d->has_draw_indirect_count && count >= 8u && vk->CmdDrawIndexedIndirectCount) {
        size_t counts[2][2] = {{0, 0}, {0, 0}};
        for (size_t i = 0; i < count; i++) {
            const DeyeM3DrawBatch *b = &ctx->batches[indices[i]];
            if (b->index_count == 0 || b->instance_count == 0) continue;
            int it = (b->index_type == DEYE_M3_INDEX_U16) ? 0 : 1;
            int cl = (b->flags & DEYE_M3_BATCH_DOUBLE_SIDED) ? 0 : 1;
            counts[it][cl]++;
        }
        for (int it = 0; it < 2; it++) {
            const uint32_t elem_bytes = (it == 0) ? 2u : 4u;
            const VkIndexType vk_it = (it == 0) ? VK_INDEX_TYPE_UINT16 : VK_INDEX_TYPE_UINT32;
            bool bound_ib = false;
            for (int cl = 0; cl < 2; cl++) {
                uint32_t n = (uint32_t)counts[it][cl];
                if (n == 0) continue;
                VkDeviceSize cmd_off = 0, cnt_off = 0;
                VkBuffer cmd_buf = VK_NULL_HANDLE, cnt_buf = VK_NULL_HANDLE;
                VkDrawIndexedIndirectCommand *cmds = (VkDrawIndexedIndirectCommand *)
                    deye_vk_arena_alloc(ctx, slot, (VkDeviceSize)n * sizeof(VkDrawIndexedIndirectCommand), &cmd_off, &cmd_buf);
                uint32_t *cnt_ptr = (uint32_t *)
                    deye_vk_arena_alloc(ctx, slot, sizeof(uint32_t), &cnt_off, &cnt_buf);
                if (!cmds || !cnt_ptr) goto fallback_direct;

                uint32_t w = 0;
                for (size_t i = 0; i < count; i++) {
                    const DeyeM3DrawBatch *b = &ctx->batches[indices[i]];
                    if (b->index_count == 0 || b->instance_count == 0) continue;
                    int bit = (b->index_type == DEYE_M3_INDEX_U16) ? 0 : 1;
                    int bcl = (b->flags & DEYE_M3_BATCH_DOUBLE_SIDED) ? 0 : 1;
                    if (bit != it || bcl != cl) continue;
                    cmds[w++] = (VkDrawIndexedIndirectCommand){
                        .indexCount = b->index_count,
                        .instanceCount = b->instance_count,
                        .firstIndex = b->index_offset_bytes / elem_bytes,
                        .vertexOffset = 0,
                        .firstInstance = b->first_slot,
                    };
                }
                *cnt_ptr = w;
                if (!bound_ib) {
                    vk->CmdBindIndexBuffer(cmd, ctx->geom_buf.buffer, 0, vk_it);
                    bound_ib = true;
                }
                vk->CmdSetCullMode(cmd, cl ? VK_CULL_MODE_BACK_BIT : VK_CULL_MODE_NONE);
                vk->CmdDrawIndexedIndirectCount(cmd, cmd_buf, cmd_off, cnt_buf, cnt_off, w,
                                                (uint32_t)sizeof(VkDrawIndexedIndirectCommand));
            }
        }
        return;
    }

fallback_direct:;
    int last_cull = -1;
    int last_it = -1;
    for (size_t i = 0; i < count; i++) {
        const DeyeM3DrawBatch *b = &ctx->batches[indices[i]];
        if (b->index_count == 0 || b->instance_count == 0) continue;
        int want_cull = (b->flags & DEYE_M3_BATCH_DOUBLE_SIDED) ? 0 : 1;
        if (want_cull != last_cull) {
            vk->CmdSetCullMode(cmd, want_cull ? VK_CULL_MODE_BACK_BIT : VK_CULL_MODE_NONE);
            last_cull = want_cull;
        }
        int it = (b->index_type == DEYE_M3_INDEX_U16) ? 0 : 1;
        if (it != last_it) {
            vk->CmdBindIndexBuffer(cmd, ctx->geom_buf.buffer, 0,
                                   it == 0 ? VK_INDEX_TYPE_UINT16 : VK_INDEX_TYPE_UINT32);
            last_it = it;
        }
        uint32_t first_index = b->index_offset_bytes / (it == 0 ? 2u : 4u);
        vk->CmdDrawIndexed(cmd, b->index_count, b->instance_count, first_index, 0, b->first_slot);
    }
}

static void vk_dispatch_2d(const DeyeVkDispatch *vk, VkCommandBuffer cmd, uint32_t w, uint32_t h, uint32_t gx, uint32_t gy) {
    vk->CmdDispatch(cmd, (w + gx - 1u) / gx, (h + gy - 1u) / gy, 1u);
}

// -----------------------------------------------------------------------------
// Post-Smoke Fire Patches, Fire Flipbooks, Depth-Tested Trails & X-Ray
// -----------------------------------------------------------------------------

static void vk_draw_fire_and_post_smoke(DeyeVkContext *ctx, uint32_t slot, VkCommandBuffer cmd,
                                        DeyeVkImage *color_target, DeyeVkImage *smoke_depth_img,
                                        const DeyeM3DrawParams *params,
                                        const VkDescriptorBufferInfo *throw_ubo) {
    const bool has_fire = (params->fire_patch_count > 0 && params->fire_patches) ||
                          (params->fire_sprite_count > 0 && params->fire_sprites);
    const bool has_dt   = (params->trails_depth_tested_count > 0 && params->trails_depth_tested);
    const bool has_xray = (params->xray_vertex_count > 0 && params->xray_meshes);
    if (!has_fire && !has_dt && !has_xray) return;

    DeyeVkDevice *d = ctx->dev;
    const DeyeVkDispatch *vk = &d->vk;
    const uint32_t w = ctx->target_w, h = ctx->target_h;

    deye_vk_transition_image(vk, cmd, color_target, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                             VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                             VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);

    VkRenderingAttachmentInfo ca = {
        .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
        .imageView = color_target->view,
        .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
        .loadOp = VK_ATTACHMENT_LOAD_OP_LOAD,
        .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
    };
    VkRenderingInfo ri = {
        .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
        .renderArea = {{0, 0}, {w, h}},
        .layerCount = 1,
        .colorAttachmentCount = 1,
        .pColorAttachments = &ca,
    };
    vk->CmdBeginRendering(cmd, &ri);
    vk_set_viewport_flipped(vk, cmd, w, h);
    vk->CmdSetCullMode(cmd, VK_CULL_MODE_NONE);
    vk_set_depth_state(vk, cmd, false, false, VK_COMPARE_OP_ALWAYS);

    VkImageView fb_views[9];
    for (uint32_t i = 0; i < DEYE_VK_MAX_FLIPBOOKS; i++) {
        fb_views[i] = ctx->flipbooks[i].view ? ctx->flipbooks[i].view : ctx->def_black_2d.view;
    }
    fb_views[8] = ctx->resolved_depth.view;
    VkImageView smoke_v = (smoke_depth_img && smoke_depth_img->view) ? smoke_depth_img->view : ctx->def_black_2d.view;

    if (params->fire_patch_count > 0 && params->fire_patches && d->fire_patch_pipe) {
        VkDescriptorBufferInfo pb;
        if (vk_arena_copy(ctx, slot, params->fire_patches, params->fire_patch_count * sizeof(DeyeM3FirePatch), &pb)) {
            VkDescriptorSet ds = vk_build_actor_set(ctx, slot, throw_ubo, &pb, NULL, NULL, NULL, NULL,
                                                    ctx->fire_noise_2d.view ? ctx->fire_noise_2d.view : ctx->def_noise_2d.view,
                                                    ctx->fire_palette_2d.view ? ctx->fire_palette_2d.view : ctx->def_palette_2d.view,
                                                    fb_views, smoke_v);
            if (ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->fire_patch_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdDraw(cmd, 6, (uint32_t)params->fire_patch_count, 0, 0);
            }
        }
    }

    if (params->fire_sprite_count > 0 && params->fire_sprites && d->fire_sprite_pipe) {
        VkDescriptorBufferInfo sb;
        if (vk_arena_copy(ctx, slot, params->fire_sprites, params->fire_sprite_count * sizeof(DeyeM3FireSprite), &sb)) {
            VkDescriptorSet ds = vk_build_actor_set(ctx, slot, throw_ubo, &sb, NULL, NULL, NULL, NULL,
                                                    ctx->fire_noise_2d.view ? ctx->fire_noise_2d.view : ctx->def_noise_2d.view,
                                                    ctx->fire_palette_2d.view ? ctx->fire_palette_2d.view : ctx->def_palette_2d.view,
                                                    fb_views, smoke_v);
            if (ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->fire_sprite_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdDraw(cmd, 6, (uint32_t)params->fire_sprite_count, 0, 0);
            }
        }
    }

    if (has_dt && d->trail_depth_pipe) {
        VkDescriptorBufferInfo tb;
        if (vk_arena_copy(ctx, slot, params->trails_depth_tested, params->trails_depth_tested_count * sizeof(DeyeM3TrailVertex), &tb)) {
            VkDescriptorSet ds = vk_build_actor_set(ctx, slot, throw_ubo, &tb, NULL, NULL, NULL, NULL,
                                                    ctx->resolved_depth.view, smoke_v, NULL, NULL);
            if (ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->trail_depth_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdDraw(cmd, (uint32_t)params->trails_depth_tested_count, 1, 0, 0);
            }
        }
    }

    if (has_xray && d->xray_pipe) {
        VkDescriptorBufferInfo xb;
        if (vk_arena_copy(ctx, slot, params->xray_meshes, params->xray_vertex_count * sizeof(DeyeM3TrailVertex), &xb)) {
            VkDescriptorSet ds = vk_build_actor_set(ctx, slot, throw_ubo, &xb, NULL, NULL, NULL, NULL,
                                                    ctx->resolved_depth.view, smoke_v, NULL, NULL);
            if (ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->xray_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdDraw(cmd, (uint32_t)params->xray_vertex_count, 1, 0, 0);
            }
        }
    }
    vk->CmdEndRendering(cmd);
}

// -----------------------------------------------------------------------------
// Master Frame Submission (deye_m3_begin / deye_m3_finish / deye_m3_draw)
// -----------------------------------------------------------------------------

uint64_t deye_m3_begin(uint64_t host, const DeyeM3DrawParams *params) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || !params || !params->width_px || !params->height_px) return 0;
    if (params->width_px > 4096u || params->height_px > 4096u) return 0;

    const double t_start = deye_vk_now_ms();
    DeyeVkDevice *d = ctx->dev;
    const DeyeVkDispatch *vk = &d->vk;
    const uint32_t w = params->width_px;
    const uint32_t h = params->height_px;
    const uint32_t quality = (params->quality <= DEYE_M3_QUALITY_ULTRA) ? params->quality : DEYE_M3_QUALITY_ULTRA;
    const bool has_skybox = (params->flags & DEYE_M3_DRAW_HAS_SKYBOX) != 0 &&
                            params->visible_sky_batches && params->visible_sky_batch_count > 0;
    const bool has_shadow = (params->flags & DEYE_M3_DRAW_HAS_MOVING_SHADOW) != 0;
    const bool has_viewmodel = (params->flags & DEYE_M3_DRAW_HAS_VIEWMODEL) != 0;
    const bool has_smoke = (params->flags & DEYE_M3_DRAW_HAS_SMOKE) != 0 && params->smoke_frame.cloud_count > 0;
    const bool run_prepass = (quality != DEYE_M3_QUALITY_LOW) && ((params->flags & DEYE_M3_DRAW_SKIP_AO) == 0);
    const bool run_ao = run_prepass;
    const int msaa_idx = (quality >= DEYE_M3_QUALITY_HIGH) ? 1 : 0;
    const uint32_t mat_sampler_idx = (quality == DEYE_M3_QUALITY_LOW) ? 0u : ((quality == DEYE_M3_QUALITY_MEDIUM) ? 1u : 2u);

    if (!deye_vk_ensure_targets(ctx, w, h, quality, has_skybox, has_shadow)) return 0;

    // Flush any pending uploads asynchronously (same graphics queue FIFO -> zero CPU stall).
    if (!deye_vk_flush_uploads(ctx, false)) return 0;
    if ((ctx->tex2d_dirty || ctx->parallax_dirty) && !deye_vk_sync_bindless_descriptors(ctx)) return 0;

    // Advance 3-slot output ring; wait ONLY if this slot from 3 frames ago is still in flight.
    const uint32_t slot = ctx->current_slot;
    ctx->current_slot = (slot + 1u) % DEYE_M3_OUTPUT_RING_SIZE;
    ctx->active_slot = slot;
    if (ctx->slot_fence[slot] > 0) {
        VkSemaphoreWaitInfo wi = {
            .sType = VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO,
            .semaphoreCount = 1,
            .pSemaphores = &ctx->timeline_sem,
            .pValues = &ctx->slot_fence[slot],
        };
        if (vk->WaitSemaphores(d->device, &wi, UINT64_MAX) != VK_SUCCESS) return 0;
        // Read previous GPU timestamp from this slot cleanly without stalling!
        if (ctx->timestamp_pool[slot]) {
            uint64_t ts[2] = {0, 0};
            if (vk->GetQueryPoolResults(d->device, ctx->timestamp_pool[slot], 0, 2, sizeof(ts), ts, sizeof(uint64_t),
                                        VK_QUERY_RESULT_64_BIT) == VK_SUCCESS && ts[1] > ts[0]) {
                ctx->last_gpu_ms = (double)(ts[1] - ts[0]) * (double)d->props.limits.timestampPeriod * 1e-6;
            }
        }
    }

    // Reset this ring slot's command pool, descriptor pool, and arena head.
    (void)vk->ResetCommandPool(d->device, ctx->frame_cmd_pool[slot], 0);
    (void)vk->ResetDescriptorPool(d->device, ctx->frame_desc_pool[slot], 0);
    ctx->frame_arena[slot].head = 0;

    VkCommandBuffer cmd = ctx->frame_cmd[slot];
    VkCommandBufferBeginInfo cbbi = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    if (vk->BeginCommandBuffer(cmd, &cbbi) != VK_SUCCESS) return 0;

    if (ctx->timestamp_pool[slot]) {
        vk->CmdResetQueryPool(cmd, ctx->timestamp_pool[slot], 0, 2);
        vk->CmdWriteTimestamp2(cmd, VK_PIPELINE_STAGE_2_TOP_OF_PIPE_BIT, ctx->timestamp_pool[slot], 0);
    }

    // Upload dynamic per-frame buffers into this ring slot's ReBAR/host-coherent arena.
    VkDescriptorBufferInfo throw_ubo, bones_ssbo, players_ssbo, props_ssbo;
    (void)vk_arena_copy(ctx, slot, &params->throw_frame, sizeof(DeyeM3ThrowFrame), &throw_ubo);
    bool has_bones = (params->bones && params->bone_matrix_count > 0) &&
                     vk_arena_copy(ctx, slot, params->bones, params->bone_matrix_count * 64u, &bones_ssbo);
    bool has_players = (params->players && params->player_count > 0) &&
                       vk_arena_copy(ctx, slot, params->players, params->player_count * sizeof(DeyeM3PlayerInstance), &players_ssbo);
    bool has_props = (params->props && params->prop_count > 0) &&
                     vk_arena_copy(ctx, slot, params->props, params->prop_count * sizeof(DeyeM3PropInstance), &props_ssbo);

    // Patch world frame uniform with authoritative quality flags and prepass indicator.
    DeyeM3FrameUniform wf = params->world_frame;
    if (wf.quality_flags[0] == 0u && quality != DEYE_M3_QUALITY_LOW) {
        wf.quality_flags[0] = deye_vk_quality_shader_flags(quality);
    }
    wf.quality_flags[2] = run_prepass ? 1u : 0u;
    wf.screen[0] = (float)w;
    wf.screen[1] = (float)h;

    // Pre-bucket visible batches once per frame.
    for (uint32_t s = 0; s < DEYE_VK_NUM_STAGES; s++) ctx->stage_bucket_count[s] = 0;
    for (uint32_t s = 0; s < 4u; s++) ctx->sky_bucket_count[s] = 0;
    if (params->visible_batches && ctx->batches) {
        for (size_t i = 0; i < params->visible_batch_count; i++) {
            uint32_t bi = params->visible_batches[i];
            if (bi >= ctx->batch_count) continue;
            uint32_t st = ctx->batches[bi].stage;
            if (st < DEYE_VK_NUM_STAGES) {
                vk_bucket_push(&ctx->stage_buckets[st], &ctx->stage_bucket_count[st], &ctx->stage_bucket_cap[st], bi);
            }
        }
    }
    if (has_skybox && params->visible_sky_batches && ctx->batches) {
        for (size_t i = 0; i < params->visible_sky_batch_count; i++) {
            uint32_t bi = params->visible_sky_batches[i];
            if (bi >= ctx->batch_count) continue;
            uint32_t st = ctx->batches[bi].stage;
            if (st < 4u) {
                vk_bucket_push(&ctx->sky_buckets[st], &ctx->sky_bucket_count[st], &ctx->sky_bucket_cap[st], bi);
            }
        }
    }
    const bool has_water_or_glass = (ctx->stage_bucket_count[DEYE_M3_STAGE_WATER] > 0 ||
                                     ctx->stage_bucket_count[DEYE_M3_STAGE_GLASS] > 0);
    const bool has_effects = (ctx->stage_bucket_count[DEYE_M3_STAGE_EFFECTS] > 0 ||
                              ctx->stage_bucket_count[DEYE_M3_STAGE_EFFECTS_ADDITIVE] > 0);

    // =========================================================================
    // PASS 1: Moving Sun Shadows (D32_SFLOAT, dynamic actors & props only)
    // =========================================================================
    if (has_shadow && ((has_players && has_bones) || has_props)) {
        deye_vk_transition_image(vk, cmd, &ctx->moving_shadow_depth, VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
                                 VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT);

        VkRenderingAttachmentInfo da = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = ctx->moving_shadow_depth.view,
            .imageLayout = VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
            .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
            .clearValue = {.depthStencil = {1.0f, 0}},
        };
        VkRenderingInfo ri = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = {{0, 0}, {ctx->moving_shadow_size, ctx->moving_shadow_size}},
            .layerCount = 1,
            .pDepthAttachment = &da,
        };
        vk->CmdBeginRendering(cmd, &ri);
        vk_set_viewport_flipped(vk, cmd, ctx->moving_shadow_size, ctx->moving_shadow_size);
        vk->CmdSetCullMode(cmd, VK_CULL_MODE_BACK_BIT);
        vk_set_depth_state(vk, cmd, true, true, VK_COMPARE_OP_LESS);

        VkDescriptorBufferInfo sh_ubo;
        (void)vk_arena_copy(ctx, slot, params->moving_shadow_clip, 64, &sh_ubo);

        if (has_players && has_bones && d->shadow_player_pipe) {
            vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->shadow_player_pipe);
            for (size_t i = 0; i < params->player_count; i++) {
                if (!params->players[i].cast_shadow) continue;
                const DeyeVkMesh *m = vk_find_mesh(ctx->skinned_meshes, params->players[i].mesh_id);
                if (!m) continue;
                VkDescriptorBufferInfo vb = {m->vertices.buffer, 0, VK_WHOLE_SIZE};
                VkDescriptorSet ds = vk_build_actor_set(ctx, slot, &sh_ubo, &vb, &bones_ssbo, &players_ssbo,
                                                        NULL, NULL, NULL, NULL, NULL, NULL);
                if (!ds) continue;
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                DeyeVkPushConst pc = {.u0 = (uint32_t)i};
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdPushConstants(cmd, d->actor_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(pc), &pc);
                vk->CmdBindIndexBuffer(cmd, m->indices.buffer, 0, VK_INDEX_TYPE_UINT32);
                vk->CmdDrawIndexed(cmd, m->index_count, 1, 0, 0, 0);
            }
        }
        if (has_props && d->shadow_prop_pipe) {
            vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->shadow_prop_pipe);
            for (size_t i = 0; i < params->prop_count; i++) {
                if (!params->props[i].cast_shadow) continue;
                const DeyeVkMesh *m = vk_find_mesh(ctx->prop_meshes, params->props[i].mesh_id);
                if (!m) continue;
                VkDescriptorBufferInfo vb = {m->vertices.buffer, 0, VK_WHOLE_SIZE};
                VkDescriptorSet ds = vk_build_actor_set(ctx, slot, &sh_ubo, &vb, &props_ssbo, NULL,
                                                        NULL, NULL, NULL, NULL, NULL, NULL);
                if (!ds) continue;
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                DeyeVkPushConst pc = {.u0 = (uint32_t)i};
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdPushConstants(cmd, d->actor_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(pc), &pc);
                vk->CmdBindIndexBuffer(cmd, m->indices.buffer, 0, VK_INDEX_TYPE_UINT32);
                vk->CmdDrawIndexed(cmd, m->index_count, 1, 0, 0, 0);
            }
        }
        vk->CmdEndRendering(cmd);
    }
    deye_vk_transition_image(vk, cmd, &ctx->moving_shadow_depth, VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL,
                             VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);

    // =========================================================================
    // PASS 2 (Optional): Sky + 3D Skybox into sky_bg
    // =========================================================================
    if (has_skybox && ctx->sky_bg.image) {
        DeyeM3FrameUniform sf = params->skybox_frame;
        sf.quality_flags[0] = wf.quality_flags[0] & ~(DEYE_M3_Q_AO);
        sf.quality_flags[2] = 0u;
        sf.screen[0] = (float)w;
        sf.screen[1] = (float)h;

        if (msaa_idx == 1) {
            deye_vk_transition_image(vk, cmd, &ctx->hdr_msaa, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                                     VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
        }
        deye_vk_transition_image(vk, cmd, &ctx->sky_bg, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
        deye_vk_transition_image(vk, cmd, &ctx->sky_depth_msaa, VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
                                 VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT);

        VkRenderingAttachmentInfo ca = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = (msaa_idx == 1) ? ctx->hdr_msaa.view : ctx->sky_bg.view,
            .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            .resolveMode = (msaa_idx == 1) ? VK_RESOLVE_MODE_AVERAGE_BIT : VK_RESOLVE_MODE_NONE,
            .resolveImageView = (msaa_idx == 1) ? ctx->sky_bg.view : VK_NULL_HANDLE,
            .resolveImageLayout = (msaa_idx == 1) ? VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL : VK_IMAGE_LAYOUT_UNDEFINED,
            .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = (msaa_idx == 1) ? VK_ATTACHMENT_STORE_OP_DONT_CARE : VK_ATTACHMENT_STORE_OP_STORE,
            .clearValue = {.color = {.float32 = {0.0f, 0.0f, 0.0f, 1.0f}}},
        };
        VkRenderingAttachmentInfo da = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = ctx->sky_depth_msaa.view,
            .imageLayout = VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
            .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .clearValue = {.depthStencil = {0.0f, 0}},
        };
        VkRenderingInfo ri = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = {{0, 0}, {w, h}},
            .layerCount = 1,
            .colorAttachmentCount = 1,
            .pColorAttachments = &ca,
            .pDepthAttachment = &da,
        };
        vk->CmdBeginRendering(cmd, &ri);
        vk_set_viewport_flipped(vk, cmd, w, h);

        VkDescriptorSet sky_ds = vk_build_world_set(ctx, slot, &sf, ctx->def_white_2d.view, ctx->def_black_2d.view, ctx->def_flat_normal_2d.view);
        if (sky_ds && d->sky_pipe[msaa_idx]) {
            VkDescriptorSet sets[2] = {ctx->bindless_set, sky_ds};
            DeyeVkPushConst pc = {.u0 = mat_sampler_idx};
            vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->world_pipe_layout, 0, 2, sets, 0, NULL);
            vk->CmdPushConstants(cmd, d->world_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(pc), &pc);
            vk->CmdSetCullMode(cmd, VK_CULL_MODE_NONE);
            vk_set_depth_state(vk, cmd, false, false, VK_COMPARE_OP_ALWAYS);
            vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->sky_pipe[msaa_idx]);
            vk->CmdDraw(cmd, 3, 1, 0, 0);

            for (uint32_t stage = 0; stage < 4u; stage++) {
                if (ctx->sky_bucket_count[stage] == 0 || !d->map_pipe[msaa_idx][stage]) continue;
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->map_pipe[msaa_idx][stage]);
                vk_set_depth_state(vk, cmd, true, stage < 2u, VK_COMPARE_OP_GREATER_OR_EQUAL);
                vk_draw_bucket(ctx, slot, cmd, ctx->sky_buckets[stage], ctx->sky_bucket_count[stage]);
            }
        }
        vk->CmdEndRendering(cmd);
        deye_vk_transition_image(vk, cmd, &ctx->sky_bg, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    }

    // =========================================================================
    // PASS 3: Early-Z Depth + Octahedral View-Normal Prepass
    // =========================================================================
    if (run_prepass) {
        deye_vk_transition_image(vk, cmd, &ctx->msaa_normal, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
        deye_vk_transition_image(vk, cmd, &ctx->msaa_depth, VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
                                 VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT);

        VkRenderingAttachmentInfo ca = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = ctx->msaa_normal.view,
            .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
            .clearValue = {.color = {.float32 = {0.5f, 0.5f, 0.0f, 0.0f}}},
        };
        VkRenderingAttachmentInfo da = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = ctx->msaa_depth.view,
            .imageLayout = VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
            .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
            .clearValue = {.depthStencil = {0.0f, 0}},
        };
        VkRenderingInfo ri = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = {{0, 0}, {w, h}},
            .layerCount = 1,
            .colorAttachmentCount = 1,
            .pColorAttachments = &ca,
            .pDepthAttachment = &da,
        };
        vk->CmdBeginRendering(cmd, &ri);
        vk_set_viewport_flipped(vk, cmd, w, h);
        vk_set_depth_state(vk, cmd, true, true, VK_COMPARE_OP_GREATER_OR_EQUAL);

        const size_t n_op = ctx->stage_bucket_count[DEYE_M3_STAGE_OPAQUE];
        const size_t n_mk = ctx->stage_bucket_count[DEYE_M3_STAGE_MASK];
        if (n_op > 0 || n_mk > 0) {
            VkDescriptorSet pre_ds = vk_build_world_set(ctx, slot, &wf, ctx->def_white_2d.view, ctx->def_black_2d.view, ctx->def_flat_normal_2d.view);
            if (pre_ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, pre_ds};
                DeyeVkPushConst pc = {.u0 = mat_sampler_idx};
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->world_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdPushConstants(cmd, d->world_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(pc), &pc);
                if (n_op > 0 && d->prepass_pipe[msaa_idx][0][0]) {
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->prepass_pipe[msaa_idx][0][0]);
                    vk_draw_bucket(ctx, slot, cmd, ctx->stage_buckets[DEYE_M3_STAGE_OPAQUE], n_op);
                }
                if (n_mk > 0) {
                    int a2c = (msaa_idx == 1 && (wf.quality_flags[0] & DEYE_M3_Q_A2C) != 0u) ? 1 : 0;
                    if (d->prepass_pipe[msaa_idx][1][a2c]) {
                        vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->prepass_pipe[msaa_idx][1][a2c]);
                        vk_draw_bucket(ctx, slot, cmd, ctx->stage_buckets[DEYE_M3_STAGE_MASK], n_mk);
                    }
                }
            }
        }
        vk->CmdEndRendering(cmd);

        // =====================================================================
        // PASS 4: Compute Resolve + Intel XeGTAO + 13-tap Cross-Bilateral Denoise
        // =====================================================================
        deye_vk_transition_image(vk, cmd, &ctx->msaa_depth, VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
        deye_vk_transition_image(vk, cmd, &ctx->msaa_normal, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
        deye_vk_transition_image(vk, cmd, &ctx->resolved_depth, VK_IMAGE_LAYOUT_GENERAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
        deye_vk_transition_image(vk, cmd, &ctx->resolved_normal, VK_IMAGE_LAYOUT_GENERAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);

        VkPipeline res_pipe = (msaa_idx == 1) ? d->resolve_msaa4_pipe : d->resolve_1x_pipe;
        if (res_pipe) {
            VkDescriptorSet ds = vk_build_fx_set(ctx, slot, NULL,
                                                 ctx->msaa_depth.view, VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL,
                                                 ctx->msaa_normal.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                                 ctx->resolved_depth.view, ctx->resolved_normal.view,
                                                 NULL, NULL, NULL);
            if (ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, res_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->fx_pipe_layout, 0, 2, sets, 0, NULL);
                vk_dispatch_2d(vk, cmd, w, h, 8, 8);
            }
        }

        deye_vk_transition_image(vk, cmd, &ctx->resolved_depth, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
                                 VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
        deye_vk_transition_image(vk, cmd, &ctx->resolved_normal, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
                                 VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);

        if (run_ao && d->gtao_main_pipe && d->gtao_denoise_pipe) {
            const uint32_t ao_w = ctx->ao_raw.width;
            const uint32_t ao_h = ctx->ao_raw.height;
            const uint32_t scale = (ao_w < w) ? 2u : 1u;
            const uint32_t slices = (quality == DEYE_M3_QUALITY_ULTRA) ? 4u : ((quality == DEYE_M3_QUALITY_HIGH) ? 3u : 2u);
            const uint32_t steps  = (quality == DEYE_M3_QUALITY_ULTRA) ? 6u : ((quality == DEYE_M3_QUALITY_HIGH) ? 5u : 4u);
            const float radius_m  = (quality == DEYE_M3_QUALITY_ULTRA) ? 1.45f : ((quality == DEYE_M3_QUALITY_HIGH) ? 1.25f : 1.15f);
            const float ao_power  = (quality == DEYE_M3_QUALITY_ULTRA) ? 1.35f : ((quality == DEYE_M3_QUALITY_HIGH) ? 1.25f : 1.15f);
            const float aspect = (float)w / (float)h;
            const float tan_half_y = 0.75f;
            VkGtaoUniform gp = {
                .dims   = {(float)w, (float)h, (float)ao_w, (float)ao_h},
                .proj   = {tan_half_y * aspect, tan_half_y, wf.screen[2] > 0.0f ? wf.screen[2] : 0.1016f, wf.screen[3] > 0.0f ? wf.screen[3] : 762.0f},
                .radius = {radius_m, ao_power, radius_m * 0.25f, radius_m},
                .counts = {slices, steps, scale, 0u},
            };
            VkDescriptorBufferInfo gtao_ubo;
            if (vk_arena_copy(ctx, slot, &gp, sizeof(gp), &gtao_ubo)) {
                deye_vk_transition_image(vk, cmd, &ctx->ao_raw, VK_IMAGE_LAYOUT_GENERAL,
                                         VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
                VkDescriptorSet ds1 = vk_build_fx_set(ctx, slot, &gtao_ubo,
                                                      ctx->resolved_depth.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                                      ctx->resolved_normal.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                                      ctx->ao_raw.view, NULL, NULL, NULL, NULL);
                if (ds1) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, ds1};
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->gtao_main_pipe);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->fx_pipe_layout, 0, 2, sets, 0, NULL);
                    vk_dispatch_2d(vk, cmd, ao_w, ao_h, 8, 8);
                }

                deye_vk_transition_image(vk, cmd, &ctx->ao_raw, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                         VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
                deye_vk_transition_image(vk, cmd, &ctx->ao_denoised, VK_IMAGE_LAYOUT_GENERAL,
                                         VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
                VkDescriptorSet ds2 = vk_build_fx_set(ctx, slot, &gtao_ubo,
                                                      ctx->ao_raw.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                                      ctx->resolved_normal.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                                      ctx->ao_denoised.view, NULL, NULL, NULL, NULL);
                if (ds2) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, ds2};
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->gtao_denoise_pipe);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->fx_pipe_layout, 0, 2, sets, 0, NULL);
                    vk_dispatch_2d(vk, cmd, ao_w, ao_h, 8, 8);
                }
                deye_vk_transition_image(vk, cmd, &ctx->ao_denoised, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                         VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
            }
        }
    }

    // =========================================================================
    // PASS 5: Forward PBR Map + Sky + Agents + Props + Viewmodel (Dynamic 4x MSAA)
    // =========================================================================
    const bool has_dyn_depth = (has_players && has_bones) || has_props || has_viewmodel;
    const bool need_depth_after_fwd = true; // Used by water/glass/effects/smoke/fire/xray/pinhole fix!
    const bool need_post_fwd_resolve = (!run_prepass && need_depth_after_fwd) || (has_dyn_depth && need_depth_after_fwd);

    if (msaa_idx == 1) {
        deye_vk_transition_image(vk, cmd, &ctx->hdr_msaa, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
    }
    deye_vk_transition_image(vk, cmd, &ctx->scene_resolved, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                             VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
    deye_vk_transition_image(vk, cmd, &ctx->msaa_depth, VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
                             VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
                             VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT | VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT);

    {
        VkRenderingAttachmentInfo ca = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = (msaa_idx == 1) ? ctx->hdr_msaa.view : ctx->scene_resolved.view,
            .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            .resolveMode = (msaa_idx == 1) ? VK_RESOLVE_MODE_AVERAGE_BIT : VK_RESOLVE_MODE_NONE,
            .resolveImageView = (msaa_idx == 1) ? ctx->scene_resolved.view : VK_NULL_HANDLE,
            .resolveImageLayout = (msaa_idx == 1) ? VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL : VK_IMAGE_LAYOUT_UNDEFINED,
            .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = (msaa_idx == 1) ? VK_ATTACHMENT_STORE_OP_DONT_CARE : VK_ATTACHMENT_STORE_OP_STORE,
            .clearValue = {.color = {.float32 = {0.0f, 0.0f, 0.0f, 1.0f}}},
        };
        VkRenderingAttachmentInfo da = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = ctx->msaa_depth.view,
            .imageLayout = VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL,
            .loadOp = run_prepass ? VK_ATTACHMENT_LOAD_OP_LOAD : VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = need_post_fwd_resolve ? VK_ATTACHMENT_STORE_OP_STORE : VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .clearValue = {.depthStencil = {0.0f, 0}},
        };
        VkRenderingInfo ri = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = {{0, 0}, {w, h}},
            .layerCount = 1,
            .colorAttachmentCount = 1,
            .pColorAttachments = &ca,
            .pDepthAttachment = &da,
        };
        vk->CmdBeginRendering(cmd, &ri);
        vk_set_viewport_flipped(vk, cmd, w, h);

        VkDescriptorSet world_ds = vk_build_world_set(ctx, slot, &wf,
                                                      run_ao ? ctx->ao_denoised.view : ctx->def_white_2d.view,
                                                      ctx->resolved_depth.view, ctx->resolved_normal.view);
        DeyeVkPushConst wpc = {.u0 = mat_sampler_idx};

        // 5a. Forward PBR Map Opaque & Mask (Equal-Z zero overdraw when prepass ran).
        if (world_ds) {
            VkDescriptorSet sets[2] = {ctx->bindless_set, world_ds};
            vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->world_pipe_layout, 0, 2, sets, 0, NULL);
            vk->CmdPushConstants(cmd, d->world_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(wpc), &wpc);
            for (uint32_t stage = 0; stage < 2u; stage++) {
                if (ctx->stage_bucket_count[stage] == 0 || !d->map_pipe[msaa_idx][stage]) continue;
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->map_pipe[msaa_idx][stage]);
                vk_set_depth_state(vk, cmd, true, !run_prepass,
                                   run_prepass ? VK_COMPARE_OP_EQUAL : VK_COMPARE_OP_GREATER_OR_EQUAL);
                vk_draw_bucket(ctx, slot, cmd, ctx->stage_buckets[stage], ctx->stage_bucket_count[stage]);
            }
        }

        // 5b. Sky background at depth == 0.0 (Equal-Z -> shades ONLY uncovered sky samples).
        vk->CmdSetCullMode(cmd, VK_CULL_MODE_NONE);
        vk_set_depth_state(vk, cmd, true, false, VK_COMPARE_OP_EQUAL);
        if (has_skybox && ctx->sky_bg.view && d->sky_blit_pipe[msaa_idx]) {
            VkDescriptorSet sb_ds = vk_build_world_set(ctx, slot, &wf, ctx->sky_bg.view, ctx->def_black_2d.view, ctx->def_flat_normal_2d.view);
            if (sb_ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, sb_ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->sky_blit_pipe[msaa_idx]);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->world_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdDraw(cmd, 3, 1, 0, 0);
            }
        } else if (world_ds && d->sky_pipe[msaa_idx]) {
            VkDescriptorSet sets[2] = {ctx->bindless_set, world_ds};
            vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->sky_pipe[msaa_idx]);
            vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->world_pipe_layout, 0, 2, sets, 0, NULL);
            vk->CmdDraw(cmd, 3, 1, 0, 0);
        }

        // 5b2. Forward PBR Blend & Additive over Opaque + Sky.
        if (world_ds && (ctx->stage_bucket_count[2] > 0 || ctx->stage_bucket_count[3] > 0)) {
            VkDescriptorSet sets[2] = {ctx->bindless_set, world_ds};
            vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->world_pipe_layout, 0, 2, sets, 0, NULL);
            vk->CmdPushConstants(cmd, d->world_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(wpc), &wpc);
            vk_set_depth_state(vk, cmd, true, false, VK_COMPARE_OP_GREATER_OR_EQUAL);
            for (uint32_t stage = 2u; stage < 4u; stage++) {
                if (ctx->stage_bucket_count[stage] == 0 || !d->map_pipe[msaa_idx][stage]) continue;
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->map_pipe[msaa_idx][stage]);
                vk_draw_bucket(ctx, slot, cmd, ctx->stage_buckets[stage], ctx->stage_bucket_count[stage]);
            }
        }

        // 5c. Skinned CS2 Agents + Ground Contact Shadows.
        if (has_players && has_bones && d->player_pipe[msaa_idx]) {
            vk_set_depth_state(vk, cmd, true, true, VK_COMPARE_OP_GREATER_OR_EQUAL);
            vk->CmdSetCullMode(cmd, VK_CULL_MODE_BACK_BIT);
            vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->player_pipe[msaa_idx]);
            for (size_t i = 0; i < params->player_count; i++) {
                const DeyeVkMesh *m = vk_find_mesh(ctx->skinned_meshes, params->players[i].mesh_id);
                if (!m) continue;
                VkDescriptorBufferInfo vb = {m->vertices.buffer, 0, VK_WHOLE_SIZE};
                VkImageView diff = vk_tex2d_view(ctx, params->players[i].texture_id, ctx->def_white_2d.view);
                VkDescriptorSet ds = vk_build_actor_set(ctx, slot, &throw_ubo, &vb, &bones_ssbo, &players_ssbo,
                                                        NULL, NULL, diff, NULL, NULL, NULL);
                if (!ds) continue;
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                DeyeVkPushConst pc = {.u0 = (uint32_t)i};
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdPushConstants(cmd, d->actor_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(pc), &pc);
                vk->CmdBindIndexBuffer(cmd, m->indices.buffer, 0, VK_INDEX_TYPE_UINT32);
                vk->CmdDrawIndexed(cmd, m->index_count, 1, 0, 0, 0);
            }
            if (d->player_ground_pipe[msaa_idx]) {
                VkDescriptorSet gds = vk_build_actor_set(ctx, slot, &throw_ubo, NULL, NULL, &players_ssbo,
                                                         NULL, NULL, NULL, NULL, NULL, NULL);
                if (gds) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, gds};
                    vk_set_depth_state(vk, cmd, true, false, VK_COMPARE_OP_GREATER_OR_EQUAL);
                    vk->CmdSetCullMode(cmd, VK_CULL_MODE_NONE);
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->player_ground_pipe[msaa_idx]);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                    vk->CmdDraw(cmd, 6, (uint32_t)params->player_count, 0, 0);
                }
            }
        }

        // 5d. Rigid Props (Grenades, Dropped Items, Bomb).
        if (has_props && d->prop_pipe[msaa_idx]) {
            vk_set_depth_state(vk, cmd, true, true, VK_COMPARE_OP_GREATER_OR_EQUAL);
            vk->CmdSetCullMode(cmd, VK_CULL_MODE_BACK_BIT);
            vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->prop_pipe[msaa_idx]);
            for (size_t i = 0; i < params->prop_count; i++) {
                const DeyeVkMesh *m = vk_find_mesh(ctx->prop_meshes, params->props[i].mesh_id);
                if (!m) continue;
                VkDescriptorBufferInfo vb = {m->vertices.buffer, 0, VK_WHOLE_SIZE};
                VkImageView diff = vk_tex2d_view(ctx, params->props[i].texture_id, ctx->def_white_2d.view);
                VkDescriptorSet ds = vk_build_actor_set(ctx, slot, &throw_ubo, &vb, &props_ssbo, NULL,
                                                        NULL, NULL, diff, NULL, NULL, NULL);
                if (!ds) continue;
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                DeyeVkPushConst pc = {.u0 = (uint32_t)i};
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdPushConstants(cmd, d->actor_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(pc), &pc);
                vk->CmdBindIndexBuffer(cmd, m->indices.buffer, 0, VK_INDEX_TYPE_UINT32);
                vk->CmdDrawIndexed(cmd, m->index_count, 1, 0, 0, 0);
            }
        }

        // 5e. Trails, Glows, Replay Cues (in-scene depth-tested).
        vk_set_depth_state(vk, cmd, true, false, VK_COMPARE_OP_GREATER_OR_EQUAL);
        vk->CmdSetCullMode(cmd, VK_CULL_MODE_NONE);
        if (params->trails && params->trail_vertex_count > 0 && d->trail_pipe[msaa_idx]) {
            VkDescriptorBufferInfo tb;
            if (vk_arena_copy(ctx, slot, params->trails, params->trail_vertex_count * sizeof(DeyeM3TrailVertex), &tb)) {
                VkDescriptorSet ds = vk_build_actor_set(ctx, slot, &throw_ubo, &tb, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
                if (ds) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->trail_pipe[msaa_idx]);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                    vk->CmdDraw(cmd, (uint32_t)params->trail_vertex_count, 1, 0, 0);
                }
            }
        }
        if (params->glows && params->glow_count > 0 && d->glow_pipe[msaa_idx]) {
            VkDescriptorBufferInfo gb;
            if (vk_arena_copy(ctx, slot, params->glows, params->glow_count * sizeof(DeyeM3GlowInstance), &gb)) {
                VkDescriptorSet ds = vk_build_actor_set(ctx, slot, &throw_ubo, &gb, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
                if (ds) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->glow_pipe[msaa_idx]);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                    vk->CmdDraw(cmd, 6, (uint32_t)params->glow_count, 0, 0);
                }
            }
        }
        if (params->replay_cues && params->replay_cue_count > 0 && d->replay_pipe[msaa_idx]) {
            VkDescriptorBufferInfo rb;
            if (vk_arena_copy(ctx, slot, params->replay_cues, params->replay_cue_count * sizeof(DeyeM3GlowInstance), &rb)) {
                VkDescriptorSet ds = vk_build_actor_set(ctx, slot, &throw_ubo, &rb, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
                if (ds) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->replay_pipe[msaa_idx]);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                    vk->CmdDraw(cmd, 6, (uint32_t)params->replay_cue_count, 0, 0);
                }
            }
        }

        // 5f. First-Person Viewmodel (near reversed-Z [0.5, 1.0]).
        if (has_viewmodel && has_bones && d->viewmodel_pipe[msaa_idx]) {
            const DeyeVkMesh *vm = vk_find_mesh(ctx->skinned_meshes, params->vm_mesh_id);
            if (vm) {
                DeyeM3Finish fin;
                if (params->flags & DEYE_M3_DRAW_HAS_VM_FINISH) fin = params->vm_finish;
                else memset(&fin, 0, sizeof(fin));
                VkDescriptorBufferInfo vm_ubo, fin_ubo;
                VkDescriptorBufferInfo vb = {vm->vertices.buffer, 0, VK_WHOLE_SIZE};
                VkImageView ex9[9];
                for (uint32_t k = 0; k < 9u; k++) ex9[k] = vk_tex2d_view(ctx, params->vm_extra_tex[k], ctx->def_white_2d.view);
                if (vk_arena_copy(ctx, slot, &params->vm_params, sizeof(DeyeM3ViewmodelParams), &vm_ubo) &&
                    vk_arena_copy(ctx, slot, &fin, sizeof(DeyeM3Finish), &fin_ubo)) {
                    VkDescriptorSet ds = vk_build_actor_set(ctx, slot, &throw_ubo, &vb, &bones_ssbo, NULL,
                                                            &vm_ubo, &fin_ubo,
                                                            vk_tex2d_view(ctx, params->vm_texture_id, ctx->def_white_2d.view),
                                                            NULL, ex9, NULL);
                    if (ds) {
                        VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                        DeyeVkPushConst pc = {.u0 = params->vm_bone_offset};
                        vk_set_depth_state(vk, cmd, true, true, VK_COMPARE_OP_GREATER_OR_EQUAL);
                        vk->CmdSetCullMode(cmd, VK_CULL_MODE_BACK_BIT);
                        vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->viewmodel_pipe[msaa_idx]);
                        vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->actor_pipe_layout, 0, 2, sets, 0, NULL);
                        vk->CmdPushConstants(cmd, d->actor_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(pc), &pc);
                        vk->CmdBindIndexBuffer(cmd, vm->indices.buffer, 0, VK_INDEX_TYPE_UINT32);
                        vk->CmdDrawIndexed(cmd, vm->index_count, 1, 0, 0, 0);
                    }
                }
            }
        }
        vk->CmdEndRendering(cmd);
    }

    // Refresh resolved_depth after forward pass so smoke/water/glass/fire/pinhole fix see exact depth.
    if (need_post_fwd_resolve) {
        deye_vk_transition_image(vk, cmd, &ctx->msaa_depth, VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
        deye_vk_transition_image(vk, cmd, &ctx->resolved_depth, VK_IMAGE_LAYOUT_GENERAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
        VkPipeline rd_pipe = (msaa_idx == 1) ? d->resolve_depth_msaa4_pipe : d->resolve_depth_1x_pipe;
        if (rd_pipe) {
            VkDescriptorSet ds = vk_build_fx_set(ctx, slot, NULL,
                                                 ctx->msaa_depth.view, VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL,
                                                 NULL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                                 ctx->resolved_depth.view, NULL, NULL, NULL, NULL);
            if (ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, rd_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->fx_pipe_layout, 0, 2, sets, 0, NULL);
                vk_dispatch_2d(vk, cmd, w, h, 8, 8);
            }
        }
        deye_vk_transition_image(vk, cmd, &ctx->resolved_depth, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    }

    // 5g. Single-sample Transparent & Refractive Pass (Water, Glass, Effects).
    if ((has_water_or_glass || has_effects) && ctx->batches && params->visible_batches && ctx->geom_buf.buffer) {
        if (has_water_or_glass && ((wf.quality_flags[0] & (DEYE_M3_Q_WATER | DEYE_M3_Q_GLASS)) != 0u)) {
            deye_vk_transition_image(vk, cmd, &ctx->scene_resolved, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                                     VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_READ_BIT);
            deye_vk_transition_image(vk, cmd, &ctx->scene_copy, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                                     VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT);
            VkImageCopy ic = {
                .srcSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
                .dstSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
                .extent = {w, h, 1},
            };
            vk->CmdCopyImage(cmd, ctx->scene_resolved.image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                             ctx->scene_copy.image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &ic);
            deye_vk_transition_image(vk, cmd, &ctx->scene_copy, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                     VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
        }
        deye_vk_transition_image(vk, cmd, &ctx->scene_resolved, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                                 VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);

        VkRenderingAttachmentInfo ca = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = ctx->scene_resolved.view,
            .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            .loadOp = VK_ATTACHMENT_LOAD_OP_LOAD,
            .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
        };
        VkRenderingInfo ri = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = {{0, 0}, {w, h}},
            .layerCount = 1,
            .colorAttachmentCount = 1,
            .pColorAttachments = &ca,
        };
        vk->CmdBeginRendering(cmd, &ri);
        vk_set_viewport_flipped(vk, cmd, w, h);
        vk_set_depth_state(vk, cmd, false, false, VK_COMPARE_OP_ALWAYS);

        VkDescriptorSet tds = vk_build_world_set(ctx, slot, &wf, ctx->scene_copy.view,
                                                 ctx->resolved_depth.view,
                                                 run_ao ? ctx->ao_denoised.view : ctx->def_white_2d.view);
        if (tds) {
            VkDescriptorSet sets[2] = {ctx->bindless_set, tds};
            DeyeVkPushConst pc = {.u0 = mat_sampler_idx};
            vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->world_pipe_layout, 0, 2, sets, 0, NULL);
            vk->CmdPushConstants(cmd, d->world_pipe_layout, VK_SHADER_STAGE_ALL, 0, sizeof(pc), &pc);
            const uint32_t t_stages[4] = {DEYE_M3_STAGE_WATER, DEYE_M3_STAGE_GLASS, DEYE_M3_STAGE_EFFECTS, DEYE_M3_STAGE_EFFECTS_ADDITIVE};
            const VkPipeline t_pipes[4] = {d->water_pipe, d->glass_pipe, d->effects_pipe, d->effects_additive_pipe};
            for (int si = 0; si < 4; si++) {
                uint32_t st = t_stages[si];
                if (ctx->stage_bucket_count[st] == 0 || !t_pipes[si]) continue;
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, t_pipes[si]);
                vk_draw_bucket(ctx, slot, cmd, ctx->stage_buckets[st], ctx->stage_bucket_count[st]);
            }
        }
        vk->CmdEndRendering(cmd);
    }

    // =========================================================================
    // PASS 6: 32^3 Volumetric Smoke + Fire/X-Ray + Auto-Exposure + Bloom + Present
    // =========================================================================
    DeyeVkImage *post_src = &ctx->scene_resolved;
    if (has_smoke && d->smoke_single_pipe && d->smoke_multi_pipe) {
        VkMultiSmokeGpu sg;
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
            memcpy(sg.clouds[ci].origin, sc->origin, 16);
            memcpy(sg.clouds[ci].box_min, sc->box_min, 16);
            memcpy(sg.clouds[ci].box_max, sc->box_max, 16);
            memcpy(sg.clouds[ci].tint, sc->tint, 16);
            memcpy(sg.clouds[ci].blast_meta, sc->blast_meta, 16);
            memcpy(sg.clouds[ci].blast_pos, sc->blast_pos, sizeof(sc->blast_pos));
            memcpy(sg.clouds[ci].blast_params, sc->blast_params, sizeof(sc->blast_params));
        }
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

        deye_vk_transition_image(vk, cmd, &ctx->scene_resolved, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
        deye_vk_transition_image(vk, cmd, &ctx->hdr_post, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
        deye_vk_transition_image(vk, cmd, &ctx->smoke_depth, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);

        VkRenderingAttachmentInfo cas[2] = {
            {
                .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
                .imageView = ctx->hdr_post.view,
                .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                .loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
                .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
            },
            {
                .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
                .imageView = ctx->smoke_depth.view,
                .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
                .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
                .clearValue = {.color = {.float32 = {0, 0, 0, 0}}},
            },
        };
        VkRenderingInfo ri = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = {{0, 0}, {w, h}},
            .layerCount = 1,
            .colorAttachmentCount = 2,
            .pColorAttachments = cas,
        };
        vk->CmdBeginRendering(cmd, &ri);
        vk_set_viewport_flipped(vk, cmd, w, h);
        vk->CmdSetCullMode(cmd, VK_CULL_MODE_NONE);
        vk_set_depth_state(vk, cmd, false, false, VK_COMPARE_OP_ALWAYS);

        VkDescriptorBufferInfo smk_ubo;
        VkImageView vols[4], masks[4];
        for (uint32_t ci = 0; ci < 4u; ci++) {
            vols[ci] = ctx->def_vol_3d.view;
            masks[ci] = ctx->def_vol_3d.view;
            if (ci < ccount) {
                uint32_t vid = params->smoke_frame.clouds[ci].volume_id;
                uint32_t mid = params->smoke_frame.clouds[ci].blast_mask_id;
                vols[ci] = deye_vk_smoke_view(ctx, vid);
                if (mid < DEYE_VK_MAX_SMOKE_SLOTS && ctx->smoke_masks[mid].view) masks[ci] = ctx->smoke_masks[mid].view;
            }
        }
        if (vk_arena_copy(ctx, slot, &sg, sizeof(sg), &smk_ubo)) {
            VkDescriptorSet ds = vk_build_fx_set(ctx, slot, &smk_ubo,
                                                 ctx->scene_resolved.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                                 ctx->resolved_depth.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                                 NULL, NULL,
                                                 ctx->smoke_noise_3d.view ? ctx->smoke_noise_3d.view : ctx->def_smoke_noise_3d.view,
                                                 vols, masks);
            if (ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, (ccount > 1u) ? d->smoke_multi_pipe : d->smoke_single_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->fx_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdDraw(cmd, 3, 1, 0, 0);
            }
        }
        vk->CmdEndRendering(cmd);

        deye_vk_transition_image(vk, cmd, &ctx->smoke_depth, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
        post_src = &ctx->hdr_post;
        vk_draw_fire_and_post_smoke(ctx, slot, cmd, post_src, &ctx->smoke_depth, params, &throw_ubo);
    } else {
        vk_draw_fire_and_post_smoke(ctx, slot, cmd, post_src, &ctx->def_black_2d, params, &throw_ubo);
    }

    deye_vk_transition_image(vk, cmd, post_src, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                             VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
                             VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);

    // 6b. Compute 64x36 Auto-Exposure + 4-Level Bloom.
    DeyeM3PostLook look = params->post_look;
    if (look.curve2[1] == 0.0f || look.curve2[3] == 0.0f) {
        look.adapt[0] = 0.0f; look.adapt[1] = 1.0f; look.adapt[2] = 1.0f; look.adapt[3] = 1.0f;
        look.curve[0] = 0.22f; look.curve[1] = 0.30f; look.curve[2] = 0.10f; look.curve[3] = 0.20f;
        look.curve2[0] = 0.01f; look.curve2[1] = 0.30f; look.curve2[2] = 11.2f; look.curve2[3] = 1.0f / 0.8588f;
    }
    const bool adapts = (look.adapt[0] > 0.0f);
    const bool has_bloom = (look.bloom_params[3] > 0.5f && look.bloom_params[0] > 0.0f && look.bloom_params[2] > 0.0f);

    VkPostUniform pp;
    memset(&pp, 0, sizeof(pp));
    pp.texel[0] = wf.screen[2] > 0.0f ? wf.screen[2] : 0.1016f; // near_m (used by present pinhole filter)
    pp.texel[1] = wf.screen[3] > 0.0f ? wf.screen[3] : 762.0f;  // far_m
    memcpy(pp.b, look.adapt, 16);
    memcpy(pp.bloom, look.bloom_mix, 16);
    memcpy(pp.curve, look.curve, 16);
    memcpy(pp.curve2, look.curve2, 16);
    memcpy(pp.lut, look.lut, 16);
    pp.lut[3] = has_bloom ? 1.0f : 0.0f;
    pp.pov_fx[0] = ctx->pov_flash_alpha;
    pp.pov_fx[1] = ctx->pov_scope_amount;
    pp.pov_fx[2] = ctx->pov_scope_zoom_blur;
    pp.pov_fx[3] = (float)w / (float)h;

    if (!adapts) {
        deye_vk_transition_image(vk, cmd, &ctx->post_exposure, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT);
        VkClearColorValue one = {.float32 = {1.0f, 0.0f, 0.0f, 1.0f}};
        VkImageSubresourceRange rng = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        vk->CmdClearColorImage(cmd, ctx->post_exposure.image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &one, 1, &rng);
        deye_vk_transition_image(vk, cmd, &ctx->post_exposure, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
                                 VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    } else if (d->post_luminance_pipe && d->post_reduce_pipe) {
        deye_vk_transition_image(vk, cmd, &ctx->post_luma, VK_IMAGE_LAYOUT_GENERAL,
                                 VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
        VkDescriptorBufferInfo pp_ubo;
        if (vk_arena_copy(ctx, slot, &pp, sizeof(pp), &pp_ubo)) {
            VkDescriptorSet ds1 = vk_build_post_set(ctx, slot, &pp_ubo, post_src->view, NULL, NULL, NULL, NULL, ctx->post_luma.view);
            if (ds1) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds1};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_luminance_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_pipe_layout, 0, 2, sets, 0, NULL);
                vk_dispatch_2d(vk, cmd, 64, 36, 8, 8);
            }
            deye_vk_transition_image(vk, cmd, &ctx->post_luma, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                     VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
            deye_vk_transition_image(vk, cmd, &ctx->post_exposure, VK_IMAGE_LAYOUT_GENERAL,
                                     VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
            VkDescriptorSet ds2 = vk_build_post_set(ctx, slot, &pp_ubo, ctx->post_luma.view, NULL, NULL, NULL, NULL, ctx->post_exposure.view);
            if (ds2) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds2};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_reduce_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdDispatch(cmd, 1, 1, 1);
            }
            deye_vk_transition_image(vk, cmd, &ctx->post_exposure, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                     VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
                                     VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
        }
    }

    if (has_bloom && d->post_threshold_pipe && d->post_blur_pipe && d->post_copy_pipe && d->post_combine_pipe) {
        VkPostUniform tp = pp;
        tp.texel[0] = 1.0f / (float)w;
        tp.texel[1] = 1.0f / (float)h;
        tp.a[0] = -look.bloom_params[1] / look.bloom_params[2];
        tp.a[1] =  1.0f / look.bloom_params[2];
        tp.a[2] =  look.bloom_params[0];
        tp.a[3] =  look.adapt[3];

        VkDescriptorBufferInfo tp_ubo;
        if (vk_arena_copy(ctx, slot, &tp, sizeof(tp), &tp_ubo)) {
            deye_vk_transition_image(vk, cmd, &ctx->bloom_level[0], VK_IMAGE_LAYOUT_GENERAL,
                                     VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
            VkDescriptorSet ds = vk_build_post_set(ctx, slot, &tp_ubo, post_src->view, NULL, ctx->post_exposure.view, NULL, NULL, ctx->bloom_level[0].view);
            if (ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_threshold_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_pipe_layout, 0, 2, sets, 0, NULL);
                vk_dispatch_2d(vk, cmd, ctx->bloom_w[0], ctx->bloom_h[0], 8, 8);
            }
        }

        for (int i = 0; i < 4; i++) {
            if (i > 0) {
                deye_vk_transition_image(vk, cmd, &ctx->bloom_level[i - 1], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                         VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
                deye_vk_transition_image(vk, cmd, &ctx->bloom_level[i], VK_IMAGE_LAYOUT_GENERAL,
                                         VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
                VkDescriptorSet cds = vk_build_post_set(ctx, slot, NULL, ctx->bloom_level[i - 1].view, NULL, NULL, NULL, NULL, ctx->bloom_level[i].view);
                if (cds) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, cds};
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_copy_pipe);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_pipe_layout, 0, 2, sets, 0, NULL);
                    vk_dispatch_2d(vk, cmd, ctx->bloom_w[i], ctx->bloom_h[i], 8, 8);
                }
            }
            VkPostUniform bp = pp;
            float tx = 1.0f / (float)ctx->bloom_w[i];
            float ty = 1.0f / (float)ctx->bloom_h[i];
            bp.texel[0] = tx; bp.texel[1] = ty; bp.texel[2] = tx; bp.texel[3] = 0.0f;
            VkDescriptorBufferInfo bh_ubo;
            if (vk_arena_copy(ctx, slot, &bp, sizeof(bp), &bh_ubo)) {
                deye_vk_transition_image(vk, cmd, &ctx->bloom_level[i], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                         VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
                deye_vk_transition_image(vk, cmd, &ctx->bloom_scratch[i], VK_IMAGE_LAYOUT_GENERAL,
                                         VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
                VkDescriptorSet ds = vk_build_post_set(ctx, slot, &bh_ubo, ctx->bloom_level[i].view, NULL, NULL, NULL, NULL, ctx->bloom_scratch[i].view);
                if (ds) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_blur_pipe);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_pipe_layout, 0, 2, sets, 0, NULL);
                    vk_dispatch_2d(vk, cmd, ctx->bloom_w[i], ctx->bloom_h[i], 8, 8);
                }
            }
            bp.texel[2] = 0.0f; bp.texel[3] = ty;
            VkDescriptorBufferInfo bv_ubo;
            if (vk_arena_copy(ctx, slot, &bp, sizeof(bp), &bv_ubo)) {
                deye_vk_transition_image(vk, cmd, &ctx->bloom_scratch[i], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                         VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
                deye_vk_transition_image(vk, cmd, &ctx->bloom_level[i], VK_IMAGE_LAYOUT_GENERAL,
                                         VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
                VkDescriptorSet ds = vk_build_post_set(ctx, slot, &bv_ubo, ctx->bloom_scratch[i].view, NULL, NULL, NULL, NULL, ctx->bloom_level[i].view);
                if (ds) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_blur_pipe);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_pipe_layout, 0, 2, sets, 0, NULL);
                    vk_dispatch_2d(vk, cmd, ctx->bloom_w[i], ctx->bloom_h[i], 8, 8);
                }
            }
        }

        for (int i = 3; i >= 1; i--) {
            VkPostUniform cp = pp;
            cp.texel[0] = 1.0f / (float)ctx->bloom_w[i];
            cp.texel[1] = 1.0f / (float)ctx->bloom_h[i];
            cp.a[0] = kVkBloomWeights[i];
            cp.a[1] = (i == 3) ? kVkBloomWeights[4] : 1.0f;
            DeyeVkImage *lower = (i == 3) ? &ctx->bloom_level[i] : &ctx->bloom_scratch[i];
            deye_vk_transition_image(vk, cmd, &ctx->bloom_level[i - 1], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                     VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
            deye_vk_transition_image(vk, cmd, lower, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                     VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
            deye_vk_transition_image(vk, cmd, &ctx->bloom_scratch[i - 1], VK_IMAGE_LAYOUT_GENERAL,
                                     VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT);
            VkDescriptorBufferInfo cp_ubo;
            if (vk_arena_copy(ctx, slot, &cp, sizeof(cp), &cp_ubo)) {
                VkDescriptorSet ds = vk_build_post_set(ctx, slot, &cp_ubo, ctx->bloom_level[i - 1].view, lower->view, NULL, NULL, NULL, ctx->bloom_scratch[i - 1].view);
                if (ds) {
                    VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_combine_pipe);
                    vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, d->post_pipe_layout, 0, 2, sets, 0, NULL);
                    vk_dispatch_2d(vk, cmd, ctx->bloom_w[i - 1], ctx->bloom_h[i - 1], 8, 8);
                }
            }
        }
        deye_vk_transition_image(vk, cmd, &ctx->bloom_scratch[0], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                                 VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    }

    // 6c. Final CS2 Present Pass into output_ring[slot] (BGRA8_SRGB).
    deye_vk_transition_image(vk, cmd, &ctx->output_ring[slot], VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                             VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
    {
        VkRenderingAttachmentInfo ca = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = ctx->output_ring[slot].view,
            .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            .loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
            .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
        };
        VkRenderingInfo ri = {
            .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = {{0, 0}, {w, h}},
            .layerCount = 1,
            .colorAttachmentCount = 1,
            .pColorAttachments = &ca,
        };
        vk->CmdBeginRendering(cmd, &ri);
        vk_set_viewport_flipped(vk, cmd, w, h);
        vk->CmdSetCullMode(cmd, VK_CULL_MODE_NONE);
        vk_set_depth_state(vk, cmd, false, false, VK_COMPARE_OP_ALWAYS);

        VkDescriptorBufferInfo pres_ubo;
        if (d->post_present_pipe && vk_arena_copy(ctx, slot, &pp, sizeof(pp), &pres_ubo)) {
            VkDescriptorSet ds = vk_build_post_set(ctx, slot, &pres_ubo,
                                                   post_src->view,
                                                   has_bloom ? ctx->bloom_scratch[0].view : ctx->def_black_2d.view,
                                                   ctx->post_exposure.view,
                                                   ctx->lut_3d.view ? ctx->lut_3d.view : ctx->def_lut_3d.view,
                                                   ctx->resolved_depth.view,
                                                   NULL);
            if (ds) {
                VkDescriptorSet sets[2] = {ctx->bindless_set, ds};
                vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->post_present_pipe);
                vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, d->post_pipe_layout, 0, 2, sets, 0, NULL);
                vk->CmdDraw(cmd, 3, 1, 0, 0);
            }
        }
        vk->CmdEndRendering(cmd);
    }

    // Leave output_ring[slot] in SHADER_READ_ONLY_OPTIMAL ready for zero-copy external bind or readback.
    deye_vk_transition_image(vk, cmd, &ctx->output_ring[slot], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                             VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COPY_BIT,
                             VK_ACCESS_2_SHADER_SAMPLED_READ_BIT | VK_ACCESS_2_TRANSFER_READ_BIT);

    if (ctx->timestamp_pool[slot]) {
        vk->CmdWriteTimestamp2(cmd, VK_PIPELINE_STAGE_2_BOTTOM_OF_PIPE_BIT, ctx->timestamp_pool[slot], 1);
    }
    if (vk->EndCommandBuffer(cmd) != VK_SUCCESS) return 0;

    // Submit via Synchronization2 + Timeline Semaphore!
    VkCommandBufferSubmitInfo cbsi = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
        .commandBuffer = cmd,
    };
    VkSemaphoreSubmitInfo sig = {
        .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
        .semaphore = ctx->timeline_sem,
        .value = ctx->next_fence + 1u,
        .stageMask = VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
    };
    VkSubmitInfo2 si = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
        .commandBufferInfoCount = 1,
        .pCommandBufferInfos = &cbsi,
        .signalSemaphoreInfoCount = 1,
        .pSignalSemaphoreInfos = &sig,
    };
    if (vk->QueueSubmit2(d->gfx_queue, 1, &si, VK_NULL_HANDLE) != VK_SUCCESS) return 0;
    ctx->next_fence = sig.value;
    ctx->slot_fence[slot] = sig.value;
    ctx->has_pending_frame = true;
    ctx->last_cpu_encode_ms = deye_vk_now_ms() - t_start;
    return 1u;
}

uint64_t deye_m3_finish(uint64_t host) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    DeyeVkDevice *d = ctx->dev;
    const uint32_t slot = ctx->active_slot;
    if (ctx->has_pending_frame && ctx->slot_fence[slot] > 0) {
        VkSemaphoreWaitInfo wi = {
            .sType = VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO,
            .semaphoreCount = 1,
            .pSemaphores = &ctx->timeline_sem,
            .pValues = &ctx->slot_fence[slot],
        };
        if (d->vk.WaitSemaphores(d->device, &wi, UINT64_MAX) != VK_SUCCESS) return 0;
        ctx->has_pending_frame = false;
        if (ctx->timestamp_pool[slot]) {
            uint64_t ts[2] = {0, 0};
            if (d->vk.GetQueryPoolResults(d->device, ctx->timestamp_pool[slot], 0, 2, sizeof(ts), ts, sizeof(uint64_t),
                                          VK_QUERY_RESULT_64_BIT) == VK_SUCCESS && ts[1] > ts[0]) {
                ctx->last_gpu_ms = (double)(ts[1] - ts[0]) * (double)d->props.limits.timestampPeriod * 1e-6;
            }
        }
    }
    return (uint64_t)(uintptr_t)ctx->output_ring[slot].image;
}

uint64_t deye_m3_draw(uint64_t host, const DeyeM3DrawParams *params) {
    if (!deye_m3_begin(host, params)) return 0;
    return deye_m3_finish(host);
}

// -----------------------------------------------------------------------------
// Pointer-Free Per-Frame Staging + Staged Draw (Blood FFI)
// -----------------------------------------------------------------------------

static bool vk_copy_stage(void **dst_ptr, size_t *dst_count, size_t *dst_cap,
                          const void *src, size_t count, size_t elem_size) {
    *dst_count = 0;
    if (count == 0) return true;
    if (!src || elem_size == 0 || count > (SIZE_MAX / elem_size)) return false;
    if (count > *dst_cap) {
        size_t new_cap = (*dst_cap > 0) ? (*dst_cap * 2u) : 64u;
        if (new_cap < count) new_cap = count;
        void *nb = realloc(*dst_ptr, new_cap * elem_size);
        if (!nb) return false;
        *dst_ptr = nb;
        *dst_cap = new_cap;
    }
    memcpy(*dst_ptr, src, count * elem_size);
    *dst_count = count;
    return true;
}

uint64_t deye_m3_stage_batches(uint64_t host,
                               const uint32_t *visible_batches, size_t visible_batch_count,
                               const uint32_t *visible_sky_batches, size_t visible_sky_batch_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_vis_batches, &ctx->stage_vis_batch_count, &ctx->stage_vis_batch_cap,
                       visible_batches, visible_batch_count, sizeof(uint32_t))) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_vis_sky_batches, &ctx->stage_vis_sky_batch_count, &ctx->stage_vis_sky_batch_cap,
                       visible_sky_batches, visible_sky_batch_count, sizeof(uint32_t))) return 0;
    return 1u;
}

uint64_t deye_m3_stage_actors(uint64_t host,
                              const DeyeM3PlayerInstance *players, size_t player_count,
                              const float *bones, size_t bone_matrix_count,
                              const DeyeM3PropInstance *props, size_t prop_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_players, &ctx->stage_player_count, &ctx->stage_player_cap,
                       players, player_count, sizeof(DeyeM3PlayerInstance))) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_bones, &ctx->stage_bone_count, &ctx->stage_bone_cap,
                       bones, bone_matrix_count, 16u * sizeof(float))) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_props, &ctx->stage_prop_count, &ctx->stage_prop_cap,
                       props, prop_count, sizeof(DeyeM3PropInstance))) return 0;
    return 1u;
}

uint64_t deye_m3_stage_trails(uint64_t host,
                              const DeyeM3TrailVertex *trails, size_t trail_count,
                              const DeyeM3TrailVertex *trails_dt, size_t trails_dt_count,
                              const DeyeM3TrailVertex *xray, size_t xray_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_trails, &ctx->stage_trail_count, &ctx->stage_trail_cap,
                       trails, trail_count, sizeof(DeyeM3TrailVertex))) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_trails_dt, &ctx->stage_trails_dt_count, &ctx->stage_trails_dt_cap,
                       trails_dt, trails_dt_count, sizeof(DeyeM3TrailVertex))) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_xray, &ctx->stage_xray_count, &ctx->stage_xray_cap,
                       xray, xray_count, sizeof(DeyeM3TrailVertex))) return 0;
    return 1u;
}

uint64_t deye_m3_stage_fx(uint64_t host,
                          const DeyeM3GlowInstance *glows, size_t glow_count,
                          const DeyeM3GlowInstance *cues, size_t cue_count,
                          const DeyeM3FirePatch *patches, size_t patch_count,
                          const DeyeM3FireSprite *sprites, size_t sprite_count) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_glows, &ctx->stage_glow_count, &ctx->stage_glow_cap,
                       glows, glow_count, sizeof(DeyeM3GlowInstance))) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_cues, &ctx->stage_cue_count, &ctx->stage_cue_cap,
                       cues, cue_count, sizeof(DeyeM3GlowInstance))) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_patches, &ctx->stage_patch_count, &ctx->stage_patch_cap,
                       patches, patch_count, sizeof(DeyeM3FirePatch))) return 0;
    if (!vk_copy_stage((void **)&ctx->stage_sprites, &ctx->stage_sprite_count, &ctx->stage_sprite_cap,
                       sprites, sprite_count, sizeof(DeyeM3FireSprite))) return 0;
    return 1u;
}

static void vk_assemble_staged(DeyeVkContext *ctx, const DeyeM3FrameConfig *cfg, DeyeM3DrawParams *out) {
    memset(out, 0, sizeof(*out));
    memcpy(out, cfg, sizeof(DeyeM3FrameConfig));
    out->visible_batches           = ctx->stage_vis_batches;
    out->visible_batch_count       = ctx->stage_vis_batch_count;
    out->visible_sky_batches       = ctx->stage_vis_sky_batches;
    out->visible_sky_batch_count   = ctx->stage_vis_sky_batch_count;
    out->players                   = ctx->stage_players;
    out->player_count              = ctx->stage_player_count;
    out->bones                     = ctx->stage_bones;
    out->bone_matrix_count         = ctx->stage_bone_count;
    out->props                     = ctx->stage_props;
    out->prop_count                = ctx->stage_prop_count;
    out->trails                    = ctx->stage_trails;
    out->trail_vertex_count        = ctx->stage_trail_count;
    out->trails_depth_tested       = ctx->stage_trails_dt;
    out->trails_depth_tested_count = ctx->stage_trails_dt_count;
    out->xray_meshes               = ctx->stage_xray;
    out->xray_vertex_count         = ctx->stage_xray_count;
    out->glows                     = ctx->stage_glows;
    out->glow_count                = ctx->stage_glow_count;
    out->replay_cues               = ctx->stage_cues;
    out->replay_cue_count          = ctx->stage_cue_count;
    out->fire_patches              = ctx->stage_patches;
    out->fire_patch_count          = ctx->stage_patch_count;
    out->fire_sprites              = ctx->stage_sprites;
    out->fire_sprite_count         = ctx->stage_sprite_count;
}

uint64_t deye_m3_begin_staged(uint64_t host, const DeyeM3FrameConfig *cfg) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || !cfg) return 0;
    DeyeM3DrawParams params;
    vk_assemble_staged(ctx, cfg, &params);
    return deye_m3_begin(host, &params);
}

uint64_t deye_m3_draw_staged(uint64_t host, const DeyeM3FrameConfig *cfg) {
    if (!deye_m3_begin_staged(host, cfg)) return 0;
    return deye_m3_finish(host);
}

// The Vulkan backend does not expose a per-process allocation counter.
uint64_t deye_m3_device_bytes(void) { return 0; }

uint64_t deye_m3_last_timings(uint64_t host, DeyeM3Timings *out_timings) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || !out_timings) return 0;
    out_timings->cpu_encode_ms  = ctx->last_cpu_encode_ms;
    out_timings->gpu_ms         = ctx->last_gpu_ms;
    // Vulkan timestamps are device-relative until calibrated to host uptime.
    out_timings->gpu_start_ns   = 0;
    out_timings->archive_hit    = ctx->dev->archive_hit ? 1u : 0u;
    out_timings->pipeline_count = ctx->dev->pipeline_count;
    // The current Vulkan path has no Hi-Z pass.
    out_timings->hiz_culled = 0;
    out_timings->hiz_tested = 0;
    return 1u;
}

uint64_t deye_m3_readback_bgra8(uint64_t host, uint8_t *dst_bgra, size_t dst_len,
                                uint32_t *out_w, uint32_t *out_h) {
    DeyeVkContext *ctx = deye_vk_lookup(host);
    if (!ctx || !dst_bgra || ctx->explicit_upload_batch) return 0;
    if (!deye_m3_finish(host)) return 0;

    DeyeVkDevice *d = ctx->dev;
    const DeyeVkDispatch *vk = &d->vk;
    DeyeVkImage *out = &ctx->output_ring[ctx->active_slot];
    if (!out->image || !ctx->readback_buf.mapped) return 0;

    uint32_t w = out->width, h = out->height;
    size_t needed = (size_t)w * (size_t)h * 4u;
    if (dst_len < needed || ctx->readback_buf.size < needed) return 0;

    // Use upload command buffer for synchronous one-shot readback copy into host-cached buffer.
    if (!deye_vk_flush_uploads(ctx, true) ||
        vk->ResetCommandPool(d->device, ctx->upload_cmd_pool, 0) != VK_SUCCESS) return 0;
    VkCommandBufferBeginInfo bi = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    if (vk->BeginCommandBuffer(ctx->upload_cmd, &bi) != VK_SUCCESS) return 0;

    deye_vk_transition_image(vk, ctx->upload_cmd, out, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                             VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_READ_BIT);
    VkBufferImageCopy bic = {
        .bufferOffset = 0,
        .imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
        .imageExtent = {w, h, 1},
    };
    vk->CmdCopyImageToBuffer(ctx->upload_cmd, out->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                             ctx->readback_buf.buffer, 1, &bic);
    deye_vk_transition_image(vk, ctx->upload_cmd, out, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                             VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);

    VkMemoryBarrier2 mb = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
        .srcStageMask = VK_PIPELINE_STAGE_2_COPY_BIT,
        .srcAccessMask = VK_ACCESS_2_TRANSFER_WRITE_BIT,
        .dstStageMask = VK_PIPELINE_STAGE_2_HOST_BIT,
        .dstAccessMask = VK_ACCESS_2_HOST_READ_BIT,
    };
    VkDependencyInfo dep = {.sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO, .memoryBarrierCount = 1, .pMemoryBarriers = &mb};
    vk->CmdPipelineBarrier2(ctx->upload_cmd, &dep);
    if (vk->EndCommandBuffer(ctx->upload_cmd) != VK_SUCCESS) return 0;

    VkCommandBufferSubmitInfo cbsi = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO, .commandBuffer = ctx->upload_cmd};
    VkSemaphoreSubmitInfo sig = {.sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO, .semaphore = ctx->upload_sem, .value = ctx->upload_fence + 1u, .stageMask = VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT};
    VkSubmitInfo2 si = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2, .commandBufferInfoCount = 1, .pCommandBufferInfos = &cbsi, .signalSemaphoreInfoCount = 1, .pSignalSemaphoreInfos = &sig};
    if (vk->QueueSubmit2(d->gfx_queue, 1, &si, VK_NULL_HANDLE) != VK_SUCCESS) return 0;
    ctx->upload_fence = sig.value;
    ctx->upload_pending = true;
    if (!deye_vk_flush_uploads(ctx, true)) {
        // A drained readback can fail independently of the loaded map.
        if (!ctx->upload_pending) ctx->upload_failed = false;
        return 0;
    }

    memcpy(dst_bgra, ctx->readback_buf.mapped, needed);
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    return 1u;
}

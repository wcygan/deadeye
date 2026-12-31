// Deadeye Metal 3 Renderer — Narrow POD C ABI & Shared GPU Structs.
// All GPU-shared structs are 16-byte aligned and match MSL 3.0 layouts 1:1
// so Blood @repr(C) structs cross FFI directly with zero translation.
#ifndef DEADEYE_M3_TYPES_H
#define DEADEYE_M3_TYPES_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Sentinel for absent geometry stream, texture slot, or shadow channel.
#define DEYE_M3_NONE 0xFFFFFFFFu

// High-bit flag selecting persistent shared texture namespace (survives map resets/switches).
// Always check slot == DEYE_M3_NONE before testing DEYE_M3_SHARED_TEX_FLAG.
#define DEYE_M3_SHARED_TEX_FLAG 0x80000000u

// Maximum dynamic throw point lights (fire, flash, HE) per frame.
#define DEYE_M3_MAX_THROW_LIGHTS 8u

// Maximum overlapping volumetric smoke clouds per joint raymarch pass.
#define DEYE_M3_MAX_SMOKE_CLOUDS 4u

// Maximum HE blast cavities per smoke cloud.
#define DEYE_M3_MAX_SMOKE_BLASTS 4u

// Output ring-buffer depth (eliminates per-frame MTLTexture alloc & UI race).
#define DEYE_M3_OUTPUT_RING_SIZE 3u

// Quality presets.
enum DeyeM3Quality {
    DEYE_M3_QUALITY_LOW    = 0u,
    DEYE_M3_QUALITY_MEDIUM = 1u,
    DEYE_M3_QUALITY_HIGH   = 2u,
    DEYE_M3_QUALITY_ULTRA  = 3u,
};

// Frame.quality_flags[0] feature bits.
enum DeyeM3QualityFlag {
    DEYE_M3_Q_AO              = (1u << 0u),
    DEYE_M3_Q_AO_MULTI_BOUNCE = (1u << 1u),
    DEYE_M3_Q_SPECULAR_AO     = (1u << 2u),
    DEYE_M3_Q_FOLIAGE_SSS     = (1u << 3u),
    DEYE_M3_Q_WETNESS         = (1u << 4u),
    DEYE_M3_Q_WATER           = (1u << 5u),
    DEYE_M3_Q_GLASS           = (1u << 6u),
    DEYE_M3_Q_A2C             = (1u << 7u),
    DEYE_M3_Q_PARALLAX        = (1u << 8u),
    DEYE_M3_Q_INDOOR_CUBEMAPS = (1u << 9u),
    DEYE_M3_Q_INDOOR_LIGHTS   = (1u << 10u),
    DEYE_M3_Q_DETAIL_TEX      = (1u << 11u),
};

// Native Apple Silicon texture pixel formats supported by upload APIs.
enum DeyeM3TextureFormat {
    DEYE_M3_TEX_RGBA8_UNORM     = 0u,
    DEYE_M3_TEX_RGBA8_SRGB      = 1u,
    DEYE_M3_TEX_BC1_UNORM       = 2u,
    DEYE_M3_TEX_BC1_SRGB        = 3u,
    DEYE_M3_TEX_BC3_UNORM       = 4u,
    DEYE_M3_TEX_BC3_SRGB        = 5u,
    DEYE_M3_TEX_BC4_UNORM       = 6u,
    DEYE_M3_TEX_BC5_UNORM       = 7u,
    DEYE_M3_TEX_BC6H_RGB_UFLOAT = 8u,
    DEYE_M3_TEX_BC6H_RGB_FLOAT  = 9u,
    DEYE_M3_TEX_BC7_UNORM       = 10u,
    DEYE_M3_TEX_BC7_SRGB        = 11u,
    DEYE_M3_TEX_RGBA16_FLOAT    = 12u,
    DEYE_M3_TEX_R32_FLOAT       = 13u,
};

// Draw batch rendering stage.
enum DeyeM3Stage {
    DEYE_M3_STAGE_OPAQUE           = 0u,
    DEYE_M3_STAGE_MASK             = 1u,
    DEYE_M3_STAGE_BLEND            = 2u,
    DEYE_M3_STAGE_ADDITIVE         = 3u,
    DEYE_M3_STAGE_WATER            = 4u,
    DEYE_M3_STAGE_GLASS            = 5u,
    DEYE_M3_STAGE_EFFECTS          = 6u,
    DEYE_M3_STAGE_EFFECTS_ADDITIVE = 7u,
};

// Draw batch flags.
enum DeyeM3BatchFlags {
    DEYE_M3_BATCH_DOUBLE_SIDED = (1u << 0u),
    DEYE_M3_BATCH_SKYBOX       = (1u << 1u),
};

// Index element size.
enum DeyeM3IndexType {
    DEYE_M3_INDEX_U16 = 0u,
    DEYE_M3_INDEX_U32 = 1u,
};

// Material.info[2] flags.
enum DeyeM3MaterialFlag {
    DEYE_M3_MAT_MODEL_TINT_1           = (1u << 0u),
    DEYE_M3_MAT_NEW_BLENDING           = (1u << 3u),
    DEYE_M3_MAT_UV2_1                  = (1u << 4u),
    DEYE_M3_MAT_RGB_NORMAL_1           = (1u << 7u),
    DEYE_M3_MAT_ADDITIVE               = (1u << 10u),
    DEYE_M3_MAT_MASK_1                 = (1u << 11u),
    DEYE_M3_MAT_DOUBLE_SIDED           = (1u << 14u),
    DEYE_M3_MAT_FOLIAGE                = (1u << 15u),
    DEYE_M3_MAT_WATER                  = (1u << 16u),
    DEYE_M3_MAT_GLASS                  = (1u << 17u),
    DEYE_M3_MAT_ENV_WETNESS            = (1u << 18u),
    DEYE_M3_MAT_COMPLEX_METAL_COLOR_A  = (1u << 19u),
    DEYE_M3_MAT_COMPLEX_METAL_TEX_G    = (1u << 20u),
    DEYE_M3_MAT_COMPLEX_SELF_ILLUM     = (1u << 21u),
    DEYE_M3_MAT_COMPLEX_SELF_ILLUM_MONO= (1u << 22u),
    DEYE_M3_MAT_COMPLEX_TINT_MASK      = (1u << 23u),
    DEYE_M3_MAT_COMPLEX_SPEC_DIRECT    = (1u << 24u),
    DEYE_M3_MAT_COMPLEX_SPEC_INDIRECT  = (1u << 25u),
    DEYE_M3_MAT_COMPLEX_DETAIL_MONO    = (1u << 26u),
    DEYE_M3_MAT_COMPLEX_UV2_SELF_ILLUM = (1u << 27u),
    DEYE_M3_MAT_COMPLEX_UV2_TINT_MASK  = (1u << 28u),
    DEYE_M3_MAT_COMPLEX_UV2_DETAIL     = (1u << 29u),
    DEYE_M3_MAT_COMPLEX_UV2_DETAIL_MASK= (1u << 30u),
    DEYE_M3_MAT_COMPLEX_VLG_SRGB_OV    = (1u << 31u),
};

// IndoorLight.light_info[2] flags.
enum DeyeM3LightFlag {
    DEYE_M3_LIGHT_RENDER_DIFFUSE  = (1u << 0u),
    DEYE_M3_LIGHT_RENDER_SPECULAR = (1u << 1u),
    DEYE_M3_LIGHT_SPOT_CONE       = (1u << 2u),
    DEYE_M3_LIGHT_BARN_ORTHO      = (1u << 3u),
};

// -----------------------------------------------------------------------------
// Shared GPU Structs (all 16-byte aligned, exact MSL 3.0 layout)
// -----------------------------------------------------------------------------

// One drawn map instance (208 bytes).
typedef struct DeyeM3Slot {
    float world[16];          // col-major 4x4 (scene metres, Y-up)
    float normal_matrix[12];  // 3 padded float4 columns (inv-transpose of upper 3x3)
    uint32_t positions;       // 4-byte word offset into geometry buffer
    uint32_t uv0;
    uint32_t uv1;
    uint32_t lightmap;
    uint32_t frames;
    uint32_t colors;
    uint32_t paint;
    uint32_t material;
    uint32_t probe_offset;
    uint32_t probe_count;
    uint32_t uv_flags;        // bit 0: uv0 Float32, bit 1: uv1 Float32
    uint32_t _pad1;
    float uv0_xform[4];       // (offset.x, offset.y, scale.x, scale.y)
    float uv1_xform[4];
    uint32_t env_offset;
    uint32_t env_count;
    uint32_t light_offset;
    uint32_t light_count;
} DeyeM3Slot;

// One CS2 map material (880 bytes).
typedef struct DeyeM3Material {
    uint32_t tex0[4];
    uint32_t tex1[4];
    uint32_t tex2[4];
    uint32_t info[4];         // [kind 0..7, layers, flags, float_bits(alpha_cutoff)]
    float factor[4];
    float tint[4];
    float tint2[4];
    float uv[6][4];
    float adjust[9][4];
    float tint_adjust[9][4];
    float layer_a[3][4];
    float layer_b[3][4];
    float layer_c[3][4];
    float fade[4];
    float fresnel[4];
    float effects[4];
    float masks[3][4];
    float facing[2][4];
    float facing_range[4];
    uint32_t tex3[4];
    uint32_t tex4[4];
    float pbr[4];
    float emissive[4];
    float emissive2[4];
    float parallax_blur[4];
} DeyeM3Material;

// Per-frame map / 3D-skybox uniform block (912 bytes).
typedef struct DeyeM3FrameUniform {
    float view_proj[16];
    float moving_shadow[16];
    float inverse_view_proj[16];
    float view[16];
    float eye[4];                // xyz metres, w elapsed seconds
    float sun_dir[4];            // xyz unit towards sun, w 1 if active
    float sun_color[4];          // rgb linear
    uint32_t lightmaps[4];       // [irradiance_tex, direction_tex, shadow_tex, bicubic]
    float sky[4];                // rgb tint
    float sky_info[4];           // [has_sky, max_mip, ambient_mip, shadow_tex_size]
    float fog_gradient[4];
    float fog_gradient_exp[4];
    float fog_gradient_color[4];
    float fog_cube[4];
    float fog_cube_height[4];
    float fog_cube_color[4];
    float screen[4];             // [width_px, height_px, near_m, far_m]
    float shadow_mask[4];        // 4-channel sun shadow selector
    float probe_info[4];         // [probe_count, cos(sky_yaw), sin(sky_yaw), env_count]
    uint32_t quality_flags[4];   // [qflags, debug_mode, prepass_active, indoor_light_count]
    uint32_t point_meta[4];      // [throw_point_count 0..8, 0, 0, 0]
    float points[DEYE_M3_MAX_THROW_LIGHTS][4];
    float point_colors[DEYE_M3_MAX_THROW_LIGHTS][4];
    float point_falloffs[DEYE_M3_MAX_THROW_LIGHTS][4];
} DeyeM3FrameUniform;

// Light probe volume (160 bytes).
typedef struct DeyeM3ProbeVolume {
    float to_local[16];
    float atlas_scale[4];
    float atlas_offset[4];
    float border_min[4];
    float border_max[4];
    float inverse_edge[4];
    float bounds_extend[4];
} DeyeM3ProbeVolume;

// Parallax-corrected indoor cubemap volume (176 bytes).
typedef struct DeyeM3EnvMapVolume {
    float to_local[16];
    float box_mins[4];
    float box_maxs[4];
    float proj_mins[4];
    float proj_maxs[4];
    float inv_edge[4];
    float normalization_sh[4];
    uint32_t env_info[4];        // [array_index, projection (0=sphere,1=box), flags, 0]
} DeyeM3EnvMapVolume;

// Indoor direct light: Omni, Barn, or Rect (112 bytes).
typedef struct DeyeM3IndoorLight {
    float pos_range[4];
    float color_skirt[4];
    float dir_param[4];
    float right_param[4];
    float shape[4];
    float extra[4];
    uint32_t light_info[4];      // [kind (0=omni,1=barn,2=rect), shadow_ch, flags, 0]
} DeyeM3IndoorLight;

// CPU-submitted draw batch descriptor (32 bytes).
typedef struct DeyeM3DrawBatch {
    uint32_t index_offset_bytes;
    uint32_t index_count;
    uint32_t index_type;         // DeyeM3IndexType
    uint32_t first_slot;
    uint32_t instance_count;
    uint32_t stage;              // DeyeM3Stage
    uint32_t flags;              // DeyeM3BatchFlags
    uint32_t _pad;
} DeyeM3DrawBatch;

// Post-processing parameters resolved from Pack Post (96 bytes).
typedef struct DeyeM3PostLook {
    float adapt[4];              // [middle_grey_scene_or_0, min_exp, max_exp, exposure_scale]
    float bloom_params[4];       // [strength, threshold, threshold_width, enabled (0/1)]
    float bloom_mix[4];          // [add_norm, screen_norm, blur_norm, blur_raw]
    float curve[4];              // [shoulder, linear_strength, linear_angle, toe_strength]
    float curve2[4];             // [toe_num, toe_denom, white_linear, inv_curve_white]
    float lut[4];                // [lut_weight, (dim-1)/dim, 0.5/dim, has_bloom]
} DeyeM3PostLook;

// Local probe sample location for players & viewmodels (32 bytes).
typedef struct DeyeM3LightLocation {
    float ambient[4];            // xyz atlas uvw, w weight
    float shadow[4];             // xyz shadow uvw, w unused
} DeyeM3LightLocation;

// Local lighting bundle for players & viewmodels (160 bytes).
typedef struct DeyeM3LocalLight {
    float sun[4];                // rgb sun color, w 1 if active
    float mask[4];               // 4-channel shadow mask
    DeyeM3LightLocation locations[4];
} DeyeM3LocalLight;

// Skinned vertex for agents & viewmodels (64 bytes, 4x float4/uint4).
typedef struct DeyeM3SkinnedVertex {
    float pos[3];
    float u;
    float normal[3];
    float v;
    uint32_t bones[4];
    float weights[4];
} DeyeM3SkinnedVertex;

// Static prop vertex for grenades, dropped items, bomb (32 bytes).
typedef struct DeyeM3PropVertex {
    float pos[3];
    float normal[3];
    float uv[2];
} DeyeM3PropVertex;

// Per-frame skinned CS2 agent instance (240 bytes).
typedef struct DeyeM3PlayerInstance {
    float origin[4];             // xyz feet in Source HU, w contact shadow opacity
    float lighting[4];           // x sun_unblocked, y unused, z rim_boost, w unused
    float ankles[2][4];          // xyz ankle positions in Source HU
    DeyeM3LocalLight local_light;
    uint32_t mesh_id;
    uint32_t texture_id;
    uint32_t bone_offset;        // index into frame's mat4 bone array
    uint32_t cast_shadow;        // 1 to cast moving sun shadow
} DeyeM3PlayerInstance;

// Per-frame rigid prop / grenade / bomb instance (80 bytes).
typedef struct DeyeM3PropInstance {
    float model[16];             // Source HU col-major transform
    uint32_t mesh_id;
    uint32_t texture_id;
    uint32_t cast_shadow;
    uint32_t _pad;
} DeyeM3PropInstance;

// Tactical trail / guide / X-ray silhouette vertex (48 bytes).
typedef struct DeyeM3TrailVertex {
    float pos[3];
    float param0;                // >0.5 enables sun lighting
    float normal[3];
    float param1;                // near fade mode: 0 none, 1 guide, 2 live trail
    float color[4];
} DeyeM3TrailVertex;

// Glow burst or replay cue (tracers, sparks, impacts) instance (32 bytes).
typedef struct DeyeM3GlowInstance {
    float centre[4];             // glow: (xyz, size); cue: (start xyz, tag 0..6)
    float color[4];              // glow: (rgba); cue: (end xyz or r/angle/t, opacity)
} DeyeM3GlowInstance;

// Fire / steam / HE puff / smoke plume billboard sprite (96 bytes).
typedef struct DeyeM3FireSprite {
    float pos[4];
    float shape[4];              // radius, roll, seed, v_aspect
    float look[4];               // alpha, age, gradient_row, kind (0..4)
    float colour[4];             // linear rgb * overbright, coverage
    float tone[4];               // level, desaturation, gradient_share, 0
    float book[4];               // flipbook_slot (-1 none), first_frame, count, fps_jitter
} DeyeM3FireSprite;

// Projected floor fire & scorch decal patch (48 bytes).
typedef struct DeyeM3FirePatch {
    float pos[4];
    float normal[4];
    float patch_data[4];         // radius, glow, scorch, seed
} DeyeM3FirePatch;

// Throw / Fire / Viewmodel / Replay frame uniform (336 bytes).
typedef struct DeyeM3ThrowFrame {
    float view_proj[16];         // Source HU -> reversed-Z clip
    float view[16];              // Source HU -> camera view (HU, looking -Z)
    float projection[16];        // camera view -> reversed-Z clip
    float eye[4];                // xyz Source HU, w elapsed seconds
    float sun[4];                // xyz Source unit toward sun, w strength
    float screen[4];             // [width_px, height_px, near_m, far_m]
    float flip[4];               // [flipbooks_active, palette_film_row, 0, 0]
    float grid[4];               // [b0_cols, b0_rows, b1_cols, b1_rows]
    float grid2[4];              // [b2_cols, b2_rows, b3_cols, b3_rows]
    float grid3[4];              // [b4_cols, b4_rows, b5_cols, b5_rows]
    float grid4[4];              // [b6_cols, b6_rows, b7_cols, b7_rows]
    float floor_params[4];       // [sequences, frames_each, fps, gain]
} DeyeM3ThrowFrame;

// Viewmodel reflection probe (96 bytes).
typedef struct DeyeM3ReflectionProbe {
    float to_local[16];
    float min_slice[4];          // xyz box_min, w cube_array_slice
    float max_weight[4];         // xyz box_max, w blend weight
} DeyeM3ReflectionProbe;

// Viewmodel uniform block (464 bytes).
typedef struct DeyeM3ViewmodelParams {
    float from_eye[16];
    float wide[4];
    float sky_tint[4];
    float sky_rotation[4];
    DeyeM3ReflectionProbe probes[2];
    DeyeM3LocalLight local_light;
} DeyeM3ViewmodelParams;

// Viewmodel weapon/glove finish uniform (320 bytes).
typedef struct DeyeM3Finish {
    uint32_t options[4];         // paint style, layers bitmask, glove pattern ID, ID mask
    float properties[4];         // roughness, metalness, wear, colour_scale
    float placement[4];          // scale, angle, offset_x, offset_y
    float palette[8][4];
    uint32_t indices[4];
    float fabric[4][4];
    float fabric_uv[4][4];
} DeyeM3Finish;

// One 32^3 volumetric smoke cloud (224 bytes).
typedef struct DeyeM3SmokeCloud {
    float origin[4];             // xyz grid min corner (HU), w grid world size (640 HU)
    float box_min[4];            // xyz AABB min (HU), w seconds after detonation
    float box_max[4];            // xyz AABB max (HU), w fade (1..0)
    float tint[4];               // rgb team tint multiplier, w unused
    float blast_meta[4];         // x blast_count (0..4), y has_mask (0/1), z bloom_s (<0 use box_min.w), w 0
    float blast_pos[DEYE_M3_MAX_SMOKE_BLASTS][4];
    float blast_params[DEYE_M3_MAX_SMOKE_BLASTS][4];
    uint32_t volume_id;          // uploaded 3D smoke volume handle
    uint32_t blast_mask_id;      // uploaded 3D blast mask handle (or DEYE_M3_NONE)
    uint32_t _p0;
    uint32_t _p1;
} DeyeM3SmokeCloud;

// Volumetric smoke frame parameters (1200 bytes).
typedef struct DeyeM3SmokeFrame {
    float inverse_view_proj[16]; // reversed-Z clip -> Source HU
    float view_proj[16];         // Source HU -> reversed-Z clip
    float eye[4];                // xyz Source HU, w active (1/0) or cloud_count
    float right[4];
    float up[4];
    float back[4];
    float union_min[4];
    float union_max[4];
    float sun_dir[4];            // xyz Source unit toward sun, w frame_number (jitter)
    float sun_color[4];
    float sky_color[4];
    float screen[4];             // [width_px, height_px, 0, 0]
    uint32_t cloud_count;        // 0..=4
    uint32_t _pad[3];
    DeyeM3SmokeCloud clouds[DEYE_M3_MAX_SMOKE_CLOUDS];
} DeyeM3SmokeFrame;

// Pointer-free frame configuration prefix (4368 bytes; exact prefix of DeyeM3DrawParams
// from width_px through smoke_frame) for Blood FFI deye_m3_draw_staged.
typedef struct DeyeM3FrameConfig {
    uint32_t width_px;
    uint32_t height_px;
    uint32_t quality;            // DeyeM3Quality (0..3)
    uint32_t flags;              // DeyeM3DrawFlag bitmask
    DeyeM3FrameUniform world_frame;
    DeyeM3FrameUniform skybox_frame;
    float moving_shadow_clip[16];
    DeyeM3ThrowFrame throw_frame;
    DeyeM3PostLook post_look;
    DeyeM3ViewmodelParams vm_params;
    DeyeM3Finish vm_finish;
    uint32_t vm_mesh_id;
    uint32_t vm_texture_id;
    uint32_t vm_bone_offset;
    uint32_t vm_extra_tex[9];    // pattern, masks, ao, diffuse, normal, wear, detail, finish_mask, textile_ids (or DEYE_M3_NONE)
    DeyeM3SmokeFrame smoke_frame;
} DeyeM3FrameConfig;

// Pointer-free mip descriptor referencing a byte range in a caller-owned buffer (24 bytes).
typedef struct DeyeM3MipDesc {
    uint64_t byte_offset;
    uint32_t byte_len;
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
} DeyeM3MipDesc;

// Master frame submission bundle passed to deye_m3_begin / deye_m3_draw.
typedef struct DeyeM3DrawParams {
    uint32_t width_px;
    uint32_t height_px;
    uint32_t quality;            // DeyeM3Quality (0..3)
    uint32_t flags;              // bit 0: has_skybox, bit 1: has_moving_shadow, bit 2: has_viewmodel, bit 3: has_smoke, bit 4: has_finish
    DeyeM3FrameUniform world_frame;
    DeyeM3FrameUniform skybox_frame;
    float moving_shadow_clip[16];
    DeyeM3ThrowFrame throw_frame;
    DeyeM3PostLook post_look;
    DeyeM3ViewmodelParams vm_params;
    DeyeM3Finish vm_finish;
    uint32_t vm_mesh_id;
    uint32_t vm_texture_id;
    uint32_t vm_bone_offset;
    uint32_t vm_extra_tex[9];    // pattern, masks, ao, diffuse, normal, wear, detail, finish_mask, textile_ids (or DEYE_M3_NONE)
    DeyeM3SmokeFrame smoke_frame;

    // Borrowed per-frame slices (valid for duration of begin/draw call).
    const uint32_t *visible_batches;
    size_t visible_batch_count;
    const uint32_t *visible_sky_batches;
    size_t visible_sky_batch_count;

    const DeyeM3PlayerInstance *players;
    size_t player_count;
    const float *bones;          // flat array of mat4 (16 floats each)
    size_t bone_matrix_count;

    const DeyeM3PropInstance *props;
    size_t prop_count;

    const DeyeM3TrailVertex *trails;
    size_t trail_vertex_count;
    const DeyeM3TrailVertex *trails_depth_tested;
    size_t trails_depth_tested_count;
    const DeyeM3TrailVertex *xray_meshes;
    size_t xray_vertex_count;

    const DeyeM3GlowInstance *glows;
    size_t glow_count;
    const DeyeM3GlowInstance *replay_cues;
    size_t replay_cue_count;

    const DeyeM3FirePatch *fire_patches;
    size_t fire_patch_count;
    const DeyeM3FireSprite *fire_sprites;
    size_t fire_sprite_count;
} DeyeM3DrawParams;

// DrawParams.flags bit masks.
enum DeyeM3DrawFlag {
    DEYE_M3_DRAW_HAS_SKYBOX        = (1u << 0u),
    DEYE_M3_DRAW_HAS_MOVING_SHADOW = (1u << 1u),
    DEYE_M3_DRAW_HAS_VIEWMODEL     = (1u << 2u),
    DEYE_M3_DRAW_HAS_SMOKE         = (1u << 3u),
    DEYE_M3_DRAW_HAS_VM_FINISH     = (1u << 4u),
    DEYE_M3_DRAW_SKIP_AO           = (1u << 5u),
    DEYE_M3_DRAW_GPU_DRIVEN        = (1u << 6u),
    DEYE_M3_DRAW_HAS_WATER_GLASS   = (1u << 7u),
    DEYE_M3_DRAW_HAS_EFFECTS       = (1u << 8u),
};

// Mip level upload slice for 2D / Cube / 3D textures.
typedef struct DeyeM3MipSlice {
    const uint8_t *data;
    size_t byte_len;
    uint32_t width;
    uint32_t height;
    uint32_t depth;              // 1 for 2D/cube face, depth for 3D
    uint32_t bytes_per_row;
    uint32_t bytes_per_image;    // 0 for 2D
} DeyeM3MipSlice;

// Per-frame timing snapshot (milliseconds).
typedef struct DeyeM3Timings {
    double cpu_encode_ms;
    double gpu_ms;
    uint32_t archive_hit;        // 1 if loaded pipelines from MTLBinaryArchive cache
    uint32_t pipeline_count;
    uint32_t hiz_culled;
    uint32_t hiz_tested;
    uint64_t gpu_start_ns;
} DeyeM3Timings;
_Static_assert(sizeof(DeyeM3Timings) == 40, "DeyeM3Timings size mismatch");

// Static layout verification (exact 16-byte GPU alignment).
_Static_assert(sizeof(DeyeM3Slot) == 208, "DeyeM3Slot size mismatch");
_Static_assert(sizeof(DeyeM3Material) == 880, "DeyeM3Material size mismatch");
_Static_assert(sizeof(DeyeM3FrameUniform) == 912, "DeyeM3FrameUniform size mismatch");
_Static_assert(sizeof(DeyeM3ProbeVolume) == 160, "DeyeM3ProbeVolume size mismatch");
_Static_assert(sizeof(DeyeM3EnvMapVolume) == 176, "DeyeM3EnvMapVolume size mismatch");
_Static_assert(sizeof(DeyeM3IndoorLight) == 112, "DeyeM3IndoorLight size mismatch");
_Static_assert(sizeof(DeyeM3DrawBatch) == 32, "DeyeM3DrawBatch size mismatch");
_Static_assert(sizeof(DeyeM3PostLook) == 96, "DeyeM3PostLook size mismatch");
_Static_assert(sizeof(DeyeM3LocalLight) == 160, "DeyeM3LocalLight size mismatch");
_Static_assert(sizeof(DeyeM3SkinnedVertex) == 64, "DeyeM3SkinnedVertex size mismatch");
_Static_assert(sizeof(DeyeM3PropVertex) == 32, "DeyeM3PropVertex size mismatch");
_Static_assert(sizeof(DeyeM3TrailVertex) == 48, "DeyeM3TrailVertex size mismatch");
_Static_assert(sizeof(DeyeM3GlowInstance) == 32, "DeyeM3GlowInstance size mismatch");
_Static_assert(sizeof(DeyeM3FireSprite) == 96, "DeyeM3FireSprite size mismatch");
_Static_assert(sizeof(DeyeM3FirePatch) == 48, "DeyeM3FirePatch size mismatch");
_Static_assert(sizeof(DeyeM3ThrowFrame) == 336, "DeyeM3ThrowFrame size mismatch");
_Static_assert(sizeof(DeyeM3Finish) == 320, "DeyeM3Finish size mismatch");
_Static_assert(sizeof(DeyeM3SmokeCloud) == 224, "DeyeM3SmokeCloud size mismatch");
_Static_assert(sizeof(DeyeM3SmokeFrame) == 1200, "DeyeM3SmokeFrame size mismatch");
_Static_assert(sizeof(DeyeM3ViewmodelParams) == 464, "DeyeM3ViewmodelParams size mismatch");
_Static_assert(sizeof(DeyeM3FrameConfig) == 4368, "DeyeM3FrameConfig size mismatch");
_Static_assert(offsetof(DeyeM3DrawParams, visible_batches) == sizeof(DeyeM3FrameConfig),
               "DeyeM3FrameConfig must be exact prefix of DeyeM3DrawParams");
_Static_assert(sizeof(DeyeM3MipDesc) == 24, "DeyeM3MipDesc size mismatch");

// -----------------------------------------------------------------------------
// Narrow C ABI (matches package.blood "deye_*" wildcard)
// -----------------------------------------------------------------------------

// Context lifecycle & async pipeline warmup (MTLBinaryArchive cached on disk).
void     deye_m3_prefetch(const uint8_t *data, size_t len);
uint64_t deye_m3_map_stage(uint64_t start_ns, const uint8_t *label, size_t len);
void     deye_m3_trim_cached_maps(uint64_t host, uint64_t budget, uint64_t incoming, uint64_t *keys, size_t count);
void     deye_m3_warm(const char *cache_dir, size_t cache_dir_len);
uint64_t deye_m3_create(uint64_t host, const char *cache_dir, size_t cache_dir_len);
void     deye_m3_release(uint64_t host);
void     deye_m3_reset_map(uint64_t host);

// Map geometry & scene tables upload (MTLStorageModePrivate via blit staging).
// begin_upload permits borrowing caller-owned sources until end_upload
// drains all blits. For bounded staging, fd must back the offset-zero pack
// mapping and stay open for this scope. Other sources pass -1 and [].
uint64_t deye_m3_begin_upload(uint64_t host, int32_t fd, const uint8_t *pack, size_t pack_len);
uint64_t deye_m3_end_upload(uint64_t host);
void     deye_m3_set_max_tex_dim(uint64_t host, uint32_t max_dim);

// Optional per-batch world-space AABBs (6 floats/batch: min_xyz, max_xyz in scene metres)
// for prev-frame GPU Hi-Z occlusion culling (auto-disabled on teleports / frame 0).
uint64_t deye_m3_upload_batch_bounds(uint64_t host, const float *aabb_min_max_6f, size_t batch_count);

// In-process VRAM map LRU cache (max 3 maps / 6 GiB budget; < 1 ms map swap).
uint64_t deye_m3_activate_cached_map(uint64_t host, uint64_t map_key);
void     deye_m3_cache_current_map(uint64_t host, uint64_t map_key);

uint64_t deye_m3_upload_geometry(uint64_t host, const uint8_t *bytes, size_t byte_len);
uint64_t deye_m3_upload_slots(uint64_t host, const DeyeM3Slot *slots, size_t count);
uint64_t deye_m3_upload_materials(uint64_t host, const DeyeM3Material *mats, size_t count);
uint64_t deye_m3_upload_batches(uint64_t host, const DeyeM3DrawBatch *batches, size_t count);
uint64_t deye_m3_upload_probes(uint64_t host, const DeyeM3ProbeVolume *vols, size_t count);
uint64_t deye_m3_upload_env_maps(uint64_t host, const DeyeM3EnvMapVolume *vols, size_t count);
uint64_t deye_m3_upload_indoor_lights(uint64_t host, const DeyeM3IndoorLight *lights, size_t count);
uint64_t deye_m3_upload_slot_lists(uint64_t host, const uint32_t *indices, size_t count);

// Bindless 2D textures (native BC1/BC3/BC4/BC5/BC6H/BC7/RGBA8/RGBA16F/R32F + all mips).
// `slot` is the shader texture index (materials[].tex*.x..w or lightmaps[0..2]).
uint64_t deye_m3_reserve_textures(uint64_t host, uint32_t capacity);
uint64_t deye_m3_upload_texture_2d(uint64_t host, uint32_t slot, uint32_t format,
                                   uint32_t width, uint32_t height,
                                   const DeyeM3MipSlice *mips, size_t mip_count);

// Environment, light probe, LUT, smoke, and fire textures.
uint64_t deye_m3_upload_sky_cube(uint64_t host, uint32_t format, uint32_t size,
                                 const DeyeM3MipSlice *faces_and_mips, size_t mip_count);
uint64_t deye_m3_upload_parallax_cube(uint64_t host, uint32_t slot, uint32_t format, uint32_t size,
                                      const DeyeM3MipSlice *faces_and_mips, size_t mip_count);
uint64_t deye_m3_upload_env_cube_array(uint64_t host, uint32_t format, uint32_t size,
                                       uint32_t cube_count, uint32_t mip_count,
                                       const DeyeM3MipSlice *slices, size_t total_slice_count);
uint64_t deye_m3_upload_probe_3d(uint64_t host, uint32_t shadow, uint32_t format,
                                 uint32_t width, uint32_t height, uint32_t depth, uint32_t bytes_per_row,
                                 const uint8_t *bytes, size_t byte_len);
uint64_t deye_m3_upload_lut_3d(uint64_t host, uint32_t dim, const uint8_t *rgba8, size_t byte_len);
uint64_t deye_m3_upload_smoke_noise_3d(uint64_t host, uint32_t dim, const uint8_t *rgba8_or_r8, size_t byte_len);
uint64_t deye_m3_upload_smoke_volume_3d(uint64_t host, uint32_t volume_id, uint32_t dim,
                                        const uint8_t *rgba8, size_t byte_len);
uint64_t deye_m3_upload_smoke_mask_3d(uint64_t host, uint32_t mask_id, uint32_t dim,
                                      const uint8_t *rgba8, size_t byte_len);
uint64_t deye_m3_upload_fire_assets(uint64_t host,
                                    uint32_t noise_w, uint32_t noise_h, const uint8_t *noise_rgba8, size_t noise_len,
                                    uint32_t pal_w, uint32_t pal_h, const uint8_t *pal_rgba8, size_t pal_len);
uint64_t deye_m3_upload_flipbook(uint64_t host, uint32_t book_slot, uint32_t format,
                                 uint32_t width, uint32_t height,
                                 const DeyeM3MipSlice *mips, size_t mip_count);

// Pointer-free slice-based texture uploaders (for Blood FFI without raw pointers in structs).
uint64_t deye_m3_upload_texture_2d_buf(uint64_t host, uint32_t slot, uint32_t format,
                                       uint32_t width, uint32_t height,
                                       const uint8_t *bytes, size_t bytes_len,
                                       const DeyeM3MipDesc *mips, size_t mip_count);
// Race-free mid-render texture upgrade (e.g. progressive mip-2 placeholder -> full mip-0..N).
uint64_t deye_m3_upgrade_texture_2d_buf(uint64_t host, uint32_t slot, uint32_t format,
                                        uint32_t width, uint32_t height,
                                        const uint8_t *bytes, size_t bytes_len,
                                        const DeyeM3MipDesc *mips, size_t mip_count);
uint64_t deye_m3_upload_sky_cube_buf(uint64_t host, uint32_t format, uint32_t size, uint32_t mip_count,
                                     const uint8_t *bytes, size_t bytes_len,
                                     const DeyeM3MipDesc *slices, size_t slice_count);
uint64_t deye_m3_upload_parallax_cube_buf(uint64_t host, uint32_t slot, uint32_t format, uint32_t size, uint32_t mip_count,
                                          const uint8_t *bytes, size_t bytes_len,
                                          const DeyeM3MipDesc *slices, size_t slice_count);
uint64_t deye_m3_upload_env_cube_array_buf(uint64_t host, uint32_t format, uint32_t size,
                                           uint32_t cube_count, uint32_t mip_count,
                                           const uint8_t *bytes, size_t bytes_len,
                                           const DeyeM3MipDesc *slices, size_t slice_count);
uint64_t deye_m3_upload_flipbook_buf(uint64_t host, uint32_t book_slot, uint32_t format,
                                     uint32_t width, uint32_t height,
                                     const uint8_t *bytes, size_t bytes_len,
                                     const DeyeM3MipDesc *mips, size_t mip_count);

// Pointer-free per-frame slice staging + staged draw (for Blood FFI).
uint64_t deye_m3_stage_batches(uint64_t host,
                               const uint32_t *visible_batches, size_t visible_batch_count,
                               const uint32_t *visible_sky_batches, size_t visible_sky_batch_count);
uint64_t deye_m3_stage_actors(uint64_t host,
                              const DeyeM3PlayerInstance *players, size_t player_count,
                              const float *bones, size_t bone_matrix_count,
                              const DeyeM3PropInstance *props, size_t prop_count);
uint64_t deye_m3_stage_trails(uint64_t host,
                              const DeyeM3TrailVertex *trails, size_t trail_count,
                              const DeyeM3TrailVertex *trails_dt, size_t trails_dt_count,
                              const DeyeM3TrailVertex *xray, size_t xray_count);
uint64_t deye_m3_stage_fx(uint64_t host,
                          const DeyeM3GlowInstance *glows, size_t glow_count,
                          const DeyeM3GlowInstance *cues, size_t cue_count,
                          const DeyeM3FirePatch *patches, size_t patch_count,
                          const DeyeM3FireSprite *sprites, size_t sprite_count);
uint64_t deye_m3_begin_staged(uint64_t host, const DeyeM3FrameConfig *cfg);
uint64_t deye_m3_draw_staged(uint64_t host, const DeyeM3FrameConfig *cfg);

// Skinned agent / viewmodel meshes & rigid prop meshes.
uint64_t deye_m3_upload_skinned_mesh(uint64_t host, uint32_t mesh_id,
                                     const DeyeM3SkinnedVertex *verts, size_t vert_count,
                                     const uint32_t *indices, size_t index_count);
uint64_t deye_m3_upload_prop_mesh(uint64_t host, uint32_t mesh_id,
                                  const DeyeM3PropVertex *verts, size_t vert_count,
                                  const uint32_t *indices, size_t index_count);

// Frame submission:
// - deye_m3_begin encodes & commits GPU work asynchronously into next ring slot.
// - deye_m3_finish waits for completion & returns retained MTLTexture handle for UI bind_external.
// - deye_m3_draw executes begin + finish synchronously (race-free with separate UI command queue).
uint64_t deye_m3_begin(uint64_t host, const DeyeM3DrawParams *params);
uint64_t deye_m3_finish(uint64_t host);
uint64_t deye_m3_draw(uint64_t host, const DeyeM3DrawParams *params);

// First-person POV post-processing FX (flashbang whiteout & sniper scope overlay; all 0.0 by default).
void     deye_m3_set_pov_fx(uint64_t host, float flash_alpha, float scope_amount, float scope_zoom_blur);

// Diagnostics & verification helpers.
uint64_t deye_m3_device_bytes(void);
uint64_t deye_m3_last_timings(uint64_t host, DeyeM3Timings *out_timings);
uint64_t deye_m3_readback_bgra8(uint64_t host, uint8_t *dst_bgra, size_t dst_len,
                                uint32_t *out_w, uint32_t *out_h);

#ifdef __cplusplus
}
#endif

// -----------------------------------------------------------------------------
// Internal Objective-C Interfaces (visible only to native/metal/*.m)
// -----------------------------------------------------------------------------
#if defined(__OBJC__) && defined(DEYE_M3_INTERNAL)

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

// Map pipeline keys: 8 stages x 2 culling modes x 2 sample counts (1x, 4x)
#define DEYE_M3_NUM_STAGES 8u
#define DEYE_M3_MAX_FLIPBOOKS 8u
#define DEYE_M3_MAX_SMOKE_SLOTS 16u
#define DEYE_M3_MAX_MESHES 256u
#define DEYE_M3_MAX_PARALLAX_CUBES 64u

@interface DYE3Mesh : NSObject {
@public
    id<MTLBuffer> vertices;
    id<MTLBuffer> indices;
    uint32_t vertexCount;
    uint32_t indexCount;
}
@end

// Snapshot of resident map GPU assets for < 1 ms in-process VRAM LRU caching.
@interface DYE3MapAssets : NSObject {
@public
    uint64_t mapKey;
    uint64_t lastUsedSeq;
    size_t estimatedVramBytes;
    uint32_t maxTexDimUsed;
    id<MTLBuffer> geomBuf;
    id<MTLBuffer> slotsBuf;
    id<MTLBuffer> materialsBuf;
    id<MTLBuffer> probeVolsBuf;
    id<MTLBuffer> envMapsBuf;
    id<MTLBuffer> indoorLightsBuf;
    id<MTLBuffer> slotListsBuf;
    id<MTLBuffer> batchesBuf;
    id<MTLBuffer> batchBoundsBuf;
    id<MTLBuffer> mapOrderBuf;
    uint32_t mapStageOffset[DEYE_M3_NUM_STAGES][2];
    uint32_t mapStageCount[DEYE_M3_NUM_STAGES][2];
    uint32_t mapOrderTotal;
    id<MTLIndirectCommandBuffer> mapIcb[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> mapIcbArgBuf[DEYE_M3_OUTPUT_RING_SIZE];
    NSData *batchData;
    size_t batchCount;
    size_t batchBoundsCount;
    NSMutableArray<id<MTLTexture>> *tex2dObjs;
    NSMutableArray<id<MTLHeap>> *texHeaps;
    NSMutableArray<id<MTLTexture>> *tex2dStandalone;
    uint32_t tex2dCapacity;
    NSMutableArray<id<MTLTexture>> *parallaxCubeObjs;
    id<MTLTexture> skyCube;
    id<MTLTexture> envCubeArray;
    id<MTLTexture> probeIrradiance3D;
    id<MTLTexture> probeShadows3D;
    id<MTLTexture> lut3D;
}
@end

@interface DYE3Program : NSObject {
@public
    id<MTLDevice> device;
    BOOL archiveHit;
    uint32_t pipelineCount;

    // Sky & background blit [msaaIndex: 0=1x, 1=4x]
    id<MTLRenderPipelineState> skyPipe[2];
    id<MTLRenderPipelineState> skyBlitPipe[2];

    // Prepass [msaaIndex: 0=1x, 1=4x][mask: 0=opaque, 1=mask][a2c: 0/1]
    id<MTLRenderPipelineState> prepassPipe[2][2][2];

    // Forward PBR map [msaaIndex: 0=1x, 1=4x][stage: 0=opaque,1=mask,2=blend,3=additive]
    id<MTLRenderPipelineState> mapPipe[2][4];
    id<MTLRenderPipelineState> mapOpaqueDirectPipe; // Optional 4x MSAA opaque variant without prepass or debug views.
    id<MTLRenderPipelineState> mapMaskA2CPipe; // 4x MSAA mask with A2C + alphaToOne (for High TBDR HSR)

    // Depth-only opaque occluder PSO for cut-frame two-phase Hi-Z [msaaIndex: 0=1x, 1=4x]
    id<MTLRenderPipelineState> depthOnlyPipe[2];

    // Post-opaque transparent & refractive (always 1x HDR): water, glass, effects, effects_additive
    id<MTLRenderPipelineState> waterPipe;
    id<MTLRenderPipelineState> glassPipe;
    id<MTLRenderPipelineState> effectsPipe;
    id<MTLRenderPipelineState> effectsAdditivePipe;

    // Moving sun shadow casters (Depth32Float 1x)
    id<MTLRenderPipelineState> shadowPlayerPipe;
    id<MTLRenderPipelineState> shadowPropPipe;

    // Dynamic world actors, props, viewmodels, trails, glows, fire [msaaIndex: 0=1x, 1=4x]
    id<MTLRenderPipelineState> playerPipe[2];
    id<MTLRenderPipelineState> playerGroundPipe[2];
    id<MTLRenderPipelineState> propPipe[2];
    id<MTLRenderPipelineState> viewmodelPipe[2];
    id<MTLRenderPipelineState> trailPipe[2];
    id<MTLRenderPipelineState> trailDepthPipe;      // 1x post-smoke
    id<MTLRenderPipelineState> xrayPipe;            // 1x post-smoke
    id<MTLRenderPipelineState> glowPipe[2];
    id<MTLRenderPipelineState> replayPipe[2];
    id<MTLRenderPipelineState> firePatchPipe;       // 1x HDR
    id<MTLRenderPipelineState> fireSpritePipe;      // 1x HDR

    // Compute Resolve, Hi-Z SPD Occlusion Culling, GPU-Driven ICB & Intel XeGTAO
    id<MTLComputePipelineState> resolveMsaa4Pipe;
    id<MTLComputePipelineState> resolve1xPipe;
    id<MTLComputePipelineState> hizBuildMip0Msaa4Pipe;
    id<MTLComputePipelineState> hizBuildMip01xPipe;
    id<MTLComputePipelineState> hizBuildMip0Depth1xPipe;
    id<MTLComputePipelineState> hizDownsamplePipe;
    id<MTLComputePipelineState> hizSpdTopPipe;
    id<MTLComputePipelineState> hizSpdTailPipe;
    id<MTLComputePipelineState> hizCullBatchesPipe;
    id<MTLComputePipelineState> cullAndEncodeIcbPipe;
    id<MTLComputePipelineState> gtaoMainPipe;
    id<MTLComputePipelineState> gtaoDenoisePipe;

    // 32^3 Volumetric Smoke Composite (1x HDR + R32F smoke_depth MRT, plus half-res + bilateral upsample)
    id<MTLRenderPipelineState> smokeSinglePipe;
    id<MTLRenderPipelineState> smokeMultiPipe;
    id<MTLRenderPipelineState> smokeSingleHalfPipe;
    id<MTLRenderPipelineState> smokeMultiHalfPipe;
    id<MTLRenderPipelineState> smokeUpsamplePipe;

    // Post-processing compute + final present
    id<MTLComputePipelineState> postExposureFusedPipe;
    id<MTLComputePipelineState> postDownsampleQuarterPipe;
    id<MTLComputePipelineState> postDownsampleBloomPipe;
    id<MTLComputePipelineState> postThresholdQuarterPipe;
    id<MTLComputePipelineState> postThresholdPipe;
    id<MTLComputePipelineState> postBlurPipe;
    id<MTLComputePipelineState> postCopyPipe;
    id<MTLComputePipelineState> postCombinePipe;
    id<MTLRenderPipelineState> postPresentPipe;

    // Depth-stencil states
    id<MTLDepthStencilState> dsReversedGreaterWrite;   // GreaterEqual, write YES
    id<MTLDepthStencilState> dsReversedEqualNoWrite;   // Equal, write NO
    id<MTLDepthStencilState> dsReversedGreaterNoWrite; // GreaterEqual, write NO
    id<MTLDepthStencilState> dsReversedZeroEqualNoWrite;// Equal (sky at z=0), write NO
    id<MTLDepthStencilState> dsShadowLessWrite;        // Less, write YES (moving sun)
    id<MTLDepthStencilState> dsNone;                   // Always, write NO

    // Samplers
    id<MTLSamplerState> matSampler[3];                 // aniso 4, 8, 16
    id<MTLSamplerState> clampLinearSampler;
    id<MTLSamplerState> repeatLinearSampler;
    id<MTLSamplerState> shadowCompareSampler;
}
@end

@class DYE3UploadProfile, DYE3PackRead, DYE3UploadRing;
@interface DYE3Context : NSObject {
@public
    DYE3Program *program;
    id<MTLCommandQueue> queue;
    id<MTLSharedEvent> ringEvent;
    uint64_t nextFence;

    // 3-slot output ring (BGRA8Unorm_sRGB) — zero per-frame texture alloc.
    id<MTLTexture> outputRing[DEYE_M3_OUTPUT_RING_SIZE];
    uint64_t slotFence[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLCommandBuffer> slotCmd[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLCommandBuffer> pendingCmd;
    uint32_t currentSlot;
    uint32_t activeSlot;
    uint32_t targetW;
    uint32_t targetH;
    uint32_t targetQuality;

    // Frame graph render targets (reallocated only on resize / quality change).
    id<MTLTexture> hdrMsaa;            // MTLStorageModeMemoryless 4x RGBA16F (0 bytes DRAM!)
    id<MTLTexture> skyDepthMsaa;       // MTLStorageModeMemoryless 4x Depth32F (0 bytes DRAM!)
    id<MTLTexture> skyDepthHalf;       // MTLStorageModeMemoryless 1x half-res Depth32F for 3D skybox
    id<MTLTexture> skyBg;              // 1x RGBA16F (half-res on >1280x720, allocated on demand if 3D skybox used)
    id<MTLTexture> msaaDepth;          // Depth32F (4x or 1x, Private for prepass/resolve)
    id<MTLTexture> msaaNormal;         // RGBA8Unorm (4x or 1x, Private for prepass/resolve)
    id<MTLTexture> resolvedNormal;     // RGBA16Float 1x
    id<MTLTexture> aoRaw;              // RGBA16Float (half or full res)
    id<MTLTexture> aoDenoised;         // RGBA16Float (half or full res)
    id<MTLTexture> sceneResolved;      // 1x RGBA16Float
    id<MTLTexture> sceneScratch;       // 1x RGBA16Float, refraction source then smoke composite
    id<MTLTexture> smokeDepth;         // 1x R32Float (smoke opaque-front depth)
    id<MTLTexture> smokeHalfColor;     // half-res RGBA16Float (premultiplied volumetric smoke)
    id<MTLTexture> smokeHalfDepth;     // half-res RG32Float (r=front_depth, g=scene_depth)
    uint32_t smokeHalfW;
    uint32_t smokeHalfH;
    id<MTLTexture> movingShadowDepth;  // Depth32Float 1x (1536..4096)
    uint32_t movingShadowSize;

    // Post-processing targets (1x1 exposure + 4-level RG11B10F/RGBA16F bloom pyramid).
    id<MTLTexture> postExposure;       // 1x1 RGBA16Float
    id<MTLTexture> bloomLevel[4];
    id<MTLTexture> bloomScratch[4];
    uint32_t bloomW[4];
    uint32_t bloomH[4];

    // Prev-frame Reversed-Z Hi-Z min-depth pyramid (R32Float mipmapped).
    id<MTLTexture> hizPyramid;
    id<MTLTexture> hizDepth1x;
    id<MTLTexture> hizMipViews[12];
    uint32_t hizMipCount;
    uint32_t hizW;
    uint32_t hizH;
    BOOL hizValid;
    float prevViewProj[16];
    float prevEye[3];
    float prevForward[3];

    // Default fallback textures (guarantee zero null bindings or GPU faults).
    id<MTLTexture> defWhite2D;
    id<MTLTexture> defBlack2D;
    id<MTLTexture> defDepth2D;
    id<MTLTexture> defFlatNormal2D;
    id<MTLTexture> defNoise2D;
    id<MTLTexture> defPalette2D;
    id<MTLTexture> defCube;
    id<MTLTexture> defCubeArray;
    id<MTLTexture> defVol3D;
    id<MTLTexture> defLut3D;
    id<MTLTexture> defSmokeNoise3D;
    id<MTLBuffer> defZeroBuf;

    // Resident map GPU buffers.
    id<MTLBuffer> geomBuf;
    id<MTLBuffer> slotsBuf;
    id<MTLBuffer> materialsBuf;
    id<MTLBuffer> probeVolsBuf;
    id<MTLBuffer> envMapsBuf;
    id<MTLBuffer> indoorLightsBuf;
    id<MTLBuffer> slotListsBuf;
    id<MTLBuffer> batchesBuf;
    id<MTLBuffer> batchBoundsBuf;
    // Immutable CPU mirror shared with the cache. The typed view is valid
    // while batchData is retained and never aliases the caller's storage.
    NSData *batchData;
    const DeyeM3DrawBatch *batches;
    size_t batchCount;
    size_t batchBoundsCount;

    // GPU-driven ICB sorted map batches + triple-ringed Indirect Command Buffers.
    id<MTLBuffer> mapOrderBuf;
    uint32_t mapStageOffset[DEYE_M3_NUM_STAGES][2];
    uint32_t mapStageCount[DEYE_M3_NUM_STAGES][2];
    uint32_t mapOrderTotal;
    id<MTLIndirectCommandBuffer> mapIcb[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> mapIcbArgBuf[DEYE_M3_OUTPUT_RING_SIZE];

    // GPU Hi-Z indirect draw buffers (triple-ringed, zero stall).
    id<MTLBuffer> dynHizVis[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynIndirectArgs[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> hizStatsBuf[DEYE_M3_OUTPUT_RING_SIZE];
    uint32_t lastHizCulled;
    uint32_t lastHizTested;
    uint32_t *hizVisScratch;
    size_t hizVisScratchCap;

    // In-process VRAM map LRU cache (max 3 maps / 6 GiB).
    NSMutableDictionary<NSNumber *, DYE3MapAssets *> *mapCache;
    uint64_t mapCacheSeq;

    // Bindless 2D texture array (triple-ringed MTLResourceID tables + retired texture pool for race-free upgrades).
    NSMutableArray<id<MTLTexture>> *tex2dObjs;
    // Persistent shared actor/viewmodel/prop textures (cleared ONLY in deye_m3_release).
    NSMutableArray<id<MTLTexture>> *sharedTexObjs;
    NSMutableArray<id<MTLHeap>> *texHeaps;
    NSMutableArray<id<MTLTexture>> *tex2dStandalone;
    id<MTLBuffer> tex2dTable[DEYE_M3_OUTPUT_RING_SIZE];
    BOOL tex2dTableDirty[DEYE_M3_OUTPUT_RING_SIZE];
    NSMutableArray<id<MTLTexture>> *retiredTex[DEYE_M3_OUTPUT_RING_SIZE];
    uint32_t tex2dCapacity;

    // Bindless parallax cubemap array.
    NSMutableArray<id<MTLTexture>> *parallaxCubeObjs;
    id<MTLBuffer> parallaxCubeTable;
    BOOL parallaxTableDirty;

    // Batched async GPU uploads. zeroCopyUpload signals that borrowing is
    // safe for this scope. A matching packRead uses bounded staging instead.
    id<MTLCommandBuffer> uploadCmd;
    id<MTLCommandBuffer> lastUploadCmd;
    DYE3UploadProfile *uploadProfile;
    id<MTLBlitCommandEncoder> uploadBlit;
    NSMutableArray<id<MTLBuffer>> *uploadStaging;
    size_t uploadStagingBytes;
    size_t uploadBlitBytes;
    DYE3PackRead *packRead;
    DYE3UploadRing *uploadRing;
    NSMutableArray<id<MTLCommandBuffer>> *pendingUploads;
    BOOL zeroCopyUpload, uploadFailed;
    const void *noCopyPtr[4];
    size_t noCopyLen[4];
    uintptr_t noCopyBase[4];
    id<MTLBuffer> noCopyBuf[4];
    uint32_t noCopyCount;
    uint32_t maxTexDim;

    // Pre-bucketed per-frame draw indices split by [stage][cull: 0=back, 1=none].
    uint32_t *stageBuckets[DEYE_M3_NUM_STAGES][2];
    size_t stageBucketCount[DEYE_M3_NUM_STAGES][2];
    size_t stageBucketCap[DEYE_M3_NUM_STAGES][2];
    uint32_t *skyBuckets[4][2];
    size_t skyBucketCount[4][2];
    size_t skyBucketCap[4][2];

    // First-person POV post-processing FX.
    float povFlashAlpha;
    float povScopeAmount;
    float povScopeZoomBlur;

    // Map / Shared textures.
    id<MTLTexture> skyCube;
    id<MTLTexture> envCubeArray;
    id<MTLTexture> probeIrradiance3D;
    id<MTLTexture> probeShadows3D;
    id<MTLTexture> lut3D;
    id<MTLTexture> smokeNoise3D;
    id<MTLTexture> fireNoise2D;
    id<MTLTexture> firePalette2D;
    id<MTLTexture> flipbooks[DEYE_M3_MAX_FLIPBOOKS];
    id<MTLTexture> smokeVolumes[DEYE_M3_MAX_SMOKE_SLOTS];
    id<MTLTexture> smokeMasks[DEYE_M3_MAX_SMOKE_SLOTS];

    // Uploaded skinned & rigid meshes.
    NSMutableDictionary<NSNumber *, DYE3Mesh *> *skinnedMeshes;
    NSMutableDictionary<NSNumber *, DYE3Mesh *> *propMeshes;

    // Dynamic per-frame shared staging buffers (grown on demand, triple-ringed).
    id<MTLBuffer> dynBones[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynPlayers[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynProps[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynTrails[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynTrailsDT[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynXray[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynGlows[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynReplay[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynFirePatches[DEYE_M3_OUTPUT_RING_SIZE];
    id<MTLBuffer> dynFireSprites[DEYE_M3_OUTPUT_RING_SIZE];

    // Host-side per-frame staged slice storage (for Blood FFI deye_m3_stage_* / deye_m3_draw_staged).
    uint32_t *stageVisBatches;     size_t stageVisBatchCount;    size_t stageVisBatchCap;
    uint32_t *stageVisSkyBatches;  size_t stageVisSkyBatchCount; size_t stageVisSkyBatchCap;
    DeyeM3PlayerInstance *stagePlayers; size_t stagePlayerCount; size_t stagePlayerCap;
    float *stageBones;             size_t stageBoneCount;        size_t stageBoneCap;
    DeyeM3PropInstance *stageProps;size_t stagePropCount;        size_t stagePropCap;
    DeyeM3TrailVertex *stageTrails;size_t stageTrailCount;       size_t stageTrailCap;
    DeyeM3TrailVertex *stageTrailsDT; size_t stageTrailsDTCount; size_t stageTrailsDTCap;
    DeyeM3TrailVertex *stageXray;  size_t stageXrayCount;        size_t stageXrayCap;
    DeyeM3GlowInstance *stageGlows;size_t stageGlowCount;        size_t stageGlowCap;
    DeyeM3GlowInstance *stageCues; size_t stageCueCount;         size_t stageCueCap;
    DeyeM3FirePatch *stagePatches; size_t stagePatchCount;       size_t stagePatchCap;
    DeyeM3FireSprite *stageSprites;size_t stageSpriteCount;      size_t stageSpriteCap;

    // Last frame telemetry.
    double lastCpuEncodeMs;
    double lastGpuMs;
    uint64_t lastGpuStartNs;
    double pendingStartWallMs;
}
@end

// Internal cross-file helpers (m3_context.m <-> m3_upload.m <-> m3_passes.m).
DYE3Context *deye_m3_lookup(uint64_t host);
MTLPixelFormat deye_m3_pixel_format(uint32_t fmt);
uint32_t deye_m3_quality_shader_flags(uint32_t quality);
BOOL deye_m3_ensure_targets(DYE3Context *ctx, uint32_t w, uint32_t h, uint32_t quality, BOOL needSkybox, BOOL needShadow);
id<MTLBuffer> deye_m3_upload_ring_buf(id<MTLDevice> dev, id<MTLBuffer> __strong *slotBuf, const void *src, size_t bytes);
BOOL deye_m3_rebuild_tex2d_table_slot(DYE3Context *ctx, uint32_t slot);
BOOL deye_m3_rebuild_parallax_table(DYE3Context *ctx);
void deye_m3_clear_batch_bounds(DYE3Context *ctx);
void deye_m3_flush_uploads(DYE3Context *ctx, BOOL waitForCompletion);
BOOL deye_m3_make_defaults(DYE3Context *ctx);

#endif // __OBJC__ && DEYE_M3_INTERNAL

#endif // DEADEYE_M3_TYPES_H

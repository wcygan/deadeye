// Deadeye Vulkan 1.3 Renderer — Narrow POD C23 ABI & Shared GPU Structs.
// Byte-for-byte identical to native/metal/m3_types.h (including Wave A additive
// upload batching, mip-0 cap, and POV flash/scope FX) so Blood @repr(C) structs
// cross FFI identically on macOS (Metal 3), Linux (Vulkan 1.3), and Windows (Vulkan 1.3).
#ifndef DEADEYE_VK_TYPES_H
#define DEADEYE_VK_TYPES_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Sentinel for absent geometry stream, texture slot, or shadow channel.
#define DEYE_M3_NONE 0xFFFFFFFFu

// High-bit flag selecting persistent shared texture namespace (survives map resets/switches).
#define DEYE_M3_SHARED_TEX_FLAG 0x80000000u

// Maximum dynamic throw point lights (fire, flash, HE) per frame.
#define DEYE_M3_MAX_THROW_LIGHTS 8u

// Maximum overlapping volumetric smoke clouds per joint raymarch pass.
#define DEYE_M3_MAX_SMOKE_CLOUDS 4u

// Maximum HE blast cavities per smoke cloud.
#define DEYE_M3_MAX_SMOKE_BLASTS 4u

// Output ring-buffer depth (eliminates per-frame image alloc & UI race).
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

// Native GPU texture pixel formats supported by upload APIs.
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
// Shared GPU Structs (all 16-byte aligned, exact std140/std430/MSL layout)
// -----------------------------------------------------------------------------

// One drawn map instance (208 bytes).
typedef struct DeyeM3Slot {
    float world[16];
    float normal_matrix[12];
    uint32_t positions;
    uint32_t uv0;
    uint32_t uv1;
    uint32_t lightmap;
    uint32_t frames;
    uint32_t colors;
    uint32_t paint;
    uint32_t material;
    uint32_t probe_offset;
    uint32_t probe_count;
    uint32_t uv_flags;
    uint32_t _pad1;
    float uv0_xform[4];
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
    uint32_t info[4];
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
    float eye[4];
    float sun_dir[4];
    float sun_color[4];
    uint32_t lightmaps[4];
    float sky[4];
    float sky_info[4];
    float fog_gradient[4];
    float fog_gradient_exp[4];
    float fog_gradient_color[4];
    float fog_cube[4];
    float fog_cube_height[4];
    float fog_cube_color[4];
    float screen[4];
    float shadow_mask[4];
    float probe_info[4];
    uint32_t quality_flags[4];
    uint32_t point_meta[4];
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
    uint32_t env_info[4];
} DeyeM3EnvMapVolume;

// Indoor direct light: Omni, Barn, or Rect (112 bytes).
typedef struct DeyeM3IndoorLight {
    float pos_range[4];
    float color_skirt[4];
    float dir_param[4];
    float right_param[4];
    float shape[4];
    float extra[4];
    uint32_t light_info[4];
} DeyeM3IndoorLight;

// CPU-submitted draw batch descriptor (32 bytes).
typedef struct DeyeM3DrawBatch {
    uint32_t index_offset_bytes;
    uint32_t index_count;
    uint32_t index_type;
    uint32_t first_slot;
    uint32_t instance_count;
    uint32_t stage;
    uint32_t flags;
    uint32_t _pad;
} DeyeM3DrawBatch;

// Post-processing parameters resolved from Pack Post (96 bytes).
typedef struct DeyeM3PostLook {
    float adapt[4];
    float bloom_params[4];
    float bloom_mix[4];
    float curve[4];
    float curve2[4];
    float lut[4];
} DeyeM3PostLook;

// Local probe sample location for players & viewmodels (32 bytes).
typedef struct DeyeM3LightLocation {
    float ambient[4];
    float shadow[4];
} DeyeM3LightLocation;

// Local lighting bundle for players & viewmodels (160 bytes).
typedef struct DeyeM3LocalLight {
    float sun[4];
    float mask[4];
    DeyeM3LightLocation locations[4];
} DeyeM3LocalLight;

// Skinned vertex for agents & viewmodels (64 bytes).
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
    float origin[4];
    float lighting[4];
    float ankles[2][4];
    DeyeM3LocalLight local_light;
    uint32_t mesh_id;
    uint32_t texture_id;
    uint32_t bone_offset;
    uint32_t cast_shadow;
} DeyeM3PlayerInstance;

// Per-frame rigid prop / grenade / bomb instance (80 bytes).
typedef struct DeyeM3PropInstance {
    float model[16];
    uint32_t mesh_id;
    uint32_t texture_id;
    uint32_t cast_shadow;
    uint32_t _pad;
} DeyeM3PropInstance;

// Tactical trail / guide / X-ray silhouette vertex (48 bytes).
typedef struct DeyeM3TrailVertex {
    float pos[3];
    float param0;
    float normal[3];
    float param1;
    float color[4];
} DeyeM3TrailVertex;

// Glow burst or replay cue instance (32 bytes).
typedef struct DeyeM3GlowInstance {
    float centre[4];
    float color[4];
} DeyeM3GlowInstance;

// Fire / steam / HE puff / smoke plume billboard sprite (96 bytes).
typedef struct DeyeM3FireSprite {
    float pos[4];
    float shape[4];
    float look[4];
    float colour[4];
    float tone[4];
    float book[4];
} DeyeM3FireSprite;

// Projected floor fire & scorch decal patch (48 bytes).
typedef struct DeyeM3FirePatch {
    float pos[4];
    float normal[4];
    float patch_data[4];
} DeyeM3FirePatch;

// Throw / Fire / Viewmodel / Replay frame uniform (336 bytes).
typedef struct DeyeM3ThrowFrame {
    float view_proj[16];
    float view[16];
    float projection[16];
    float eye[4];
    float sun[4];
    float screen[4];
    float flip[4];
    float grid[4];
    float grid2[4];
    float grid3[4];
    float grid4[4];
    float floor_params[4];
} DeyeM3ThrowFrame;

// Viewmodel reflection probe (96 bytes).
typedef struct DeyeM3ReflectionProbe {
    float to_local[16];
    float min_slice[4];
    float max_weight[4];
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
    uint32_t options[4];
    float properties[4];
    float placement[4];
    float palette[8][4];
    uint32_t indices[4];
    float fabric[4][4];
    float fabric_uv[4][4];
} DeyeM3Finish;

// One 32^3 volumetric smoke cloud (224 bytes).
typedef struct DeyeM3SmokeCloud {
    float origin[4];
    float box_min[4];
    float box_max[4];
    float tint[4];
    float blast_meta[4];
    float blast_pos[DEYE_M3_MAX_SMOKE_BLASTS][4];
    float blast_params[DEYE_M3_MAX_SMOKE_BLASTS][4];
    uint32_t volume_id;
    uint32_t blast_mask_id;
    uint32_t _p0;
    uint32_t _p1;
} DeyeM3SmokeCloud;

// Volumetric smoke frame parameters (1200 bytes).
typedef struct DeyeM3SmokeFrame {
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
    uint32_t cloud_count;
    uint32_t _pad[3];
    DeyeM3SmokeCloud clouds[DEYE_M3_MAX_SMOKE_CLOUDS];
} DeyeM3SmokeFrame;

// Pointer-free frame configuration prefix (4368 bytes).
typedef struct DeyeM3FrameConfig {
    uint32_t width_px;
    uint32_t height_px;
    uint32_t quality;
    uint32_t flags;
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
    uint32_t vm_extra_tex[9];
    DeyeM3SmokeFrame smoke_frame;
} DeyeM3FrameConfig;

// Pointer-free mip descriptor (24 bytes).
typedef struct DeyeM3MipDesc {
    uint64_t byte_offset;
    uint32_t byte_len;
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
} DeyeM3MipDesc;

// Master frame submission bundle.
typedef struct DeyeM3DrawParams {
    uint32_t width_px;
    uint32_t height_px;
    uint32_t quality;
    uint32_t flags;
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
    uint32_t vm_extra_tex[9];
    DeyeM3SmokeFrame smoke_frame;

    const uint32_t *visible_batches;
    size_t visible_batch_count;
    const uint32_t *visible_sky_batches;
    size_t visible_sky_batch_count;

    const DeyeM3PlayerInstance *players;
    size_t player_count;
    const float *bones;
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
};

// Mip level upload slice.
typedef struct DeyeM3MipSlice {
    const uint8_t *data;
    size_t byte_len;
    uint32_t width;
    uint32_t height;
    uint32_t depth;
    uint32_t bytes_per_row;
    uint32_t bytes_per_image;
} DeyeM3MipSlice;

// Per-frame timing snapshot (milliseconds).
typedef struct DeyeM3Timings {
    double cpu_encode_ms;
    double gpu_ms;
    uint32_t archive_hit;
    uint32_t pipeline_count;
    uint32_t hiz_culled;
    uint32_t hiz_tested;
    uint64_t gpu_start_ns;
} DeyeM3Timings;
_Static_assert(sizeof(DeyeM3Timings) == 40, "DeyeM3Timings size mismatch");

// Exact 16-byte GPU alignment & ABI layout verification (identical to Metal 3).
static_assert(sizeof(DeyeM3Slot) == 208, "DeyeM3Slot size mismatch");
static_assert(sizeof(DeyeM3Material) == 880, "DeyeM3Material size mismatch");
static_assert(sizeof(DeyeM3FrameUniform) == 912, "DeyeM3FrameUniform size mismatch");
static_assert(sizeof(DeyeM3ProbeVolume) == 160, "DeyeM3ProbeVolume size mismatch");
static_assert(sizeof(DeyeM3EnvMapVolume) == 176, "DeyeM3EnvMapVolume size mismatch");
static_assert(sizeof(DeyeM3IndoorLight) == 112, "DeyeM3IndoorLight size mismatch");
static_assert(sizeof(DeyeM3DrawBatch) == 32, "DeyeM3DrawBatch size mismatch");
static_assert(sizeof(DeyeM3PostLook) == 96, "DeyeM3PostLook size mismatch");
static_assert(sizeof(DeyeM3LocalLight) == 160, "DeyeM3LocalLight size mismatch");
static_assert(sizeof(DeyeM3SkinnedVertex) == 64, "DeyeM3SkinnedVertex size mismatch");
static_assert(sizeof(DeyeM3PropVertex) == 32, "DeyeM3PropVertex size mismatch");
static_assert(sizeof(DeyeM3TrailVertex) == 48, "DeyeM3TrailVertex size mismatch");
static_assert(sizeof(DeyeM3GlowInstance) == 32, "DeyeM3GlowInstance size mismatch");
static_assert(sizeof(DeyeM3FireSprite) == 96, "DeyeM3FireSprite size mismatch");
static_assert(sizeof(DeyeM3FirePatch) == 48, "DeyeM3FirePatch size mismatch");
static_assert(sizeof(DeyeM3ThrowFrame) == 336, "DeyeM3ThrowFrame size mismatch");
static_assert(sizeof(DeyeM3Finish) == 320, "DeyeM3Finish size mismatch");
static_assert(sizeof(DeyeM3SmokeCloud) == 224, "DeyeM3SmokeCloud size mismatch");
static_assert(sizeof(DeyeM3SmokeFrame) == 1200, "DeyeM3SmokeFrame size mismatch");
static_assert(sizeof(DeyeM3ViewmodelParams) == 464, "DeyeM3ViewmodelParams size mismatch");
static_assert(sizeof(DeyeM3FrameConfig) == 4368, "DeyeM3FrameConfig size mismatch");
static_assert(offsetof(DeyeM3DrawParams, visible_batches) == sizeof(DeyeM3FrameConfig),
              "DeyeM3FrameConfig must be exact prefix of DeyeM3DrawParams");
static_assert(sizeof(DeyeM3MipDesc) == 24, "DeyeM3MipDesc size mismatch");

// -----------------------------------------------------------------------------
// Narrow C ABI (matches package.blood "deye_*" wildcard 1:1 with Metal 3)
// -----------------------------------------------------------------------------

void     deye_m3_prefetch(const uint8_t *data, size_t len);
uint64_t deye_m3_map_stage(uint64_t start_ns, const uint8_t *label, size_t len);
void     deye_m3_trim_cached_maps(uint64_t host, uint64_t budget, uint64_t incoming, uint64_t *keys, size_t count);
void     deye_m3_warm(const char *cache_dir, size_t cache_dir_len);
uint64_t deye_m3_create(uint64_t host, const char *cache_dir, size_t cache_dir_len);
void     deye_m3_release(uint64_t host);
void     deye_m3_reset_map(uint64_t host);
uint64_t deye_m3_activate_cached_map(uint64_t host, uint64_t map_key);
void     deye_m3_cache_current_map(uint64_t host, uint64_t map_key);

// Additive Wave A upload batching, VRAM mip-0 cap, and POV flash/scope FX.
uint64_t deye_m3_begin_upload(uint64_t host, int32_t fd, const uint8_t *pack, size_t pack_len);
uint64_t deye_m3_end_upload(uint64_t host);
void     deye_m3_set_max_tex_dim(uint64_t host, uint32_t max_dim);
void     deye_m3_set_pov_fx(uint64_t host, float flash_alpha, float scope_amount, float scope_zoom_blur);

uint64_t deye_m3_upload_geometry(uint64_t host, const uint8_t *bytes, size_t byte_len);
uint64_t deye_m3_upload_slots(uint64_t host, const DeyeM3Slot *slots, size_t count);
uint64_t deye_m3_upload_materials(uint64_t host, const DeyeM3Material *mats, size_t count);
uint64_t deye_m3_upload_batches(uint64_t host, const DeyeM3DrawBatch *batches, size_t count);
uint64_t deye_m3_upload_batch_bounds(uint64_t host, const float *aabb_min_max_6f, size_t batch_count);
uint64_t deye_m3_upload_probes(uint64_t host, const DeyeM3ProbeVolume *vols, size_t count);
uint64_t deye_m3_upload_env_maps(uint64_t host, const DeyeM3EnvMapVolume *vols, size_t count);
uint64_t deye_m3_upload_indoor_lights(uint64_t host, const DeyeM3IndoorLight *lights, size_t count);
uint64_t deye_m3_upload_slot_lists(uint64_t host, const uint32_t *indices, size_t count);

uint64_t deye_m3_reserve_textures(uint64_t host, uint32_t capacity);
uint64_t deye_m3_upload_texture_2d(uint64_t host, uint32_t slot, uint32_t format,
                                   uint32_t width, uint32_t height,
                                   const DeyeM3MipSlice *mips, size_t mip_count);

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

uint64_t deye_m3_upload_texture_2d_buf(uint64_t host, uint32_t slot, uint32_t format,
                                       uint32_t width, uint32_t height,
                                       const uint8_t *bytes, size_t bytes_len,
                                       const DeyeM3MipDesc *mips, size_t mip_count);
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

uint64_t deye_m3_upload_skinned_mesh(uint64_t host, uint32_t mesh_id,
                                     const DeyeM3SkinnedVertex *verts, size_t vert_count,
                                     const uint32_t *indices, size_t index_count);
uint64_t deye_m3_upload_prop_mesh(uint64_t host, uint32_t mesh_id,
                                  const DeyeM3PropVertex *verts, size_t vert_count,
                                  const uint32_t *indices, size_t index_count);

uint64_t deye_m3_begin(uint64_t host, const DeyeM3DrawParams *params);
uint64_t deye_m3_finish(uint64_t host);
uint64_t deye_m3_draw(uint64_t host, const DeyeM3DrawParams *params);

uint64_t deye_m3_device_bytes(void);
uint64_t deye_m3_last_timings(uint64_t host, DeyeM3Timings *out_timings);
uint64_t deye_m3_readback_bgra8(uint64_t host, uint8_t *dst_bgra, size_t dst_len,
                                uint32_t *out_w, uint32_t *out_h);

// Optional Vulkan OS external-memory export (Linux DMABUF/OPAQUE_FD, Windows NT HANDLE).
uint64_t deye_m3_export_handle(uint64_t host, int32_t *out_fd, uint64_t *out_win32_handle,
                               uint32_t *out_w, uint32_t *out_h);

#ifdef __cplusplus
}
#endif

// -----------------------------------------------------------------------------
// Internal Vulkan 1.3 Context & Resource Structures (visible to native/vulkan/*.c)
// -----------------------------------------------------------------------------
#ifdef DEYE_VK_INTERNAL

#include "vk_mini_headers.h"

#define DEYE_VK_NUM_STAGES         8u
#define DEYE_VK_MAX_FLIPBOOKS      8u
#define DEYE_VK_MAX_SMOKE_SLOTS    16u
static_assert(2u * DEYE_VK_MAX_SMOKE_SLOTS <= 32u, "Smoke writes must fit in one mask");
#define DEYE_VK_MAX_MESHES         512u
#define DEYE_VK_MAX_PARALLAX_CUBES 64u
#define DEYE_VK_MAX_BINDLESS_2D    8192u
#define DEYE_VK_MAX_CONTEXTS       16u
#define DEYE_VK_MAX_SLABS          128u
#define DEYE_VK_STAGING_RING_BYTES (64u * 1024u * 1024u)
#define DEYE_VK_HEAP_SLAB_BYTES    (64u * 1024u * 1024u)

// Dynamic Vulkan 1.3 dispatch table loaded from libvulkan.so.1 / vulkan-1.dll.
typedef struct DeyeVkDispatch {
    void *lib_handle;
    PFN_vkGetInstanceProcAddr                  GetInstanceProcAddr;
    PFN_vkGetDeviceProcAddr                    GetDeviceProcAddr;
    PFN_vkEnumerateInstanceVersion             EnumerateInstanceVersion;
    PFN_vkCreateInstance                       CreateInstance;
    PFN_vkDestroyInstance                      DestroyInstance;
    PFN_vkEnumeratePhysicalDevices             EnumeratePhysicalDevices;
    PFN_vkGetPhysicalDeviceProperties          GetPhysicalDeviceProperties;
    PFN_vkGetPhysicalDeviceFeatures2           GetPhysicalDeviceFeatures2;
    PFN_vkGetPhysicalDeviceQueueFamilyProperties GetPhysicalDeviceQueueFamilyProperties;
    PFN_vkGetPhysicalDeviceMemoryProperties    GetPhysicalDeviceMemoryProperties;
    PFN_vkEnumerateDeviceExtensionProperties   EnumerateDeviceExtensionProperties;
    PFN_vkCreateDevice                         CreateDevice;
    PFN_vkDestroyDevice                        DestroyDevice;
    PFN_vkGetDeviceQueue                       GetDeviceQueue;
    PFN_vkDeviceWaitIdle                       DeviceWaitIdle;
    PFN_vkQueueSubmit2                         QueueSubmit2;
    PFN_vkQueueWaitIdle                        QueueWaitIdle;
    PFN_vkAllocateMemory                       AllocateMemory;
    PFN_vkFreeMemory                           FreeMemory;
    PFN_vkMapMemory                            MapMemory;
    PFN_vkUnmapMemory                          UnmapMemory;
    PFN_vkCreateBuffer                         CreateBuffer;
    PFN_vkDestroyBuffer                        DestroyBuffer;
    PFN_vkGetBufferMemoryRequirements          GetBufferMemoryRequirements;
    PFN_vkBindBufferMemory                     BindBufferMemory;
    PFN_vkCreateImage                          CreateImage;
    PFN_vkDestroyImage                         DestroyImage;
    PFN_vkGetImageMemoryRequirements           GetImageMemoryRequirements;
    PFN_vkBindImageMemory                      BindImageMemory;
    PFN_vkCreateImageView                      CreateImageView;
    PFN_vkDestroyImageView                     DestroyImageView;
    PFN_vkCreateSampler                        CreateSampler;
    PFN_vkDestroySampler                       DestroySampler;
    PFN_vkCreateShaderModule                   CreateShaderModule;
    PFN_vkDestroyShaderModule                  DestroyShaderModule;
    PFN_vkCreatePipelineCache                  CreatePipelineCache;
    PFN_vkDestroyPipelineCache                 DestroyPipelineCache;
    PFN_vkGetPipelineCacheData                 GetPipelineCacheData;
    PFN_vkCreateDescriptorSetLayout            CreateDescriptorSetLayout;
    PFN_vkDestroyDescriptorSetLayout           DestroyDescriptorSetLayout;
    PFN_vkCreateDescriptorPool                 CreateDescriptorPool;
    PFN_vkDestroyDescriptorPool                DestroyDescriptorPool;
    PFN_vkResetDescriptorPool                  ResetDescriptorPool;
    PFN_vkAllocateDescriptorSets               AllocateDescriptorSets;
    PFN_vkUpdateDescriptorSets                 UpdateDescriptorSets;
    PFN_vkCreatePipelineLayout                 CreatePipelineLayout;
    PFN_vkDestroyPipelineLayout                DestroyPipelineLayout;
    PFN_vkCreateGraphicsPipelines              CreateGraphicsPipelines;
    PFN_vkCreateComputePipelines               CreateComputePipelines;
    PFN_vkDestroyPipeline                      DestroyPipeline;
    PFN_vkCreateCommandPool                    CreateCommandPool;
    PFN_vkDestroyCommandPool                   DestroyCommandPool;
    PFN_vkResetCommandPool                     ResetCommandPool;
    PFN_vkAllocateCommandBuffers               AllocateCommandBuffers;
    PFN_vkBeginCommandBuffer                   BeginCommandBuffer;
    PFN_vkEndCommandBuffer                     EndCommandBuffer;
    PFN_vkCreateSemaphore                      CreateSemaphore;
    PFN_vkDestroySemaphore                     DestroySemaphore;
    PFN_vkWaitSemaphores                       WaitSemaphores;
    PFN_vkGetSemaphoreCounterValue             GetSemaphoreCounterValue;
    PFN_vkCreateQueryPool                      CreateQueryPool;
    PFN_vkDestroyQueryPool                     DestroyQueryPool;
    PFN_vkGetQueryPoolResults                  GetQueryPoolResults;
    PFN_vkCmdResetQueryPool                    CmdResetQueryPool;
    PFN_vkCmdWriteTimestamp2                   CmdWriteTimestamp2;
    PFN_vkCmdPipelineBarrier2                  CmdPipelineBarrier2;
    PFN_vkCmdBeginRendering                    CmdBeginRendering;
    PFN_vkCmdEndRendering                      CmdEndRendering;
    PFN_vkCmdBindPipeline                      CmdBindPipeline;
    PFN_vkCmdBindDescriptorSets                CmdBindDescriptorSets;
    PFN_vkCmdPushConstants                     CmdPushConstants;
    PFN_vkCmdSetViewport                       CmdSetViewport;
    PFN_vkCmdSetScissor                        CmdSetScissor;
    PFN_vkCmdSetCullMode                       CmdSetCullMode;
    PFN_vkCmdSetFrontFace                      CmdSetFrontFace;
    PFN_vkCmdSetDepthTestEnable                CmdSetDepthTestEnable;
    PFN_vkCmdSetDepthWriteEnable               CmdSetDepthWriteEnable;
    PFN_vkCmdSetDepthCompareOp                 CmdSetDepthCompareOp;
    PFN_vkCmdBindIndexBuffer                   CmdBindIndexBuffer;
    PFN_vkCmdDraw                              CmdDraw;
    PFN_vkCmdDrawIndexed                       CmdDrawIndexed;
    PFN_vkCmdDrawIndexedIndirectCount          CmdDrawIndexedIndirectCount;
    PFN_vkCmdDispatch                          CmdDispatch;
    PFN_vkCmdCopyBuffer                        CmdCopyBuffer;
    PFN_vkCmdCopyBufferToImage                 CmdCopyBufferToImage;
    PFN_vkCmdCopyImageToBuffer                 CmdCopyImageToBuffer;
    PFN_vkCmdCopyImage                         CmdCopyImage;
    PFN_vkCmdClearColorImage                   CmdClearColorImage;
    PFN_vkGetMemoryFdKHR                       GetMemoryFdKHR;
    PFN_vkGetMemoryWin32HandleKHR              GetMemoryWin32HandleKHR;
} DeyeVkDispatch;

typedef struct DeyeVkBuffer {
    VkBuffer buffer;
    VkDeviceMemory memory;     // Non-null only for dedicated allocations
    VkDeviceSize size;
    void *mapped;              // Non-null for persistent host-visible buffers
    bool dedicated;
} DeyeVkBuffer;

typedef struct DeyeVkImage {
    VkImage image;
    VkImageView view;
    VkDeviceMemory memory;     // Non-null only for dedicated allocations
    VkFormat format;
    VkImageLayout layout;
    VkImageAspectFlags aspect;
    uint32_t width;
    uint32_t height;
    uint32_t depth;
    uint32_t mip_levels;
    uint32_t array_layers;
    VkSampleCountFlagBits samples;
    bool dedicated;
    int32_t export_fd;
    uint64_t export_win32_handle;
} DeyeVkImage;

typedef struct DeyeVkMemSlab {
    VkDeviceMemory memory;
    VkDeviceSize size;
    VkDeviceSize used;
    uint32_t memory_type_index;
} DeyeVkMemSlab;

typedef struct DeyeVkMesh {
    uint32_t mesh_id;
    bool active;
    DeyeVkBuffer vertices;
    DeyeVkBuffer indices;
    uint32_t vertex_count;
    uint32_t index_count;
} DeyeVkMesh;

// Push constant block (16 bytes, shared across world/actor/post passes).
typedef struct DeyeVkPushConst {
    uint32_t u0;   // player_idx / prop_idx / bone_offset / mat_sampler_idx
    uint32_t u1;   // flags / extra
    float f0;      // reserved / pov param
    float f1;
} DeyeVkPushConst;

// Per-frame uniform/dynamic sub-allocator (triple-ringed, persistently mapped).
typedef struct DeyeVkFrameArena {
    DeyeVkBuffer buf;
    VkDeviceSize head;
    VkDeviceSize align;
} DeyeVkFrameArena;

// Shared Vulkan 1.3 device + compiled pipeline suite.
typedef struct DeyeVkDevice {
    DeyeVkDispatch vk;
    VkInstance instance;
    VkPhysicalDevice phys;
    VkDevice device;
    VkPhysicalDeviceProperties props;
    VkPhysicalDeviceMemoryProperties mem_props;

    uint32_t gfx_family;
    uint32_t compute_family;
    uint32_t transfer_family;
    VkQueue gfx_queue;
    VkQueue compute_queue;
    VkQueue transfer_queue;
    bool has_async_compute;
    bool has_dedicated_transfer;
    bool has_ext_mem_fd;
    bool has_ext_mem_win32;
    bool has_draw_indirect_count;
    uint32_t max_bindless_2d;
    uint32_t max_bindless_cubes;

    VkPipelineCache pipeline_cache;
    char cache_path[512];
    char spirv_dir[512];
    bool archive_hit;
    uint32_t pipeline_count;

    // Samplers: 0=aniso4, 1=aniso8, 2=aniso16, 3=clampLinear, 4=repeatLinear, 5=shadowCompare
    VkSampler samplers[6];

    // Descriptor set layouts & pipeline layouts
    VkDescriptorSetLayout bindless_set_layout;    // Set 0: bindless 2D + parallax cubes + 6 samplers
    VkDescriptorSetLayout world_set_layout;       // Set 1: world/prepass/sky/transparent
    VkDescriptorSetLayout actor_set_layout;       // Set 1: players/props/vm/trails/glows/fire
    VkDescriptorSetLayout fx_set_layout;          // Set 1: resolve/gtao/smoke
    VkDescriptorSetLayout post_set_layout;        // Set 1: luma/reduce/bloom/present

    VkPipelineLayout world_pipe_layout;
    VkPipelineLayout actor_pipe_layout;
    VkPipelineLayout fx_pipe_layout;
    VkPipelineLayout post_pipe_layout;

    // Graphics pipelines [msaaIdx: 0=1x, 1=4x]
    VkPipeline sky_pipe[2];
    VkPipeline sky_blit_pipe[2];
    VkPipeline prepass_pipe[2][2][2];             // [msaa][mask][a2c]
    VkPipeline map_pipe[2][4];                    // [msaa][opaque,mask,blend,additive]
    VkPipeline water_pipe;
    VkPipeline glass_pipe;
    VkPipeline effects_pipe;
    VkPipeline effects_additive_pipe;

    VkPipeline shadow_player_pipe;
    VkPipeline shadow_prop_pipe;

    VkPipeline player_pipe[2];
    VkPipeline player_ground_pipe[2];
    VkPipeline prop_pipe[2];
    VkPipeline viewmodel_pipe[2];
    VkPipeline trail_pipe[2];
    VkPipeline trail_depth_pipe;
    VkPipeline xray_pipe;
    VkPipeline glow_pipe[2];
    VkPipeline replay_pipe[2];
    VkPipeline fire_patch_pipe;
    VkPipeline fire_sprite_pipe;

    // Compute Resolve & Intel XeGTAO
    VkPipeline resolve_msaa4_pipe;
    VkPipeline resolve_depth_msaa4_pipe;
    VkPipeline resolve_1x_pipe;
    VkPipeline resolve_depth_1x_pipe;
    VkPipeline gtao_main_pipe;
    VkPipeline gtao_denoise_pipe;

    // 32^3 Volumetric Smoke Composite
    VkPipeline smoke_single_pipe;
    VkPipeline smoke_multi_pipe;

    // Post-processing compute + final present
    VkPipeline post_luminance_pipe;
    VkPipeline post_reduce_pipe;
    VkPipeline post_threshold_pipe;
    VkPipeline post_blur_pipe;
    VkPipeline post_copy_pipe;
    VkPipeline post_combine_pipe;
    VkPipeline post_present_pipe;
} DeyeVkDevice;

// Per-host Vulkan 1.3 renderer context.
typedef struct DeyeVkContext {
    uint64_t host_id;
    DeyeVkDevice *dev;

    // Timeline semaphore + per-slot ring state (3-slot output ring)
    VkSemaphore timeline_sem;
    uint64_t next_fence;
    uint64_t slot_fence[DEYE_M3_OUTPUT_RING_SIZE];
    uint32_t current_slot;
    uint32_t active_slot;
    bool has_pending_frame;

    VkCommandPool frame_cmd_pool[DEYE_M3_OUTPUT_RING_SIZE];
    VkCommandBuffer frame_cmd[DEYE_M3_OUTPUT_RING_SIZE];
    VkDescriptorPool frame_desc_pool[DEYE_M3_OUTPUT_RING_SIZE];
    DeyeVkFrameArena frame_arena[DEYE_M3_OUTPUT_RING_SIZE];
    VkQueryPool timestamp_pool[DEYE_M3_OUTPUT_RING_SIZE];

    // Batched upload command pool + persistent 64 MB staging ring
    VkCommandPool upload_cmd_pool;
    VkCommandBuffer upload_cmd;
    VkSemaphore upload_sem;
    uint64_t upload_fence;
    DeyeVkBuffer upload_staging;
    VkDeviceSize upload_staging_head;
    bool upload_recording;
    bool upload_pending;
    bool upload_failed;
    bool explicit_upload_batch;
    uint32_t smoke_writes; // Runtime volumes in low 16 bits, masks in high 16.

    // Device-local slab allocator (map textures & static buffers)
    DeyeVkMemSlab map_slabs[DEYE_VK_MAX_SLABS];
    uint32_t map_slab_count;
    DeyeVkMemSlab persist_slabs[DEYE_VK_MAX_SLABS];
    uint32_t persist_slab_count;

    // Persistent host-cached readback buffer (for deye_m3_readback_bgra8)
    DeyeVkBuffer readback_buf;

    // Target dimensions & quality
    uint32_t target_w;
    uint32_t target_h;
    uint32_t target_quality;
    uint32_t max_tex_dim;
    float pov_flash_alpha;
    float pov_scope_amount;
    float pov_scope_zoom_blur;

    // 3-slot BGRA8_SRGB output ring (exportable via DMABUF / Win32 NT HANDLE)
    DeyeVkImage output_ring[DEYE_M3_OUTPUT_RING_SIZE];

    // Frame graph render targets
    DeyeVkImage hdr_msaa;
    DeyeVkImage sky_depth_msaa;
    DeyeVkImage sky_bg;
    DeyeVkImage msaa_depth;
    DeyeVkImage msaa_normal;
    DeyeVkImage resolved_depth;
    DeyeVkImage resolved_normal;
    DeyeVkImage ao_raw;
    DeyeVkImage ao_denoised;
    DeyeVkImage scene_resolved;
    DeyeVkImage scene_copy;
    DeyeVkImage hdr_post;
    DeyeVkImage smoke_depth;
    DeyeVkImage moving_shadow_depth;
    uint32_t moving_shadow_size;

    // Post-processing targets (64x36 + 1x1 + 4-level bloom pyramid)
    DeyeVkImage post_luma;
    DeyeVkImage post_exposure;
    DeyeVkImage bloom_level[4];
    DeyeVkImage bloom_scratch[4];
    uint32_t bloom_w[4];
    uint32_t bloom_h[4];

    // Default fallback images & dummy buffers (guarantee zero null descriptors)
    DeyeVkImage def_white_2d;
    DeyeVkImage def_black_2d;
    DeyeVkImage def_flat_normal_2d;
    DeyeVkImage def_noise_2d;
    DeyeVkImage def_palette_2d;
    DeyeVkImage def_cube;
    DeyeVkImage def_cube_array;
    DeyeVkImage def_vol_3d;
    DeyeVkImage def_lut_3d;
    DeyeVkImage def_smoke_noise_3d;

    DeyeVkBuffer dummy_ssbo;

    // Resident map GPU buffers
    DeyeVkBuffer geom_buf;
    DeyeVkBuffer slots_buf;
    DeyeVkBuffer materials_buf;
    DeyeVkBuffer probe_vols_buf;
    DeyeVkBuffer env_maps_buf;
    DeyeVkBuffer indoor_lights_buf;
    DeyeVkBuffer slot_lists_buf;
    DeyeM3DrawBatch *batches;
    size_t batch_count;

    // Bindless descriptor pool & Set 0
    VkDescriptorPool bindless_pool;
    VkDescriptorSet bindless_set;
    DeyeVkImage *tex2d_slots;
    uint32_t tex2d_capacity;
    bool tex2d_dirty;
    DeyeVkImage *shared_tex_slots;
    uint32_t shared_tex_capacity;

    DeyeVkImage parallax_cubes[DEYE_VK_MAX_PARALLAX_CUBES];
    bool parallax_dirty;

    // Map / shared textures
    DeyeVkImage sky_cube;
    DeyeVkImage env_cube_array;
    DeyeVkImage probe_irradiance_3d;
    DeyeVkImage probe_shadows_3d;
    DeyeVkImage lut_3d;
    DeyeVkImage smoke_noise_3d;
    DeyeVkImage fire_noise_2d;
    DeyeVkImage fire_palette_2d;
    DeyeVkImage flipbooks[DEYE_VK_MAX_FLIPBOOKS];
    DeyeVkImage smoke_volumes[DEYE_VK_MAX_SMOKE_SLOTS];
    DeyeVkImage smoke_masks[DEYE_VK_MAX_SMOKE_SLOTS];

    // Uploaded skinned & rigid meshes
    DeyeVkMesh skinned_meshes[DEYE_VK_MAX_MESHES];
    DeyeVkMesh prop_meshes[DEYE_VK_MAX_MESHES];

    // Pre-bucketed per-frame draw indices (reused across frames, zero alloc)
    uint32_t *stage_buckets[DEYE_VK_NUM_STAGES];
    size_t stage_bucket_count[DEYE_VK_NUM_STAGES];
    size_t stage_bucket_cap[DEYE_VK_NUM_STAGES];
    uint32_t *sky_buckets[4];
    size_t sky_bucket_count[4];
    size_t sky_bucket_cap[4];

    // Host-side per-frame staged slice storage (for Blood FFI deye_m3_stage_*)
    uint32_t *stage_vis_batches;       size_t stage_vis_batch_count;     size_t stage_vis_batch_cap;
    uint32_t *stage_vis_sky_batches;   size_t stage_vis_sky_batch_count; size_t stage_vis_sky_batch_cap;
    DeyeM3PlayerInstance *stage_players; size_t stage_player_count;      size_t stage_player_cap;
    float *stage_bones;                size_t stage_bone_count;          size_t stage_bone_cap;
    DeyeM3PropInstance *stage_props;   size_t stage_prop_count;          size_t stage_prop_cap;
    DeyeM3TrailVertex *stage_trails;   size_t stage_trail_count;         size_t stage_trail_cap;
    DeyeM3TrailVertex *stage_trails_dt;size_t stage_trails_dt_count;     size_t stage_trails_dt_cap;
    DeyeM3TrailVertex *stage_xray;     size_t stage_xray_count;          size_t stage_xray_cap;
    DeyeM3GlowInstance *stage_glows;   size_t stage_glow_count;          size_t stage_glow_cap;
    DeyeM3GlowInstance *stage_cues;    size_t stage_cue_count;           size_t stage_cue_cap;
    DeyeM3FirePatch *stage_patches;    size_t stage_patch_count;         size_t stage_patch_cap;
    DeyeM3FireSprite *stage_sprites;   size_t stage_sprite_count;        size_t stage_sprite_cap;

    // Telemetry
    double last_cpu_encode_ms;
    double last_gpu_ms;
} DeyeVkContext;

// A failed submission can invalidate a volume ID already cached by Blood.
static inline VkImageView deye_vk_smoke_view(const DeyeVkContext *ctx, uint32_t id) {
    if (id < DEYE_VK_MAX_SMOKE_SLOTS && ctx->smoke_volumes[id].view) return ctx->smoke_volumes[id].view;
    return ctx->smoke_volumes[0].view ? ctx->smoke_volumes[0].view : ctx->def_vol_3d.view;
}

// Internal cross-file helpers (vk_context.c <-> vk_upload.c <-> vk_passes.c).
DeyeVkContext *deye_vk_lookup(uint64_t host);
double         deye_vk_now_ms(void);
VkFormat       deye_vk_pixel_format(uint32_t fmt);
bool           deye_vk_format_is_bc(uint32_t fmt);
uint32_t       deye_vk_bytes_per_row_default(uint32_t fmt, uint32_t width);
uint32_t       deye_vk_quality_shader_flags(uint32_t quality);
uint32_t       deye_vk_find_memory_type(const DeyeVkDevice *d, uint32_t type_bits,
                                        VkMemoryPropertyFlags req, VkMemoryPropertyFlags pref);

bool deye_vk_alloc_buffer(DeyeVkContext *ctx, VkDeviceSize size, VkBufferUsageFlags usage,
                          VkMemoryPropertyFlags mem_req, VkMemoryPropertyFlags mem_pref,
                          bool persistent_slab, bool dedicated, DeyeVkBuffer *out);
void deye_vk_destroy_buffer(DeyeVkDevice *d, DeyeVkBuffer *b);

bool deye_vk_alloc_image(DeyeVkContext *ctx, const VkImageCreateInfo *ci, VkImageViewType view_type,
                         VkImageAspectFlags aspect, bool persistent_slab, bool dedicated,
                         bool exportable, DeyeVkImage *out);
void deye_vk_destroy_image(DeyeVkDevice *d, DeyeVkImage *img);

void deye_vk_transition_image(const DeyeVkDispatch *vk, VkCommandBuffer cmd, DeyeVkImage *img,
                              VkImageLayout new_layout, VkPipelineStageFlags2 dst_stage,
                              VkAccessFlags2 dst_access);

bool deye_vk_ensure_targets(DeyeVkContext *ctx, uint32_t w, uint32_t h, uint32_t quality,
                            bool need_skybox, bool need_shadow);
bool deye_vk_make_defaults(DeyeVkContext *ctx);
bool deye_vk_flush_uploads(DeyeVkContext *ctx, bool wait_for_completion);
void deye_vk_discard_smoke(DeyeVkContext *ctx);
bool deye_vk_sync_bindless_descriptors(DeyeVkContext *ctx);

void *deye_vk_arena_alloc(DeyeVkContext *ctx, uint32_t slot, VkDeviceSize size,
                          VkDeviceSize *out_offset, VkBuffer *out_buf);
VkDescriptorSet deye_vk_alloc_frame_set(DeyeVkContext *ctx, uint32_t slot, VkDescriptorSetLayout layout);

#endif // DEYE_VK_INTERNAL

#endif // DEADEYE_VK_TYPES_H

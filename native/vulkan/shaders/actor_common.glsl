// Deadeye Vulkan 1.3 — Actor, Viewmodel, Prop, Trail, Glow & Fire Shared Structs (Set 1).

struct ThrowFrame {
    mat4 view_proj;
    mat4 view;
    mat4 projection;
    vec4 eye;
    vec4 sun;
    vec4 screen;
    vec4 flip;
    vec4 grid;
    vec4 grid2;
    vec4 grid3;
    vec4 grid4;
    vec4 floor_params;
};

struct SkinnedVert {
    vec4 pos_u;
    vec4 normal_v;
    uvec4 bones;
    vec4 weights;
};

// Scalar layout guarantees exact 32-byte stride matching DeyeM3PropVertex.
struct PropVert {
    float px, py, pz;
    float nx, ny, nz;
    float u, v;
};

struct PlayerInst {
    vec4 origin;
    vec4 lighting;
    vec4 ankles[2];
    LocalLight local_light;
    uint mesh_id;
    uint texture_id;
    uint bone_offset;
    uint cast_shadow;
};

struct PropInst {
    mat4 model;
    uint mesh_id;
    uint texture_id;
    uint cast_shadow;
    uint _pad;
};

struct ReflectionProbe {
    mat4 to_local;
    vec4 min_slice;
    vec4 max_weight;
};

struct VmParams {
    mat4 from_eye;
    vec4 wide;
    vec4 sky_tint;
    vec4 sky_rotation;
    ReflectionProbe probes[2];
    LocalLight local_light;
};

struct Finish {
    uvec4 options;
    vec4 properties;
    vec4 placement;
    vec4 palette[8];
    uvec4 indices;
    vec4 fabric[4];
    vec4 fabric_uv[4];
};

struct TrailVert {
    vec4 pos_p0;
    vec4 normal_p1;
    vec4 color;
};

struct GlowInst {
    vec4 centre;
    vec4 color;
};

struct FireSprite {
    vec4 pos;
    vec4 shape;
    vec4 look;
    vec4 colour;
    vec4 tone;
    vec4 book;
};

struct FirePatch {
    vec4 pos;
    vec4 normal;
    vec4 patch_data;
};

vec2 quad_corner(uint k) {
    const vec2 c[6] = vec2[6](vec2(-1,-1), vec2(1,-1), vec2(1,1), vec2(-1,-1), vec2(1,1), vec2(-1,1));
    return c[k];
}

float throw_scene_dist(ThrowFrame tf, float d) {
    float near_m = tf.screen.z, far_m = tf.screen.w;
    return near_m * far_m / max(d * (far_m - near_m) + near_m, 1e-6) / INCH;
}

float tex_depth_at(texture2D t, vec4 clip) {
    ivec2 sz = textureSize(sampler2D(t, u_samplers[3]), 0);
    ivec2 px = clamp(ivec2(clip.xy), ivec2(0), sz - 1);
    return texelFetch(sampler2D(t, u_samplers[3]), px, 0).r;
}

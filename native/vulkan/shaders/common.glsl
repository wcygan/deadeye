// Deadeye Vulkan 1.3 — GLSL 4.60 Common Structs, Bindless Set 0, PBR BRDF,
// Lightmaps, Probes, Parallax Indoor Cubemaps, Indoor Direct Lights, Fog, Model Light.
// Matches native/metal/m3_shaders_common.h math 1:1.

#extension GL_EXT_nonuniform_qualifier : require

const uint NONE = 0xffffffffu;
const float PI = 3.14159265;
const float HALF_PI = 1.57079633;
const vec3 LUMA = vec3(0.2125, 0.7154, 0.0721);
const float DIRECTION_MAX_XY = 0.99619;
const float INCH = 0.0254;

const uint Q_AO = 1u << 0u;
const uint Q_AO_MULTI_BOUNCE = 1u << 1u;
const uint Q_SPECULAR_AO = 1u << 2u;
const uint Q_FOLIAGE_SSS = 1u << 3u;
const uint Q_WETNESS = 1u << 4u;
const uint Q_WATER = 1u << 5u;
const uint Q_GLASS = 1u << 6u;
const uint Q_A2C = 1u << 7u;
const uint Q_PARALLAX = 1u << 8u;
const uint Q_INDOOR_CUBEMAPS = 1u << 9u;
const uint Q_INDOOR_LIGHTS = 1u << 10u;
const uint Q_DETAIL_TEX = 1u << 11u;

const uint MODEL_TINT_1 = 1u;
const uint NEW_BLENDING = 8u;
const uint UV2_1 = 16u;
const uint RGB_NORMAL_1 = 128u;
const uint ADDITIVE = 1024u;
const uint MASK_1 = 2048u;
const uint DOUBLE_SIDED = 16384u;
const uint MAT_FOLIAGE = 32768u;
const uint MAT_WATER = 65536u;
const uint MAT_GLASS = 131072u;
const uint ENV_WETNESS = 1u << 18u;
const uint COMPLEX_METAL_COLOR_A = 1u << 19u;
const uint COMPLEX_METAL_TEX_G = 1u << 20u;
const uint COMPLEX_SELF_ILLUM = 1u << 21u;
const uint COMPLEX_SELF_ILLUM_MONO = 1u << 22u;
const uint COMPLEX_TINT_MASK = 1u << 23u;
const uint COMPLEX_SPEC_DIRECT = 1u << 24u;
const uint COMPLEX_SPEC_INDIRECT = 1u << 25u;
const uint COMPLEX_DETAIL_MONO = 1u << 26u;
const uint COMPLEX_UV2_SELF_ILLUM = 1u << 27u;
const uint COMPLEX_UV2_TINT_MASK = 1u << 28u;
const uint COMPLEX_UV2_DETAIL = 1u << 29u;
const uint COMPLEX_UV2_DETAIL_MASK = 1u << 30u;
const uint COMPLEX_VLG_SRGB_OVERLAY = 1u << 31u;

const uint LIGHT_RENDER_DIFFUSE = 1u << 0u;
const uint LIGHT_RENDER_SPECULAR = 1u << 1u;
const uint LIGHT_SPOT_CONE = 1u << 2u;
const uint LIGHT_BARN_ORTHO = 1u << 3u;

// Set 0: Global Bindless Descriptor Set
layout(set = 0, binding = 0) uniform texture2D u_tex2d[];
layout(set = 0, binding = 1) uniform textureCube u_parallax_cubes[];
layout(set = 0, binding = 2) uniform sampler u_samplers[5];       // 0..2: aniso4/8/16, 3: clamp, 4: repeat
layout(set = 0, binding = 3) uniform samplerShadow u_shadow_sampler;

layout(push_constant) uniform PushConst {
    uint u0;
    uint u1;
    float f0;
    float f1;
} pc;

struct Frame {
    mat4 view_proj;
    mat4 moving_shadow;
    mat4 inverse_view_proj;
    mat4 view;
    vec4 eye;
    vec4 sun_dir;
    vec4 sun_color;
    uvec4 lightmaps;
    vec4 sky;
    vec4 sky_info;
    vec4 fog_gradient;
    vec4 fog_gradient_exp;
    vec4 fog_gradient_color;
    vec4 fog_cube;
    vec4 fog_cube_height;
    vec4 fog_cube_color;
    vec4 screen;
    vec4 shadow_mask;
    vec4 probe_info;
    uvec4 quality_flags;
    uvec4 point_meta;
    vec4 points[8];
    vec4 point_colors[8];
    vec4 point_falloffs[8];
};

struct ProbeVolume {
    mat4 to_local;
    vec4 atlas_scale;
    vec4 atlas_offset;
    vec4 border_min;
    vec4 border_max;
    vec4 inverse_edge;
    vec4 bounds_extend;
};

struct EnvMapVolume {
    mat4 to_local;
    vec4 box_mins;
    vec4 box_maxs;
    vec4 proj_mins;
    vec4 proj_maxs;
    vec4 inv_edge;
    vec4 normalization_sh;
    uvec4 env_info;
};

struct IndoorLight {
    vec4 pos_range;
    vec4 color_skirt;
    vec4 dir_param;
    vec4 right_param;
    vec4 shape;
    vec4 extra;
    uvec4 light_info;
};

struct Slot {
    mat4 world;
    vec4 normal_c0;
    vec4 normal_c1;
    vec4 normal_c2;
    uint positions;
    uint uv0;
    uint uv1;
    uint lightmap;
    uint frames;
    uint colors;
    uint paint;
    uint material;
    uint probe_offset;
    uint probe_count;
    uint uv_flags;
    uint _pad1;
    vec4 uv0_xform;
    vec4 uv1_xform;
    uint env_offset;
    uint env_count;
    uint light_offset;
    uint light_count;
};

struct Material {
    uvec4 tex0;
    uvec4 tex1;
    uvec4 tex2;
    uvec4 info;
    vec4 factor;
    vec4 tint;
    vec4 tint2;
    vec4 uv[6];
    vec4 adjust[9];
    vec4 tint_adjust[9];
    vec4 layer_a[3];
    vec4 layer_b[3];
    vec4 layer_c[3];
    vec4 fade;
    vec4 fresnel;
    vec4 effects;
    vec4 masks[3];
    vec4 facing[2];
    vec4 facing_range;
    uvec4 tex3;
    uvec4 tex4;
    vec4 pbr;
    vec4 emissive;
    vec4 emissive2;
    vec4 parallax_blur;
};

struct Uv {
    vec2 uv;
    vec2 dx;
    vec2 dy;
};

struct LightLocation {
    vec4 ambient;
    vec4 shadow;
};

struct LocalLight {
    vec4 sun;
    vec4 mask;
    LightLocation locations[4];
};

struct Incident {
    vec3 ambient;
    vec3 sun;
};

struct ProbeSample {
    vec3 irradiance;
    vec4 shadows;
    float coverage;
};

struct EnvSample {
    vec3 radiance;
    float coverage;
};

struct DirectResult {
    vec3 diffuse;
    vec3 specular;
};

float min3(vec3 v) { return min(v.x, min(v.y, v.z)); }

vec3 linear_to_srgb_vec(vec3 c) {
    vec3 lo = c * 12.92;
    vec3 hi = 1.055 * pow(max(c, vec3(1e-6)), vec3(1.0 / 2.4)) - 0.055;
    return mix(hi, lo, lessThanEqual(c, vec3(0.0031308)));
}

vec3 srgb_to_linear_vec(vec3 c) {
    vec3 lo = c / 12.92;
    vec3 hi = pow(max((c + 0.055) / 1.055, vec3(1e-6)), vec3(2.4));
    return mix(hi, lo, lessThanEqual(c, vec3(0.04045)));
}

vec4 sample_tex(uint sampler_idx, uint t, Uv at, vec4 def_val) {
    if (t == NONE) return def_val;
    return textureGrad(sampler2D(u_tex2d[nonuniformEXT(t)], u_samplers[sampler_idx]), at.uv, at.dx, at.dy);
}

vec4 sample_tex_bias(uint sampler_idx, uint t, Uv at, float mip_bias, vec4 def_val) {
    if (t == NONE) return def_val;
    float sc = exp2(clamp(mip_bias, 0.0, 8.0));
    return textureGrad(sampler2D(u_tex2d[nonuniformEXT(t)], u_samplers[sampler_idx]), at.uv, at.dx * sc, at.dy * sc);
}

Uv pick_uv(Uv a, Uv b, bool use_b) { return use_b ? b : a; }

vec2 oct_wrap(vec2 v) {
    vec2 s = vec2(v.x >= 0.0 ? 1.0 : -1.0, v.y >= 0.0 ? 1.0 : -1.0);
    return (vec2(1.0) - abs(v.yx)) * s;
}

vec2 oct_encode(vec3 n_in) {
    float l1 = abs(n_in.x) + abs(n_in.y) + abs(n_in.z);
    vec3 n = n_in / max(l1, 1e-6);
    vec2 p = n.xy;
    if (n.z < 0.0) p = oct_wrap(p);
    return p * 0.5 + 0.5;
}

vec3 oct_decode(vec2 e) {
    vec2 f = e * 2.0 - 1.0;
    vec3 n = vec3(f.x, f.y, 1.0 - abs(f.x) - abs(f.y));
    float t = clamp(-n.z, 0.0, 1.0);
    n.x += (n.x >= 0.0 ? -t : t);
    n.y += (n.y >= 0.0 ? -t : t);
    return normalize(n);
}

float linear_depth_m(Frame frame, float rev_depth) {
    float near_m = frame.screen.z;
    float far_m = frame.screen.w;
    return (near_m * far_m) / max(near_m + rev_depth * (far_m - near_m), 1e-6);
}

vec3 source_direction(vec3 d) { return vec3(d.z, d.x, d.y); }

vec3 sky_direction(Frame frame, vec3 d) {
    vec3 src = source_direction(d);
    float c = frame.probe_info.y;
    float s = frame.probe_info.z;
    return vec3(c * src.x + s * src.y, -s * src.x + c * src.y, src.z);
}

vec3 sky_at(Frame frame, textureCube sky_cube, vec3 d, float lod) {
    return textureLod(samplerCube(sky_cube, u_samplers[3]), sky_direction(frame, d), lod).rgb * frame.sky.rgb;
}

vec4 compute_fog(Frame frame, textureCube sky_cube, vec3 world) {
    vec3 rel = world - frame.eye.xyz;
    float dist = length(rel);
    vec3 color = vec3(0.0);
    float keep = 1.0;
    vec4 g = frame.fog_gradient;
    if (frame.fog_gradient_color.a > 0.0) {
        vec2 c = pow(clamp(vec2(dist, world.y) * g.zw + g.xy, vec2(0.0001), vec2(1.0)), frame.fog_gradient_exp.xy);
        float f = c.x * c.y * frame.fog_gradient_color.a;
        color = mix(color, frame.fog_gradient_color.rgb, f);
        keep *= 1.0 - f;
    }
    vec4 cube = frame.fog_cube;
    vec4 height = frame.fog_cube_height;
    if (frame.fog_cube_color.y > 0.0 && frame.sky_info.x > 0.5) {
        float x = pow(max(dist * cube.y + cube.x, 0.0001), cube.w);
        float y = pow(max(world.y * height.y + height.x, 0.0001), height.z);
        float blend = clamp(x, 0.0, 1.0) * clamp(y, 0.0, 1.0);
        float lod = clamp(1.0 - blend * cube.z, 0.0, 1.0) * height.w;
        float f = blend * frame.fog_cube_color.y;
        vec3 sky = textureLod(samplerCube(sky_cube, u_samplers[3]), sky_direction(frame, rel / max(dist, 0.0001)), lod).rgb * frame.fog_cube_color.x;
        color = mix(color, sky, f);
        keep *= 1.0 - f;
    }
    if (keep >= 1.0) return vec4(0.0);
    return vec4(color / (1.0 - keep), 1.0 - keep);
}

vec3 fogged(Frame frame, textureCube sky_cube, vec3 c, vec3 world) {
    vec4 f = compute_fog(frame, sky_cube, world);
    return mix(c, f.rgb, f.a);
}

float contrast_brightness(float value, float contrast, float brightness) {
    return clamp(((value - 0.5) * contrast + 0.5) * brightness, 0.0, 1.0);
}

vec3 colorize(vec3 albedo, vec3 tint, float amount) {
    vec3 tint_norm = normalize(max(tint, vec3(0.001)));
    float luma = dot(albedo, LUMA);
    float tinted = min(luma / dot(tint_norm, LUMA), 3.0 * luma * max(max(tint.r, tint.g), tint.b));
    return clamp(mix(albedo, tint_norm * tinted, amount), vec3(0.0), vec3(1.0));
}

vec3 hemi_oct(vec2 e) {
    vec2 t = vec2(e.x + e.y - 1.003922, e.x - e.y);
    vec3 n = normalize(vec3(t, 1.0 - abs(t.x) - abs(t.y)));
    return vec3(n.x, -n.y, n.z);
}

vec3 decode_normal(vec4 texel, bool rgb, float contrast) {
    vec3 n = rgb ? normalize(texel.xyz * 2.0 - 1.0) : hemi_oct(texel.xy);
    return normalize(mix(vec3(0.0, 0.0, 1.0), n, contrast));
}

vec3 probe_ambient_cube(texture3D probe_irr, vec3 coords, vec3 normal) {
    vec3 offsets = mix(vec3(0.0, 1.0, 2.0), vec3(3.0, 4.0, 5.0), lessThan(normal, vec3(0.0))) / 6.0;
    vec3 sq = normal * normal;
    vec3 sum = textureLod(sampler3D(probe_irr, u_samplers[3]), coords + vec3(0.0, 0.0, offsets.x), 0.0).rgb * sq.x;
    sum += textureLod(sampler3D(probe_irr, u_samplers[3]), coords + vec3(0.0, 0.0, offsets.y), 0.0).rgb * sq.y;
    sum += textureLod(sampler3D(probe_irr, u_samplers[3]), coords + vec3(0.0, 0.0, offsets.z), 0.0).rgb * sq.z;
    return sum;
}

vec4 shadow_bicubic(uint t, vec2 uv, float size) {
    vec2 texel = uv * size - 0.5;
    vec2 base = floor(texel);
    vec2 f = texel - base;
    vec2 f2 = f * f;
    vec2 f3 = f2 * f;
    vec2 w0 = (-f3 + 3.0 * f2 - 3.0 * f + 1.0) / 6.0;
    vec2 w1 = (3.0 * f3 - 6.0 * f2 + 4.0) / 6.0;
    vec2 w2 = (-3.0 * f3 + 3.0 * f2 + 3.0 * f + 1.0) / 6.0;
    vec2 w3 = f3 / 6.0;
    vec2 weight0 = w0 + w1;
    vec2 weight1 = w2 + w3;
    vec2 uv0 = (base + w1 / weight0 - 1.5) / size;
    vec2 uv1 = (base + w3 / weight1 + 0.5) / size;
    vec4 s = textureLod(sampler2D(u_tex2d[nonuniformEXT(t)], u_samplers[3]), vec2(uv0.x, uv0.y), 0.0) * weight0.x * weight0.y;
    s += textureLod(sampler2D(u_tex2d[nonuniformEXT(t)], u_samplers[3]), vec2(uv1.x, uv0.y), 0.0) * weight1.x * weight0.y;
    s += textureLod(sampler2D(u_tex2d[nonuniformEXT(t)], u_samplers[3]), vec2(uv0.x, uv1.y), 0.0) * weight0.x * weight1.y;
    s += textureLod(sampler2D(u_tex2d[nonuniformEXT(t)], u_samplers[3]), vec2(uv1.x, uv1.y), 0.0) * weight1.x * weight1.y;
    return s;
}

vec3 lightmap_shading(vec3 irradiance, vec3 direction, vec3 normal_ts) {
    vec2 xy = direction.xy * 2.0 - 1.0;
    xy *= DIRECTION_MAX_XY / max(DIRECTION_MAX_XY, length(xy));
    vec3 lgt = vec3(xy, sqrt(max(1.0 - dot(xy, xy), 0.0)));
    vec3 non_dir = irradiance * clamp(direction.z, 0.0, 1.0);
    float n_dot_l = max(dot(lgt, normal_ts), 0.0);
    return n_dot_l * (irradiance - non_dir) / lgt.z + non_dir;
}

float d_ggx(float n_dot_h, float alpha) {
    float a = n_dot_h * alpha;
    float k = min(alpha / (1.0 - n_dot_h * n_dot_h + a * a), 453.5);
    return k * k;
}

float vis_schlick(float n_dot_l, float n_dot_v, float roughness) {
    float k = (roughness + 1.0) * (roughness + 1.0) / 8.0;
    return 1.0 / (4.0 * max((n_dot_l * (1.0 - k) + k) * (n_dot_v * (1.0 - k) + k), 0.0001));
}

vec3 env_brdf(vec3 f0, float roughness, float n_dot_v) {
    vec4 c0 = vec4(-1.0, -0.0275, -0.572, 0.022);
    vec4 c1 = vec4(1.0, 0.0425, 1.04, -0.04);
    vec4 r = roughness * c0 + c1;
    float a004 = min(r.x * r.x, exp2(-9.28 * n_dot_v)) * r.x + r.y;
    vec2 ab = vec2(-1.04, 1.04) * a004 + r.zw;
    return f0 * ab.x + ab.y;
}

vec3 multi_bounce_ao(float ao, vec3 albedo) {
    vec3 a = 2.0404 * albedo - 0.3324;
    vec3 b = -4.7951 * albedo + 0.6417;
    vec3 c = 2.7552 * albedo + 0.6903;
    return max(vec3(ao), ((ao * a + b) * ao + c) * ao);
}

float specular_occlusion(float n_dot_v, float ao, float roughness) {
    return clamp(pow(max(n_dot_v + ao, 1e-6), exp2(-16.0 * roughness - 1.0)) - 1.0 + ao, 0.0, 1.0);
}

vec3 evaluate_throw_point_light(Frame frame, vec3 world, vec3 n) {
    uint count = min(frame.point_meta.x, 8u);
    if (count == 0u) return vec3(0.0);
    vec3 acc = vec3(0.0);
    for (uint i = 0u; i < count; i++) {
        vec4 pt = frame.points[i];
        if (pt.w <= 0.0) continue;
        vec4 col = frame.point_colors[i];
        vec4 fall = frame.point_falloffs[i];
        vec3 to_l = pt.xyz - world;
        float dist_m = length(to_l);
        float d = dist_m / max(fall.y, 1e-6);
        if (col.w > 0.0 && d >= col.w) continue;
        float falloff = 1.0 / max(pow(max(d, 1e-6), fall.x), 0.01);
        if (col.w > 0.0) {
            float edge = clamp(1.0 - pow(d / col.w, 4.0), 0.0, 1.0);
            falloff *= edge * edge;
        }
        vec3 l_dir = to_l / max(dist_m, 1e-6);
        acc += col.rgb * (pt.w * falloff * max(dot(n, l_dir), 0.0) * 0.318309886);
    }
    return acc;
}

Incident model_light(LocalLight p, vec3 n, vec3 fill, vec3 fallback_sun, float unblocked,
                     texture3D atlas, texture3D shadows) {
    vec3 offsets = mix(vec3(0.0, 1.0, 2.0), vec3(3.0, 4.0, 5.0), lessThan(n, vec3(0.0))) / 6.0;
    vec3 sq = n * n;
    float coverage = 0.0;
    vec3 indirect = vec3(0.0);
    vec4 baked = vec4(0.0);
    bool has_mask = any(notEqual(p.mask, vec4(0.0)));
    for (uint i = 0u; i < 4u; i++) {
        LightLocation at = p.locations[i];
        float weight = at.ambient.w;
        if (weight <= 0.0) break;
        vec3 uv = at.ambient.xyz;
        vec3 x = textureLod(sampler3D(atlas, u_samplers[3]), uv + vec3(0.0, 0.0, offsets.x), 0.0).rgb;
        vec3 y = textureLod(sampler3D(atlas, u_samplers[3]), uv + vec3(0.0, 0.0, offsets.y), 0.0).rgb;
        vec3 z = textureLod(sampler3D(atlas, u_samplers[3]), uv + vec3(0.0, 0.0, offsets.z), 0.0).rgb;
        indirect += (x * sq.x + y * sq.y + z * sq.z) * weight;
        if (has_mask) baked += textureLod(sampler3D(shadows, u_samplers[3]), at.shadow.xyz, 0.0) * weight;
        coverage += weight;
    }
    float remaining = max(1.0 - coverage, 0.0);
    float visibility = unblocked;
    if (has_mask && coverage > 0.0) {
        visibility = clamp(1.0 - dot(baked / coverage, p.mask), 0.0, 1.0);
    }
    vec3 sun = (p.sun.w > 0.0) ? p.sun.rgb : (fallback_sun * remaining);
    return Incident(indirect + fill * remaining, sun * visibility);
}

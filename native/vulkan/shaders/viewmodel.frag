#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 4, std140) uniform VmParamsBlock { VmParams vp; };
layout(set = 1, binding = 5, std140) uniform FinishBlock { Finish fin; };
layout(set = 1, binding = 6) uniform texture2D u_model_tex;
layout(set = 1, binding = 8) uniform texture2D u_extra[9]; // pattern, masks, ao, diffuse, normal, wear, detail, finish_mask, textile_ids
layout(set = 1, binding = 10) uniform textureCube u_vm_sky;
layout(set = 1, binding = 11) uniform textureCubeArray u_vm_rooms;
layout(set = 1, binding = 12) uniform texture3D u_vm_irr;
layout(set = 1, binding = 13) uniform texture3D u_vm_sh;

layout(location = 0) in vec3 v_normal;
layout(location = 1) in vec2 v_uv;
layout(location = 2) in vec3 v_world;
layout(location = 0) out vec4 out_color;

vec3 vm_reflected_light(vec3 world, vec3 dir, float rough) {
    vec3 total = vec3(0.0);
    float remain = 1.0;
    float room_mips = float(max(textureQueryLevels(samplerCubeArray(u_vm_rooms, u_samplers[3])), 1) - 1);
    for (uint i = 0u; i < 2u; i++) {
        ReflectionProbe pr = vp.probes[i];
        float w = pr.max_weight.w;
        if (w <= 0.0) break;
        vec3 ray = normalize((pr.to_local * vec4(dir, 0.0)).xyz);
        vec3 lo = pr.min_slice.xyz, hi = pr.max_weight.xyz;
        if (all(greaterThan(hi, lo))) {
            vec3 p = (pr.to_local * vec4(world, 1.0)).xyz;
            vec3 safe = mix(ray, vec3(1e-6), lessThan(abs(ray), vec3(1e-6)));
            vec3 edge = max((lo - p) / safe, (hi - p) / safe);
            vec3 hit = p + ray * abs(min(edge.x, min(edge.y, edge.z)));
            if (dot(hit, hit) > 1e-6) ray = mix(normalize(hit), ray, rough * rough);
        }
        float mip = rough * room_mips;
        total += w * textureLod(samplerCubeArray(u_vm_rooms, u_samplers[3]), vec4(ray, pr.min_slice.w), mip).rgb;
        remain -= w;
    }
    if (remain > 0.001) {
        float c = vp.sky_rotation.x, s = vp.sky_rotation.y;
        vec3 uvw = vec3(c * dir.x + s * dir.y, -s * dir.x + c * dir.y, dir.z);
        vec3 sky = vec3(0.87, 0.93, 1.0);
        if (vp.sky_tint.w > 0.0) {
            float sky_mips = float(max(textureQueryLevels(samplerCube(u_vm_sky, u_samplers[3])), 1) - 1);
            sky = textureLod(samplerCube(u_vm_sky, u_samplers[3]), uvw, rough * sky_mips).rgb * vp.sky_tint.rgb;
        }
        total += remain * mix(vec3(0.18, 0.15, 0.12), sky, smoothstep(-0.3, 0.13, dir.z));
    }
    return min(total, vec3(8.0));
}

void main() {
    vec2 uv = v_uv;
    uint style = fin.options.x;
    uint layers = fin.options.y;
    bool glove = style >= 16u;
    vec3 base = texture(sampler2D(u_model_tex, u_samplers[4]), uv).rgb;
    if (!glove && (layers & 8u) != 0u) base = texture(sampler2D(u_extra[3], u_samplers[4]), uv).rgb;
    vec3 n = normalize(v_normal);
    if ((layers & 16u) != 0u) {
        vec2 xy = texture(sampler2D(u_extra[4], u_samplers[4]), uv).rg * 2.0 - 1.0;
        vec3 dx = dFdx(v_world), dy = dFdy(v_world);
        vec3 a = cross(dy, n), b = cross(n, dx);
        vec3 t = a * dFdx(uv.x) + b * dFdy(uv.x);
        vec3 s = a * dFdx(uv.y) + b * dFdy(uv.y);
        float inv_l = inversesqrt(max(1e-15, max(dot(t, t), dot(s, s))));
        n = normalize(n + (t * xy.x + s * xy.y) * inv_l * 0.8);
    }
    vec4 pl = fin.placement;
    float scale_y = (style == 17u && fin.properties.y > 0.0) ? fin.properties.y : pl.x;
    vec2 uv0 = (uv - 0.5) * vec2(pl.x, scale_y);
    vec2 pat_uv = cos(pl.y) * uv0 + sin(pl.y) * vec2(-uv0.y, uv0.x) + 0.5 + pl.zw;
    vec4 pat = ((layers & 1u) != 0u) ? texture(sampler2D(u_extra[0], u_samplers[4]), pat_uv) : vec4(1.0);
    vec4 msk = ((layers & 2u) != 0u) ? texture(sampler2D(u_extra[1], u_samplers[4]), uv) : vec4(1.0, 0.0, 0.0, 0.0);
    float ao = 1.0;
    if ((layers & 4u) != 0u) { vec4 cav = texture(sampler2D(u_extra[2], u_samplers[4]), uv); ao = (style == 16u) ? cav.g : cav.r; }
    float rough = (fin.properties.x > 0.0) ? fin.properties.x : 0.54;
    float metal = glove ? 0.0 : fin.properties.y;
    float wear = fin.properties.z;
    vec3 c = base;
    if (style > 0u && !glove) {
        vec3 paint = fin.palette[0].rgb;
        float amount = 1.0;
        if (style == 1u) paint = mix(mix(mix(fin.palette[0].rgb, fin.palette[1].rgb, msk.r), fin.palette[2].rgb, msk.g), fin.palette[3].rgb, msk.b);
        else if (style <= 6u) paint = mix(mix(mix(fin.palette[0].rgb, fin.palette[1].rgb, pat.r), fin.palette[2].rgb, pat.g), fin.palette[3].rgb, pat.b);
        if (style >= 4u && style <= 6u) { amount = msk.r; paint *= 0.84 + 0.45 * pat.a; }
        if (style >= 7u && (layers & 1u) != 0u) {
            paint = pat.rgb;
            if (style == 8u) amount = msk.r;
            if ((layers & 128u) != 0u) metal = max(metal, texture(sampler2D(u_extra[7], u_samplers[4]), uv).r);
        }
        if ((layers & 32u) != 0u) {
            float scr = texture(sampler2D(u_extra[5], u_samplers[4]), uv * 1.7 + pl.zw).r;
            amount *= 1.0 - smoothstep(0.50, 0.80, wear * 0.7 + (1.0 - ao) * 0.45 + scr * 0.38);
        }
        metal *= amount;
        rough = mix(0.68, rough, amount);
        c = mix(base, paint * fin.properties.w, amount);
    } else if (glove && (layers & 64u) != 0u) {
        vec4 weave = texture(sampler2D(u_extra[6], u_samplers[4]), uv * (style == 17u ? 2.4 : fin.palette[0].a));
        c *= (0.70 + 0.58 * weave.r) * fin.properties.w;
        ao *= ao;
        c = mix(c, vec3(0.34, 0.28, 0.23), wear * (1.0 - ao) * 0.9);
    }
    vec3 eye = normalize(tf.eye.xyz - v_world);
    vec3 refl = reflect(-eye, n);
    float fresnel = pow(1.0 - clamp(dot(n, eye), 0.0, 1.0), 4.0);
    float key = max(0.0, dot(n, tf.sun.xyz));
    Incident lgt = model_light(vp.local_light, n, vec3(0.54 + 0.23 * n.z), vec3(tf.sun.w * 0.86), 1.0, u_vm_irr, u_vm_sh);
    vec3 albedo = pow(max(c, vec3(0.0)), vec3(2.2));
    vec3 sky = vm_reflected_light(v_world, refl, rough);
    float spec = pow(max(dot(refl, tf.sun.xyz), 0.0), mix(116.0, 9.0, rough));
    vec3 gloss = mix(vec3(0.035), albedo, metal);
    float diff_k = (style == 4u || style == 8u || style == 10u) ? (1.0 - 0.72 * metal) : 1.0;
    vec3 lit = albedo * diff_k * (lgt.ambient + key * lgt.sun)
             + gloss * (0.22 + 0.78 * (1.0 - rough)) * (sky + (1.8 / 0.86) * spec * lgt.sun)
             + sky * fresnel * (0.08 + 0.18 * metal);
    if (glove) lit = lit * (0.72 + 0.11 * n.z) + vec3(0.005 + 0.062 * fresnel);
    out_color = vec4(lit * (0.20 + 0.80 * ao), 1.0);
}

// Deadeye Vulkan 1.3 — 32^3 Volumetric Smoke Raymarch (Single + Multi-Cloud up to 4 + HE Blasts).
// Matches native/metal/m3_shaders_fx.h math 1:1.

struct CloudUniform {
    vec4 origin;
    vec4 box_min;
    vec4 box_max;
    vec4 tint;
    vec4 blast_meta;
    vec4 blast_pos[4];
    vec4 blast_params[4];
};

layout(set = 1, binding = 0, std140) uniform MultiSmokeUniform {
    mat4 inverse_view_proj;
    mat4 view_proj;
    vec4 eye;
    vec4 right;
    vec4 up;
    vec4 back;
    vec4 union_min;
    vec4 union_max;
    vec4 sun_dir;
    vec4 sun_color;
    vec4 sky_color;
    vec4 screen;
    CloudUniform clouds[4];
} multi;

layout(set = 1, binding = 1) uniform texture2D u_scene_color;
layout(set = 1, binding = 2) uniform texture2D u_scene_depth;
layout(set = 1, binding = 5) uniform texture3D u_ntex;
layout(set = 1, binding = 6) uniform texture3D u_vols[4];
layout(set = 1, binding = 7) uniform texture3D u_masks[4];

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_smoke_depth;

const float SMK_DENSITY = 0.78;
const float SMK_AMBIENT = 0.58;
const float SMK_DIRECT = 0.24;
const float SMK_INTERIOR_DARK = 0.72;
const float SMK_RIM = 0.14;
const float SMK_AO_DIST = 16.0;
const float SMK_AO_STR = 0.06;
const float SMK_BOIL = -0.3;
const float SMK_NOISE_SPD = 1.5;
const float SMK_N_LOW = 3.0;
const float SMK_N_HIGH = 7.0;
const float SMK_S_LOW = 0.5;
const float SMK_S_HIGH = 0.35;
const float SMK_N_OFF = -0.95;
const float SMK_N_MAX = 1.05;
const float SMK_N_NORM = 0.5;
const float SMK_N_NDIR = 0.5;
const float SMK_V_NBLEND = 0.5;
const float SMK_JITTER = 0.45;
const float SMK_Z_COMP = 1.26;

float fx_ign(vec2 p) {
    return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
}

vec2 smk_box_hit(vec3 ro, vec3 rd, vec3 bmin, vec3 bmax) {
    vec3 inv = 1.0 / rd;
    vec3 a = (bmin - ro) * inv, b = (bmax - ro) * inv;
    vec3 lo = min(a, b), hi = max(a, b);
    return vec2(max(max(lo.x, lo.y), lo.z), min(min(hi.x, hi.y), hi.z));
}

float smk_noise(vec3 c) {
    return textureLod(sampler3D(u_ntex, u_samplers[4]), c * 0.07, 0.0).r * SMK_N_MAX * 4.6;
}

vec3 smk_saturate1(vec3 c, float k) {
    float hi = max(c.r, max(c.g, c.b)), lo = min(c.r, min(c.g, c.b));
    if (hi <= 0.0 || hi == lo) return c;
    float s = (hi - lo) / hi;
    float s2 = clamp(s * k, 0.0, 1.0);
    return hi - (hi - c) * (s2 / s);
}

vec3 smk_world_at(mat4 inv_vp, vec2 ndc, float depth) {
    vec4 p = inv_vp * vec4(ndc, depth, 1.0);
    return p.xyz / p.w;
}

vec3 smk_plume_uvw(CloudUniform cl, vec3 uvw) {
    float z_base = (cl.box_min.z - cl.origin.z) / max(cl.origin.w, 1e-4);
    return vec3(uvw.x, uvw.y, z_base + (uvw.z - z_base) * SMK_Z_COMP);
}

float smk_bloom_s(CloudUniform cl) { return (cl.blast_meta.z >= 0.0) ? cl.blast_meta.z : cl.box_min.w; }

vec3 smk_blast(CloudUniform cl, uint ci, vec3 p, vec3 uvw) {
    int count = int(cl.blast_meta.x + 0.5);
    if (count <= 0) return vec3(1.0, 0.0, 0.0);
    vec4 m4 = (cl.blast_meta.y > 0.5) ? textureLod(sampler3D(u_masks[nonuniformEXT(ci)], u_samplers[3]), uvw, 0.0) : vec4(1.0);
    float mult = 1.0, rim = 0.0, flash = 0.0;
    for (int i = 0; i < 4; i++) {
        if (i >= count) break;
        vec4 bp = cl.blast_pos[i]; float dt = bp.w;
        vec4 pr = cl.blast_params[i]; float dur = pr.z;
        if (dt < 0.0 || dt >= dur) continue;
        float exp_v = (i == 0) ? m4.x : ((i == 1) ? m4.y : ((i == 2) ? m4.z : m4.w));
        if (exp_v <= 0.005) continue;
        float r_max = pr.x, feather = max(pr.y, 1.0);
        vec3 delta = p - bp.xyz; float dist = length(delta);
        if (dist > r_max + feather + 55.0) continue;
        float open = smoothstep(0.0, 0.08, dt);
        float close_t = clamp((dt - 0.55) / max(dur - 0.55, 0.1), 0.0, 1.0);
        float close_s = smoothstep(0.0, 1.0, close_t);
        float close = (close_s > 0.0) ? pow(close_s, 1.65) : 0.0;
        float z_bias = clamp((bp.z + 28.0 - p.z) / 92.0, -0.25, 0.55);
        float eff_close = clamp(close + z_bias * smoothstep(0.05, 0.45, close_t) * 0.55, 0.0, 1.0);
        float r_now = r_max * open * (1.0 - eff_close);
        vec3 flow_dir = delta / max(dist, 1.0);
        vec3 nc = p * 0.032 - flow_dir * min(dt, 0.35) * 1.8 + vec3(0.0, 0.0, -dt * 0.50);
        float warp = (clamp(smk_noise(nc), 0.0, 1.0) - 0.5) * mix(16.0, 44.0, eff_close);
        float eff_dist = dist + warp;
        float hole = 1.0 - smoothstep(r_now - feather * 0.35, r_now + feather * 0.65, eff_dist);
        float floor_d = mix(0.0, 1.0, smoothstep(0.78, 1.0, eff_close));
        mult = min(mult, mix(1.0, floor_d, hole * exp_v));
        float rx = (eff_dist - (r_now + 24.0)) / 28.0;
        rim += exp(-rx * rx) * open * (1.0 - smoothstep(0.10, 0.65, dt)) * exp_v;
        if (dt < 0.30) { float ft = 1.0 - smoothstep(0.0, 0.30, dt); flash += ft * ft * exp(-dist / 130.0) * exp_v; }
    }
    return vec3(mult, rim, flash);
}

float smk_cloud_at(CloudUniform cl, uint ci, vec3 p, vec3 uvw) {
    vec3 s_uvw = smk_plume_uvw(cl, uvw);
    if (s_uvw.z < 0.0 || s_uvw.z > 1.0) return 0.0;
    vec4 v = textureLod(sampler3D(u_vols[nonuniformEXT(ci)], u_samplers[3]), s_uvw, 0.0);
    float arr = v.g * (255.0 / 40.0);
    float base = v.r * smoothstep(arr, arr + 0.5, smk_bloom_s(cl));
    if (base <= 0.001 || cl.blast_meta.x < 0.5) return base;
    vec3 b = smk_blast(cl, ci, p, uvw);
    return clamp(base * b.x + base * b.y * 0.14, 0.0, 1.0);
}

void raymarch_smoke(bool is_multi) {
    ivec2 csz = textureSize(sampler2D(u_scene_color, u_samplers[3]), 0);
    ivec2 px = clamp(ivec2(gl_FragCoord.xy), ivec2(0), csz - 1);
    vec3 color = texelFetch(sampler2D(u_scene_color, u_samplers[3]), px, 0).rgb;
    uint cloud_count = is_multi ? min(uint(multi.eye.w + 0.5), 4u) : ((multi.eye.w >= 0.5) ? 1u : 0u);
    if (cloud_count == 0u) {
        out_color = vec4(color, 1.0);
        out_smoke_depth = vec4(0.0);
        return;
    }
    vec2 uv = gl_FragCoord.xy / max(multi.screen.xy, vec2(1.0));
    vec2 ndc = vec2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    vec3 ro = multi.eye.xyz;
    vec3 rd = normalize(smk_world_at(multi.inverse_view_proj, ndc, 0.5) - ro);
    ivec2 dsz = textureSize(sampler2D(u_scene_depth, u_samplers[3]), 0);
    float dz = texelFetch(sampler2D(u_scene_depth, u_samplers[3]), clamp(px, ivec2(0), dsz - 1), 0).r;
    float t_scene = (dz > 0.0) ? distance(smk_world_at(multi.inverse_view_proj, ndc, dz), ro) : 1e20;
    vec2 uhit = smk_box_hit(ro, rd, multi.union_min.xyz, multi.union_max.xyz);
    if (min(uhit.y, t_scene) <= max(uhit.x, 0.0)) {
        out_color = vec4(color, 1.0);
        out_smoke_depth = vec4(0.0);
        return;
    }
    float t0 = 1e20, t1 = 0.0;
    for (uint ci = 0u; ci < cloud_count; ci++) {
        vec2 ch = smk_box_hit(ro, rd, multi.clouds[ci].box_min.xyz, multi.clouds[ci].box_max.xyz);
        float c0 = max(ch.x, 0.0), c1 = min(ch.y, t_scene);
        if (c1 > c0) { t0 = min(t0, c0); t1 = max(t1, c1); }
    }
    if (t1 <= t0) {
        out_color = vec4(color, 1.0);
        out_smoke_depth = vec4(0.0);
        return;
    }
    vec3 right = normalize(multi.right.xyz), up = normalize(multi.up.xyz);
    mat3 view = mat3(right, up, normalize(multi.back.xyz));
    vec3 forward = -view[2];
    float stride = is_multi ? 6.0 : 4.0;
    float step_scale = is_multi ? 1.5 : 1.0;
    int max_steps = is_multi ? 768 : 256;
    float t = max(t0, 4.0) + stride * fract(fx_ign(gl_FragCoord.xy) + multi.sun_dir.w * 0.61803399) * SMK_JITTER;
    vec4 acc = vec4(0.0);
    float sun_sum = 0.0, ao_sum = 0.0, front_depth = 0.0;
    for (int i = 0; i < max_steps; i++) {
        if (t > t1 || acc.a > 0.991) break;
        vec3 p = ro + rd * t;
        float eaten_sum = 0.0, lit_sum = 0.0, wt_sum = 0.0, ao_step = 0.0;
        vec3 col_sum = vec3(0.0);
        bool hit_any = false;
        for (uint ci = 0u; ci < cloud_count; ci++) {
            CloudUniform cl = multi.clouds[ci];
            if (any(lessThan(p, cl.box_min.xyz)) || any(greaterThan(p, cl.box_max.xyz))) continue;
            float sz = max(cl.origin.w, 1e-4);
            vec3 uvw = (p - cl.origin.xyz) / sz;
            vec3 s_uvw = smk_plume_uvw(cl, uvw);
            if (s_uvw.z < 0.0 || s_uvw.z > 1.0) continue;
            vec4 base_v = textureLod(sampler3D(u_vols[nonuniformEXT(ci)], u_samplers[3]), s_uvw, 0.0);
            float arr = base_v.g * (255.0 / 40.0);
            float base_w = base_v.r * smoothstep(arr, arr + 0.5, smk_bloom_s(cl));
            float w = base_w, blast_flash = 0.0;
            if (base_w > 0.001 && cl.blast_meta.x > 0.5) {
                vec3 b = smk_blast(cl, ci, p, uvw);
                w = clamp(base_w * b.x + base_w * b.y * 0.14, 0.0, 1.0);
                blast_flash = b.z;
            }
            if (w <= 0.04) continue;
            float step_w = 0.03 * sz;
            vec3 vol_n = normalize(vec3(
                w - smk_cloud_at(cl, ci, p + right * step_w, uvw + right * 0.03),
                smk_cloud_at(cl, ci, p - up * step_w, uvw - up * 0.03) - w, 0.06));
            float time = cl.box_min.w * SMK_NOISE_SPD, ht = time * 0.5;
            vec3 scroll = vec3(2.0, 2.0, 4.5) * time * 0.1;
            float life = clamp(cl.box_max.w, 1e-4, 1.0);
            float inner = smoothstep(0.0, 0.8, life), outer = smoothstep(0.2, 1.0, life);
            float hold = clamp(cl.box_max.w * 8.0, 0.0, 1.0);
            vec3 centre = cl.origin.xyz + vec3(sz * 0.5);
            vec3 c = s_uvw - 0.5, q = c * 7.0;
            float swirl = time * 0.04 + (0.2 + (sin(q.z * 5.0) + 0.5) * 0.15) * sin(ht + 0.5) * sin(time * 0.187 + 0.5) * 0.2;
            float sw = sin(swirl), cw = cos(swirl);
            vec2 xy = vec2(q.x * cw - q.y * sw, q.x * sw + q.y * cw);
            float wob = time + sin(ht) * 0.02;
            vec2 xz = vec2(xy.x, q.z) + vec2(sin(wob + q.z * 2.7), cos(wob + xy.x * 2.7)) * 0.05;
            vec3 m = vec3(xz.x, xy.y, xz.y + (sin(xz.x * 3.0 + time * 0.35) + sin(xy.y * 2.84 + time * 0.235)) * 0.05);
            vec3 low = m * SMK_N_LOW;
            float n_low = smk_noise(abs(low) - scroll);
            vec3 low_n = normalize(vec3(n_low - smk_noise(abs(low + right * 0.2) - scroll),
                                        n_low - smk_noise(abs(low + up * 0.2) - scroll), 0.8 / SMK_N_LOW));
            vec3 h = q + view * (low_n + vol_n) * pow(max(n_low, 1e-4), 0.1) * SMK_BOIL * 0.2 + vec3(2.0, 2.0, 4.5) * ((n_low - 1.0) * 0.2) * SMK_BOIL * c.z;
            h.x += sin(m.z + time * 0.25) * 0.05;
            vec3 high = h * SMK_N_HIGH;
            float n_high = smk_noise(high);
            vec3 high_n = normalize(vec3(n_high - smk_noise(high + right * 0.2),
                                         n_high - smk_noise(high + up * 0.2), 0.8 / SMK_N_HIGH));
            float far_k = SMK_S_HIGH * dot(rd, forward) * clamp(distance(p, ro) * 0.005, 0.0, 1.0);
            float nv = mix(0.95, clamp(n_low, 0.0, 1.0), SMK_S_LOW) + mix(0.95, clamp(n_high, 0.0, 1.0), far_k) + SMK_N_OFF;
            float d = clamp((w - 0.04) * 1.042, 0.0, 1.0);
            d = clamp(d + (1.0 - clamp(distance(ro, p) * 0.1, 0.0, 1.0)) * d, 0.0, 1.0);
            float d0 = d;
            if (life < 1.0) d0 = (inner == outer) ? (d * life) : (d * (1.0 - smoothstep(outer, inner, clamp(length(vec3(c.xy, c.z * 1.2)), 0.0, 1.0))));
            float eaten = mix(d0 - (1.0 - nv), d0 + nv, d0) * hold;
            vec3 outward = normalize(c + vec3(0.0, 0.0, 1e-4));
            vec3 detail = vec3(low_n.xy * SMK_S_LOW + high_n.xy * mix(0.5, 1.0, clamp(n_low - 0.5, 0.0, 1.0)) * far_k, 0.0);
            vec3 n = view * (mix(outward * view, vol_n, SMK_V_NBLEND) + detail * SMK_N_NORM * mix(1.0, 2.0, clamp((200.0 - distance(p, centre)) * 0.005, 0.0, 1.0)));
            vec3 po = clamp(mix(c * dot(outward, n), normalize(n + vec3(0.0, 0.0, 0.5)) * length(c), vec3(0.2)) + 0.5, vec3(0.03), vec3(0.97));
            vec4 pr = textureLod(sampler3D(u_vols[nonuniformEXT(ci)], u_samplers[3]), mix(s_uvw, po, 0.35), 0.0);
            float mu = dot(mix(outward, n, SMK_N_NDIR), multi.sun_dir.xyz);
            float lit = (pow(clamp(mu * 0.8 + 0.2, 0.0, 1.0), 1.5) + pow(clamp(mu * 1.4 - 0.5, 0.0, 1.0), 3.0)) * smoothstep(0.15, 0.85, pr.a);
            float sky_vis = mix(0.48, 1.0, pr.b);
            vec3 amb = smk_saturate1(sky_vis * (multi.sky_color.rgb + multi.sun_color.rgb * (0.05 * pr.b)), 1.08);
            amb = max(amb, vec3(0.32, 0.33, 0.35));
            amb = normalize(amb + 0.001) * min(length(amb), 2.5);
            float ss = clamp(1.0 - min(0.32, eaten), 0.0, 1.0) * clamp(1.0 - (d0 * 2.4 - eaten) * SMK_INTERIOR_DARK, 0.0, 1.0);
            vec3 amb_term = amb * ss * nv * (0.72 + lit * 0.28) * (0.88 + n.z * 0.38) * SMK_AMBIENT;
            vec3 dir_term = multi.sun_color.rgb * (0.45 * lit) * (0.55 + 0.45 * ss) * SMK_DIRECT;
            vec3 soft_tint = mix(vec3(1.0), cl.tint.rgb, 0.55);
            vec3 col = amb_term * soft_tint + dir_term * mix(soft_tint, vec3(1.0), 0.35);
            if (blast_flash > 0.001) col += vec3(1.4, 0.55, 0.14) * blast_flash * (0.45 + 0.55 * clamp(1.0 - d0, 0.0, 1.0));
            float ao = smoothstep(0.0, 0.2, eaten + 0.3) * clamp((SMK_AO_DIST - max(0.0, t_scene - t)) / SMK_AO_DIST, 0.0, 1.0) * d0 * 2.0 * SMK_AO_STR;
            float ep = max(eaten, 0.0), wt = ep + 1e-4 * w;
            eaten_sum += is_multi ? ep : eaten;
            col_sum += col * wt; lit_sum += lit * wt; wt_sum += wt;
            ao_step = max(ao_step, ao); hit_any = true;
        }
        if (hit_any) {
            vec3 cc = col_sum / max(wt_sum, 1e-6);
            float lc = lit_sum / max(wt_sum, 1e-6);
            float ab = smoothstep(0.0, 0.2 / (SMK_DENSITY * mix(0.5, 2.0, acc.a)), eaten_sum);
            float a = is_multi ? (1.0 - pow(max(1.0 - ab, 0.0), 1.5)) : ab;
            acc += vec4(cc * a, a) * (1.0 - acc.a);
            sun_sum += lc * step_scale;
            ao_sum += ao_step * a * step_scale;
            if (front_depth == 0.0 && acc.a >= 0.42) {
                vec4 clp = multi.view_proj * vec4(p, 1.0);
                if (clp.w > 0.0) front_depth = clamp(clp.z / clp.w, 0.0, 1.0);
            }
        }
        t += stride;
    }
    if (acc.a > 1e-5) {
        float edge = clamp(ao_sum - acc.a * 0.2, 0.0, 0.45) * smoothstep(0.02, 0.35, acc.a);
        acc = vec4(acc.rgb * (1.0 - edge), min(1.0, acc.a + edge * 0.35));
        float along = pow(clamp(dot(rd, multi.sun_dir.xyz), 0.0, 1.0), 4.0) * 0.25;
        vec3 sun2 = multi.sun_color.rgb * multi.sun_color.rgb;
        vec3 lit_smk = acc.rgb * (1.0 + sun2 * ((along + pow(along, 50.0) * 8.0) * (1.0 - sqrt(acc.a)) * acc.a) * sun_sum * SMK_RIM);
        color = color * (1.0 - clamp(acc.a, 0.0, 0.9999)) + lit_smk;
    }
    out_color = vec4(color, 1.0);
    out_smoke_depth = vec4(front_depth, 0.0, 0.0, 0.0);
}

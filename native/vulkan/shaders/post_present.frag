#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"

layout(set = 1, binding = 0, std140) uniform PostParams {
    vec4 texel;   // xy = near_m, far_m
    vec4 a;
    vec4 b;
    vec4 bloom;
    vec4 curve;
    vec4 curve2;
    vec4 lut;
    vec4 pov_fx;  // [flash_alpha, scope_amount, scope_zoom_blur, aspect]
} params;

layout(set = 1, binding = 1) uniform texture2D u_input;
layout(set = 1, binding = 2) uniform texture2D u_lower;
layout(set = 1, binding = 3) uniform texture2D u_exposure;
layout(set = 1, binding = 4) uniform texture3D u_lut;
layout(set = 1, binding = 5) uniform texture2D u_depth;

layout(location = 0) in vec2 v_uv;
layout(location = 0) out vec4 out_color;

vec3 hable_curve(vec3 x) {
    vec4 c = params.curve;
    vec3 n = x * (c.x * x + c.y * c.z) + params.curve2.x * c.w;
    vec3 d = x * (c.x * x + c.y) + params.curve2.y * c.w;
    return n / d - params.curve2.x / params.curve2.y;
}

float post_linear_z(float rev_d) {
    float near_m = params.texel.x, far_m = params.texel.y;
    return (near_m * far_m) / max(near_m + rev_d * (far_m - near_m), 1e-6);
}

void main() {
    float e = params.b.w * texelFetch(sampler2D(u_exposure, u_samplers[3]), ivec2(0, 0), 0).r;
    vec3 hdr = textureLod(sampler2D(u_input, u_samplers[3]), v_uv, 0.0).rgb;

    // Suppress isolated 1-px static-brush T-junction sky pinholes (center depth == 0.0
    // completely surrounded by >=3 close foreground neighbors < 15m).
    ivec2 sz = textureSize(sampler2D(u_depth, u_samplers[3]), 0);
    ivec2 px = clamp(ivec2(gl_FragCoord.xy), ivec2(0), sz - 1);
    float cd = texelFetch(sampler2D(u_depth, u_samplers[3]), px, 0).r;
    if (cd <= 0.0 && px.x > 0 && px.y > 0 && px.x < sz.x - 1 && px.y < sz.y - 1) {
        const ivec2 offs[4] = ivec2[4](ivec2(-1,0), ivec2(1,0), ivec2(0,-1), ivec2(0,1));
        int fg_count = 0;
        vec3 fg_sum = vec3(0.0);
        for (int k = 0; k < 4; k++) {
            float nd = texelFetch(sampler2D(u_depth, u_samplers[3]), px + offs[k], 0).r;
            if (nd > 0.0 && post_linear_z(nd) < 15.0) {
                fg_sum += texelFetch(sampler2D(u_input, u_samplers[3]), px + offs[k], 0).rgb;
                fg_count++;
            }
        }
        if (fg_count >= 3) {
            hdr = fg_sum / float(fg_count);
        }
    }

    vec3 c = hdr * e;
    vec3 blm = (params.lut.w > 0.5) ? textureLod(sampler2D(u_lower, u_samplers[3]), v_uv, 0.0).rgb : vec3(0.0);
    c = c * (1.0 - params.bloom.w) + blm * (params.bloom.z * e);
    c += blm * params.bloom.x;
    c = hable_curve(min(c * 2.8, vec3(params.curve2.z))) * params.curve2.w;
    c = linear_to_srgb_vec(clamp(c, vec3(0.0), vec3(1.0)));
    vec3 s = blm * e;
    vec3 scr = clamp(s / (s + 0.187) * 1.035, vec3(0.0), vec3(1.0)) * params.bloom.y;
    c = c + scr - c * scr;
    if (params.lut.x > 0.0) {
        c = mix(c, textureLod(sampler3D(u_lut, u_samplers[3]), c * params.lut.y + params.lut.z, 0.0).rgb, params.lut.x);
    }

    // CS2 Sniper Scope Vignette + Outer Mask + Crisp Black Crosshairs.
    float scope = clamp(params.pov_fx.y, 0.0, 1.0);
    if (scope > 0.01) {
        float aspect = max(params.pov_fx.w, 0.5);
        vec2 p = (v_uv - 0.5) * vec2(aspect, 1.0);
        float r = length(p);
        float lens_r = 0.44;
        float vignette = smoothstep(lens_r, lens_r * 0.62, r);
        float outer_mask = 1.0 - smoothstep(lens_r - 0.008, lens_r + 0.004, r);
        vec2 px_delta = abs(v_uv - 0.5) * vec2(sz);
        float blur_w = 1.0 + clamp(params.pov_fx.z, 0.0, 1.0) * 3.0;
        float line_h = 1.0 - smoothstep(0.55, 1.15 * blur_w, px_delta.y);
        float line_v = 1.0 - smoothstep(0.55, 1.15 * blur_w, px_delta.x);
        float reticle = max(line_h, line_v);
        vec3 scoped = c * mix(1.0, vignette, 0.85) * outer_mask;
        scoped *= (1.0 - reticle * 0.92 * outer_mask);
        c = mix(c, scoped, scope);
    }

    // CS2 First-Person Flashbang Whiteout (post-scope so full flash blinds scoped AWP too).
    float flash = clamp(params.pov_fx.x, 0.0, 1.0);
    if (flash > 0.001) {
        c = mix(c, vec3(1.0), flash);
    }

    // Output linear into BGRA8_SRGB attachment (hardware applies exact sRGB OETF).
    out_color = vec4(srgb_to_linear_vec(clamp(c, vec3(0.0), vec3(1.0))), 1.0);
}

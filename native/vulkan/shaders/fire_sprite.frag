#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 6) uniform texture2D u_fire_noise;
layout(set = 1, binding = 7) uniform texture2D u_palette;
layout(set = 1, binding = 8) uniform texture2D u_books_and_depth[9];
layout(set = 1, binding = 9) uniform texture2D u_smoke_d;

layout(location = 0) in vec2 v_quad;
layout(location = 1) in vec2 v_uv;
layout(location = 2) in vec4 v_look;
layout(location = 3) in vec4 v_colour;
layout(location = 4) in vec3 v_tone;
layout(location = 5) in float v_seed;
layout(location = 6) in float v_distance;
layout(location = 7) in vec2 v_book_uv;
layout(location = 8) in vec4 v_book_frame;
layout(location = 0) out vec4 out_color;

vec4 sample_book(uint slot, vec2 grid, float index, vec2 q, vec4 dq) {
    float row = floor(index / max(grid.x, 1.0));
    vec2 uv = (vec2(index - row * grid.x, row) + vec2(q.x, 1.0 - q.y)) / max(grid, vec2(1.0));
    vec2 dx = vec2(dq.x, -dq.y) / max(grid, vec2(1.0));
    vec2 dy = vec2(dq.z, -dq.w) / max(grid, vec2(1.0));
    return textureGrad(sampler2D(u_books_and_depth[nonuniformEXT(min(slot, 7u))], u_samplers[3]), uv, dx, dy);
}

vec3 gradient_at(float lv, float row) {
    return pow(max(textureLod(sampler2D(u_palette, u_samplers[3]), vec2(lv, row), 0.0).rgb, vec3(0.0)), vec3(2.2));
}

void main() {
    vec4 duv = vec4(dFdx(v_uv), dFdy(v_uv));
    vec4 dbook = vec4(dFdx(v_book_uv), dFdy(v_book_uv));
    float bg_d = max(tex_depth_at(u_books_and_depth[8], gl_FragCoord), tex_depth_at(u_smoke_d, gl_FragCoord));
    if (gl_FragCoord.z < bg_d) discard;
    float d = length(v_quad);
    bool is_book = v_look.w < 0.5 && v_book_frame.x > -0.5;
    if (!is_book && d >= 1.0) discard;
    float age = v_look.y;
    vec2 o = vec2(v_seed * 7.31, v_seed * 3.17);
    float fdist = (v_look.w > 2.5 && v_look.w < 3.5) ? 14.0 : 6.0;
    float feather = v_look.x * clamp((throw_scene_dist(tf, bg_d) - v_distance) / fdist, 0.0, 1.0);
    if (is_book) {
        if (any(lessThan(v_book_uv, vec2(0.0))) || any(greaterThan(v_book_uv, vec2(1.0)))) discard;
        uint slot = uint(v_book_frame.x + 0.5);
        vec2 grids[8] = vec2[8](tf.grid.xy, tf.grid.zw, tf.grid2.xy, tf.grid2.zw, tf.grid3.xy, tf.grid3.zw, tf.grid4.xy, tf.grid4.zw);
        vec2 grid = grids[min(slot, 7u)];
        vec4 t = mix(sample_book(slot, grid, v_book_frame.y, v_book_uv, dbook),
                     sample_book(slot, grid, v_book_frame.z, v_book_uv, dbook), v_book_frame.w);
        float lv = clamp(max(t.r, max(t.g, t.b)) * v_tone.x, 0.0, 1.0);
        vec3 own = pow(max(t.rgb, vec3(0.0)), vec3(2.2));
        vec3 col = mix(own, gradient_at(lv, v_look.z), v_tone.z);
        col = mix(col, vec3(dot(col, vec3(0.2126, 0.7152, 0.0722))), v_tone.y);
        out_color = vec4(col * v_colour.rgb * t.a, t.a * v_colour.a * lv) * feather;
        return;
    }
    vec3 col; float a;
    if (v_look.w < 0.5) {
        vec2 q = v_uv * 0.36 + o;
        float warp = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q * 0.8 + vec2(0.0, -0.3 * age), duv.xy * 0.288, duv.zw * 0.288).g - 0.5;
        float n1 = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q + vec2(0.35 * warp, -0.5 * age), duv.xy * 0.36, duv.zw * 0.36).r;
        float n2 = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q * 2.3 + vec2(-0.25 * warp, -1.0 * age), duv.xy * 0.828, duv.zw * 0.828).b;
        float gr = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q * 3.1 + vec2(0.0, -1.7 * age), duv.xy * 1.116, duv.zw * 1.116).a;
        float n = n1 * 0.62 + n2 * 0.38;
        float body = 1.0 - smoothstep(0.15, 1.0, length(v_quad - vec2(0.0, 0.25 * age - 0.1)) + (n - 0.5) * 1.4 + (gr - 0.5) * 0.5);
        float lv = clamp(pow(max(body, 0.0), 0.35) * (0.62 + 0.5 * n) * mix(1.1, 0.72, age) * v_tone.x, 0.0, 1.0);
        a = smoothstep(0.0, 0.9, body) * (0.5 + 0.5 * n);
        col = gradient_at(lv, v_look.z);
        col = mix(col, vec3(dot(col, vec3(0.2126, 0.7152, 0.0722))), v_tone.y);
    } else if (v_look.w < 1.5) {
        float n = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), v_uv * 0.3 + o + vec2(0.0, -0.2 * age), duv.xy * 0.3, duv.zw * 0.3).r;
        a = (1.0 - smoothstep(0.25, 1.0, d + (n - 0.5) * 0.9)) * (0.5 + 0.7 * n);
        col = vec3(1.0);
    } else if (v_look.w < 2.5) {
        a = 1.0 - smoothstep(0.0, 1.0, d); a *= a; col = vec3(1.0);
    } else if (v_look.w < 3.5) {
        vec2 q = v_uv * 0.34 + o;
        float warp = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q * 0.75 + vec2(0.0, -0.18 * age), duv.xy * 0.255, duv.zw * 0.255).g - 0.5;
        float fbm = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q + vec2(0.28 * warp, -0.26 * age), duv.xy * 0.34, duv.zw * 0.34).r * 0.65
                  + textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q * 2.15 + vec2(-0.22 * warp, -0.45 * age), duv.xy * 0.731, duv.zw * 0.731).b * 0.35;
        a = (1.0 - smoothstep(0.18, 0.98, d + (fbm - 0.5) * (0.58 + 0.32 * v_look.z))) * (0.68 + 0.48 * fbm);
        col = vec3(0.74 + 0.26 * clamp(v_quad.y * 0.6 + 0.5, 0.0, 1.0) + 0.14 * (fbm - 0.5));
    } else {
        vec2 q = v_uv * 0.32 + o;
        float warp = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q * 0.7 + vec2(0.0, -0.35 * age), duv.xy * 0.224, duv.zw * 0.224).g - 0.5;
        float n = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q + vec2(0.28 * warp, -0.45 * age), duv.xy * 0.32, duv.zw * 0.32).r * 0.65
                + textureGrad(sampler2D(u_fire_noise, u_samplers[4]), q * 2.1 + vec2(-0.22 * warp, -0.85 * age), duv.xy * 0.672, duv.zw * 0.672).b * 0.35;
        a = (1.0 - smoothstep(0.18, 1.0, d + (n - 0.5) * 0.75)) * (0.55 + 0.65 * n);
        float under = clamp(-v_quad.y * 0.5 + 0.5, 0.0, 1.0) * v_tone.x;
        col = vec3(1.0 + 0.55 * under, 1.0 + 0.25 * under, 1.0);
    }
    a *= feather;
    out_color = vec4(col * v_colour.rgb * a, a * v_colour.a);
}

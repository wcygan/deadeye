#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 6) uniform texture2D u_fire_noise;
layout(set = 1, binding = 7) uniform texture2D u_palette;
layout(set = 1, binding = 8) uniform texture2D u_books_and_depth[9]; // 0..7 flipbooks, 8 = resolved_depth
layout(set = 1, binding = 9) uniform texture2D u_smoke_d;

layout(location = 0) in vec2 v_quad;
layout(location = 1) in vec4 v_patch_data;
layout(location = 2) in float v_distance;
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
    vec4 dq = vec4(dFdx(v_quad), dFdy(v_quad));
    float sd = tex_depth_at(u_books_and_depth[8], gl_FragCoord);
    float smd = tex_depth_at(u_smoke_d, gl_FragCoord);
    float bg_d = max(sd, smd);
    if (gl_FragCoord.z < bg_d) discard;
    float d = length(v_quad);
    if (d >= 1.0) discard;
    vec2 o = vec2(v_patch_data.w * 5.1, v_patch_data.w * 9.7);
    float n = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), v_quad * 0.35 + o, dq.xy * 0.35, dq.zw * 0.35).r;
    float surf_mask = 1.0 - smoothstep(5.0, 16.0, abs(throw_scene_dist(tf, sd) - v_distance));
    float smk_fade = (smd > 0.0) ? clamp((throw_scene_dist(tf, smd) - v_distance) / 6.0, 0.0, 1.0) : 1.0;
    float mask = (1.0 - smoothstep(0.35, 1.0, d + (n - 0.5) * 0.6)) * surf_mask * smk_fade;
    float time = tf.eye.w;
    float tint = mix(1.0, 0.33, fract(v_patch_data.w * 13.7));
    float lv = 0.0, cover = mask, gain = 1.0;
    if (tf.floor_params.w > 0.0) {
        gain = tf.floor_params.w;
        float roll = (90.0 + 90.0 * (fract(v_patch_data.w * 3.91) - 0.5) + time * mix(-10.0, 10.0, fract(v_patch_data.w * 5.37))) * (PI / 180.0);
        mat2 rot = mat2(vec2(cos(roll), sin(roll)), vec2(-sin(roll), cos(roll)));
        vec2 warp = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), v_quad * 0.65 + o + vec2(time * 0.28, -time * 0.22), dq.xy * 0.65, dq.zw * 0.65).rg - 0.5;
        vec2 q = clamp(rot * (v_quad + warp * 0.14) * 0.5 + 0.5, vec2(0.0), vec2(1.0));
        vec4 dqr = vec4(rot * dq.xy * 0.5, rot * dq.zw * 0.5);
        float each = max(tf.floor_params.y, 1.0);
        float play = time * tf.floor_params.z + v_patch_data.w * each;
        float cyc = floor(play / each);
        float seq = floor(fract((v_patch_data.w + cyc * 0.371) * 7.13) * tf.floor_params.x);
        float f0 = seq * each + mod(floor(play), each);
        float f1 = seq * each + mod(floor(play) + 1.0, each);
        vec4 t = mix(sample_book(7u, tf.grid4.zw, f0, q, dqr), sample_book(7u, tf.grid4.zw, f1, q, dqr), fract(play));
        float peak = max(t.r, max(t.g, t.b));
        float erode = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), v_quad * 0.85 + o.yx + vec2(-time * 0.19, time * 0.31), dq.xy * 0.85, dq.zw * 0.85).g;
        float wave = 0.5 + 0.5 * sin(time * (13.0 + 7.0 * fract(v_patch_data.w * 11.3)) + v_patch_data.w * 6.28318);
        float pulse = 0.10 + 0.90 * wave * wave;
        float alive = smoothstep(0.28, 0.82, erode * 0.72 + pulse * 0.45);
        lv = clamp(peak * mix(0.45, 1.05, pulse), 0.0, 1.0);
        cover = max(t.a, peak) * smoothstep(0.06, 0.28, peak) * alive * mask;
    } else {
        float flk = textureGrad(sampler2D(u_fire_noise, u_samplers[4]), v_quad * 0.55 + o + vec2(time * 0.31, -time * 0.23), dq.xy * 0.55, dq.zw * 0.55).g;
        lv = clamp(mask * (0.3 + 0.75 * flk), 0.0, 1.0);
    }
    vec3 film = gradient_at(lv, tf.flip.y) * v_patch_data.y * cover * (1.7 * gain) * tint;
    float scorch = v_patch_data.z * mask * (0.55 + 0.5 * textureGrad(sampler2D(u_fire_noise, u_samplers[4]), v_quad * 0.9 + o.yx, dq.xy * 0.9, dq.zw * 0.9).b) * 0.30;
    out_color = vec4(film, clamp(scorch, 0.0, 0.65));
}

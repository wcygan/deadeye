#version 460
#extension GL_GOOGLE_include_directive : enable
#define DEYE_MAP_FRAGMENT_INPUTS 1
#include "common.glsl"
#include "map_eval.glsl"

layout(location = 0) out vec4 out_color;

void main() {
    Uv uv0 = Uv(v_uv.xy, dFdx(v_uv.xy), dFdy(v_uv.xy));
    ivec2 sz = textureSize(sampler2D(u_resolved_depth, u_samplers[3]), 0);
    ivec2 pixel = clamp(ivec2(gl_FragCoord.xy), ivec2(0), sz - 1);
    if (gl_FragCoord.z < texelFetch(sampler2D(u_resolved_depth, u_samplers[3]), pixel, 0).r) discard;
    uint mi = v_draw_meta.x;
    uvec4 tex0 = materials[mi].tex0;
    vec4 c = sample_tex(pc.u0, tex0.x, uv0, vec4(0.85, 0.92, 0.95, 0.35)) * materials[mi].factor;
    vec4 n_tex = sample_tex(pc.u0, tex0.y, uv0, FLAT_N);
    uint flags = materials[mi].info.z;
    vec3 normal_ts = decode_normal(n_tex, (flags & RGB_NORMAL_1) != 0u, 1.0);
    float roughness = clamp((tex0.y != NONE && (flags & RGB_NORMAL_1) == 0u) ? n_tex.b : 0.08, 0.04, 0.65);
    vec3 ng = normalize(v_normal);
    if (!gl_FrontFacing) ng = -ng;
    vec3 tangent = normalize(v_tangent.xyz);
    vec3 bitangent = cross(ng, tangent) * v_tangent.w;
    vec3 n = normalize(tangent * normal_ts.x + bitangent * normal_ts.y + ng * normal_ts.z);
    vec3 v = normalize(frame.eye.xyz - v_world);
    float n_dot_v = max(dot(n, v), 0.001);
    float fresnel = 0.04 + 0.96 * pow(1.0 - n_dot_v, 5.0);
    vec3 r = reflect(-v, n);
    vec3 indirect = vec3(0.45);
    float indirect_scale = 0.45;
    vec4 baked_shadows = vec4(0.0);
    if (frame.probe_info.x > 0.0 && v_vol_ranges.y > 0u) {
        ProbeSample pr = sample_probes_world(v_world, n, v_vol_ranges.xy);
        if (pr.coverage > 0.05) {
            indirect = pr.irradiance / pr.coverage;
            baked_shadows = pr.shadows / pr.coverage;
            float sky_luma = dot(sky_at(frame, u_sky_cube, n, frame.sky_info.z), LUMA) + 0.001;
            indirect_scale = clamp(dot(indirect, LUMA) / sky_luma, 0.12, 0.85);
        }
    }
    EnvSample indoor = sample_env_maps_world(v_world, n, r, roughness, indirect, v_vol_ranges.zw);
    vec3 sky_refl = ((frame.sky_info.x > 0.5) ? sky_at(frame, u_sky_cube, r, roughness * frame.sky_info.y) : vec3(0.4, 0.45, 0.5)) * indirect_scale;
    vec3 env_refl = indoor.radiance + sky_refl * clamp(1.0 - indoor.coverage, 0.0, 1.0);
    if ((frame.quality_flags.x & Q_GLASS) == 0u) {
        float alpha = clamp(c.a * 0.5 + fresnel * 0.65, 0.12, 0.88);
        vec3 col = mix(c.rgb * indirect_scale, env_refl, clamp(fresnel, 0.08, 0.85));
        out_color = vec4(fogged(frame, u_sky_cube, col, v_world), alpha);
        return;
    }
    vec2 screen_uv = clamp(gl_FragCoord.xy / max(frame.screen.xy, vec2(1.0)) + normal_ts.xy * 0.006, vec2(0.001), vec2(0.999));
    vec3 bg = textureLod(sampler2D(u_tex6, u_samplers[3]), screen_uv, 0.0).rgb;
    vec3 transmitted = bg * mix(vec3(1.0), c.rgb, clamp(c.a * 0.65 + 0.15, 0.15, 0.75));
    vec3 rgb = mix(transmitted, env_refl, clamp(fresnel * 0.85 + 0.06, 0.06, 0.90));
    if (frame.sun_dir.w > 0.5) {
        vec3 h = normalize(v + frame.sun_dir.xyz);
        rgb += frame.sun_color.rgb * (pow(max(dot(n, h), 0.0), 160.0) * 0.6 * indirect_scale);
    }
    rgb += evaluate_indoor_lights_world(v_world, n, v, vec3(0.04), roughness, n_dot_v, baked_shadows, v_draw_meta.zw, true).specular;
    out_color = vec4(fogged(frame, u_sky_cube, rgb, v_world), 1.0);
}

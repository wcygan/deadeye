#version 460
#extension GL_GOOGLE_include_directive : enable
#define DEYE_MAP_FRAGMENT_INPUTS 1
#include "common.glsl"
#include "map_eval.glsl"

layout(location = 0) out vec4 out_color;

float hash21(vec2 p_in) {
    vec2 p = fract(p_in * vec2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

float value_noise(vec2 p) {
    vec2 i = floor(p), f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), u.x),
               mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), u.x), u.y);
}

vec3 water_ripple_normal(vec2 world_xz, float t) {
    vec2 p1 = world_xz * 2.6 + vec2(t * 0.18, t * 0.11);
    vec2 p2 = world_xz * 5.3 + vec2(-t * 0.14, t * 0.22);
    float eps = 0.035;
    float h0 = value_noise(p1) * 0.65 + value_noise(p2) * 0.35;
    float hx = value_noise(p1 + vec2(eps, 0.0)) * 0.65 + value_noise(p2 + vec2(eps, 0.0)) * 0.35;
    float hz = value_noise(p1 + vec2(0.0, eps)) * 0.65 + value_noise(p2 + vec2(0.0, eps)) * 0.35;
    return normalize(vec3(-(hx - h0) / eps * 0.115, 1.0, -(hz - h0) / eps * 0.115));
}

void main() {
    ivec2 sz = textureSize(sampler2D(u_resolved_depth, u_samplers[3]), 0);
    ivec2 pixel = clamp(ivec2(gl_FragCoord.xy), ivec2(0), sz - 1);
    vec2 screen_uv = gl_FragCoord.xy / max(frame.screen.xy, vec2(1.0));
    float t = frame.eye.w;
    float bg_rev_d = texelFetch(sampler2D(u_resolved_depth, u_samplers[3]), pixel, 0).r;
    if (gl_FragCoord.z < bg_rev_d) discard;
    float here_z = linear_depth_m(frame, gl_FragCoord.z);
    float bg_z = (bg_rev_d > 0.0) ? linear_depth_m(frame, bg_rev_d) : (here_z + 1.5);
    vec3 ray = v_world - frame.eye.xyz;
    float along = max(length(ray), 0.001);
    vec3 v = -ray / along;
    float water_depth = max((bg_z - here_z) * along / max(here_z, 0.001), 0.0);
    vec3 n = normalize(v_normal);
    if (!gl_FrontFacing) n = -n;
    n = normalize(mix(n, water_ripple_normal(v_world.xz, t), 0.88));
    vec3 indirect = vec3(0.42);
    float indirect_scale = 0.42;
    vec4 baked_shadows = vec4(0.0);
    float visibility = 1.0;
    if (frame.probe_info.x > 0.0 && v_vol_ranges.y > 0u) {
        ProbeSample pr = sample_probes_world(v_world, n, v_vol_ranges.xy);
        if (pr.coverage > 0.05) {
            indirect = pr.irradiance / pr.coverage;
            baked_shadows = pr.shadows / pr.coverage;
            visibility = clamp(1.0 - dot(baked_shadows, frame.shadow_mask), 0.0, 1.0);
            float sky_luma = dot(sky_at(frame, u_sky_cube, vec3(0.0, 1.0, 0.0), frame.sky_info.z), LUMA) + 0.001;
            indirect_scale = clamp(dot(indirect, LUMA) / sky_luma, 0.16, 0.78);
        }
    }
    float n_dot_v = max(dot(n, v), 0.001);
    float fresnel = 0.02 + 0.98 * pow(1.0 - n_dot_v, 5.0);
    vec3 r = reflect(-v, n);
    EnvSample indoor = sample_env_maps_world(v_world, n, r, 0.08, indirect, v_vol_ranges.zw);
    vec3 sky_refl = ((frame.sky_info.x > 0.5) ? sky_at(frame, u_sky_cube, r, 0.8) : vec3(0.35, 0.46, 0.56)) * indirect_scale;
    vec3 reflection = indoor.radiance + sky_refl * clamp(1.0 - indoor.coverage, 0.0, 1.0);
    vec3 spec_total = vec3(0.0);
    if (frame.sun_dir.w > 0.5 && visibility > 0.001) {
        vec3 h = normalize(v + frame.sun_dir.xyz);
        spec_total += frame.sun_color.rgb * (pow(max(dot(n, h), 0.0), 360.0) * 1.6 * indirect_scale * visibility);
    }
    spec_total += evaluate_indoor_lights_world(v_world, n, v, vec3(0.02), 0.08, n_dot_v, baked_shadows, v_draw_meta.zw, true).specular;
    float foam_noise = value_noise(v_world.xz * 9.0 + vec2(t * 0.3, -t * 0.2));
    float shore = (1.0 - smoothstep(0.0, 0.075, water_depth)) * smoothstep(0.40, 0.82, foam_noise);
    vec3 foam_col = vec3(0.68, 0.74, 0.76) * max(indirect_scale, 0.32);
    vec3 deep_scatter = vec3(0.020, 0.080, 0.098) * max(dot(frame.sun_color.rgb, LUMA) * 0.30, 0.30);
    float refl_weight = clamp(fresnel * 0.72, 0.03, 0.78);
    if ((frame.quality_flags.x & Q_WATER) == 0u) {
        float alpha = clamp(1.0 - exp(-water_depth * 0.65) * (1.0 - refl_weight), 0.28, 0.92);
        vec3 low_rgb = mix(mix(deep_scatter, reflection, refl_weight) + spec_total, foam_col, shore * 0.35);
        out_color = vec4(fogged(frame, u_sky_cube, low_rgb, v_world), alpha);
        return;
    }
    float refract_scale = 0.020 * clamp(water_depth * 1.1, 0.0, 1.0);
    vec2 refract_uv = clamp(screen_uv + n.xz * refract_scale, vec2(0.001), vec2(0.999));
    ivec2 refr_px = clamp(ivec2(refract_uv * frame.screen.xy), ivec2(0), sz - 1);
    float refr_d = texelFetch(sampler2D(u_resolved_depth, u_samplers[3]), refr_px, 0).r;
    vec2 use_uv = (refr_d <= gl_FragCoord.z) ? refract_uv : screen_uv;
    vec3 bg_color = textureLod(sampler2D(u_tex6, u_samplers[3]), use_uv, 0.0).rgb;
    vec3 absorb = exp(-water_depth * vec3(0.62, 0.25, 0.19));
    vec3 refracted = mix(deep_scatter, bg_color, absorb);
    vec3 rgb = mix(mix(refracted, reflection, refl_weight) + spec_total, foam_col, shore * 0.38);
    out_color = vec4(fogged(frame, u_sky_cube, rgb, v_world), 1.0);
}

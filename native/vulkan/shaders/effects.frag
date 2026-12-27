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
    float bg_rev_d = texelFetch(sampler2D(u_resolved_depth, u_samplers[3]), pixel, 0).r;
    if (gl_FragCoord.z < bg_rev_d) discard;
    uint mi = v_draw_meta.x;
    uint info_z = materials[mi].info.z;
    vec4 fx = materials[mi].effects;
    uvec4 mask_texs = materials[mi].tex1;
    vec4 c = sample_tex(pc.u0, materials[mi].tex0.x, uv0, vec4(1.0));
    vec4 tint = v_color * materials[mi].factor;
    float opacity = c.a * tint.a * fx.w;
    float time = frame.eye.w;
    for (uint k = 0u; k < 3u; k++) {
        if ((info_z & (MASK_1 << k)) != 0u) {
            vec4 pan = materials[mi].masks[k];
            uint mt = (k == 0u) ? mask_texs.x : ((k == 1u) ? mask_texs.y : mask_texs.z);
            if (mt != NONE) {
                vec2 muv = uv0.uv * pan.xy + pan.zw * time;
                opacity *= textureGrad(sampler2D(u_tex2d[nonuniformEXT(mt)], u_samplers[pc.u0]), muv, uv0.dx * pan.xy, uv0.dy * pan.xy).r;
            } else {
                vec2 off = vec2(0.37, 0.61) * float(k) + pan.zw * time;
                opacity *= textureGrad(sampler2D(u_noise_tex, u_samplers[pc.u0]), uv0.uv * pan.xy + off, uv0.dx * pan.xy, uv0.dy * pan.xy).r;
            }
        }
    }
    vec3 ray = v_world - frame.eye.xyz;
    float along = length(ray);
    vec3 n = normalize(v_normal);
    if (!gl_FrontFacing) n = -n;
    vec4 fr = materials[mi].fresnel;
    float fresnel = clamp(dot(-ray / max(along, 0.0001), n), 0.0001, 1.0);
    fresnel = mix(fr.z, fr.w, clamp(pow(fresnel, fr.x) * fr.y, 0.0, 1.0));
    vec4 fd = materials[mi].fade;
    float fade = pow(max(mix(fd.z, fd.w, clamp(along / max(fd.x, 1e-4), 0.0, 1.0)), 0.000001), fd.y);
    float feather = 1.0;
    if (fx.x > 0.0 && bg_rev_d > 0.0) {
        float scene_dist = linear_depth_m(frame, bg_rev_d);
        float here = linear_depth_m(frame, gl_FragCoord.z);
        float behind = (scene_dist - here) * along / max(here, 0.0001);
        feather = pow(clamp(behind / fx.x, 0.0001, 1.0), fx.y);
    }
    opacity *= fresnel * fade * feather;
    vec3 rgb = c.rgb * tint.rgb * fx.z;
    vec4 f = compute_fog(frame, u_sky_cube, v_world);
    rgb = ((info_z & ADDITIVE) != 0u) ? (rgb * (1.0 - f.a)) : mix(rgb, f.rgb, f.a);
    out_color = vec4(rgb, clamp(opacity, 0.0, 1.0));
}

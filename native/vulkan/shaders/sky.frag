#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "map_eval.glsl"

layout(location = 0) in vec2 v_ndc;
layout(location = 0) out vec4 out_color;

void main() {
    vec4 far_p = frame.inverse_view_proj * vec4(v_ndc, 0.0, 1.0);
    vec4 near_p = frame.inverse_view_proj * vec4(v_ndc, 1.0, 1.0);
    vec3 d = normalize(far_p.xyz / far_p.w - near_p.xyz / near_p.w);
    if (frame.sky_info.x < 0.5) {
        out_color = vec4(0.66, 0.76, 0.86, 1.0);
        return;
    }
    out_color = vec4(sky_at(frame, u_sky_cube, d, 0.0), 1.0);
}

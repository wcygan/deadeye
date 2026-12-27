#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "map_eval.glsl"

layout(location = 0) in vec2 v_ndc;
layout(location = 0) out vec4 out_color;

void main() {
    vec2 uv = vec2(v_ndc.x * 0.5 + 0.5, 0.5 - v_ndc.y * 0.5);
    out_color = vec4(textureLod(sampler2D(u_tex6, u_samplers[3]), uv, 0.0).rgb, 1.0);
}

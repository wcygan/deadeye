#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 3, std430) readonly buffer PlayerBuf { PlayerInst players[]; };

layout(location = 0) in vec2 v_world_xy;
layout(location = 1) flat in uint v_id;
layout(location = 0) out vec4 out_color;

void main() {
    vec4 base = players[v_id].origin;
    float shade = 0.0;
    for (uint k = 0u; k < 2u; k++) {
        vec3 pt = players[v_id].ankles[k].xyz;
        vec2 d = v_world_xy - pt.xy;
        shade += 0.53 * exp(-dot(d, d) / 30.0) * clamp((16.0 - (pt.z - base.z)) * 0.09, 0.0, 1.0);
    }
    out_color = vec4(0.008, 0.012, 0.021, min(shade * base.w, 0.65));
}

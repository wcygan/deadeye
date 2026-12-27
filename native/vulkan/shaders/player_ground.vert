#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 3, std430) readonly buffer PlayerBuf { PlayerInst players[]; };

layout(location = 0) out vec2 v_world_xy;
layout(location = 1) flat out uint v_id;

void main() {
    const vec2 corners[6] = vec2[6](vec2(-1,-1), vec2(1,-1), vec2(1,1), vec2(1,1), vec2(-1,1), vec2(-1,-1));
    uint iid = uint(gl_InstanceIndex);
    vec3 base = players[iid].origin.xyz;
    vec2 xy = base.xy + corners[gl_VertexIndex] * 26.0;
    gl_Position = tf.view_proj * vec4(xy, base.z + 0.48, 1.0);
    v_world_xy = xy;
    v_id = iid;
}

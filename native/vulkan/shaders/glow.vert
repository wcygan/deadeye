#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 1, std430) readonly buffer GlowBuf { GlowInst insts[]; };

layout(location = 0) out vec2 v_quad;
layout(location = 1) out vec4 v_color;

void main() {
    GlowInst g = insts[gl_InstanceIndex];
    vec2 q = quad_corner(uint(gl_VertexIndex));
    vec4 vw = tf.view * vec4(g.centre.xyz, 1.0);
    vw = vec4(vw.xy + q * g.centre.w * 0.5, vw.z + g.centre.w * 0.25, vw.w);
    gl_Position = tf.projection * vw;
    v_quad = q;
    v_color = g.color;
}

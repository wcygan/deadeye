#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 1, std430) readonly buffer PatchBuf { FirePatch patches[]; };

layout(location = 0) out vec2 v_quad;
layout(location = 1) out vec4 v_patch_data;
layout(location = 2) out float v_distance;

void main() {
    FirePatch pt = patches[gl_InstanceIndex];
    vec2 position = quad_corner(uint(gl_VertexIndex));
    vec3 n = normalize(pt.normal.xyz);
    vec3 t = normalize(abs(n.z) < 0.9 ? cross(n, vec3(0.0, 0.0, 1.0)) : cross(n, vec3(1.0, 0.0, 0.0)));
    vec3 b = cross(n, t);
    vec3 world = pt.pos.xyz + n * 2.0 + (t * position.x + b * position.y) * pt.patch_data.x;
    vec4 vw = tf.view * vec4(world, 1.0);
    gl_Position = tf.view_proj * vec4(world, 1.0);
    v_quad = position;
    v_patch_data = pt.patch_data;
    v_distance = -vw.z;
}

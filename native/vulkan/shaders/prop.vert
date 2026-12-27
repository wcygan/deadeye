#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 1, std430) readonly buffer PropVertBuf { PropVert verts[]; };
layout(set = 1, binding = 2, std430) readonly buffer PropBuf { PropInst props[]; };

layout(location = 0) out vec3 v_normal;
layout(location = 1) out vec2 v_uv;
layout(location = 2) out vec3 v_world;

void main() {
    PropVert v = verts[gl_VertexIndex];
    mat4 m = props[pc.u0].model;
    vec4 world = m * vec4(v.px, v.py, v.pz, 1.0);
    gl_Position = tf.view_proj * world;
    v_normal = (m * vec4(v.nx, v.ny, v.nz, 0.0)).xyz;
    v_uv = vec2(v.u, v.v);
    v_world = world.xyz;
}

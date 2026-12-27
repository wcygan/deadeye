#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ShadowProjBlock { mat4 proj; };
layout(set = 1, binding = 1, std430) readonly buffer PropVertBuf { PropVert verts[]; };
layout(set = 1, binding = 2, std430) readonly buffer PropBuf { PropInst props[]; };

void main() {
    PropVert v = verts[gl_VertexIndex];
    gl_Position = proj * (props[pc.u0].model * vec4(v.px, v.py, v.pz, 1.0));
}

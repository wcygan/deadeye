#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ShadowProjBlock { mat4 proj; };
layout(set = 1, binding = 1, std430) readonly buffer SkinnedVertBuf { SkinnedVert verts[]; };
layout(set = 1, binding = 2, std430) readonly buffer BoneBuf { mat4 bones[]; };
layout(set = 1, binding = 3, std430) readonly buffer PlayerBuf { PlayerInst players[]; };

void main() {
    SkinnedVert v = verts[gl_VertexIndex];
    uint base = players[pc.u0].bone_offset;
    mat4 m = bones[base + v.bones.x] * v.weights.x + bones[base + v.bones.y] * v.weights.y
           + bones[base + v.bones.z] * v.weights.z + bones[base + v.bones.w] * v.weights.w;
    gl_Position = proj * (m * vec4(v.pos_u.xyz, 1.0));
}

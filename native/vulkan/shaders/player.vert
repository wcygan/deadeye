#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 1, std430) readonly buffer SkinnedVertBuf { SkinnedVert verts[]; };
layout(set = 1, binding = 2, std430) readonly buffer BoneBuf { mat4 bones[]; };
layout(set = 1, binding = 3, std430) readonly buffer PlayerBuf { PlayerInst players[]; };

layout(location = 0) out vec3 v_normal;
layout(location = 1) out vec3 v_world;
layout(location = 2) out vec2 v_uv;
layout(location = 3) out vec4 v_light;
layout(location = 4) flat out uint v_slot;

void main() {
    SkinnedVert v = verts[gl_VertexIndex];
    PlayerInst pl = players[pc.u0];
    uint base = pl.bone_offset;
    mat4 m = bones[base + v.bones.x] * v.weights.x + bones[base + v.bones.y] * v.weights.y
           + bones[base + v.bones.z] * v.weights.z + bones[base + v.bones.w] * v.weights.w;
    vec4 world = m * vec4(v.pos_u.xyz, 1.0);
    gl_Position = tf.view_proj * world;
    v_world = world.xyz;
    v_normal = (m * vec4(v.normal_v.xyz, 0.0)).xyz;
    v_uv = vec2(v.pos_u.w, v.normal_v.w);
    v_light = pl.lighting;
    v_slot = pc.u0;
}

#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 1, std430) readonly buffer SkinnedVertBuf { SkinnedVert verts[]; };
layout(set = 1, binding = 2, std430) readonly buffer BoneBuf { mat4 bones[]; };
layout(set = 1, binding = 4, std140) uniform VmParamsBlock { VmParams vp; };

layout(location = 0) out vec3 v_normal;
layout(location = 1) out vec2 v_uv;
layout(location = 2) out vec3 v_world;

void main() {
    SkinnedVert v = verts[gl_VertexIndex];
    uint base = pc.u0;
    mat4 j = bones[base + v.bones.x] * v.weights.x + bones[base + v.bones.y] * v.weights.y
           + bones[base + v.bones.z] * v.weights.z + bones[base + v.bones.w] * v.weights.w;
    vec3 p = (j * vec4(v.pos_u.xyz, 1.0)).xyz;
    vec3 n_raw = (j * vec4(v.normal_v.xyz, 0.0)).xyz;
    vec3 n = (dot(n_raw, n_raw) > 1e-12) ? normalize(n_raw) : vec3(0.0);
    float wide = vp.wide.x;
    vec4 world = vp.from_eye * vec4(-p.y * wide, p.z * wide, -p.x, 1.0);
    vec3 wn_raw = (vp.from_eye * vec4(-n.y, n.z, -n.x, 0.0)).xyz;
    vec3 wn = (dot(wn_raw, wn_raw) > 1e-12) ? normalize(wn_raw) : vec3(0.0, 0.0, 1.0);
    vec4 clip = tf.view_proj * world;
    clip.z = 0.5 * clip.z + 0.5 * clip.w;
    gl_Position = clip;
    v_normal = wn;
    v_uv = vec2(v.pos_u.w, v.normal_v.w);
    v_world = world.xyz;
}

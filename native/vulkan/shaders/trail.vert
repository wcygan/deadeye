#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 1, std430) readonly buffer TrailBuf { TrailVert verts[]; };

layout(location = 0) out vec4 v_color;
layout(location = 1) out vec3 v_normal;
layout(location = 2) out vec2 v_params;
layout(location = 3) out float v_depth;

void main() {
    TrailVert v = verts[gl_VertexIndex];
    vec4 vw = tf.view * vec4(v.pos_p0.xyz, 1.0);
    gl_Position = tf.view_proj * vec4(v.pos_p0.xyz, 1.0);
    v_color = v.color;
    v_normal = v.normal_p1.xyz;
    v_params = vec2(v.pos_p0.w, v.normal_p1.w);
    v_depth = -vw.z;
}

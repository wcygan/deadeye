#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 6) uniform texture2D u_model_tex;

layout(location = 0) in vec3 v_normal;
layout(location = 1) in vec2 v_uv;
layout(location = 2) in vec3 v_world;
layout(location = 0) out vec4 out_color;

void main() {
    vec3 albedo = pow(max(texture(sampler2D(u_model_tex, u_samplers[4]), v_uv).rgb, vec3(0.0)), vec3(2.2));
    vec3 n = normalize(v_normal);
    float lit = max(dot(n, tf.sun.xyz), 0.0) * tf.sun.w + 0.35;
    vec3 to_eye = normalize(tf.eye.xyz - v_world);
    float sheen = pow(max(dot(reflect(-tf.sun.xyz, n), to_eye), 0.0), 24.0) * 0.4 * tf.sun.w;
    out_color = vec4(albedo * lit + vec3(sheen), 1.0);
}

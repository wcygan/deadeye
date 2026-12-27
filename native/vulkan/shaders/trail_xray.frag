#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 6) uniform texture2D u_scene_d;
layout(set = 1, binding = 7) uniform texture2D u_smoke_d;

layout(location = 0) in vec4 v_color;
layout(location = 1) in vec3 v_normal;
layout(location = 2) in vec2 v_params;
layout(location = 3) in float v_depth;
layout(location = 0) out vec4 out_color;

void main() {
    float bg_d = max(tex_depth_at(u_scene_d, gl_FragCoord), tex_depth_at(u_smoke_d, gl_FragCoord));
    if (bg_d <= 0.0 || v_depth <= throw_scene_dist(tf, bg_d) + 3.0) discard;
    vec3 rgb = v_color.rgb;
    if (v_params.x > 0.5) rgb *= (max(dot(normalize(v_normal), tf.sun.xyz), 0.0) * tf.sun.w + 0.55);
    out_color = vec4(rgb, v_color.a);
}

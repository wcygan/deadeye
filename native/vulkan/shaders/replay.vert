#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 1, std430) readonly buffer CueBuf { GlowInst insts[]; };

layout(location = 0) out vec2 v_uv;
layout(location = 1) flat out vec3 v_look;

void main() {
    GlowInst g = insts[gl_InstanceIndex];
    vec2 q = quad_corner(uint(gl_VertexIndex));
    vec4 a = tf.view * vec4(g.centre.xyz, 1.0);
    float tag = g.centre.w;
    if (tag == 0.0 || tag == 5.0 || tag == 6.0) {
        vec4 b = tf.view * vec4(g.color.xyz, 1.0);
        float near_hu = -tf.screen.z / INCH;
        if (min(a.z, b.z) >= near_hu) {
            gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
            v_uv = q;
            v_look = vec3(0.0);
            return;
        }
        vec4 first = (a.z > near_hu) ? mix(a, b, (near_hu - a.z) / (b.z - a.z)) : a;
        vec4 last = (b.z > near_hu) ? mix(b, a, (near_hu - b.z) / (a.z - b.z)) : b;
        vec4 start = tf.projection * first, end = tf.projection * last;
        vec2 d = (end.xy / end.w - start.xy / start.w) * tf.screen.xy;
        vec2 perp = vec2(-d.y, d.x) / max(length(d), 1.0);
        vec4 v = (q.x > 0.0) ? end : start;
        float bw = clamp(tf.screen.y / 540.0, 1.15, 2.7);
        float ws = (tag == 6.0) ? 3.2 : ((tag == 5.0) ? 1.45 : 1.0);
        vec2 off = perp * (bw * ws * q.y * 2.0 * v.w) / tf.screen.xy;
        gl_Position = v + vec4(off, 0.0, 0.0);
        v_uv = q;
        v_look = vec3(tag, 0.0, g.color.w);
        return;
    }
    float r = g.color.x, ang = g.color.y;
    vec2 rot = vec2(cos(ang), sin(ang));
    vec2 uv = vec2(dot(q, rot), dot(q, vec2(-rot.y, rot.x)));
    gl_Position = tf.projection * (a + vec4(q * r, 0.0, 0.0));
    v_uv = uv;
    v_look = vec3(tag, g.color.zw);
}

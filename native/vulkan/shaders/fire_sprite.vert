#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 1, std430) readonly buffer SpriteBuf { FireSprite sprites[]; };

layout(location = 0) out vec2 v_quad;
layout(location = 1) out vec2 v_uv;
layout(location = 2) out vec4 v_look;
layout(location = 3) out vec4 v_colour;
layout(location = 4) out vec3 v_tone;
layout(location = 5) out float v_seed;
layout(location = 6) out float v_distance;
layout(location = 7) out vec2 v_book_uv;
layout(location = 8) out vec4 v_book_frame;

void main() {
    FireSprite sp = sprites[gl_InstanceIndex];
    vec2 position = quad_corner(uint(gl_VertexIndex));
    vec4 vw = tf.view * vec4(sp.pos.xyz, 1.0);
    vec3 up = (tf.view * vec4(0.0, 0.0, 1.0, 0.0)).xyz;
    vec2 y = normalize(mix(vec2(0.0, 1.0), up.xy, smoothstep(0.05, 0.3, length(up.xy))) + vec2(0.0, 1e-5));
    vec2 x = vec2(y.y, -y.x);
    float radius = sp.shape.x;
    float v_asp = (sp.shape.w > 0.01) ? sp.shape.w : 1.0;
    vw = vec4(vw.xy + x * position.x * radius + y * position.y * radius * v_asp, vw.zw);
    gl_Position = tf.projection * vw;
    float c = cos(sp.shape.y), s = sin(sp.shape.y);
    mat2 roll = mat2(vec2(c, s), vec2(-s, c));
    v_uv = roll * position * clamp(radius / 30.0, 0.5, 2.0);
    v_quad = position;
    v_seed = sp.shape.z;
    v_distance = -vw.z;
    float scr = radius * tf.projection[1][1] / max(-vw.z, 1.0);
    v_look = vec4(sp.look.x * (1.0 - smoothstep(0.45, 0.575, scr)), sp.look.yzw);
    v_colour = sp.colour;
    v_tone = sp.tone.xyz;
    v_book_uv = roll * position * 0.5 + 0.5;
    float f = clamp(sp.look.y * sp.book.w, 0.0, 1.0) * max(sp.book.z - 1.0, 0.0);
    float first = floor(f);
    v_book_frame = vec4((tf.flip.x > 0.5) ? sp.book.x : -1.0, sp.book.y + first, sp.book.y + min(first + 1.0, sp.book.z - 1.0), f - first);
}

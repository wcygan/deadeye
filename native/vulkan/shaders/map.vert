#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "map_eval.glsl"

invariant gl_Position;
layout(location = 0) out vec3 v_world;
layout(location = 1) out vec3 v_normal;
layout(location = 2) out vec4 v_tangent;
layout(location = 3) out vec4 v_uv;
layout(location = 4) out vec2 v_lightmap_uv;
layout(location = 5) out vec4 v_color;
layout(location = 6) out vec4 v_paint;
layout(location = 7) flat out uvec4 v_draw_meta;
layout(location = 8) flat out uvec4 v_vol_ranges;

vec2 geom_pair(uint word) {
    return vec2(uintBitsToFloat(geometry[word]), uintBitsToFloat(geometry[word + 1u]));
}

void main() {
    uint v = uint(gl_VertexIndex);
    uint i = uint(gl_InstanceIndex);
    Slot slot = slots[i];
    vec2 xy = unpackSnorm2x16(geometry[slot.positions + 2u * v]);
    float z = unpackSnorm2x16(geometry[slot.positions + 2u * v + 1u]).x;
    vec4 world = slot.world * vec4(xy, z, 1.0);
    gl_Position = frame.view_proj * world;
    v_world = world.xyz;
    vec4 n_raw = unpackSnorm4x8(geometry[slot.frames + 2u * v]);
    vec4 t_raw = unpackSnorm4x8(geometry[slot.frames + 2u * v + 1u]);
    mat3 nmat = mat3(slot.normal_c0.xyz, slot.normal_c1.xyz, slot.normal_c2.xyz);
    v_normal = nmat * n_raw.xyz;
    v_tangent = vec4((slot.world * vec4(t_raw.xyz, 0.0)).xyz, t_raw.w < 0.0 ? -1.0 : 1.0);
    vec2 uv0 = ((slot.uv_flags & 1u) != 0u)
        ? geom_pair(slot.uv0 + 2u * v)
        : (unpackUnorm2x16(geometry[slot.uv0 + v]) * slot.uv0_xform.zw + slot.uv0_xform.xy);
    vec2 uv1 = uv0;
    if (slot.uv1 != NONE) {
        uv1 = ((slot.uv_flags & 2u) != 0u)
            ? geom_pair(slot.uv1 + 2u * v)
            : (unpackUnorm2x16(geometry[slot.uv1 + v]) * slot.uv1_xform.zw + slot.uv1_xform.xy);
    }
    v_uv = vec4(uv0, uv1);
    v_lightmap_uv = vec2(0.0);
    uint lit = 0u;
    if (slot.lightmap != NONE) {
        v_lightmap_uv = unpackUnorm2x16(geometry[slot.lightmap + v]);
        lit = 1u;
    }
    v_color = (slot.colors != NONE) ? unpackUnorm4x8(geometry[slot.colors + v]) : vec4(1.0);
    v_paint = (slot.paint != NONE) ? unpackUnorm4x8(geometry[slot.paint + v]) : vec4(0.0);
    v_draw_meta = uvec4(slot.material, lit, slot.light_offset, slot.light_count);
    v_vol_ranges = uvec4(slot.probe_offset, slot.probe_count, slot.env_offset, slot.env_count);
}

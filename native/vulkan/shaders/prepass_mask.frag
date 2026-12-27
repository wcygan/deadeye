#version 460
#extension GL_GOOGLE_include_directive : enable
#define DEYE_MAP_FRAGMENT_INPUTS 1
#include "common.glsl"
#include "map_eval.glsl"

layout(location = 0) out vec4 out_normal;

void main() {
    Uv uv0 = Uv(v_uv.xy, dFdx(v_uv.xy), dFdy(v_uv.xy));
    Uv uv1 = Uv(v_uv.zw, dFdx(v_uv.zw), dFdy(v_uv.zw));
    uint mi = v_draw_meta.x;
    uvec4 info = materials[mi].info;
    uint kind = info.x;
    uint flags = info.z;
    float cutoff = uintBitsToFloat(info.w);
    uvec4 tex0 = materials[mi].tex0;
    float alpha;
    if (kind == 1u) {
        Uv at1 = layer_uv(mi, 0u, (flags & UV2_1) != 0u, uv0, uv1);
        alpha = sample_tex(pc.u0, tex0.x, at1, vec4(1.0)).a;
    } else if (kind == 6u) {
        Uv at = layer_uv(mi, 0u, false, uv0, uv1);
        alpha = sample_tex(pc.u0, tex0.x, at, vec4(1.0)).a * materials[mi].factor.a;
    } else {
        alpha = sample_tex(pc.u0, tex0.x, uv0, vec4(1.0)).a * materials[mi].factor.a;
    }
    vec3 ng = normalize(v_normal);
    if ((flags & DOUBLE_SIDED) != 0u && !gl_FrontFacing) ng = -ng;
    vec2 enc = oct_encode(normalize((frame.view * vec4(ng, 0.0)).xyz));
    if ((frame.quality_flags.x & Q_A2C) != 0u) {
        float sharp = clamp((alpha - cutoff) / max(fwidth(alpha), 0.0001) + 0.5, 0.0, 1.0);
        if (sharp <= 0.001) discard;
        out_normal = vec4(enc, 1.0, sharp);
        return;
    }
    if (alpha < cutoff) discard;
    out_normal = vec4(enc, 1.0, 1.0);
}

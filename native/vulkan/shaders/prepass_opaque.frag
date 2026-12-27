#version 460
#extension GL_GOOGLE_include_directive : enable
#define DEYE_MAP_FRAGMENT_INPUTS 1
#include "common.glsl"
#include "map_eval.glsl"

layout(location = 0) out vec4 out_normal;

void main() {
    uint flags = materials[v_draw_meta.x].info.z;
    vec3 ng = normalize(v_normal);
    if ((flags & DOUBLE_SIDED) != 0u && !gl_FrontFacing) ng = -ng;
    vec3 vn = normalize((frame.view * vec4(ng, 0.0)).xyz);
    out_normal = vec4(oct_encode(vn), 1.0, 1.0);
}

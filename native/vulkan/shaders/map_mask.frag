#version 460
#extension GL_GOOGLE_include_directive : enable
#define DEYE_MAP_FRAGMENT_INPUTS 1
#include "common.glsl"
#include "map_eval.glsl"

layout(location = 0) out vec4 out_color;

void main() {
    float cutoff = uintBitsToFloat(materials[v_draw_meta.x].info.w);
    bool skip_discard = (frame.quality_flags.x & Q_A2C) != 0u && frame.quality_flags.z != 0u;
    out_color = vec4(shade_map(gl_FrontFacing, cutoff, skip_discard).color, 1.0);
}

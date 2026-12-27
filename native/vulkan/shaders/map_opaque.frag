#version 460
#extension GL_GOOGLE_include_directive : enable
#define DEYE_MAP_FRAGMENT_INPUTS 1
#include "common.glsl"
#include "map_eval.glsl"

layout(location = 0) out vec4 out_color;

void main() {
    out_color = vec4(shade_map(gl_FrontFacing, -1.0, false).color, 1.0);
}

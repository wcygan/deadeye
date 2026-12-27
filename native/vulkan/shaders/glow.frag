#version 460

layout(location = 0) in vec2 v_quad;
layout(location = 1) in vec4 v_color;
layout(location = 0) out vec4 out_color;

void main() {
    float r = length(v_quad);
    float a = (exp(-r * r * 28.0) + 0.12 * exp(-r * r * 4.0)) * clamp(1.0 - r, 0.0, 1.0);
    out_color = vec4(v_color.rgb, a * v_color.a);
}

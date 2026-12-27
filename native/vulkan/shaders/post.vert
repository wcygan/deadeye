#version 460
layout(location = 0) out vec2 v_uv;

void main() {
    uint v = uint(gl_VertexIndex);
    vec2 xy = vec2(float((v << 1u) & 2u), float(v & 2u)) * 2.0 - 1.0;
    gl_Position = vec4(xy, 0.0, 1.0);
    v_uv = vec2(xy.x * 0.5 + 0.5, 0.5 - xy.y * 0.5);
}

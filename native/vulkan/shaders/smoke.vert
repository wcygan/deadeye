#version 460
void main() {
    uint v = uint(gl_VertexIndex);
    vec2 uv = vec2(float((v << 1u) & 2u), float(v & 2u));
    gl_Position = vec4(uv * 2.0 - 1.0, 0.0, 1.0);
}

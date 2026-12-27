#version 460

layout(location = 0) in vec2 v_uv;
layout(location = 1) flat in vec3 v_look;
layout(location = 0) out vec4 out_color;

void main() {
    vec2 p = v_uv;
    float tag = v_look.x, t = v_look.y, op = v_look.z;
    if (tag == 0.0) {
        float taper = smoothstep(-1.0, -0.34, p.x) * (1.0 - smoothstep(0.65, 1.0, p.x));
        out_color = vec4(vec3(2.7, 1.28, 0.34) * op * taper * exp(-p.y * p.y * 5.0), 0.0);
        return;
    }
    if (tag == 5.0) {
        float head = smoothstep(-1.0, 0.35, p.x) * (1.0 - smoothstep(0.75, 1.0, p.x));
        vec3 rgb = mix(vec3(5.5, 2.6, 0.65), vec3(14.0, 10.5, 5.2), smoothstep(-0.3, 0.85, p.x));
        out_color = vec4(rgb * op * head * exp(-p.y * p.y * 6.5), 0.0);
        return;
    }
    if (tag == 6.0) {
        float cov = smoothstep(-1.0, -0.45, p.x) * (1.0 - smoothstep(0.35, 1.0, p.x)) * exp(-p.y * p.y * 2.8) * op;
        out_color = vec4(0.048, 0.038, 0.030, 1.0) * cov;
        return;
    }
    float r2 = dot(p, p), edge = 1.0 - smoothstep(0.42, 1.0, r2);
    if (tag == 1.0) {
        float core = exp(-r2 * 33.0) + 0.7 * exp(-7.0 * p.x * p.x - 122.0 * p.y * p.y);
        out_color = vec4((vec3(9.0, 5.1, 1.65) * core + vec3(1.4, 0.36, 0.035) * exp(-r2 * 5.0)) * op * edge, 0.0);
        return;
    }
    if (tag == 4.0) {
        out_color = vec4(vec3(6.0, 3.5, 1.4) * exp(-r2 * 6.5) * op * edge, 0.0);
        return;
    }
    float radial = r2 + 0.12 * sin(p.x * 11.0 + t) * sin(p.y * 8.0 + p.x * 4.0);
    if (tag == 2.0) {
        out_color = vec4(0.43, 0.35, 0.26, 1.0) * (1.0 - smoothstep(0.0, 0.95, radial)) * edge * op;
        return;
    }
    out_color = vec4(0.25, 0.004, 0.002, 1.0) * (1.0 - smoothstep(0.05, 0.72, radial + p.y * p.y * 0.66)) * edge * op;
}

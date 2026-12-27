#version 460
#extension GL_GOOGLE_include_directive : enable
#include "common.glsl"
#include "actor_common.glsl"

layout(set = 1, binding = 0, std140) uniform ThrowFrameBlock { ThrowFrame tf; };
layout(set = 1, binding = 3, std430) readonly buffer PlayerBuf { PlayerInst players[]; };
layout(set = 1, binding = 6) uniform texture2D u_diffuse;
layout(set = 1, binding = 12) uniform texture3D u_probe_irr;
layout(set = 1, binding = 13) uniform texture3D u_probe_sh;

layout(location = 0) in vec3 v_normal;
layout(location = 1) in vec3 v_world;
layout(location = 2) in vec2 v_uv;
layout(location = 3) in vec4 v_light;
layout(location = 4) flat in uint v_slot;
layout(location = 0) out vec4 out_color;

void main() {
    vec3 albedo = texture(sampler2D(u_diffuse, u_samplers[4]), v_uv).rgb;
    vec3 n = normalize(v_normal);
    vec3 v = normalize(tf.eye.xyz - v_world);
    vec3 sun = tf.sun.xyz;
    vec3 amb = mix(vec3(0.34, 0.29, 0.26), vec3(0.83, 0.93, 1.1), n.z * 0.5 + 0.5);
    Incident lgt = model_light(players[v_slot].local_light, n, amb, vec3(2.75, 2.45, 2.08), v_light.x, u_probe_irr, u_probe_sh);
    vec3 lit = lgt.ambient + lgt.sun * max(dot(n, sun), 0.0);
    float fres = pow(1.0 - clamp(abs(dot(n, v)), 0.0, 1.0), 3.5);
    float rim = fres * 0.036 * max(n.z + 0.55, 0.0);
    vec3 focus_rim = vec3(0.95, 0.58, 0.34) * (fres * v_light.z * 2.2);
    vec3 gloss = pow(max(dot(n, normalize(sun + v)), 0.0), 27.0) * lgt.sun * 0.027;
    out_color = vec4(albedo * lit + gloss + vec3(rim) + focus_rim, 1.0);
}

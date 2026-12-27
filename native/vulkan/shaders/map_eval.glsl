// Deadeye Vulkan 1.3 — World Descriptor Bindings (Set 1), All 8 CS2 Material Evaluators,
// Lightmap/Probe/Cubemap/Indoor-Light Shading (1:1 match to native/metal/m3_shaders_world.h).

layout(set = 1, binding = 0, std140) uniform FrameBlock { Frame frame; };
layout(set = 1, binding = 1, std430) readonly buffer SlotBuf { Slot slots[]; };
layout(set = 1, binding = 2, std430) readonly buffer GeomBuf { uint geometry[]; };
layout(set = 1, binding = 3, std430) readonly buffer MatBuf { Material materials[]; };
layout(set = 1, binding = 4, std430) readonly buffer ProbeBuf { ProbeVolume probe_volumes[]; };
layout(set = 1, binding = 5, std430) readonly buffer SlotListBuf { uint slot_lists[]; };
layout(set = 1, binding = 6, std430) readonly buffer EnvMapBuf { EnvMapVolume env_maps[]; };
layout(set = 1, binding = 7, std430) readonly buffer IndoorLightBuf { IndoorLight indoor_lights[]; };

layout(set = 1, binding = 8)  uniform textureCube u_sky_cube;
layout(set = 1, binding = 9)  uniform texture2D u_noise_tex;
layout(set = 1, binding = 10) uniform texture3D u_probe_irr;
layout(set = 1, binding = 11) uniform texture3D u_probe_sh;
layout(set = 1, binding = 12) uniform textureCubeArray u_env_cube_array;
layout(set = 1, binding = 13) uniform texture2D u_moving_depth;
layout(set = 1, binding = 14) uniform texture2D u_tex6;           // ao_tex / scene_copy / sky_bg
layout(set = 1, binding = 15) uniform texture2D u_resolved_depth;
layout(set = 1, binding = 16) uniform texture2D u_resolved_normal;

const vec4 FLAT_N = vec4(0.5, 0.5, 1.0, 1.0);
const vec4 NO_HEIGHT = vec4(0.5, 1.0, 1.0, 0.0);

struct Surface {
    vec3 albedo;
    float alpha;
    vec3 normal;
    float roughness;
    float metalness;
    float occlusion;
    float wetness;
    vec3 emissive;
    bool spec_direct;
    bool spec_indirect;
};

struct Shaded {
    vec3 color;
    float alpha;
};

Uv layer_uv(uint mi, uint layer, bool set2, Uv uv0, Uv uv1) {
    Uv base = set2 ? uv1 : uv0;
    vec4 r0 = materials[mi].uv[layer * 2u];
    vec4 r1 = materials[mi].uv[layer * 2u + 1u];
    mat2 lin = mat2(vec2(r0.x, r1.x), vec2(r0.y, r1.y));
    return Uv(lin * base.uv + vec2(r0.z, r1.z), lin * base.dx, lin * base.dy);
}

vec3 color_matrix_adjust(uint mi, uint layer, vec3 c) {
    vec4 x = vec4(c, 1.0);
    return vec3(
        dot(materials[mi].adjust[layer * 3u], x),
        dot(materials[mi].adjust[layer * 3u + 1u], x),
        dot(materials[mi].adjust[layer * 3u + 2u], x));
}

vec3 color_matrix_tint(uint mi, uint layer, vec3 c) {
    vec4 x = vec4(c, 1.0);
    return vec3(
        dot(materials[mi].tint_adjust[layer * 3u], x),
        dot(materials[mi].tint_adjust[layer * 3u + 1u], x),
        dot(materials[mi].tint_adjust[layer * 3u + 2u], x));
}

vec3 layer_color(uint mi, uint layer, vec3 color, float tint_mask, bool model_tint) {
    vec3 corrected = color_matrix_adjust(mi, layer, color);
    vec3 tinted = mix(corrected, color_matrix_tint(mi, layer, color), tint_mask);
    vec4 tint = materials[mi].tint;
    return colorize(tinted, tint.rgb, tint.a * tint_mask * (model_tint ? 1.0 : 0.0));
}

ProbeSample sample_probes_world(vec3 world, vec3 normal, uvec2 range) {
    ProbeSample p = ProbeSample(vec3(0.0), vec4(0.0), 0.0);
    vec3 n = source_direction(normal);
    uint end = range.x + range.y;
    for (uint k = range.x; k < end; k++) {
        if (p.coverage > 0.99) break;
        ProbeVolume v = probe_volumes[slot_lists[k]];
        vec3 local = (v.to_local * vec4(world, 1.0)).xyz;
        vec3 from_min = clamp((local + v.bounds_extend.xyz) * v.inverse_edge.xyz, vec3(0.0), vec3(1.0));
        vec3 from_max = clamp((1.0 - local + v.bounds_extend.xyz) * v.inverse_edge.xyz, vec3(0.0), vec3(1.0));
        float weight = smoothstep(0.0, 1.0, min(min3(from_min), min3(from_max))) * (1.0 - p.coverage);
        if (weight <= 0.0) continue;
        vec3 c = local * vec3(1.0, 1.0, 1.0 / 6.0);
        c = clamp(c, v.border_min.xyz, v.border_max.xyz) * vec3(1.0, 1.0, 6.0);
        c = (c * v.atlas_scale.xyz + v.atlas_offset.xyz) * vec3(1.0, 1.0, 1.0 / 6.0);
        p.irradiance += probe_ambient_cube(u_probe_irr, c, n) * weight;
        vec3 s = clamp(local, vec3(0.0), vec3(1.0)) * v.atlas_scale.xyz + v.atlas_offset.xyz;
        p.shadows += textureLod(sampler3D(u_probe_sh, u_samplers[3]), s, 0.0) * weight;
        p.coverage += weight;
    }
    return p;
}

EnvSample sample_env_maps_world(vec3 world, vec3 n, vec3 refl_dir, float roughness, vec3 indirect, uvec2 range) {
    EnvSample out_s = EnvSample(vec3(0.0), 0.0);
    if ((frame.quality_flags.x & Q_INDOOR_CUBEMAPS) == 0u || frame.probe_info.w <= 0.0 || range.y == 0u) return out_s;
    float ind_luma = dot(indirect, LUMA);
    float rough_mip = sqrt(clamp(roughness, 0.0, 1.0));
    uint end = range.x + range.y;
    for (uint k = range.x; k < end; k++) {
        if (out_s.coverage > 0.99) break;
        EnvMapVolume v = env_maps[slot_lists[k]];
        vec3 local_pos = (v.to_local * vec4(world, 1.0)).xyz;
        float edge = 0.0;
        if (v.env_info.y != 0u) {
            vec3 d_min = local_pos - v.box_mins.xyz;
            vec3 d_max = v.box_maxs.xyz - local_pos;
            if (min(min3(d_min), min3(d_max)) <= 0.0) continue;
            vec3 f_min = clamp(d_min * v.inv_edge.xyz, vec3(0.0), vec3(1.0));
            vec3 f_max = clamp(d_max * v.inv_edge.xyz, vec3(0.0), vec3(1.0));
            edge = smoothstep(0.0, 1.0, min(min3(f_min), min3(f_max)));
        } else {
            float radius = max(v.proj_maxs.w, 1.0);
            float d_c = length(local_pos);
            if (d_c >= radius) continue;
            edge = smoothstep(0.0, 1.0, clamp((radius - d_c) * v.inv_edge.x, 0.0, 1.0));
        }
        float weight = edge * (1.0 - out_s.coverage);
        if (weight <= 0.0001) continue;
        vec3 local_r = (v.to_local * vec4(refl_dir, 0.0)).xyz;
        vec3 cube_dir = normalize(local_r);
        if (v.env_info.y != 0u) {
            vec3 safe_r = mix(local_r, vec3(1e-6), lessThan(abs(local_r), vec3(1e-6)));
            vec3 t0 = (v.proj_mins.xyz - local_pos) / safe_r;
            vec3 t1 = (v.proj_maxs.xyz - local_pos) / safe_r;
            float dist = abs(min3(max(t0, t1)));
            vec3 raw_hit = local_pos + local_r * dist;
            vec3 hit_dir = (dot(raw_hit, raw_hit) > 1e-8) ? normalize(raw_hit) : cube_dir;
            cube_dir = normalize(mix(hit_dir, cube_dir, roughness * roughness));
        }
        float lod = clamp(rough_mip * v.box_maxs.w, 0.0, v.box_maxs.w);
        vec3 c = textureLod(samplerCubeArray(u_env_cube_array, u_samplers[3]), vec4(cube_dir, float(v.env_info.x)), lod).rgb * v.inv_edge.w;
        if (v.box_mins.w > 0.5) {
            float baked_luma = max(dot(vec4(n, 1.0), v.normalization_sh), 0.002);
            float max_scale = mix(1.0, 1.6, roughness);
            c *= clamp(ind_luma / baked_luma, 0.15, max_scale);
        }
        out_s.radiance += c * weight;
        out_s.coverage += weight;
    }
    return out_s;
}

vec3 sample_environment_reflection(vec3 world, vec3 n, vec3 r, float roughness, vec3 indirect,
                                   float visibility, float wetness, uvec2 env_range,
                                   bool has_sky_ambient, vec3 sky_ambient_in) {
    EnvSample indoor = sample_env_maps_world(world, n, r, roughness, indirect, env_range);
    vec3 total = indoor.radiance;
    float rem = clamp(1.0 - indoor.coverage, 0.0, 1.0);
    if (rem > 0.001 && frame.sky_info.x > 0.5) {
        vec3 sky_refl = sky_at(frame, u_sky_cube, r, roughness * frame.sky_info.y);
        vec3 sky_ambient = has_sky_ambient ? sky_ambient_in : sky_at(frame, u_sky_cube, n, frame.sky_info.z);
        float sky_light = dot(sky_ambient, LUMA) + 0.0001;
        float scale = min(dot(indirect, LUMA) / sky_light, 1.0);
        float sky_open = mix(0.32, 1.0, smoothstep(0.0, 0.35, visibility));
        float wet_scale = mix(1.0, sky_open, wetness);
        total += sky_refl * scale * wet_scale * rem;
    }
    return total;
}

DirectResult evaluate_indoor_lights_world(vec3 world, vec3 n, vec3 v, vec3 f0, float roughness,
                                          float n_dot_v, vec4 baked_shadows, uvec2 light_range,
                                          bool allow_specular) {
    DirectResult acc = DirectResult(vec3(0.0), vec3(0.0));
    if ((frame.quality_flags.x & Q_INDOOR_LIGHTS) == 0u || frame.quality_flags.w == 0u || light_range.y == 0u) return acc;
    vec3 refl = reflect(-v, n);
    uint end = light_range.x + light_range.y;
    for (uint k = light_range.x; k < end; k++) {
        IndoorLight lgt = indoor_lights[slot_lists[k]];
        float range = max(lgt.pos_range.w, 0.01);
        vec3 to_center = lgt.pos_range.xyz - world;
        float center_dist_sq = dot(to_center, to_center);
        if (center_dist_sq >= range * range) continue;
        float vis = 1.0;
        uint ch = lgt.light_info.y;
        if (ch < 4u) {
            vec4 ch_mask = vec4(ch == 0u ? 1.0 : 0.0, ch == 1u ? 1.0 : 0.0,
                                ch == 2u ? 1.0 : 0.0, ch == 3u ? 1.0 : 0.0);
            vis = clamp(1.0 - dot(baked_shadows, ch_mask), 0.0, 1.0);
        }
        if (vis <= 0.001) continue;
        uint kind = lgt.light_info.x;
        uint lflags = lgt.light_info.z;
        vec3 fwd = lgt.dir_param.xyz;
        vec3 right = lgt.right_param.xyz;
        vec3 up = normalize(cross(fwd, right));
        float eff_rough = clamp(max(roughness, lgt.extra.x), 0.04, 1.0);
        float alpha = eff_rough * eff_rough;
        vec3 l_diff_vec = to_center;
        vec3 l_spec_vec = to_center;
        float shape_atten = 1.0;
        float dist_atten = 1.0;
        float spec_alpha = alpha;
        float spec_norm = 1.0;
        float skirt = clamp(lgt.color_skirt.w, 0.001, 0.999);
        float center_dist = sqrt(max(center_dist_sq, 1e-6));
        float range_fade = 1.0 - smoothstep(range * (1.0 - skirt), range, center_dist);
        if (kind == 0u) {
            vec3 l_dir = to_center / center_dist;
            if ((lflags & LIGHT_SPOT_CONE) != 0u) {
                float cos_theta = dot(-l_dir, fwd);
                float cone_lo = lgt.right_param.w;
                float cone_hi = max(lgt.dir_param.w, cone_lo + 1e-4);
                float spot = smoothstep(cone_lo, cone_hi, cos_theta);
                shape_atten = spot * spot;
            }
            dist_atten = range_fade / max(center_dist_sq, 0.0254 * 0.0254);
            float src_r = lgt.shape.x;
            if (src_r > 0.001) {
                spec_alpha = clamp(alpha + src_r / (2.0 * max(center_dist, 0.1)), alpha, 1.0);
                float ra = alpha / spec_alpha;
                spec_norm = ra * ra;
            }
        } else if (kind == 1u) {
            float local_z = dot(-to_center, fwd);
            if (local_z <= 0.001) continue;
            float local_x = dot(-to_center, right) - lgt.extra.z * local_z;
            float local_y = dot(-to_center, up) - lgt.extra.w * local_z;
            float hw = max(lgt.shape.x, 0.02);
            float hh = max(lgt.shape.y, 0.02);
            float u_norm, v_norm;
            if ((lflags & LIGHT_BARN_ORTHO) != 0u) {
                u_norm = abs(local_x) / hw;
                v_norm = abs(local_y) / hh;
                dist_atten = range_fade;
            } else {
                float near_m = max(lgt.dir_param.w, 0.01);
                float scale_z = (local_z + near_m) / near_m;
                u_norm = abs(local_x) / (hw * scale_z);
                v_norm = abs(local_y) / (hh * scale_z);
                float falloff_sq = max(lgt.right_param.w, 0.001);
                float eye_z = local_z + near_m;
                float eye_dist_sq = eye_z * eye_z + local_x * local_x + local_y * local_y;
                dist_atten = range_fade * (falloff_sq / max(eye_dist_sq, falloff_sq));
            }
            float soft_x = clamp(lgt.shape.z, 0.02, 0.99);
            float soft_y = clamp(lgt.shape.w, 0.02, 0.99);
            float mx = 1.0 - smoothstep(1.0 - soft_x, 1.0, u_norm);
            float my = 1.0 - smoothstep(1.0 - soft_y, 1.0, v_norm);
            float ell = 1.0 - smoothstep(1.0 - max(soft_x, soft_y), 1.0, sqrt(u_norm * u_norm + v_norm * v_norm));
            shape_atten = mix(mx * my, ell, clamp(lgt.extra.y, 0.0, 1.0));
        } else {
            float local_z = dot(-to_center, fwd);
            if (local_z <= 0.001) continue;
            float hw = max(lgt.shape.x, 0.02);
            float hh = max(lgt.shape.y, 0.02);
            float px = clamp(dot(-to_center, right), -hw, hw);
            float py = clamp(dot(-to_center, up), -hh, hh);
            if (lgt.shape.w > 0.5) {
                float d2 = (px / hw) * (px / hw) + (py / hh) * (py / hh);
                if (d2 > 1.0) { float sc = inversesqrt(d2); px *= sc; py *= sc; }
            }
            vec3 closest_diff = lgt.pos_range.xyz + right * px + up * py;
            l_diff_vec = closest_diff - world;
            float r_dot_f = dot(refl, fwd);
            if (r_dot_f < -0.001) {
                float t_plane = dot(to_center, fwd) / r_dot_f;
                vec3 hit_on_plane = (world + refl * max(t_plane, 0.0)) - lgt.pos_range.xyz;
                float rx = clamp(dot(hit_on_plane, right), -hw, hw);
                float ry = clamp(dot(hit_on_plane, up), -hh, hh);
                l_spec_vec = (lgt.pos_range.xyz + right * rx + up * ry) - world;
            } else {
                l_spec_vec = l_diff_vec;
            }
            float area_r = sqrt(hw * hh);
            float d_eval_sq = min(center_dist_sq, dot(l_diff_vec, l_diff_vec));
            dist_atten = range_fade / max(d_eval_sq, 0.0254 * 0.0254);
            float d_spec = sqrt(max(dot(l_spec_vec, l_spec_vec), 1e-4));
            spec_alpha = clamp(alpha + area_r / (2.0 * max(d_spec, 0.15)), alpha, 1.0);
            float ra = alpha / spec_alpha;
            spec_norm = ra * ra;
            shape_atten = smoothstep(0.0, 0.25, clamp(local_z / center_dist, 0.0, 1.0));
        }
        if (shape_atten <= 0.0005 || dist_atten <= 0.00001) continue;
        float d_diff_sq = dot(l_diff_vec, l_diff_vec);
        vec3 l_diff = l_diff_vec * inversesqrt(max(d_diff_sq, 1e-6));
        float n_dot_l = max(dot(n, l_diff), 0.0);
        if (n_dot_l <= 0.0001) continue;
        vec3 radiance = lgt.color_skirt.rgb * (vis * shape_atten * dist_atten);
        if ((lflags & LIGHT_RENDER_DIFFUSE) != 0u) acc.diffuse += radiance * n_dot_l;
        if (allow_specular && (lflags & LIGHT_RENDER_SPECULAR) != 0u) {
            vec3 l_spec = normalize(l_spec_vec);
            float n_dot_ls = max(dot(n, l_spec), 0.0);
            if (n_dot_ls > 0.0001) {
                vec3 h = normalize(v + l_spec);
                float n_dot_h = max(dot(n, h), 0.0);
                float v_dot_h = max(dot(l_spec, h), 0.0);
                vec3 f = mix(f0, vec3(1.0), pow(1.0 - v_dot_h, 5.0));
                vec3 spec = d_ggx(n_dot_h, spec_alpha) * spec_norm * vis_schlick(n_dot_ls, n_dot_v, eff_rough) * n_dot_ls * f;
                acc.specular += spec * radiance;
            }
        }
    }
    return acc;
}

float band_weight(float diff, float bf, float raw_h, float softness_in, float mask_h) {
    float softness = max(softness_in, 0.0001);
    float quarter = softness * 0.25;
    float edge_denom = 0.02 + quarter;
    float crossfade = clamp(0.5 + diff / (2.0 * softness), 0.0, 1.0);
    float edge_hi = clamp((clamp(bf + diff * 0.1 + 0.2, 0.0, 1.0) - (0.98 - quarter)) / edge_denom, 0.0, 1.0);
    crossfade = mix(crossfade, 1.0, edge_hi);
    float edge_lo = clamp((edge_denom - clamp(bf + diff * 0.05 - 0.05, 0.0, 1.0)) / edge_denom, 0.0, 1.0);
    crossfade = mix(crossfade, 0.0, edge_lo);
    return clamp(crossfade * mix(0.5, raw_h, mask_h) * 2.0, 0.0, 1.0);
}

vec4 blend_layer(vec4 below, float bf, float raw_h, float zero, float scale, float softness, float underlying, float mask_h) {
    if (bf <= 0.0) return vec4(0.0, 0.0, 0.0, below.w);
    float sf = 2.0 * bf - 1.0;
    float hps = (raw_h - zero) * scale + sf + max(below.y, 0.0);
    float diff = hps - mix(below.z, below.w, underlying);
    float weight = band_weight(diff, bf, raw_h, softness, mask_h);
    vec4 o = vec4(weight, sf, 0.0, below.w);
    if (weight > 0.05) {
        o.z = sf * weight;
        o.w = mix(below.w, max(below.w, hps), weight);
    }
    return o;
}

float facing_mask(vec4 facing, vec2 band, vec3 normal) {
    if (facing.w == 0.0) return 1.0;
    return smoothstep(band.x, max(band.y, band.x + 1e-4), dot(facing.xyz, normal) * 0.5 + 0.5);
}

vec2 blend_weights(vec2 ht, vec2 hs, vec2 hz, float bf, float soft) {
    float h1 = hs.x + soft;
    float height1 = ht.x * h1;
    float h2 = hs.y + soft;
    float h22 = ht.y * (hs.y - soft);
    float b1 = (-hz.x * h1 - ((1.0 - hz.y) * h2)) - soft;
    float b2 = (1.0 - hz.x) * h1 - ((-hz.y) * h2);
    float h2x = h22 + mix(b1, b2, bf);
    vec2 w = max(vec2(height1, h2x) - vec2(max(height1, h2x) - soft), vec2(0.0));
    w.x += 0.001;
    return w / (w.x + w.y);
}

float blend_modulation(float bf, float mask, float softness) {
    float lo = max(0.0, mask - max(softness, 0.0));
    float hi = max(min(1.0, mask + max(softness, 0.0)), lo + 1e-4);
    return smoothstep(lo, hi, bf);
}

vec3 reorient_uv2_normal(vec3 n_ts, vec3 dpdx_w, vec3 dpdy_w, vec3 ng, vec3 t_mesh, vec3 b_mesh, Uv uv0, Uv at) {
    float det = at.dx.x * at.dy.y - at.dx.y * at.dy.x;
    if (abs(det) < 1e-10) return n_ts;
    float inv_det = 1.0 / det;
    vec3 t_raw = (dpdx_w * at.dy.y - dpdy_w * at.dx.y) * inv_det;
    vec3 b_raw = (dpdy_w * at.dx.x - dpdx_w * at.dy.x) * inv_det;
    vec3 t_proj = t_raw - ng * dot(t_raw, ng);
    vec3 b_proj = b_raw - ng * dot(b_raw, ng);
    float tl = length(t_proj);
    float bl = length(b_proj);
    if (tl < 1e-6 || bl < 1e-6) return n_ts;
    float b_sign = 1.0;
    float det0 = uv0.dx.x * uv0.dy.y - uv0.dx.y * uv0.dy.x;
    if (abs(det0) >= 1e-10) {
        vec3 b0_raw = (dpdy_w * uv0.dx.x - dpdx_w * uv0.dy.x) / det0;
        vec3 b0_proj = b0_raw - ng * dot(b0_raw, ng);
        if (length(b0_proj) >= 1e-6 && dot(b0_proj, b_mesh) < 0.0) b_sign = -1.0;
    }
    vec3 t_uv = t_proj / tl;
    vec3 b_uv = (b_proj / bl) * b_sign;
    vec3 nw = normalize(t_uv * n_ts.x + b_uv * n_ts.y + ng * n_ts.z);
    return vec3(dot(nw, t_mesh), dot(nw, b_mesh), dot(nw, ng));
}

#ifdef DEYE_MAP_FRAGMENT_INPUTS
float moving_visibility(Frame frame, texture2D moving_depth, vec3 world) {
    vec4 clip = frame.moving_shadow * vec4(world, 1.0);
    if (clip.w == 0.0 || any(greaterThanEqual(abs(clip.xy), vec2(1.0))) || clip.z <= 0.0 || clip.z >= 1.0) return 1.0;
    vec2 uv = clip.xy * vec2(0.5, -0.5) + 0.5;
    float depth = clip.z - 0.35 / 65536.0;
    ivec2 sz = textureSize(sampler2D(moving_depth, u_samplers[3]), 0);
    if (sz.x < 3072) {
        return texture(sampler2DShadow(moving_depth, u_shadow_sampler), vec3(uv, depth));
    }
    vec2 texel = 1.0 / vec2(sz);
    vec2 a = texel * vec2(0.65, 0.28);
    vec2 b = texel * vec2(-0.28, 0.65);
    return 0.25 * (texture(sampler2DShadow(moving_depth, u_shadow_sampler), vec3(uv + a, depth))
                 + texture(sampler2DShadow(moving_depth, u_shadow_sampler), vec3(uv - a, depth))
                 + texture(sampler2DShadow(moving_depth, u_shadow_sampler), vec3(uv + b, depth))
                 + texture(sampler2DShadow(moving_depth, u_shadow_sampler), vec3(uv - b, depth)));
}

layout(location = 0) in vec3 v_world;
layout(location = 1) in vec3 v_normal;
layout(location = 2) in vec4 v_tangent;
layout(location = 3) in vec4 v_uv;
layout(location = 4) in vec2 v_lightmap_uv;
layout(location = 5) in vec4 v_color;
layout(location = 6) in vec4 v_paint;
layout(location = 7) flat in uvec4 v_draw_meta;
layout(location = 8) flat in uvec4 v_vol_ranges;

Surface eval_environment(uint mi, Uv uv0, Uv uv1, vec3 dpdx_w, vec3 dpdy_w, bool front, float alpha_cutoff, bool skip_discard) {
    uint ms = pc.u0;
    uvec4 info = materials[mi].info;
    uint flags = info.z;
    uint layers = info.y;
    uvec4 tex0 = materials[mi].tex0;
    vec3 surf_n = normalize(v_normal);
    vec3 env_ng = ((flags & DOUBLE_SIDED) != 0u && !front) ? -surf_n : surf_n;
    vec3 env_t = normalize(v_tangent.xyz);
    vec3 env_b = cross(env_ng, env_t) * v_tangent.w;
    Uv at1 = layer_uv(mi, 0u, (flags & UV2_1) != 0u, uv0, uv1);
    vec4 c1 = sample_tex(ms, tex0.x, at1, vec4(1.0));
    if (alpha_cutoff >= 0.0 && !skip_discard && c1.a < alpha_cutoff) discard;
    vec4 h1 = sample_tex(ms, tex0.w, at1, NO_HEIGHT);
    vec4 n1 = sample_tex(ms, tex0.y, at1, FLAT_N);
    vec4 la0 = materials[mi].layer_a[0];
    vec4 lb0 = materials[mi].layer_b[0];
    vec4 lc0 = materials[mi].layer_c[0];
    float tm1 = contrast_brightness(h1.g, la0.x, la0.y);
    vec3 albedo = layer_color(mi, 0u, c1.rgb, tm1, (flags & MODEL_TINT_1) != 0u);
    vec3 normal = decode_normal(n1, (flags & RGB_NORMAL_1) != 0u, lb0.w);
    if ((flags & UV2_1) != 0u) normal = reorient_uv2_normal(normal, dpdx_w, dpdy_w, env_ng, env_t, env_b, uv0, at1);
    float roughness = contrast_brightness((tex0.y != NONE && (flags & RGB_NORMAL_1) == 0u) ? n1.b : 1.0, lc0.x, lc0.y);
    float metalness = h1.a * lc0.z;
    float occlusion = c1.a;
    float w2 = 0.0, w3 = 0.0, tm2 = 0.0, tm3 = 0.0, blended_h = h1.r;
    if (layers >= 2u) {
        vec4 fr = materials[mi].facing_range;
        float paint2 = v_paint.x * facing_mask(materials[mi].facing[0], fr.xy, surf_n);
        float paint3 = v_paint.y * facing_mask(materials[mi].facing[1], fr.zw, surf_n);
        float bf2 = clamp(paint2 * 1.1 - 0.05, 0.0, 1.0);
        float bf3 = clamp(paint3 * 1.1 - 0.05, 0.0, 1.0);
        vec4 lb1 = materials[mi].layer_b[1];
        float base_soft = lb1.x;
        if (layers == 3u) {
            float lb2x = materials[mi].layer_b[2].x;
            if (paint2 < 0.001) base_soft = lb2x;
            base_soft = mix(base_soft, lb2x, v_paint.y);
        }
        float softness = clamp(v_paint.w + base_soft, 0.001, 1.0);
        bool new_blend = (flags & NEW_BLENDING) != 0u;
        vec4 la1 = materials[mi].layer_a[1];
        vec4 carry2 = vec4(0.0, 0.0, 0.0, (h1.r - la0.w) * la0.z);
        float h2r = NO_HEIGHT.r;
        if (!new_blend || bf2 > 0.0) {
            uvec4 tex1 = materials[mi].tex1;
            Uv at2 = layer_uv(mi, 1u, (flags & (UV2_1 << 1u)) != 0u, uv0, uv1);
            vec4 c2 = sample_tex(ms, tex1.x, at2, vec4(1.0));
            vec4 h2 = sample_tex(ms, tex1.z, at2, NO_HEIGHT);
            vec4 n2 = sample_tex(ms, tex1.y, at2, FLAT_N);
            h2r = h2.r;
            tm2 = contrast_brightness(h2.g, la1.x, la1.y);
            vec3 albedo2 = layer_color(mi, 1u, c2.rgb, tm2, (flags & (MODEL_TINT_1 << 1u)) != 0u);
            if (new_blend) { carry2 = blend_layer(carry2, bf2, h2.r, la1.w, la1.z, softness, lb1.y, lb1.z); w2 = carry2.x; }
            else { w2 = blend_weights(vec2(h1.r - la0.w, h2.r - la1.w), vec2(la0.z, la1.z), vec2(la0.w, la1.w), paint2, softness).y; }
            vec4 lc1 = materials[mi].layer_c[1];
            albedo = mix(albedo, albedo2, w2);
            vec3 n2_dec = decode_normal(n2, false, lb1.w);
            if ((flags & (UV2_1 << 1u)) != 0u) n2_dec = reorient_uv2_normal(n2_dec, dpdx_w, dpdy_w, env_ng, env_t, env_b, uv0, at2);
            normal = mix(normal, n2_dec, w2);
            roughness = mix(roughness, contrast_brightness(tex1.y != NONE ? n2.b : 1.0, lc1.x, lc1.y), w2);
            metalness = mix(metalness, h2.a * lc1.z, w2);
            occlusion = mix(occlusion, c2.a, w2);
            blended_h = mix(blended_h, h2.r, w2);
        }
        if (layers == 3u && (!new_blend || bf3 > 0.0)) {
            uint tex1w = materials[mi].tex1.w;
            uvec4 tex2 = materials[mi].tex2;
            vec4 la2 = materials[mi].layer_a[2];
            vec4 lb2 = materials[mi].layer_b[2];
            vec4 lc2 = materials[mi].layer_c[2];
            Uv at3 = layer_uv(mi, 2u, (flags & (UV2_1 << 2u)) != 0u, uv0, uv1);
            vec4 c3 = sample_tex(ms, tex1w, at3, vec4(1.0));
            vec4 h3 = sample_tex(ms, tex2.y, at3, NO_HEIGHT);
            vec4 n3 = sample_tex(ms, tex2.x, at3, FLAT_N);
            tm3 = contrast_brightness(h3.g, la2.x, la2.y);
            vec3 albedo3 = layer_color(mi, 2u, c3.rgb, tm3, (flags & (MODEL_TINT_1 << 2u)) != 0u);
            if (new_blend) { w3 = blend_layer(carry2, bf3, h3.r, la2.w, la2.z, softness, lb2.y, lb2.z).x; }
            else {
                vec2 zero = vec2(max(la0.w, la1.w), la2.w);
                vec2 sc = vec2(max(la0.z, la1.z), la2.z);
                w3 = blend_weights(vec2(max(h1.r - la0.w, h2r - la1.w), h3.r - la2.w), sc, zero, bf3, softness).y;
            }
            albedo = mix(albedo, albedo3, w3);
            vec3 n3_dec = decode_normal(n3, false, lb2.w);
            if ((flags & (UV2_1 << 2u)) != 0u) n3_dec = reorient_uv2_normal(n3_dec, dpdx_w, dpdy_w, env_ng, env_t, env_b, uv0, at3);
            normal = mix(normal, n3_dec, w3);
            roughness = mix(roughness, contrast_brightness(tex2.x != NONE ? n3.b : 1.0, lc2.x, lc2.y), w3);
            metalness = mix(metalness, h3.a * lc2.z, w3);
            occlusion = mix(occlusion, c3.a, w3);
            blended_h = mix(blended_h, h3.r, w3);
        }
    }
    float share2 = w2 * (1.0 - w3);
    float share1 = clamp(1.0 - share2 - w3, 0.0, 1.0);
    vec3 mode = vec3(lc0.w, materials[mi].layer_c[1].w, materials[mi].layer_c[2].w);
    float masked = tm1 * share1 + tm2 * share2 + tm3 * w3;
    float unmasked = (mode.x != 0.0 ? share1 : 0.0) + (mode.y != 0.0 ? share2 : 0.0) + (mode.z != 0.0 ? w3 : 0.0);
    float enabled = (mode.x != 2.0 ? share1 : 0.0) + (mode.y != 2.0 ? share2 : 0.0);
    float vmask = (layers == 1u) ? tm1 : (clamp(unmasked + masked, 0.0, 1.0) * enabled + (mode.z != 2.0 ? w3 : 0.0));
    vec3 vcol = mix(vec3(1.0), v_color.rgb, v_color.a);
    albedo *= mix(vec3(1.0), vcol, clamp(vmask, 0.0, 1.0));
    float wet = 0.0;
    if ((flags & ENV_WETNESS) != 0u && (frame.quality_flags.x & Q_WETNESS) != 0u && v_paint.z > 0.005) {
        vec4 wp = materials[mi].pbr;
        vec4 we = materials[mi].emissive;
        vec4 ws = materials[mi].emissive2;
        vec4 wx = materials[mi].parallax_blur;
        float up_mask = (wx.w > 0.5) ? 1.0 : smoothstep(0.55, 0.90, surf_n.y);
        float darken_layer = clamp(we.y * share1 + we.z * share2 + we.w * w3, 0.0, 2.0);
        float porosity = clamp(roughness * 0.8 + 0.2, 0.2, 1.0);
        float wet_paint = clamp(v_paint.z, 0.0, 1.0);
        float damp = clamp(smoothstep(0.01, 0.85, wet_paint) * we.x, 0.0, 1.0);
        float puddle_soft = max(wp.z, 0.01);
        float puddle_level = wet_paint * wp.x * 2.0;
        float puddle = clamp(smoothstep(blended_h - puddle_soft, blended_h + puddle_soft, puddle_level) * wp.w * up_mask, 0.0, 1.0);
        float edge_band = clamp(smoothstep(blended_h - puddle_soft - max(wx.y, 0.0), blended_h, puddle_level) * (1.0 - puddle) * wx.x, 0.0, 1.0);
        float total_damp = clamp(max(damp, edge_band), 0.0, 1.0);
        albedo *= mix(1.0, clamp(1.0 - 0.36 * porosity * darken_layer, 0.25, 1.0), total_damp);
        if (ws.w > 0.001 && puddle > 0.01) albedo = mix(albedo, ws.rgb, puddle * ws.w * 0.5);
        roughness = mix(roughness, 0.22, total_damp * 0.55);
        roughness = mix(roughness, clamp(wp.y, 0.02, 0.25), puddle * 0.90);
        normal = normalize(mix(normal, vec3(0.0, 0.0, 1.0), puddle * 0.90));
        wet = max(total_damp * 0.35, puddle);
    }
    return Surface(albedo, c1.a, normal, roughness, metalness, sqrt(max(occlusion, 0.0)), wet, vec3(0.0), true, true);
}

Surface eval_two_layer(uint mi, Uv uv0, float alpha_cutoff, bool skip_discard) {
    uint ms = pc.u0;
    uvec4 tex0 = materials[mi].tex0;
    vec4 factor = materials[mi].factor;
    vec4 c1 = sample_tex(ms, tex0.x, uv0, vec4(1.0));
    float alpha = c1.a * factor.a;
    if (alpha_cutoff >= 0.0 && !skip_discard && alpha < alpha_cutoff) discard;
    vec2 uv2_sc = materials[mi].uv[2].xy;
    Uv at2 = Uv(uv0.uv * uv2_sc, uv0.dx * uv2_sc, uv0.dy * uv2_sc);
    vec4 tint = materials[mi].tint;
    vec4 tint2 = materials[mi].tint2;
    uvec4 tex2 = materials[mi].tex2;
    float blend = v_paint.x;
    float fancy = tint2.w;
    if (fancy > 0.5) {
        vec4 mod_t = sample_tex(ms, tex2.w, at2, vec4(0.5, 0.5, 0.0, 0.5));
        if (fancy > 2.5) blend = blend_modulation(blend, mod_t.a, tint.w);
        else if (fancy > 1.5) blend = blend_modulation(blend, mod_t.g, tint.w);
        else blend = blend_modulation(blend, mod_t.g, mod_t.r);
    }
    vec3 albedo = c1.rgb * tint.rgb;
    if (blend > 0.0) {
        vec4 c2 = sample_tex(ms, tex2.z, at2, vec4(1.0));
        albedo = mix(albedo, c2.rgb * tint2.rgb, blend);
    }
    uint flags = materials[mi].info.z;
    vec4 n = sample_tex(ms, tex0.y, uv0, FLAT_N);
    float occ = mix(sample_tex(ms, tex0.z, uv0, vec4(1.0)).r, 1.0, blend);
    return Surface(albedo * factor.rgb, alpha, decode_normal(n, (flags & RGB_NORMAL_1) != 0u, 1.0),
                   (tex0.y != NONE && (flags & RGB_NORMAL_1) == 0u) ? n.b : 1.0, 0.0, occ, 0.0, vec3(0.0), true, true);
}

Surface eval_complex(uint mi, Uv uv0, Uv uv1, float alpha_cutoff, bool skip_discard) {
    uint ms = pc.u0;
    Material mat = materials[mi];
    uint flags = mat.info.z;
    Uv at = layer_uv(mi, 0u, false, uv0, uv1);
    vec4 c_raw = sample_tex(ms, mat.tex0.x, at, vec4(1.0));
    float alpha = c_raw.a * mat.factor.a;
    if (alpha_cutoff >= 0.0 && !skip_discard && alpha < alpha_cutoff) discard;
    vec3 tint_factor = mat.factor.rgb;
    if ((flags & COMPLEX_TINT_MASK) != 0u) {
        float tm = mat.parallax_blur.z;
        if (mat.tex4.w == 0u) {
            Uv tm_uv = pick_uv(at, uv1, (flags & COMPLEX_UV2_TINT_MASK) != 0u);
            tm = sample_tex(ms, mat.tex3.z, tm_uv, vec4(1.0)).r;
        }
        tint_factor = mix(vec3(1.0), mat.factor.rgb, clamp(tm, 0.0, 1.0));
    }
    vec3 albedo = c_raw.rgb * tint_factor * v_color.rgb;
    vec4 n_tex = sample_tex(ms, mat.tex0.y, at, FLAT_N);
    vec3 normal = decode_normal(n_tex, (flags & RGB_NORMAL_1) != 0u, 1.0);
    float raw_rough = (mat.tex0.y != NONE && (flags & RGB_NORMAL_1) == 0u) ? n_tex.b : 1.0;
    float roughness = clamp(raw_rough * mat.parallax_blur.x + mat.parallax_blur.y, 0.04, 1.0);
    uint dmode = mat.tex4.z;
    if ((frame.quality_flags.x & Q_DETAIL_TEX) != 0u && dmode > 0u) {
        Uv mask_uv = pick_uv(uv0, uv1, (flags & COMPLEX_UV2_DETAIL_MASK) != 0u);
        float dm = sample_tex(ms, mat.tex4.x, mask_uv, vec4(1.0)).r;
        float mask = clamp(mat.pbr.z * max(dm, mat.pbr.w), 0.0, 1.0);
        if (mask > 0.001) {
            Uv det_uv = layer_uv(mi, 1u, (flags & COMPLEX_UV2_DETAIL) != 0u, uv0, uv1);
            if (dmode == 1u || dmode == 2u || dmode == 4u) {
                vec4 det_raw = sample_tex(ms, mat.tex3.w, det_uv, vec4(0.5, 0.5, 0.5, 1.0));
                vec3 det_rgb = ((flags & COMPLEX_DETAIL_MONO) != 0u) ? vec3(det_raw.r) : det_raw.rgb;
                if (dmode == 1u) {
                    albedo *= mix(vec3(1.0), det_rgb * 1.9922, mask);
                } else {
                    bool srgb_ov = (flags & COMPLEX_VLG_SRGB_OVERLAY) != 0u;
                    vec3 base_g = srgb_ov ? linear_to_srgb_vec(albedo) : pow(max(albedo, vec3(1e-6)), vec3(1.0 / 2.2));
                    vec3 d = det_rgb * 0.9961;
                    vec3 lo = 2.0 * base_g * d;
                    vec3 hi = 1.0 - 2.0 * (1.0 - base_g) * (1.0 - d);
                    vec3 ov_g = clamp(mix(hi, lo, lessThan(base_g, vec3(0.5))), vec3(0.0), vec3(1.0));
                    vec3 ov_lin = srgb_ov ? srgb_to_linear_vec(ov_g) : pow(max(ov_g, vec3(1e-6)), vec3(2.2));
                    albedo = mix(albedo, ov_lin, mask);
                }
            }
            if ((dmode == 3u || dmode == 4u) && mat.tex4.y != NONE) {
                vec4 nd_raw = sample_tex(ms, mat.tex4.y, det_uv, FLAT_N);
                vec3 dn = mix(vec3(0.0, 0.0, 1.0), hemi_oct(nd_raw.xy), clamp(mask * mat.emissive2.z, 0.0, 1.0));
                normal = normalize(normal * dn.z + vec3(normal.z * dn.z * dn.xy, 0.0));
            }
        }
    }
    float metalness = clamp(mat.pbr.x, 0.0, 1.0);
    if ((flags & COMPLEX_METAL_COLOR_A) != 0u) metalness = clamp(c_raw.a, 0.0, 1.0);
    else if ((flags & COMPLEX_METAL_TEX_G) != 0u && mat.tex3.x != NONE) metalness = clamp(sample_tex(ms, mat.tex3.x, at, vec4(0.0)).g, 0.0, 1.0);
    float ao = sample_tex(ms, mat.tex0.z, at, vec4(1.0)).r;
    if (mat.pbr.y > 0.0) ao = min(mix(1.0, 2.0 * ao, mat.pbr.y), 1.0);
    vec3 emissive = vec3(0.0);
    if ((flags & COMPLEX_SELF_ILLUM) != 0u) {
        Uv base_su = pick_uv(at, uv1, (flags & COMPLEX_UV2_SELF_ILLUM) != 0u);
        Uv su = Uv(base_su.uv + mat.emissive2.xy * frame.eye.w, base_su.dx, base_su.dy);
        vec4 m_raw = sample_tex(ms, mat.tex3.y, su, vec4(1.0));
        float mono_val = (m_raw.r > 1e-6) ? pow(max(m_raw.r, 1e-6), 2.2) : 0.0;
        vec3 mask_rgb = ((flags & COMPLEX_SELF_ILLUM_MONO) != 0u) ? vec3(mono_val) : m_raw.rgb;
        emissive = mat.emissive.rgb * mask_rgb * mix(vec3(1.0), albedo, mat.emissive.w);
    }
    return Surface(albedo, alpha, normal, roughness, metalness, ao, 0.0, emissive,
                   (flags & COMPLEX_SPEC_DIRECT) != 0u, (flags & COMPLEX_SPEC_INDIRECT) != 0u);
}

Surface eval_parallax_window(uint mi, Uv uv0, Uv uv1, bool front, uint flags) {
    uint ms = pc.u0;
    Material mat = materials[mi];
    vec4 c0 = sample_tex(ms, mat.tex3.x, uv0, vec4(0.35, 0.37, 0.39, 0.0));
    float mask = sample_tex(ms, mat.tex3.y, uv0, vec4(0.0)).r;
    vec4 n_tex = sample_tex(ms, mat.tex0.y, uv0, FLAT_N);
    vec3 normal_ts = decode_normal(n_tex, (flags & RGB_NORMAL_1) != 0u, 1.0);
    float roughness = clamp((mat.tex0.y != NONE && (flags & RGB_NORMAL_1) == 0u) ? n_tex.b : 0.15, 0.04, 1.0);
    vec3 tint_factor = mat.factor.rgb;
    if ((flags & COMPLEX_TINT_MASK) != 0u) {
        float tm = mat.tint2.x;
        if (mat.tex4.z == 0u && mat.tex4.x != NONE) {
            Uv tm_uv = pick_uv(uv0, uv1, (flags & COMPLEX_UV2_TINT_MASK) != 0u);
            tm = sample_tex(ms, mat.tex4.x, tm_uv, vec4(1.0)).r;
        }
        tint_factor = mix(vec3(1.0), mat.factor.rgb, clamp(tm, 0.0, 1.0));
    }
    float metalness = (((flags & COMPLEX_METAL_COLOR_A) != 0u) ? c0.a : mat.emissive.w) * mask;
    float ao = sample_tex(ms, mat.tex0.z, uv0, vec4(1.0)).r;
    if ((frame.quality_flags.x & Q_PARALLAX) == 0u) {
        vec4 c1 = sample_tex(ms, mat.tex3.z, uv0, vec4(0.0));
        vec3 c2 = sample_tex(ms, mat.tex3.w, uv0, vec4(0.18, 0.20, 0.22, 1.0)).rgb;
        vec3 rgb = mix(mix(c2, c1.rgb, c1.a), c0.rgb, mask) * tint_factor;
        vec3 e1 = c1.rgb * mat.emissive.rgb * tint_factor;
        vec3 e2 = c2 * mat.emissive2.rgb * tint_factor;
        return Surface(rgb, 1.0, normal_ts, roughness, metalness, ao, 0.0, mix(e2, e1, c1.a) * (1.0 - mask), true, true);
    }
    vec3 ng = normalize(v_normal);
    if ((flags & DOUBLE_SIDED) != 0u && !front) ng = -ng;
    vec3 tangent = normalize(v_tangent.xyz);
    vec3 bitangent = cross(ng, tangent) * v_tangent.w;
    vec3 v = normalize(frame.eye.xyz - v_world);
    vec3 view_dir_inv = -v;
    float inv_depth = 1.0 / min(dot(view_dir_inv, ng), -1e-4);
    float n_dot_v = clamp(dot(v, ng), 0.0001, 1.0);
    float fresnel = clamp(pow(n_dot_v, 0.7), 0.0, 1.0);
    vec2 view_dir_ts = vec2(dot(view_dir_inv, tangent), dot(view_dir_inv, bitangent));
    vec2 normal_xy = vec2(normal_ts.x, -normal_ts.y);
    vec2 parallax_dir = view_dir_ts * (fresnel * inv_depth);
    Uv uv_l1 = Uv(normal_xy * mat.pbr.z + uv0.uv + parallax_dir * mat.pbr.x, uv0.dx, uv0.dy);
    Uv uv_l2 = Uv(normal_xy * mat.pbr.w + uv0.uv + parallax_dir * mat.pbr.y, uv0.dx, uv0.dy);
    float blur1 = mix(mat.parallax_blur.x, mat.parallax_blur.y, roughness);
    float blur2 = mix(mat.parallax_blur.z, mat.parallax_blur.w, roughness);
    vec4 c1 = sample_tex_bias(ms, mat.tex3.z, uv_l1, blur1, vec4(0.0));
    vec3 c2 = sample_tex_bias(ms, mat.tex3.w, uv_l2, blur2, vec4(0.15, 0.16, 0.18, 1.0)).rgb;
    vec3 rgb = mix(mix(c2, c1.rgb, c1.a), c0.rgb, mask) * tint_factor;
    vec3 e1 = c1.rgb * mat.emissive.rgb * tint_factor;
    float e_fres = clamp(pow(n_dot_v, mat.emissive2.w), 0.0, 1.0);
    vec3 e2_col = c2;
    if (mat.tex4.y != NONE) {
        vec3 cube_dir = source_direction(view_dir_inv) + vec3(normal_xy * mat.pbr.w, 0.0);
        e2_col = textureLod(samplerCube(u_parallax_cubes[nonuniformEXT(mat.tex4.y)], u_samplers[3]), cube_dir, blur2).rgb * c2;
    }
    vec3 e2 = e2_col * e_fres * mat.emissive2.rgb * tint_factor;
    vec3 emissive = mix(e2, e1, c1.a) * (1.0 - mask);
    if (mat.tex4.w != NONE && frame.sun_dir.w > 0.5) {
        float trans_m = sample_tex(ms, mat.tex4.w, uv0, vec4(0.0)).r;
        float back_n = max(dot(-ng, frame.sun_dir.xyz), 0.0);
        emissive += rgb * frame.sun_color.rgb * (back_n * trans_m * 0.35);
    }
    return Surface(rgb, 1.0, normal_ts, roughness, metalness, ao, 0.0, emissive, true, true);
}

Surface eval_generic(uint mi, Uv uv0, float alpha_cutoff, bool skip_discard) {
    uint ms = pc.u0;
    uvec4 tex0 = materials[mi].tex0;
    vec4 c = sample_tex(ms, tex0.x, uv0, vec4(1.0)) * materials[mi].factor;
    if (alpha_cutoff >= 0.0 && !skip_discard && c.a < alpha_cutoff) discard;
    uint flags = materials[mi].info.z;
    vec4 n = sample_tex(ms, tex0.y, uv0, FLAT_N);
    float occ = sample_tex(ms, tex0.z, uv0, vec4(1.0)).r;
    return Surface(c.rgb * v_color.rgb, c.a, decode_normal(n, (flags & RGB_NORMAL_1) != 0u, 1.0),
                   (tex0.y != NONE && (flags & RGB_NORMAL_1) == 0u) ? n.b : 1.0, 0.0, occ, 0.0, vec3(0.0), true, true);
}

vec3 light_surface(Surface s, Uv lightmap, bool front, uint flags, bool is_mask) {
    bool double_sided = (flags & DOUBLE_SIDED) != 0u;
    vec3 ng = normalize(v_normal);
    vec3 tangent = normalize(v_tangent.xyz);
    if (double_sided && !front) ng = -ng;
    vec3 bitangent = cross(ng, tangent) * v_tangent.w;
    vec3 n = normalize(tangent * s.normal.x + bitangent * s.normal.y + ng * s.normal.z);
    vec3 v = normalize(frame.eye.xyz - v_world);
    float n_dot_v = max(dot(n, v), 0.0);
    vec3 indirect = vec3(0.0);
    vec4 baked_shadows = vec4(0.0);
    float visibility = 1.0;
    bool has_sky_ambient = false;
    vec3 sky_ambient = vec3(0.0);
    uvec4 lm = frame.lightmaps;
    uvec2 probe_range = v_vol_ranges.xy;
    uvec2 env_range = v_vol_ranges.zw;
    uvec2 light_range = v_draw_meta.zw;
    if (v_draw_meta.y != 0u && lm.x != NONE) {
        vec3 irr = textureGrad(sampler2D(u_tex2d[nonuniformEXT(lm.x)], u_samplers[3]), lightmap.uv, lightmap.dx, lightmap.dy).rgb;
        if (lm.y != NONE) {
            vec3 dir = textureGrad(sampler2D(u_tex2d[nonuniformEXT(lm.y)], u_samplers[3]), lightmap.uv, lightmap.dx, lightmap.dy).rgb;
            indirect = lightmap_shading(irr, dir, s.normal);
        } else { indirect = irr; }
        if (lm.z != NONE) {
            baked_shadows = (lm.w != 0u)
                ? shadow_bicubic(lm.z, lightmap.uv, frame.sky_info.w)
                : textureLod(sampler2D(u_tex2d[nonuniformEXT(lm.z)], u_samplers[3]), lightmap.uv, 0.0);
            visibility = clamp(1.0 - dot(baked_shadows, frame.shadow_mask), 0.0, 1.0);
        }
    } else {
        float coverage = 0.0;
        if (frame.probe_info.x > 0.0 && probe_range.y > 0u) {
            ProbeSample pr = sample_probes_world(v_world, n, probe_range);
            indirect = pr.irradiance;
            coverage = pr.coverage;
            if (coverage > 0.0) {
                baked_shadows = pr.shadows / coverage;
                visibility = clamp(1.0 - dot(baked_shadows, frame.shadow_mask), 0.0, 1.0);
            }
        }
        if (coverage < 0.99) {
            vec3 fill = vec3(0.3);
            if (frame.sky_info.x > 0.5) {
                sky_ambient = sky_at(frame, u_sky_cube, n, frame.sky_info.z);
                has_sky_ambient = true;
                fill = sky_ambient * 0.5;
            }
            indirect += fill * (1.0 - coverage);
        }
    }
    float ssao = 1.0;
    uint qflags = frame.quality_flags.x;
    if ((qflags & Q_AO) != 0u && frame.quality_flags.z != 0u) {
        vec2 screen_uv = gl_FragCoord.xy / max(frame.screen.xy, vec2(1.0));
        ssao = clamp(textureLod(sampler2D(u_tex6, u_samplers[3]), screen_uv, 0.0).r, 0.0, 1.0);
        if ((flags & MAT_FOLIAGE) != 0u || is_mask) ssao = mix(1.0, ssao, 0.30);
    }
    uint dbg = frame.quality_flags.y;
    if (dbg == 1u) return vec3(ssao);
    if (dbg == 2u) {
        ivec2 rsz = textureSize(sampler2D(u_resolved_normal, u_samplers[3]), 0);
        ivec2 px = clamp(ivec2(gl_FragCoord.xy), ivec2(0), rsz - 1);
        return texelFetch(sampler2D(u_resolved_normal, u_samplers[3]), px, 0).xyz * 0.5 + 0.5;
    }
    if (dbg == 3u) {
        ivec2 rsz = textureSize(sampler2D(u_resolved_depth, u_samplers[3]), 0);
        ivec2 px = clamp(ivec2(gl_FragCoord.xy), ivec2(0), rsz - 1);
        float z = linear_depth_m(frame, texelFetch(sampler2D(u_resolved_depth, u_samplers[3]), px, 0).r);
        return vec3(clamp(1.0 - z / 45.0, 0.0, 1.0));
    }
    if (dbg == 4u) return s.albedo;
    vec3 diffuse_color = s.albedo * (1.0 - s.metalness);
    vec3 f0 = mix(vec3(0.04), s.albedo, s.metalness);
    float roughness = clamp(s.roughness, 0.03, 1.0);
    vec3 direct = vec3(0.0), direct_spec = vec3(0.0);
    if (frame.sun_dir.w > 0.5 && visibility > 0.0001) {
        vec3 l = frame.sun_dir.xyz;
        float n_dot_l = max(dot(n, l), 0.0);
        vec3 sun = frame.sun_color.rgb * visibility * moving_visibility(frame, u_moving_depth, v_world);
        direct = sun * n_dot_l;
        if ((qflags & Q_FOLIAGE_SSS) != 0u && (flags & MAT_FOLIAGE) != 0u) {
            float back_sc = pow(max(dot(v, -l), 0.0), 3.0) * 0.42 + max(dot(-n, l), 0.0) * 0.22;
            direct += sun * back_sc * vec3(1.05, 1.15, 0.70);
        }
        if (s.spec_direct) {
            vec3 h = normalize(v + l);
            float n_dot_h = max(dot(n, h), 0.0);
            float v_dot_h = max(dot(l, h), 0.0);
            vec3 f = mix(f0, vec3(1.0), pow(1.0 - v_dot_h, 5.0));
            direct_spec = d_ggx(n_dot_h, max(roughness * roughness, 0.0001)) * vis_schlick(n_dot_l, n_dot_v, roughness) * n_dot_l * f * sun;
        }
    }
    DirectResult ind_dir = evaluate_indoor_lights_world(v_world, n, v, f0, roughness, n_dot_v, baked_shadows, light_range, s.spec_direct);
    direct += ind_dir.diffuse;
    direct_spec += ind_dir.specular;
    if (dbg == 6u) return ind_dir.diffuse + ind_dir.specular;
    direct += evaluate_throw_point_light(frame, v_world, n);
    vec3 env_spec = vec3(0.0), env_refl = vec3(0.0);
    if (s.spec_indirect || dbg == 5u) {
        vec3 r = reflect(-v, n);
        env_refl = sample_environment_reflection(v_world, n, r, roughness, indirect, visibility, s.wetness, env_range, has_sky_ambient, sky_ambient);
        if (s.spec_indirect) env_spec = env_refl * env_brdf(f0, roughness, n_dot_v);
    }
    if (dbg == 5u) return env_refl;
    float mat_ao = s.occlusion;
    float comb_ao = mat_ao * ssao;
    vec3 ind_ao = ((qflags & Q_AO_MULTI_BOUNCE) != 0u) ? multi_bounce_ao(comb_ao, s.albedo) : vec3(comb_ao);
    float spec_ao = ((qflags & Q_SPECULAR_AO) != 0u) ? specular_occlusion(n_dot_v, comb_ao, roughness) : comb_ao;
    return diffuse_color * (direct * mat_ao + indirect * ind_ao) + direct_spec * mat_ao + env_spec * spec_ao + s.emissive;
}

Shaded shade_map(bool front, float alpha_cutoff, bool skip_discard) {
    Uv uv0 = Uv(v_uv.xy, dFdx(v_uv.xy), dFdy(v_uv.xy));
    Uv uv1 = Uv(v_uv.zw, dFdx(v_uv.zw), dFdy(v_uv.zw));
    Uv uv_lm = Uv(v_lightmap_uv, dFdx(v_lightmap_uv), dFdy(v_lightmap_uv));
    vec3 dpdx_w = dFdx(v_world);
    vec3 dpdy_w = dFdy(v_world);
    uint mi = v_draw_meta.x;
    uvec4 info = materials[mi].info;
    uint kind = info.x;
    if (kind == 4u) {
        vec4 c = sample_tex(pc.u0, materials[mi].tex0.x, uv0, vec4(1.0)) * materials[mi].factor;
        if (alpha_cutoff >= 0.0 && !skip_discard && c.a < alpha_cutoff) discard;
        vec3 col = ((info.z & ADDITIVE) != 0u)
            ? (c.rgb * (1.0 - compute_fog(frame, u_sky_cube, v_world).a))
            : fogged(frame, u_sky_cube, c.rgb, v_world);
        return Shaded(col, c.a);
    }
    if (kind == 5u) return Shaded(fogged(frame, u_sky_cube, vec3(0.0), v_world), 1.0);
    Surface s;
    if (kind == 1u) s = eval_environment(mi, uv0, uv1, dpdx_w, dpdy_w, front, alpha_cutoff, skip_discard);
    else if (kind == 2u) s = eval_two_layer(mi, uv0, alpha_cutoff, skip_discard);
    else if (kind == 6u) s = eval_complex(mi, uv0, uv1, alpha_cutoff, skip_discard);
    else if (kind == 7u) s = eval_parallax_window(mi, uv0, uv1, front, info.z);
    else s = eval_generic(mi, uv0, alpha_cutoff, skip_discard);
    vec3 lit = light_surface(s, uv_lm, front, info.z, alpha_cutoff >= 0.0);
    return Shaded(fogged(frame, u_sky_cube, lit, v_world), s.alpha);
}
#endif

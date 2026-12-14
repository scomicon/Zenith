// src: B. Karis, "High Quality Temporal Supersampling", SIGGRAPH 2014 (YCoCg variance clipping, HDR perceptual tonemap weighting, reactive blend); C. Catmull & R. Rom, 1974 (5-tap bicubic history reconstruction with bilinear anti-ringing); Schied et al., HPG 2017 (strict 4-of-4 silhouette depth-cliff rejection & velocity-tapered history); Horizon Shader API 0.2.
// Post pass: Temporal Anti-Aliasing (TAA) resolve using `zp_taa_history` from the previous frame.

override taa: bool = true;

fn zp_tonemap_hdr(c: vec3<f32>) -> vec3<f32> {
    let clean = max(c, vec3<f32>(0.0));
    return clean / (1.0 + min(zn_luma(clean), 1.0e4));
}

fn zp_unmap_hdr(r: vec3<f32>) -> vec3<f32> {
    let clamped = clamp(r, vec3<f32>(0.0), vec3<f32>(0.9999));
    return max(clamped / (1.0 - min(zn_luma(clamped), 0.9999)), vec3<f32>(0.0));
}

fn zp_rgb_to_ycocg(rgb: vec3<f32>) -> vec3<f32> {
    let y  =  0.25 * rgb.r + 0.50 * rgb.g + 0.25 * rgb.b;
    let co =  0.50 * rgb.r                - 0.50 * rgb.b;
    let cg = -0.25 * rgb.r + 0.50 * rgb.g - 0.25 * rgb.b;
    return vec3<f32>(y, co, cg);
}

fn zp_ycocg_to_rgb(ycocg: vec3<f32>) -> vec3<f32> {
    let tmp = ycocg.x - ycocg.z;
    return max(vec3<f32>(tmp + ycocg.y, ycocg.x + ycocg.z, tmp - ycocg.y), vec3<f32>(0.0));
}

// 5-tap optimized Catmull-Rom bicubic history lookup (Karis / Jimenez) to preserve sharp textures across motion.
fn zp_sample_history_catmull_rom(uv: vec2<f32>, tex_size: vec2<f32>) -> vec3<f32> {
    let pos = uv * tex_size;
    let tc = floor(pos - 0.5) + 0.5;
    let f = pos - tc;
    let f2 = f * f;
    let f3 = f2 * f;

    let w0 = f2 - 0.5 * (f3 + f);
    let w1 = 1.5 * f3 - 2.5 * f2 + 1.0;
    let w3 = 0.5 * (f3 - f2);
    let w2 = 1.0 - w0 - w1 - w3;

    let w12 = w1 + w2;
    let offset12 = w2 / max(w12, vec2<f32>(1e-5));
    let tc0 = (tc - 1.0) / tex_size;
    let tc3 = (tc + 2.0) / tex_size;
    let tc12 = (tc + offset12) / tex_size;

    let min_uv = vec2<f32>(0.5) / tex_size;
    let max_uv = vec2<f32>(1.0) - min_uv;
    let c10 = textureSampleLevel(zp_taa_history, linear_sampler, clamp(vec2<f32>(tc12.x, tc0.y), min_uv, max_uv), 0.0).rgb;
    let c01 = textureSampleLevel(zp_taa_history, linear_sampler, clamp(vec2<f32>(tc0.x, tc12.y), min_uv, max_uv), 0.0).rgb;
    let c11 = textureSampleLevel(zp_taa_history, linear_sampler, clamp(tc12, min_uv, max_uv), 0.0).rgb;
    let c21 = textureSampleLevel(zp_taa_history, linear_sampler, clamp(vec2<f32>(tc3.x, tc12.y), min_uv, max_uv), 0.0).rgb;
    let c12 = textureSampleLevel(zp_taa_history, linear_sampler, clamp(vec2<f32>(tc12.x, tc3.y), min_uv, max_uv), 0.0).rgb;

    let wt = w12.x * w0.y;
    let wl = w0.x * w12.y;
    let wc = w12.x * w12.y;
    let wr = w3.x * w12.y;
    let wb = w12.x * w3.y;
    let sum_w = wt + wl + wc + wr + wb;
    let color = (c10 * wt + c01 * wl + c11 * wc + c21 * wr + c12 * wb) / max(sum_w, 1e-5);
    return max(color, vec3<f32>(0.0));
}

fn zp_clip_ycocg_aabb(hist: vec3<f32>, center: vec3<f32>, minimum: vec3<f32>, maximum: vec3<f32>) -> vec3<f32> {
    let p_clip = 0.5 * (maximum + minimum);
    let e_clip = 0.5 * (maximum - minimum) + vec3<f32>(1e-4);
    let v_clip = hist - p_clip;
    let v_unit = abs(v_clip / e_clip);
    let ma_unit = max(v_unit.x, max(v_unit.y, v_unit.z));
    if ma_unit > 1.0 {
        return p_clip + v_clip / ma_unit;
    }
    return hist;
}

fn post(input: PostInput) -> vec4<f32> {
    let c = max(input.color.rgb, vec3<f32>(0.0));
    if !taa {
        return vec4<f32>(c, 1.0);
    }
    let dims = textureDimensions(previous);
    let hist_dims = textureDimensions(zp_taa_history);
    if frame.reset_reasons != 0u || frame.delta_time <= 0.0 || length(frame.camera_motion) > 2.0
        || any(dims != hist_dims) || dims.x == 0u || dims.y == 0u {
        return vec4<f32>(c, 1.0);
    }

    if input.depth <= 0.0 {
        return vec4<f32>(c, 1.0);
    }

    let dims_f = vec2<f32>(dims);
    let max_cell = vec2<i32>(dims) - 1;
    let cell = min(vec2<i32>(input.pixel), max_cell);
    let surf = surface_at(cell);
    if !surf.present {
        // Entities, mobs, water, glass and particles do not follow static camera_motion.
        return vec4<f32>(c, 1.0);
    }

    let P = view_position(input.uv, input.depth);
    let dist = length(P);
    let is_foliage = surf.data > 0.5;
    let foliage_static = select(1.0, smoothstep(18.0, 34.0, dist), is_foliage);
    if foliage_static <= 0.01 {
        // Near swaying grass/leaves exceed static reprojection and ghost/jitter under motion.
        return vec4<f32>(c, 1.0);
    }

    let prev_point = P + frame.camera_motion;
    let prev_dist = length(prev_point);
    let clip = frame.previous_view_projection * vec4<f32>(prev_point, 1.0);
    if clip.w <= 0.0 || clip.z <= 0.0 || clip.z > clip.w {
        return vec4<f32>(c, 1.0);
    }
    let uv_prev = clip.xy / clip.w * vec2<f32>(0.5, -0.5) + 0.5;
    if any(uv_prev <= vec2<f32>(0.001)) || any(uv_prev >= vec2<f32>(0.999)) {
        return vec4<f32>(c, 1.0);
    }

    // Strict 4-of-4 2x2 sky-neighbor guard prevents foreground/sky edge bleeding, with bilateral depth fallback on far solid cliffs.
    let base_cell = vec2<i32>(floor(uv_prev * dims_f - 0.5));
    let h00 = textureLoad(zp_taa_history, clamp(base_cell, vec2<i32>(0), max_cell), 0);
    let h10 = textureLoad(zp_taa_history, clamp(base_cell + vec2<i32>(1, 0), vec2<i32>(0), max_cell), 0);
    let h01 = textureLoad(zp_taa_history, clamp(base_cell + vec2<i32>(0, 1), vec2<i32>(0), max_cell), 0);
    let h11 = textureLoad(zp_taa_history, clamp(base_cell + vec2<i32>(1, 1), vec2<i32>(0), max_cell), 0);
    let d00 = h00.a;
    let d10 = h10.a;
    let d01 = h01.a;
    let d11 = h11.a;
    if d00 <= 1e-4 || d10 <= 1e-4 || d01 <= 1e-4 || d11 <= 1e-4 {
        return vec4<f32>(c, 1.0);
    }

    let e00 = abs(d00 - prev_dist);
    let e10 = abs(d10 - prev_dist);
    let e01 = abs(d01 - prev_dist);
    let e11 = abs(d11 - prev_dist);
    let best_depth_err = min(min(e00, e10), min(e01, e11));
    let worst_depth_err = max(max(e00, e10), max(e01, e11));
    let match_conf = 1.0 - smoothstep(0.06, 0.22 + prev_dist * 0.018, best_depth_err);
    let cliff_conf = 1.0 - smoothstep(0.28 + prev_dist * 0.025, 0.70 + prev_dist * 0.055, worst_depth_err);
    let depth_conf = match_conf * cliff_conf;

    let f_bilat = fract(uv_prev * dims_f - 0.5);
    let m00 = 1.0 - smoothstep(0.06, 0.22 + prev_dist * 0.018, e00);
    let m10 = 1.0 - smoothstep(0.06, 0.22 + prev_dist * 0.018, e10);
    let m01 = 1.0 - smoothstep(0.06, 0.22 + prev_dist * 0.018, e01);
    let m11 = 1.0 - smoothstep(0.06, 0.22 + prev_dist * 0.018, e11);
    let bw00 = (1.0 - f_bilat.x) * (1.0 - f_bilat.y) * m00;
    let bw10 = f_bilat.x * (1.0 - f_bilat.y) * m10;
    let bw01 = (1.0 - f_bilat.x) * f_bilat.y * m01;
    let bw11 = f_bilat.x * f_bilat.y * m11;
    let wsum = bw00 + bw10 + bw01 + bw11;
    let hist_bilat = max((h00.rgb * bw00 + h10.rgb * bw10 + h01.rgb * bw01 + h11.rgb * bw11) / max(wsum, 1e-4), vec3<f32>(0.0));
    let eff_depth_conf = mix(depth_conf, match_conf * smoothstep(0.08, 0.35, wsum), smoothstep(16.0, 28.0, dist));
    if eff_depth_conf <= 0.01 {
        return vec4<f32>(c, 1.0);
    }

    // 3x3 perceptual YCoCg variance neighborhood on current frame (plus 1-px ridge detection).
    var m1 = vec3<f32>(0.0);
    var m2 = vec3<f32>(0.0);
    var mn = vec3<f32>(1e6);
    var mx = vec3<f32>(-1e6);
    var y_center = vec3<f32>(0.0);
    var y_n = 0.0;
    var y_s = 0.0;
    var y_w = 0.0;
    var y_e = 0.0;
    for (var y = -1; y <= 1; y = y + 1) {
        for (var x = -1; x <= 1; x = x + 1) {
            let s_cell = clamp(cell + vec2<i32>(x, y), vec2<i32>(0), max_cell);
            let s_rgb = select(max(textureLoad(previous, s_cell, 0).rgb, vec3<f32>(0.0)), c, x == 0 && y == 0);
            let ycocg = zp_rgb_to_ycocg(zp_tonemap_hdr(s_rgb));
            if x == 0 && y == 0 {
                y_center = ycocg;
            } else if x == 0 && y == -1 {
                y_n = ycocg.x;
            } else if x == 0 && y == 1 {
                y_s = ycocg.x;
            } else if x == -1 && y == 0 {
                y_w = ycocg.x;
            } else if x == 1 && y == 0 {
                y_e = ycocg.x;
            }
            m1 = m1 + ycocg;
            m2 = m2 + ycocg * ycocg;
            mn = min(mn, ycocg);
            mx = max(mx, ycocg);
        }
    }
    let mu = m1 / 9.0;
    let sigma = sqrt(max(m2 / 9.0 - mu * mu, vec3<f32>(0.0)));
    let v_ridge = min(abs(y_n - y_center.x), abs(y_s - y_center.x)) * select(0.0, 1.0, (y_n - y_center.x) * (y_s - y_center.x) > 0.0);
    let h_ridge = min(abs(y_w - y_center.x), abs(y_e - y_center.x)) * select(0.0, 1.0, (y_w - y_center.x) * (y_e - y_center.x) > 0.0);
    let is_ridge = smoothstep(0.03, 0.14, max(v_ridge, h_ridge));

    // Horizon renders without camera jitter, so fast camera panning must taper history rather than smearing.
    let vel_px = length((uv_prev - input.uv) * dims_f);
    let subpx_motion = smoothstep(0.02, 0.45, vel_px) * (1.0 - smoothstep(2.2, 7.5, vel_px));
    let fast_damp = 1.0 - smoothstep(3.5, 11.0, vel_px);
    let local_contrast = max(mx.x - mn.x, length(sigma));
    let edge_contrast = smoothstep(0.06, 0.24, local_contrast);
    let far_w = smoothstep(14.0, 36.0, dist);
    let far_ridge = far_w * max(edge_contrast, is_ridge) * fast_damp;

    var gamma = mix(0.80, 0.98, subpx_motion);
    gamma = mix(gamma, 1.85, far_ridge);
    if is_foliage {
        gamma = mix(0.80, 1.35, far_ridge);
    }

    let clip_min = max(mn, mu - sigma * gamma);
    let clip_max = min(mx, mu + sigma * gamma);

    // Suppress Catmull-Rom outer lobes near depth silhouettes and steep distant 1-px stripes.
    let hist_cr = zp_sample_history_catmull_rom(uv_prev, dims_f);
    let hist_lin = max(textureSampleLevel(zp_taa_history, linear_sampler, uv_prev, 0.0).rgb, vec3<f32>(0.0));
    let edge_cliff_mix = smoothstep(0.08 + prev_dist * 0.008, 0.25 + prev_dist * 0.02, worst_depth_err);
    let cr_lin_mix = clamp(max(edge_cliff_mix, 0.15 * edge_contrast * subpx_motion + 0.70 * far_w * max(edge_contrast, is_ridge)), 0.0, 0.95);
    let hist_base = mix(hist_cr, hist_lin, cr_lin_mix);
    let bilat_mix = smoothstep(16.0, 28.0, dist) * (1.0 - cliff_conf);
    let hist_hdr = mix(hist_base, hist_bilat, bilat_mix);
    let hist_ycocg = zp_rgb_to_ycocg(zp_tonemap_hdr(hist_hdr));
    let clipped_ycocg = zp_clip_ycocg_aabb(hist_ycocg, y_center, clip_min, clip_max);

    var max_hist = max(mix(0.08, 0.52, subpx_motion * 0.85), 0.82 * far_ridge);
    max_hist = mix(max_hist * 0.78, max_hist, max(far_w, 0.25));
    if is_foliage {
        max_hist = min(max_hist, mix(0.34, 0.72, far_w)) * foliage_static;
    }

    let luma_diff = abs(clipped_ycocg.x - y_center.x) / max(clipped_ycocg.x + y_center.x, 0.08);
    let raw_stab = 1.0 - smoothstep(0.08, 0.35, luma_diff) * 0.75;
    let stability = mix(raw_stab, 1.0, far_ridge * 0.88);
    let hist_w = max_hist * eff_depth_conf * stability * clamp(exp(-frame.delta_time * 4.5), 0.75, 1.0);

    let blended_ycocg = mix(y_center, clipped_ycocg, hist_w);
    let resolved = zp_unmap_hdr(zp_ycocg_to_rgb(blended_ycocg));
    return vec4<f32>(resolved, 1.0);
}

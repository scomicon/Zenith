// src: Lottes 2009, FXAA white paper; Horizon Shader API 0.2.
// Post pass: spatial edge anti-aliasing after temporal resolve.
//
// Concept: T. Lottes, "FXAA", NVIDIA white paper, 2009: find edges by local perceptual luma contrast,
// classify horizontal/vertical spans from second differences, search along the span, and separate clean
// geometric span-edge filtering from symmetric 3x3 HDR perceptual stabilization on isolated 1-px ridges.

override fxaa: bool = true;
override taa: bool = true;

const ZP_EDGE_MIN: f32 = 0.012;   // catch pre-grade distant block and foliage edges
const ZP_EDGE_REL: f32 = 0.06;    // ... above this fraction of the local maximum
const ZP_SUBPIX: f32 = 0.62;      // isolated 1-px feature stabilization
const ZP_SEARCH: i32 = 10;        // smooth variable-stride steps along the edge (up to 14 px)
const ZP_STRIDES: array<f32, 10> = array<f32, 10>(1.0, 1.0, 1.0, 1.0, 1.0, 1.5, 1.5, 2.0, 2.0, 2.0);

fn zp_luma_perceptual(rgb: vec3<f32>) -> f32 {
    let l = zn_luma(max(rgb, vec3<f32>(0.0)));
    return sqrt(l / (1.0 + l));
}

fn zp_sample_luma(uv: vec2<f32>) -> vec4<f32> {
    let c = max(textureSampleLevel(previous, linear_sampler, uv, 0.0).rgb, vec3<f32>(0.0));
    return vec4<f32>(c, zp_luma_perceptual(c));
}

fn zp_lp(uv: vec2<f32>) -> f32 {
    return zp_sample_luma(uv).a;
}

fn zp_hdr_mix(c0: vec3<f32>, c1: vec3<f32>, t: f32) -> vec3<f32> {
    let r0 = c0 / (1.0 + min(zn_luma(c0), 1.0e4));
    let r1 = c1 / (1.0 + min(zn_luma(c1), 1.0e4));
    let r = mix(r0, r1, t);
    let lr = min(zn_luma(r), 0.9999);
    return max(r / (1.0 - lr), vec3<f32>(0.0));
}

fn zp_dist_aa_weight(uv: vec2<f32>, depth: f32, avg_lp: f32) -> f32 {
    if (frame.dimension == 1) {
        return 0.0;
    }
    if (depth > 0.0) {
        let d = length(view_position(uv, depth));
        return smoothstep(16.0, 38.0, d);
    }
    // Keep dark night stars crisp while catching daytime canopy sky speckles.
    return smoothstep(0.06, 0.28, avg_lp) * 0.55;
}

fn post(input: PostInput) -> vec4<f32> {
    let c = max(input.color.rgb, vec3<f32>(0.0));
    if (!fxaa) {
        return vec4<f32>(c, 1.0);
    }
    let uv = input.uv;
    let px = 1.0 / vec2<f32>(textureDimensions(previous));

    let lm = zp_luma_perceptual(c);
    let sn = zp_sample_luma(uv + vec2<f32>(0.0, -px.y));
    let ss = zp_sample_luma(uv + vec2<f32>(0.0, px.y));
    let sw = zp_sample_luma(uv + vec2<f32>(-px.x, 0.0));
    let se = zp_sample_luma(uv + vec2<f32>(px.x, 0.0));
    let ln = sn.a;
    let ls = ss.a;
    let lw = sw.a;
    let le = se.a;

    let l_max = max(lm, max(max(ln, ls), max(lw, le)));
    let l_min = min(lm, min(min(ln, ls), min(lw, le)));
    let range = l_max - l_min;
    if (range < max(ZP_EDGE_MIN, l_max * ZP_EDGE_REL)) {
        return vec4<f32>(c, 1.0);
    }

    let snw = zp_sample_luma(uv + vec2<f32>(-px.x, -px.y));
    let sne = zp_sample_luma(uv + vec2<f32>(px.x, -px.y));
    let ssw = zp_sample_luma(uv + vec2<f32>(-px.x, px.y));
    let sse = zp_sample_luma(uv + vec2<f32>(px.x, px.y));
    let lnw = snw.a;
    let lne = sne.a;
    let lsw = ssw.a;
    let lse = sse.a;

    // Symmetric 3x3 neighbourhood in perceptual HDR coordinates avoids left/right flip-flopping on 1-px lines.
    let avg = (2.0 * (ln + ls + lw + le) + (lnw + lne + lsw + lse)) / 12.0;
    let dist_w = zp_dist_aa_weight(uv, input.depth, avg);
    let ridge = max(min(abs(ln - lm), abs(ls - lm)), min(abs(lw - lm), abs(le - lm)));
    let ridge_ratio = smoothstep(0.28, 0.72, ridge / max(range, 1e-4));
    let sub_base = smoothstep(0.0, 1.0, clamp(abs(avg - lm) / range, 0.0, 1.0));
    let sub_smooth = select(sub_base * sub_base * select(0.28, 0.20, taa), 0.0, input.depth <= 0.0);
    let ridge_w = clamp(ridge_ratio * ZP_SUBPIX, 0.0, ZP_SUBPIX) * dist_w;
    var subpix = clamp(max(sub_smooth, ridge_w), 0.0, 0.66);
    if (frame.dimension == 1) {
        // The End: weaker isolated-pixel blend so fine starfield and warp-rift detail stay sharp (own pick).
        subpix = sub_base * sub_base * 0.22;
    }

    // Edge direction: vertical second differences dominate on a horizontal edge, horizontal ones on a vertical edge.
    let edge_h = abs(lnw + lsw - 2.0 * lw) + 2.0 * abs(ln + ls - 2.0 * lm) + abs(lne + lse - 2.0 * le);
    let edge_v = abs(lnw + lne - 2.0 * ln) + 2.0 * abs(lw + le - 2.0 * lm) + abs(lsw + lse - 2.0 * ls);
    let horizontal = edge_h >= edge_v;

    // The neighbour across the edge with the steeper step is the one the edge lies against.
    let l_neg = select(lw, ln, horizontal);
    let l_pos = select(le, ls, horizontal);
    let d_neg_perp = l_neg - lm;
    let d_pos_perp = l_pos - lm;
    let g_neg = abs(d_neg_perp);
    let g_pos = abs(d_pos_perp);
    let same_sign = (d_neg_perp * d_pos_perp) > 0.0;
    let g_hi = max(g_neg, g_pos);
    let g_asym = abs(g_neg - g_pos) / max(g_hi, 1e-4);
    let two_sided = clamp(min(g_neg, g_pos) / max(g_hi, 1e-4), 0.0, 1.0);
    let ridge_sym = select(
        0.0,
        smoothstep(0.32, 0.72, two_sided) * (1.0 - smoothstep(0.06, 0.30, g_asym)),
        same_sign,
    );
    let l_along_neg = select(ln, lw, horizontal);
    let l_along_pos = select(ls, le, horizontal);
    let l_perp_neg_a = lnw;
    let l_perp_neg_b = select(lsw, lne, horizontal);
    let l_perp_pos_a = select(lne, lsw, horizontal);
    let l_perp_pos_b = lse;
    let center_along = 0.5 * (abs(l_along_neg - lm) + abs(l_along_pos - lm));
    let center_along_min = min(abs(l_along_neg - lm), abs(l_along_pos - lm));
    let side_along = 0.25 * (
        abs(l_perp_neg_a - l_neg) + abs(l_perp_neg_b - l_neg)
        + abs(l_perp_pos_a - l_pos) + abs(l_perp_pos_b - l_pos)
    );
    let along_var = max(center_along_min, 0.5 * (center_along + side_along));
    let perp_span = 0.5 * (g_neg + g_pos);
    let along_cont = 1.0 - smoothstep(0.28, 0.62, along_var / max(perp_span, 1e-4));
    let sym_ridge = ridge_sym * along_cont;
    if (frame.dimension != 1) {
        subpix = clamp(max(sub_smooth, ridge_w + 0.08 * sym_ridge * dist_w), 0.0, 0.66);
    }

    let neg_steeper = g_neg >= g_pos;
    let stop_at = 0.25 * max(g_neg, g_pos);
    let l_local = 0.5 * (select(l_pos, l_neg, neg_steeper) + lm);

    var step_len = select(px.x, px.y, horizontal);
    if (neg_steeper) {
        step_len = -step_len;
    }
    var start = uv;
    if (horizontal) {
        start.y = start.y + 0.5 * step_len;
    } else {
        start.x = start.x + 0.5 * step_len;
    }
    let along = select(vec2<f32>(0.0, px.y), vec2<f32>(px.x, 0.0), horizontal);

    // Walk along the edge both ways until the luma leaves the local average by `stop_at`.
    var p_neg = start - along;
    var p_pos = start + along;
    var d_neg = zp_lp(p_neg) - l_local;
    var d_pos = zp_lp(p_pos) - l_local;
    var done_neg = abs(d_neg) >= stop_at;
    var done_pos = abs(d_pos) >= stop_at;
    for (var i = 0; i < ZP_SEARCH; i = i + 1) {
        if (done_neg && done_pos) {
            break;
        }
        let step_along = along * ZP_STRIDES[i];
        if (!done_neg) {
            p_neg = p_neg - step_along;
            d_neg = zp_lp(p_neg) - l_local;
            done_neg = abs(d_neg) >= stop_at;
        }
        if (!done_pos) {
            p_pos = p_pos + step_along;
            d_pos = zp_lp(p_pos) - l_local;
            done_pos = abs(d_pos) >= stop_at;
        }
    }

    let dist_neg = select(uv.y - p_neg.y, uv.x - p_neg.x, horizontal);
    let dist_pos = select(p_pos.y - uv.y, p_pos.x - uv.x, horizontal);
    let neg_closer = dist_neg < dist_pos;
    let dist_min = min(dist_neg, dist_pos);
    let span = max(dist_neg + dist_pos, 1e-6);
    let end_delta = select(d_pos, d_neg, neg_closer);
    // Only shift if the nearer end of the edge steps the right way for this pixel; otherwise the pixel already is the edge.
    let correct_side = (end_delta < 0.0) != (lm < l_local);
    let ridge_damp = smoothstep(0.0, 0.75, sym_ridge);
    let edge_offset = select(0.0, 0.5 - dist_min / span, correct_side) * (1.0 - ridge_damp);

    var target_uv = uv;
    if (horizontal) {
        target_uv.y = target_uv.y + edge_offset * step_len;
    } else {
        target_uv.x = target_uv.x + edge_offset * step_len;
    }
    var edge_rgb = max(textureSampleLevel(previous, linear_sampler, target_uv, 0.0).rgb, vec3<f32>(0.0));
    let hdr_w = smoothstep(0.78, 0.90, l_max);
    if (hdr_w > 0.001 && edge_offset > 0.0) {
        let step_vec = select(vec2<f32>(step_len, 0.0), vec2<f32>(0.0, step_len), horizontal);
        let c_step = max(textureSampleLevel(previous, linear_sampler, uv + step_vec, 0.0).rgb, vec3<f32>(0.0));
        edge_rgb = mix(edge_rgb, zp_hdr_mix(c, c_step, edge_offset), hdr_w);
    }
    let perp_w = clamp(max(sym_ridge, ridge_ratio * smoothstep(0.10, 0.34, range) * 0.85) * dist_w * 0.68, 0.0, 0.68);
    if (perp_w > 0.001) {
        let c_perp = zp_hdr_mix(select(sw.rgb, sn.rgb, horizontal), select(se.rgb, ss.rgb, horizontal), 0.5);
        edge_rgb = zp_hdr_mix(edge_rgb, c_perp, perp_w);
    }

    let r_ring = (2.0 * (
        sn.rgb / (1.0 + min(zn_luma(sn.rgb), 1.0e4))
        + ss.rgb / (1.0 + min(zn_luma(ss.rgb), 1.0e4))
        + sw.rgb / (1.0 + min(zn_luma(sw.rgb), 1.0e4))
        + se.rgb / (1.0 + min(zn_luma(se.rgb), 1.0e4)))
        + (snw.rgb / (1.0 + min(zn_luma(snw.rgb), 1.0e4))
        + sne.rgb / (1.0 + min(zn_luma(sne.rgb), 1.0e4))
        + ssw.rgb / (1.0 + min(zn_luma(ssw.rgb), 1.0e4))
        + sse.rgb / (1.0 + min(zn_luma(sse.rgb), 1.0e4)))) / 12.0;
    let l_ring = min(zn_luma(r_ring), 0.9999);
    let c_ring = max(r_ring / (1.0 - l_ring), vec3<f32>(0.0));
    let ring_w = subpix * (1.0 - 0.55 * edge_offset);
    return vec4<f32>(zp_hdr_mix(edge_rgb, c_ring, ring_w), 1.0);
}

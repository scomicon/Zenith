// src: Tomasi and Manduchi 1998, Bilateral Filtering for Gray and Color Images (depth- and normal-weighted filter); Jimenez et al., SIGGRAPH 2016 (GTAO multi-bounce approximation); screen-space contact shadows; Wenzel, GDC 2006 and Hillaire, EGSR 2020 (height fog and aerial perspective); Perlin 2002 (3D quintic value noise and domain-warped volumetric fBm); Horizon Shader API 0.2 (surface_at, kept biome weights).
// Pass 6: apply ambient occlusion, screen-space contact shadows, height fog / aerial perspective and volumetric light to the world's picture.
//
// First pass that advances `previous`: input.color is the world's picture.
//
// AO filter: centered 3x3 cross-bilateral filter over `ao`, weighting each tap by stored camera distance
// (`ao.g`) and decoded surface normal (`ao.b` vs `surface_at`), so occlusion never bleeds across
// depth discontinuities or orthogonal block risers and tops (Tomasi & Manduchi, ICCV 1998).
//
// AO is applied to the final colour, since the material stage's light is already summed there: it is
// weakened where the pixel is bright (direct sunlight hides contact shadows less than ambient light does).
// That falloff, 1 / (1 + 0.35 luma), is an own heuristic.
//
// Light shafts: a continuous 4x4 tent smooths ray-march jitter, with a depth test
// per tap. Mixing sky haze across a block silhouette creates a shifted duplicate
// contour. Sky/terrain and discontinuous surface depths must stay separate.
//
// View bob: the engine draws sky/sky.wgsl along the ray through the bobbed projection, as it draws the terrain,
// the sun and the moon, so the sky needs no correction here or in the sky stage. End and Nether skies
// (`dimension == 1 / -1`) are rendered here directly via `zp_sky_ray`, which also reads the bobbed projection.

override ao_strength: f32 = 1.0;
override volumetric_light: f32 = 0.6;
override contact_shadows: bool = true;
// The Zenith Engine mod casts the sun's shadows near the camera: no contact shadows on top of them.
override engine_shadows: bool = false;
override quality_mode: u32 = 1u;
override atmospheric_fog: f32 = 0.1;

const ZP_AO_POWER: f32 = 1.20;
const ZP_ATMO_HORIZON: vec2<f32> = vec2<f32>(0.04, 0.32); // elevations of the sky the aerial perspective takes
const ZP_ATMO_AMBIENT_GAIN: f32 = 0.72;
const ZP_CONTACT_STEPS: vec4<i32> = vec4<i32>(8, 12, 16, 28);

// J. Jimenez, X. Wu, A. Pesce, A. Jarosz, SIGGRAPH 2016: Multi-bounce GTAO approximation.
fn zp_gtao_multibounce(visibility: f32, albedo: vec3<f32>) -> vec3<f32> {
    let x = clamp(visibility, 0.0, 1.0);
    let alb = clamp(albedo, vec3<f32>(0.0), vec3<f32>(0.95));
    let a =  2.0404 * alb - vec3<f32>(0.3324);
    let b = -4.7951 * alb + vec3<f32>(0.6417);
    let c =  2.7552 * alb + vec3<f32>(0.6903);
    let bounce = max(vec3<f32>(x), ((x * a + b) * x + c) * x);
    return clamp(mix(vec3<f32>(x), bounce, 0.78), vec3<f32>(0.0), vec3<f32>(1.0));
}

fn zp_estimate_albedo(colour: vec3<f32>) -> vec3<f32> {
    let luma = zn_luma(colour);
    let max_c = max(max(colour.r, colour.g), max(colour.b, 1e-4));
    let chroma = colour / max_c;
    let refl_mag = clamp(pow(luma / (luma + 0.35), 0.45) * 0.78, 0.24, 0.82);
    return clamp(chroma * refl_mag, vec3<f32>(0.02), vec3<f32>(0.88));
}

fn zp_contact_shadow(input: PostInput, P: vec3<f32>, dist: f32, colour: vec3<f32>) -> f32 {
    if (!contact_shadows || engine_shadows || frame.dimension != 0 || frame.has_shadow == 0u || frame.eye_in != 0u) {
        return 0.0;
    }
    let dist_fade = smoothstep(0.25, 0.65, dist) * (1.0 - smoothstep(10.0, 20.0, dist));
    if (dist_fade <= 0.001) {
        return 0.0;
    }
    let L = frame.light_direction;
    let body_w = zn_celestial_weights(frame.sun_direction.y, frame.moon_direction.y);
    let light_elev = max(body_w.x, body_w.y * 0.18);
    let storm = clamp(frame.rain * 0.72 + frame.thunder * 0.28, 0.0, 1.0);
    let weather_w = 1.0 - storm * 0.75;
    if (light_elev * weather_w <= 0.01 || L.y <= 0.04) {
        return 0.0;
    }
    let surf = surface_at(vec2<i32>(input.pixel));
    if (!surf.present || (surf.data > 0.5 && surf.data < 1.5)) {
        return 0.0;
    }
    let N = normalize(surf.normal);
    if (dot(N, L) <= 0.06) {
        return 0.0;
    }

    // Gate on macro shadow map so caves, deep interiors, and already-shadowed walls stay untouched.
    let sp = shadow_position(P + N * 0.06 + L * 0.04);
    if (sp.x <= 0.001 || sp.x >= 0.999 || sp.y <= 0.001 || sp.y >= 0.999 || sp.z <= 0.0 || sp.z >= 1.0) {
        return 0.0;
    }
    let sm_vis = textureSampleCompareLevel(shadow_map, shadow_sampler, sp.xy, sp.z);
    let sm_gate = smoothstep(0.12, 0.75, sm_vis);
    if (sm_gate <= 0.001) {
        return 0.0;
    }

    let steps = ZP_CONTACT_STEPS[min(quality_mode, 3u)];
    let max_len = mix(0.55, 0.95, clamp(dist / 24.0, 0.0, 1.0));
    let Q0 = P + N * (0.025 + 0.0018 * dist);
    let dt = max_len / f32(steps);
    let jitter = zn_ign(input.pixel, 0u);
    let thickness = clamp(0.10 + 0.008 * dist, 0.10, 0.28);

    let ss_dims = vec2<i32>(textureDimensions(scene_surface));
    let ss_max = max(ss_dims - vec2<i32>(1), vec2<i32>(0));
    var occ = 0.0;
    for (var i = 0; i < 16; i = i + 1) {
        if (i >= steps) {
            break;
        }
        let t = dt * (f32(i) + 0.5 + jitter);
        let Q = Q0 + L * t;
        let clip = frame.projection * (frame.view * vec4<f32>(Q, 1.0));
        if (clip.w <= 0.05) {
            break;
        }
        let ray_uv = vec2<f32>(clip.x / clip.w * 0.5 + 0.5, 0.5 - clip.y / clip.w * 0.5);
        if (any(ray_uv <= vec2<f32>(0.001)) || any(ray_uv >= vec2<f32>(0.999))) {
            break;
        }
        if (length((ray_uv - input.uv) * frame.resolution) < 1.25) {
            continue;
        }
        let ss_cell = clamp(vec2<i32>(ray_uv * vec2<f32>(ss_dims)), vec2<i32>(0), ss_max);
        let ss = bitcast<vec4<f32>>(textureLoad(scene_surface, ss_cell, 0));
        let sd = ss.w;
        if (sd <= 0.0 || (ss.z > 0.5 && ss.z < 1.5)) {
            continue;
        }
        let ndc_z = clip.z / clip.w;
        if (ndc_z < sd) {
            let S = view_position(ray_uv, sd);
            let delta = length(Q) - length(S);
            let step_h = dot(S - P, N);
            if (delta > 0.015 && delta < thickness && step_h > 0.14) {
                let edge = min(min(ray_uv.x, 1.0 - ray_uv.x), min(ray_uv.y, 1.0 - ray_uv.y));
                let edge_fade = smoothstep(0.0, 0.04, edge);
                let ray_fade = 1.0 - smoothstep(0.65, 1.0, t / max_len);
                let step_fade = smoothstep(0.14, 0.28, step_h);
                occ = max(occ, edge_fade * ray_fade * step_fade);
                break;
            }
        }
    }

    let foliage_scale = select(1.0, 0.55, surf.data > 0.5);
    let emissive_guard = 1.0 / (1.0 + zn_luma(colour) * 0.45);
    return clamp(0.34 * occ * dist_fade * light_elev * weather_w * sm_gate * foliage_scale * emissive_guard, 0.0, 0.38);
}

// Reuse the existing fog control for outdoor biome lighting.
fn zp_outdoor_climate() -> vec3<f32> {
    if atmospheric_fog <= 0.001 || frame.dimension != 0 || frame.eye_in != 0u
        || frame.blindness > 0.0 || frame.darkness > 0.0 || frame.night_vision > 0.0 {
        return vec3<f32>(0.0);
    }
    return textureLoad(zp_climate, vec2<i32>(0, 32), 0).rgb * min(atmospheric_fog, 1.0);
}

fn zp_climate_irradiance(colour: vec3<f32>, climate: vec3<f32>, strength: f32) -> vec3<f32> {
    let gain = vec3<f32>(1.0) + climate.x * vec3<f32>(0.14, 0.035, -0.19)
        + climate.y * vec3<f32>(-0.03, 0.015, 0.025) + climate.z * vec3<f32>(-0.11, 0.025, 0.19);
    let neutral_gain = gain / max(0.01, dot(gain, vec3<f32>(0.2126, 0.7152, 0.0722)));
    return mix(colour, colour * neutral_gain, strength * (1.0 - smoothstep(0.85, 2.0, zn_luma(colour))));
}

fn zp_climate_haze(day_haze: vec3<f32>, climate: vec3<f32>) -> vec3<f32> {
    let weight = clamp(dot(climate, vec3<f32>(0.63, 0.79, 0.61)), 0.0, 1.0);
    let tint = climate.x * vec3<f32>(0.53, 0.36, 0.19) * 0.63
        + climate.y * vec3<f32>(0.24, 0.31, 0.36) * 0.79
        + climate.z * vec3<f32>(0.34, 0.49, 0.69) * 0.61;
    return day_haze * (1.0 - weight) + tint;
}

// Clean-room 3D value noise (Perlin 2002 quintic fade) & 2-octave volumetric fBm for swirling fog/mist wisps.
fn zp_hash31(p: vec3<f32>) -> f32 {
    let q = fract(p * vec3<f32>(0.1031, 0.1030, 0.0973));
    let r = q + dot(q, q.yxz + vec3<f32>(33.33));
    return fract((r.x + r.y) * r.z);
}

fn zp_vnoise3(p: vec3<f32>) -> f32 {
    let i = floor(p);
    let f = fract(p);
    let u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    let n000 = zp_hash31(i);
    let n100 = zp_hash31(i + vec3<f32>(1.0, 0.0, 0.0));
    let n010 = zp_hash31(i + vec3<f32>(0.0, 1.0, 0.0));
    let n110 = zp_hash31(i + vec3<f32>(1.0, 1.0, 0.0));
    let n001 = zp_hash31(i + vec3<f32>(0.0, 0.0, 1.0));
    let n101 = zp_hash31(i + vec3<f32>(1.0, 0.0, 1.0));
    let n011 = zp_hash31(i + vec3<f32>(0.0, 1.0, 1.0));
    let n111 = zp_hash31(i + vec3<f32>(1.0, 1.0, 1.0));
    let nx00 = mix(n000, n100, u.x);
    let nx10 = mix(n010, n110, u.x);
    let nx01 = mix(n001, n101, u.x);
    let nx11 = mix(n011, n111, u.x);
    return mix(mix(nx00, nx10, u.y), mix(nx01, nx11, u.y), u.z);
}

fn zp_fbm3(p: vec3<f32>) -> f32 {
    let v0 = zp_vnoise3(p);
    let v1 = zp_vnoise3(p * 2.09 + vec3<f32>(13.7, 7.3, 19.1));
    return v0 * 0.64 + v1 * 0.36;
}

// Analytical exponential height fog (Wenzel, GDC 2006) & aerial perspective with 3D domain-warped volumetric wisps.
// Leaves caves (low eye sky-light), underwater, vision effects, render boundary, and The End untouched.
fn zp_atmospheric_fog(P: vec3<f32>, dist: f32, colour_in: vec3<f32>, climate: vec3<f32>, surface: bool) -> vec3<f32> {
    var colour = colour_in;
    if (atmospheric_fog <= 0.001 || frame.eye_in != 0u || frame.blindness > 0.0 || frame.darkness > 0.0 || dist < 2.0) {
        return colour;
    }
    if (frame.dimension == 1) {
        return colour;
    }
    let vf = select(0.0, clamp(vanilla_fog(P), 0.0, 1.0), surface);
    let edge_guard = 1.0 - smoothstep(0.15, 0.85, vf);
    let ray_dir = P / max(dist, 1e-3);
    let drift_xz = zn_water_mist_drift(frame.time) * 0.45;

    if (frame.dimension == -1) {
        if (edge_guard <= 0.001) {
            return colour;
        }
        var n_t = array<f32, 2>(28.0, 64.0);
        var n_w = array<f32, 2>(smoothstep(16.0, 38.0, dist), smoothstep(38.0, 80.0, dist));
        var ash_sum = 0.0;
        var ash_w = 0.0;
        for (var k = 0; k < 2; k = k + 1) {
            let bw = n_w[k];
            if bw <= 0.001 { continue; }
            let wp = ray_dir * n_t[k] + frame.camera_position;
            let q = vec3<f32>(wp.x * 0.036 + drift_xz.x, wp.y * 0.048 - frame.time * 0.028, wp.z * 0.036 + drift_xz.y);
            let w = zp_vnoise3(q * 0.85);
            let v = zp_fbm3(q + vec3<f32>(w - 0.5, (w - 0.5) * 0.45, 0.5 - w) * 1.25);
            ash_sum = ash_sum + v * bw;
            ash_w = ash_w + bw;
        }
        let ash_raw = select(0.5, ash_sum / max(ash_w, 1e-4), ash_w > 0.001);
        let ash_wisp = mix(0.5, smoothstep(0.24, 0.78, ash_raw), clamp(ash_w, 0.0, 1.0));
        let fog_scale = clamp(0.45 + atmospheric_fog * 0.55, 0.0, 1.25) * smoothstep(0.0, 0.04, atmospheric_fog);
        let depth_mist = (1.0 - exp(-max(dist - 4.0, 0.0) * 0.022 * fog_scale)) * 0.26;
        let ash_mist = (1.0 - exp(-max(dist - 16.0, 0.0) * 0.008 * atmospheric_fog)) * 0.18;
        let n_fog = clamp((depth_mist + ash_mist) * edge_guard * mix(0.78, 1.26, ash_wisp), 0.0, 0.38);
        let n_base = (max(frame.fog_color, vec3<f32>(0.035, 0.012, 0.005)) + vec3<f32>(0.024, 0.008, 0.002))
            * (1.0 + smoothstep(0.1, -0.3, ray_dir.y) * 0.35);
        let n_col = n_base * mix(0.88, 1.14, ash_wisp);
        return mix(colour, n_col, n_fog);
    }

    let world_y1 = frame.camera_position.y + P.y;
    let outdoor_w = max(smoothstep(0.12, 0.65, frame.eye_light_smooth.y), smoothstep(42.0, 96.0, dist) * smoothstep(52.0, 66.0, world_y1));
    if (outdoor_w <= 0.001) {
        return colour;
    }
    // Aerial perspective through the shared medium (shared/fog.wgsl): the surface is dimmed by the closed-form
    // transmittance and the medium adds the sky light it scatters (the sun's share, shadowed, is volumetric.wgsl's).
    // The material stage faded the far terrain into the render-distance fog colour (zn_fog_surface). Swap that colour
    // for the aerial perspective's, in the same gamma blend, so the edge of the loaded terrain melts into the haze.
    let ambient = zp_atmo_ambient(ray_dir, climate);
    if vf > 0.001 && zn_overworld_air_fog() {
        let swapped = pow(max(colour, vec3<f32>(0.0)), vec3<f32>(1.0 / 2.2))
            + vf * (pow(ambient, vec3<f32>(1.0 / 2.2)) - pow(zn_overworld_fog_rgb(), vec3<f32>(1.0 / 2.2)));
        colour = pow(max(swapped, vec3<f32>(0.0)), vec3<f32>(2.2));
    }
    let medium = zn_atmo_medium(atmospheric_fog);
    let transmittance = exp(-zn_atmo_optical_depth(frame.camera_position.y, ray_dir.y, dist, medium));
    let fogged = colour * transmittance + ambient * (vec3<f32>(1.0) - transmittance);
    return mix(colour_in, fogged, outdoor_w);
}

// Haze over a sky pixel: the Mie media only, the sky stage having its own Rayleigh air.
fn zp_sky_haze(direction: vec3<f32>, colour: vec3<f32>, climate: vec3<f32>) -> vec3<f32> {
    if atmospheric_fog <= 0.001 || frame.eye_in != 0u || frame.blindness > 0.0 || frame.darkness > 0.0 {
        return colour;
    }
    let outdoor_w = smoothstep(0.12, 0.65, frame.eye_light_smooth.y);
    if outdoor_w <= 0.001 {
        return colour;
    }
    let medium = zn_atmo_medium(atmospheric_fog);
    let distance = zn_atmo_sky_distance(direction);
    let transmittance = exp(-zn_atmo_optical_depth_mie(frame.camera_position.y, direction.y, distance, medium));
    let fogged = colour * transmittance + zp_atmo_ambient(direction, climate) * (1.0 - transmittance);
    return mix(colour, fogged, outdoor_w);
}

// Sky light scattered by the medium toward the camera: the sky just above the horizon in the ray's azimuth
// (the 64x32 sky-view LUT), so distant terrain fades into the horizon it stands against. Storms and the biome
// climate tint it as before.
fn zp_atmo_ambient(ray_dir: vec3<f32>, climate: vec3<f32>) -> vec3<f32> {
    let sun_elev = frame.sun_direction.y;
    let daylight = smoothstep(-0.04, 0.20, sun_elev);
    let storm = clamp(frame.rain * 0.72 + frame.thunder * 0.28, 0.0, 1.0);
    var ambient = mix(vec3<f32>(0.005, 0.009, 0.019), max(frame.sky_color, vec3<f32>(0.10, 0.18, 0.34)), daylight);
    let horizon_dir = vec3<f32>(ray_dir.x, clamp(ray_dir.y, ZP_ATMO_HORIZON.x, ZP_ATMO_HORIZON.y), ray_dir.z);
    let lut = textureSampleLevel(zp_climate, linear_sampler, zn_sky_lut_uv(horizon_dir), 0.0);
    if lut.a > 0.5 {
        ambient = lut.rgb;
    }
    ambient = mix(ambient, zp_climate_haze(ambient, climate), 0.12);
    let overcast = mix(vec3<f32>(0.009, 0.013, 0.022), vec3<f32>(0.18, 0.22, 0.27), daylight);
    return mix(ambient * ZP_ATMO_AMBIENT_GAIN, overcast, storm * 0.75);
}

fn zp_ao_decode_normal(key: f32) -> vec3<f32> {
    let k = u32(round(key));
    let q = vec3<f32>(
        f32(k & 7u),
        f32((k >> 3u) & 7u),
        f32((k >> 6u) & 7u),
    );
    let n = (q / 7.0) * 2.0 - vec3<f32>(1.0);
    let len2 = dot(n, n);
    return select(vec3<f32>(0.0, 1.0, 0.0), n * inverseSqrt(len2), len2 > 1e-6);
}

fn zp_ao_filtered(uv: vec2<f32>, dist: f32) -> f32 {
    let dims_i = vec2<i32>(textureDimensions(ao));
    let dims = vec2<f32>(dims_i);
    let max_texel = max(dims_i - vec2<i32>(1, 1), vec2<i32>(0, 0));
    let center = clamp(vec2<i32>(round(uv * dims - vec2<f32>(0.5))), vec2<i32>(0, 0), max_texel);

    let res_i = max(vec2<i32>(frame.resolution), vec2<i32>(1, 1));
    let surf_texel = clamp(vec2<i32>(uv * frame.resolution), vec2<i32>(0, 0), res_i - vec2<i32>(1, 1));
    let surf = surface_at(surf_texel);
    let has_normal = surf.present && dot(surf.normal, surf.normal) > 0.5;
    let surf_n = select(vec3<f32>(0.0), normalize(surf.normal), has_normal);

    var sum = 0.0;
    var weight = 0.0;
    var depth_sum = 0.0;
    var depth_weight = 0.0;
    for (var y = -1; y <= 1; y = y + 1) {
        for (var x = -1; x <= 1; x = x + 1) {
            let texel = clamp(center + vec2<i32>(x, y), vec2<i32>(0, 0), max_texel);
            let s = textureLoad(ao, texel, 0);
            if (s.g <= 0.0) {
                continue;
            }
            let dw = 1.0 - clamp(abs(s.g - dist) / (0.025 * dist + 0.10), 0.0, 1.0);
            let dw_fb = 1.0 - clamp(abs(s.g - dist) / (0.06 * dist + 0.25), 0.0, 1.0);
            depth_sum = depth_sum + s.r * dw_fb;
            depth_weight = depth_weight + dw_fb;

            var nw = 1.0;
            if (has_normal && s.b > 0.0) {
                let tap_n = zp_ao_decode_normal(s.b);
                nw = smoothstep(0.60, 0.92, max(dot(surf_n, tap_n), 0.0));
            }
            let w = dw * nw;
            sum = sum + s.r * w;
            weight = weight + w;
        }
    }
    let fallback = (depth_sum + 1.5) / (depth_weight + 1.5);
    return (sum + max(0.8 - weight, 0.0) * fallback) / max(weight, 0.8);
}

fn zp_light_filtered(uv: vec2<f32>, depth: f32) -> vec3<f32> {
    let dims = vec2<i32>(textureDimensions(vlight));
    let p = uv * vec2<f32>(dims) - vec2<f32>(0.5);
    let center = vec2<i32>(round(p));
    let f = p - vec2<f32>(center);
    var sum = vec3<f32>(0.0);
    var total = 0.0;
    var nearest = vec3<f32>(0.0);
    var nearest_gap = 1e9;
    for (var y = -1; y <= 1; y++) {
        for (var x = -1; x <= 1; x++) {
            let texel = clamp(center + vec2<i32>(x, y), vec2<i32>(0), dims - vec2<i32>(1));
            let tap_uv = (vec2<f32>(texel) + vec2<f32>(0.5)) / vec2<f32>(dims);
            let tap_depth = depth_at(tap_uv);
            // The closest tap in depth, for pixels no tap matches (see below).
            let gap = abs(tap_depth - depth) / max(max(depth, tap_depth), 1e-6) + select(0.0, 4.0, (depth > 0.0) != (tap_depth > 0.0));
            if gap < nearest_gap {
                nearest_gap = gap;
                nearest = textureLoad(vlight, texel, 0).rgb;
            }
            if ((depth > 0.0) != (tap_depth > 0.0)) { continue; }
            var range_weight = 1.0;
            if (depth > 0.0) {
                // Own choice: relative reversed-depth tolerance; no view-space
                // reconstruction needed for the 9 filter taps.
                let difference = abs(tap_depth - depth) / max(depth, 1e-6);
                // Wide enough that a leaf and the canopy right behind it share samples: a tight test left single
                // noisy taps on foliage, which crawled as the camera moved.
                range_weight = 1.0 - smoothstep(0.08, 0.30, difference);
            }
            let offset = vec2<f32>(f32(x), f32(y));
            let tent = max(vec2<f32>(0.0), vec2<f32>(1.0) - abs(offset - f) * 0.666667);
            let weight = tent.x * tent.y * range_weight;
            sum += textureLoad(vlight, texel, 0).rgb * weight;
            total += weight;
        }
    }
    // Subpixel geometry (a leaf against a gap, a fence post) can have no matching low-resolution sample. Zero there
    // left dark holes in the haze, which flickered on foliage as the camera moved: take the closest tap in depth.
    if total < 1e-3 {
        return nearest;
    }
    return sum / total;
}

// World-axes unit direction of the sky at `uv` for the bobbed projection (matching volumetric.wgsl).
fn zp_sky_ray(uv: vec2<f32>) -> vec3<f32> {
    let clip_xy = vec2<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    let near = frame.projection_inverse * vec4<f32>(clip_xy, 1.0, 1.0);
    let far = frame.projection_inverse * vec4<f32>(clip_xy, 0.0, 1.0);
    let ray_view = far.xyz * near.w - near.xyz * far.w;
    let ray_world = (frame.view_inverse * vec4<f32>(ray_view, 0.0)).xyz;
    let reference = view_position(uv, 0.5);
    let len = length(ray_world);
    if (len < 1e-6) {
        return normalize(reference);
    }
    return select(-ray_world, ray_world, dot(ray_world, reference) >= 0.0) / len;
}

fn zp_snowstorm_weight() -> f32 {
    if frame.dimension != 0 || frame.eye_in != 0u || frame.precipitation != 2u
        || frame.blindness > 0.0 || frame.darkness > 0.0 {
        return 0.0;
    }
    let open_air = smoothstep(0.54, 0.94, frame.eye_light_smooth.y);
    let snow = smoothstep(0.18, 0.96, frame.rain);
    return min(atmospheric_fog, 1.0) * open_air * snow * mix(0.74, 1.0, frame.thunder);
}

fn zp_snowstorm_haze(colour: vec3<f32>, distance: f32, snow: f32) -> vec3<f32> {
    let day = smoothstep(-0.12, 0.20, frame.sun_direction.y);
    let snowlight = mix(vec3<f32>(0.012, 0.019, 0.035), vec3<f32>(0.34, 0.42, 0.52), day);
    let opacity = (1.0 - exp2(-max(distance - 4.0, 0.0) * 0.050)) * snow * 0.94;
    return mix(colour, snowlight, opacity);
}

// Pure 3D world-space volumetric dawn mist integrated strictly along each pixel's unobstructed ray.
// Uses deterministic front-loaded steps with Nyquist-attenuated 3D domain-warped fBm (no screen-space
// footprint projection and no unfiltered per-pixel jitter), preventing object halos and motion shimmer.
fn zp_dawn_mist(
    colour: vec3<f32>,
    direction: vec3<f32>,
    limit: f32,
    strength: f32,
    base_y: f32,
) -> vec3<f32> {
    let eye_height = frame.camera_position.y - base_y;
    let segment = zn_water_mist_segment(eye_height, direction.y, min(limit, 92.0));
    let t_start = max(segment.x, 8.5);
    let t_end = segment.y;
    let span = t_end - t_start;
    if span <= 0.15 { return colour; }

    let n_steps = select(select(select(8u, 10u, quality_mode >= 2u), 16u, quality_mode >= 3u), 6u, quality_mode == 0u);
    let inv_n = 1.0 / f32(n_steps);

    let drift = zn_water_mist_drift(frame.time);
    let dawn_light = smoothstep(-0.16, 0.11, frame.sun_direction.y);
    let core_col = mix(vec3<f32>(0.068, 0.098, 0.150), vec3<f32>(0.25, 0.32, 0.40), dawn_light);
    let crest_col = mix(vec3<f32>(0.125, 0.168, 0.235), vec3<f32>(0.46, 0.53, 0.60), dawn_light);
    let forward = pow(max(dot(direction, frame.sun_direction), 0.0), 4.0)
        * smoothstep(-0.075, 0.10, frame.sun_direction.y);

    var accum = vec3<f32>(0.0);
    var trans = 1.0;
    for (var i = 0u; i < 16u; i = i + 1u) {
        if i >= n_steps || trans < 0.38 { break; }
        let u0 = f32(i) * inv_n;
        let u1 = f32(i + 1u) * inv_n;
        let f0 = mix(u0, u0 * u0, 0.45);
        let f1 = mix(u1, u1 * u1, 0.45);
        let t0 = t_start + span * f0;
        let t1 = t_start + span * f1;
        let dt = t1 - t0;
        let t = 0.5 * (t0 + t1);
        let near_fade = smoothstep(8.5, 22.0, t);
        if near_fade <= 0.001 { continue; }

        let p = direction * t;
        let wp = p + frame.camera_position;
        let h = eye_height + p.y;
        let h_norm = clamp(h / ZN_WATER_MIST_TOP, 0.0, 1.0);

        let q = vec3<f32>(
            wp.x * 0.052 + drift.x * 0.36,
            h * 0.38 - frame.time * 0.024,
            wp.z * 0.052 + drift.y * 0.36,
        );
        let w1 = zp_vnoise3(q * 0.88);
        let w2 = zp_vnoise3(q * 0.88 + vec3<f32>(5.2, 1.3, -3.7));
        let warped = q + vec3<f32>(w1 - 0.5, (w2 - 0.5) * 0.35, w2 - 0.5) * 1.55;
        let v0 = zp_vnoise3(warped * 1.15);
        let detail_w = 1.0 - smoothstep(4.5, 11.5, dt);
        let v1 = select(0.5, zp_vnoise3(warped * 2.38 + vec3<f32>(13.7, 7.3, 19.1)), detail_w > 0.01);
        let vapor = mix(v0, v0 * 0.68 + v1 * 0.32, detail_w);

        // Dense valley core right over water (h = 0..1.1), wispy swirling plumes rising where vapor is thick.
        let ragged_h = h_norm - (vapor - 0.5) * 0.42;
        let base_env = 1.0 - smoothstep(0.06, 0.94, ragged_h);
        let height_env = base_env * base_env;
        let billow = smoothstep(0.24, 0.82, vapor);
        let density = near_fade * height_env * (0.14 + 0.96 * billow);
        if density <= 0.001 { continue; }

        let sun_rim = vec3<f32>(0.76, 0.50, 0.34) * (forward * (0.42 + 0.58 * billow));
        let top_lit = clamp(h_norm * 0.65 + billow * 0.55, 0.0, 1.0);
        let step_col = mix(core_col, crest_col, top_lit) + sun_rim * 0.60;
        let step_alpha = 1.0 - exp(-density * dt * 0.095 * strength);
        accum += trans * step_col * step_alpha;
        trans *= (1.0 - step_alpha);
    }

    trans = max(trans, 0.44);
    return colour * trans + accum;
}

fn post(input: PostInput) -> vec4<f32> {
    var colour = max(input.color.rgb, vec3<f32>(0.0));
    let climate = zp_outdoor_climate();
    let air_light = smoothstep(0.20, 0.70, frame.eye_light_smooth.y)
        * smoothstep(-0.02, 0.16, frame.sun_direction.y) * (1.0 - frame.thunder * 0.45);
    var scene_distance = 160.0;
    var scene_point = vec3<f32>(0.0);

    if (input.depth <= 0.0 && frame.eye_in == 0u) {
        if (frame.dimension == 1) {
            let vis = 1.0 - clamp(max(frame.blindness, frame.darkness), 0.0, 1.0);
            if (vis > 0.001) {
                let d = zp_sky_ray(input.uv);
                let end_sky = zn_sky_end(d, frame.fog_color, frame.resolution.y);
                let fg_excess = max(colour - vec3<f32>(0.025, 0.016, 0.032), vec3<f32>(0.0));
                colour = mix(colour, end_sky + fg_excess, vis);
            }
        } else if frame.dimension == 0 {
            // The haze lies in front of the sky too: thick toward the horizon (and over the void below it), thin
            // overhead, so the sky's horizon, the void and the distant terrain meet in one colour.
            let direction = zp_sky_ray(input.uv);
            colour = zp_sky_haze(direction, colour, climate);
            if dot(climate, climate) > 0.001 && air_light > 0.001 {
                let horizon = 1.0 - smoothstep(0.025, 0.32, abs(direction.y));
                colour = zp_climate_irradiance(colour, climate, air_light * horizon);
            }
        } else if frame.dimension == 0 && dot(climate, climate) > 0.001 && air_light > 0.001 {
            let direction = zp_sky_ray(input.uv);
            let horizon = 1.0 - smoothstep(0.025, 0.32, abs(direction.y));
            colour = zp_climate_irradiance(colour, climate, air_light * horizon);
        } else if (frame.dimension == -1) {
            let vis = 1.0 - clamp(max(frame.blindness, frame.darkness), 0.0, 1.0);
            if (vis > 0.001) {
                let d = zp_sky_ray(input.uv);
                let nether_sky = zn_sky_nether(d, colour, frame.fog_color, frame.time);
                let fg_excess = max(colour - max(frame.fog_color, vec3<f32>(0.025, 0.008, 0.004)) * 1.15, vec3<f32>(0.0));
                colour = mix(colour, nether_sky + fg_excess, vis);
            }
        }
    }

    if (input.depth > 0.0 && (ao_strength > 0.0 || contact_shadows || atmospheric_fog > 0.001)) {
        let P = view_position(input.uv, input.depth);
        scene_point = P;
        let dist = length(P);
        scene_distance = dist;

        if (ao_strength > 0.0) {
            let surf_ao = surface_at(vec2<i32>(input.pixel));
            var visibility = 1.0;
            if (surf_ao.present) {
                visibility = pow(zp_ao_filtered(input.uv, dist), ZP_AO_POWER);
            }
            // Own choice: retain gentle underwater contact shadows without the
            // heavy black halos that obscure the seabed and kelp texture detail.
            let water_ao = mix(1.0, 0.35, select(0.0, 1.0, frame.eye_in == 1u));
            let k = ao_strength * water_ao / (1.0 + 0.35 * zn_luma(colour));
            let k_eff = clamp(min(k, 0.84) + max(k - 0.84, 0.0) * 0.20, 0.0, 0.88);
            let est_albedo = zp_estimate_albedo(colour);
            let ao_rgb = zp_gtao_multibounce(visibility, est_albedo);
            colour = colour * mix(vec3<f32>(1.0), ao_rgb, k_eff);
        }

        let c_shadow = zp_contact_shadow(input, P, dist, colour);
        colour = colour * (1.0 - c_shadow);

        if dot(climate, climate) > 0.001 && air_light > 0.001 {
            colour = zp_climate_irradiance(colour, climate, air_light);
        }
        colour = zp_atmospheric_fog(P, dist, colour, climate, true);
    }

    if (volumetric_light > 0.0) {
        colour = colour + zp_light_filtered(input.uv, input.depth);
    }
    if atmospheric_fog > 0.001 && frame.dimension == 0 && frame.eye_in == 0u
        && frame.blindness <= 0.0 && frame.darkness <= 0.0 && frame.night_vision <= 0.0 {
        let cam_sky = min(frame.eye_light.y, frame.eye_light_smooth.y);
        let mist = zn_water_mist_strength(frame.day_time, frame.rain, frame.downfall, cam_sky)
            * smoothstep(0.60, 0.94, cam_sky);
        if mist > 0.001 {
            var direction = scene_point / max(scene_distance, 0.001);
            if input.depth <= 0.0 {
                direction = zp_sky_ray(input.uv);
            }
            let base_y = select(62.88, frame.water_plane, frame.has_reflection != 0u);
            colour = zp_dawn_mist(colour, direction, scene_distance, mist * min(atmospheric_fog, 1.3), base_y);
        }
    }
    let snow = zp_snowstorm_weight();
    if snow > 0.001 {
        colour = zp_snowstorm_haze(colour, scene_distance, snow);
    }
    return vec4<f32>(colour, 1.0);
}

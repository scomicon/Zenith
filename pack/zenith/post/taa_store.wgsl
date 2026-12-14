// src: Horizon Shader API 0.2 (output persistence target for Temporal Anti-Aliasing); Schied et al., HPG 2017 (linear view-space depth validity in alpha).
// Post pass (`output = "zp_taa_history"`): records pre-FXAA resolved scene and camera-space distance for next frame's TAA pass.

override taa: bool = true;

fn post(input: PostInput) -> vec4<f32> {
    let c = max(input.color.rgb, vec3<f32>(0.0));
    if !taa {
        return vec4<f32>(c, 0.0);
    }
    var dist_marker: f32 = -1.0;
    if input.depth > 0.0 {
        dist_marker = max(length(view_position(input.uv, input.depth)), 0.01);
    }
    return vec4<f32>(c, dist_marker);
}

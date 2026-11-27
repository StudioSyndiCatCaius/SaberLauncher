// Shared helpers for Saber UI shaders: #include "common.glsl".
// The uniforms (screen, rect, tint, glow, params, accent, warn, time, backdrop, texture0) are
// declared by Saber before this file; see themes/README.md.

// This fragment in pixels, top-left origin (the same space as `rect`).
vec2 ui_px() {
	return vec2(gl_FragCoord.x, screen.y - gl_FragCoord.y);
}

// This fragment relative to the centre of `rect`.
vec2 ui_local() {
	return ui_px() - (rect.xy + rect.zw * 0.5);
}

// Signed distance to a rounded box (half size b, corner radius r): < 0 inside.
float sd_round(vec2 p, vec2 b, float r) {
	vec2 q = abs(p) - b + r;
	return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

// Signed distance to `rect` with corner radius r.
float ui_dist(float r) {
	return sd_round(ui_local(), rect.zw * 0.5, r);
}

// The blurred wallpaper (and the menus under an open dialog) at screen pixel px.
vec3 behind(vec2 px) {
	vec2 uv = clamp(vec2(px.x / screen.x, 1.0 - px.y / screen.y), vec2(0.001), vec2(0.999));
	return texture(backdrop, uv).rgb;
}

bool ui_light() {
	return params.z > 0.5;
}

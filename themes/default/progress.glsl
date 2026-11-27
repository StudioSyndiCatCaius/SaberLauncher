// Progress bars (installs, downloads, dialogs). tint = fill colour, glow = track colour (a = their
// alpha), params: x = radius (half the height), y = alpha, w = fraction 0..1 (< 0 = unknown: a sliding segment).
#include "common.glsl"

void main() {
	vec2 px = ui_px();
	vec2 hb = rect.zw * 0.5;
	vec2 c = rect.xy + hb;
	float r = min(params.x, min(hb.x, hb.y));
	float cover = clamp(0.5 - sd_round(px - c, hb, r), 0.0, 1.0);
	if (cover <= 0.0) discard;

	float x0 = rect.x;
	float x1 = rect.x;
	float f = params.w;
	if (f < 0.0) {
		float sw = rect.z * 0.3;
		x0 = rect.x + (rect.z - sw) * fract(time * 1.2);
		x1 = x0 + sw;
	} else if (f > 0.001) {
		x1 = rect.x + max(rect.w, rect.z * min(f, 1.0));
	}
	float fill = 0.0;
	if (x1 > x0) {
		vec2 fh = vec2((x1 - x0) * 0.5, hb.y);
		fill = clamp(0.5 - sd_round(px - vec2(x0 + fh.x, c.y), fh, min(r, fh.x)), 0.0, 1.0);
	}

	// fill over track
	float fa = tint.a * fill;
	float a = fa + glow.a * (1.0 - fa);
	vec3 rgb = a > 0.0 ? (tint.rgb * fa + glow.rgb * glow.a * (1.0 - fa)) / a : tint.rgb;
	finalColor = vec4(rgb, a * cover * params.y);
}

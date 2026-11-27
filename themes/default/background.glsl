// The menus' backdrop when no wallpaper is set (drawn full screen, then shaded like a wallpaper and
// blurred for the glass). tint = the theme's background colour, accent / warn = its colours,
// params: z = light theme. Large, slow colour blobs so the glass has something to bend.
#include "common.glsl"

vec3 orb(vec3 col, vec3 oc, vec2 at, float rad, float sp, float ph) {
	vec2 size = rect.zw;
	vec2 c = size * (at + vec2(0.08 * sin(time * sp + ph), 0.10 * cos(time * sp * 0.8 + ph)));
	float amt = ui_light() ? 70.0 / 255.0 : 95.0 / 255.0;
	float k = clamp(1.0 - length(ui_px() - rect.xy - c) / (max(size.x, size.y) * rad), 0.0, 1.0);
	return mix(col, oc, amt * k);
}

void main() {
	vec3 col = tint.rgb;
	col = orb(col, accent.rgb, vec2(0.22, 0.30), 0.55, 0.07, 0.0);
	col = orb(col, warn.rgb, vec2(0.80, 0.70), 0.50, 0.05, 2.1);
	col = orb(col, mix(accent.rgb, warn.rgb, 0.5), vec2(0.60, 0.15), 0.40, 0.09, 4.2);
	finalColor = vec4(col, params.y);
}

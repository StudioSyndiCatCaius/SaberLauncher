// Minimal: the backdrop when no wallpaper is set. Gradient: the background colour with a soft
// accent glow from the top-left and a dark vignette. Flat: just the colour. Dots: a faint grid.
#include "common.glsl"
#include "minimal.glsl"

void main() {
	vec2 uv = (ui_px() - rect.xy) / max(rect.zw, vec2(1.0));
	vec3 col = paper.rgb;
	if (OPT_BACKDROP < 0.5) {
		float g = exp(-length((uv - vec2(0.22, -0.15)) * vec2(1.0, 1.5)) * 2.2);
		col = mix(col, accent.rgb, g * (ui_light() ? 0.10 : 0.15));
		float g2 = exp(-length((uv - vec2(0.95, 1.15)) * vec2(1.0, 1.4)) * 2.6);
		col = mix(col, warn.rgb, g2 * 0.05);
	} else if (OPT_BACKDROP > 1.5) {
		vec2 c = mod(ui_px() - rect.xy, 28.0) - 14.0;
		col = mix(col, ink.rgb, smoothstep(1.6, 0.6, length(c)) * 0.07);
	}
	float vig = smoothstep(0.35, 1.0, length(uv - 0.5) * 1.3);
	col *= 1.0 - vig * (ui_light() ? 0.06 : 0.25);
	col = m_grain(col);
	finalColor = vec4(col, params.y);
}

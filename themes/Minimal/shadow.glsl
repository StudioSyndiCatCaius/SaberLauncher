// Minimal: a low, wide, soft shadow (cards seem to float a little above the page).
#include "common.glsl"

void main() {
	vec2 hb = rect.zw * 0.5;
	float d = sd_round(ui_local() - vec2(0.0, 10.0), hb, params.x + 4.0);
	float base = ui_light() ? 0.12 : 0.30;
	float a = base * params.y * (1.0 - smoothstep(-8.0, 22.0, d));
	finalColor = vec4(0.0, 0.0, 0.0, clamp(a, 0.0, 1.0));
}

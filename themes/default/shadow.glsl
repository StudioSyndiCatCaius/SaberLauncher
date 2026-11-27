// Soft drop shadow under panels, cards and dialogs. rect = the panel; the quad drawn covers
// rect grown by 32 px on every side. params: x = radius, y = strength (can exceed 1), z = light theme.
#include "common.glsl"

void main() {
	vec2 hb = rect.zw * 0.5;
	float d = sd_round(ui_local() - vec2(0.0, 7.0), hb, params.x + 2.0);
	float base = ui_light() ? 0.16 : 0.32;
	float a = base * params.y * (1.0 - smoothstep(-4.0, 12.0, d));
	finalColor = vec4(0.0, 0.0, 0.0, clamp(a, 0.0, 1.0));
}

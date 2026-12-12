// Minimal: the ring around the focused card / row. No pulse: a crisp accent outline with a small
// gap (Ring / Fill), or the same with a soft halo (Glow).
#include "common.glsl"
#include "minimal.glsl"

void main() {
	float d = ui_dist(params.x);
	float gap = 3.0;
	float w = m_fill() ? 1.5 : 2.0;
	float a = clamp(min(d - gap, gap + w - d) + 0.5, 0.0, 1.0);
	if (m_glow()) {
		float out_d = max(d - gap - w, 0.0);
		a = max(a, exp(-out_d / 8.0) * step(gap + w * 0.5, d) * 0.4);
	}
	finalColor = vec4(glow.rgb, a * params.y);
}

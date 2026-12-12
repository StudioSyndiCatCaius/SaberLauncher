// Minimal: flat panes for panel / card / button / bar (default's panel.glsl etc. include this).
// No refraction, no rim light: a near-solid surface, a faint top sheen, a hairline edge.
// Focus (glow.a) follows the Focus style option; buttons can fill with the accent.
#include "common.glsl"
#include "minimal.glsl"

vec4 glass_pane() {
	vec2 px = ui_px();
	float d = ui_dist(params.x);
	float cover = clamp(0.5 - d, 0.0, 1.0);
	if (cover <= 0.0) discard;

	float solid = max(tint.a, OPT_SOLIDITY);
#if UI_ELEMENT == EL_BAR
	solid = max(solid, min(OPT_SOLIDITY + 0.05, 1.0));
#endif
	vec3 col = mix(behind(px), m_surface(), solid);

	// a faint sheen from the top
	float v = clamp((px.y - rect.y) / max(rect.w, 1.0), 0.0, 1.0);
	col += (ui_light() ? 0.012 : 0.022) * (1.0 - v);

	float f = clamp(glow.a * 1.5, 0.0, 1.0); // focus
#if UI_ELEMENT == EL_BUTTON
	col = mix(col, accent.rgb, f * mix(0.25, 0.62, OPT_ACCENT_BUTTONS));
#else
	if (m_fill()) col = mix(col, glow.rgb, f * 0.18);
	if (m_glow()) col += glow.rgb * f * 0.14 * smoothstep(-22.0, 0.0, d);
#endif

	// hairline edge; focused Ring style: a 2 px accent line
	float w = mix(1.0, m_ring() ? 2.0 : 1.0, f);
	float la = OPT_BORDERS * (ui_light() ? 0.16 : 0.11);
	vec3 line = mix(ink.rgb, glow.rgb, f);
	la = mix(la, m_ring() ? 0.95 : 0.55, f);
	col = mix(col, line, m_edge(d, w) * la);

	col = m_grain(col);
	return vec4(col, cover * params.y);
}

// Minimal: shared helpers for its glass / focus / shadow / background files.
// #include "common.glsl" first. The OPT_* values come from theme.ini; the fallbacks keep these
// files compiling if they're borrowed without it.
#ifndef OPT_SOLIDITY
#define OPT_SOLIDITY 0.9
#endif
#ifndef OPT_BORDERS
#define OPT_BORDERS 1.0
#endif
#ifndef OPT_FOCUS
#define OPT_FOCUS 0.0
#endif
#ifndef OPT_ACCENT_BUTTONS
#define OPT_ACCENT_BUTTONS 1.0
#endif
#ifndef OPT_BACKDROP
#define OPT_BACKDROP 0.0
#endif
#ifndef OPT_GRAIN
#define OPT_GRAIN 0.0
#endif

// focus styles (OPT_FOCUS)
bool m_ring() { return OPT_FOCUS < 0.5; }
bool m_glow() { return OPT_FOCUS > 0.5 && OPT_FOCUS < 1.5; }
bool m_fill() { return OPT_FOCUS > 1.5; }

float m_hash(vec2 p) {
	return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453);
}

vec3 m_grain(vec3 c) {
	return c + (m_hash(floor(ui_px()) + fract(time * 7.0)) - 0.5) * 0.07 * OPT_GRAIN;
}

// The pane colour: the UI theme's panel pulled toward its background, so panes read as neutral
// surfaces rather than coloured glass.
vec3 m_surface() {
	vec3 c = mix(tint.rgb, paper.rgb, 0.35);
	return ui_light() ? c : c + vec3(0.03);
}

// 1 on a band of width w just inside the shape's edge (d = signed distance, < 0 inside).
float m_edge(float d, float w) {
	return clamp(min(d + w, -d) + 0.5, 0.0, 1.0);
}

// Focus ring around the selected card / row. rect = the element; the quad drawn covers rect grown
// by 32 px on every side. glow = accent colour, params: x = radius, y = alpha.
#include "common.glsl"

void main() {
	float d = ui_dist(params.x);
	float pulse = 0.5 + 0.5 * sin(time * 3.2);
	float a = 0.0;
	// three faint halo lines, fading outward
	for (int i = 0; i < 3; i++) {
		float g = 3.0 + float(i) * 3.0;
		float line = clamp(1.0 - abs(d - g - 1.0), 0.0, 1.0);
		a = max(a, line * (70.0 - float(i) * 22.0) / 255.0 * (0.6 + 0.4 * pulse));
	}
	// and a crisp one hugging the element
	float ring = clamp(1.25 - abs(d - 2.75), 0.0, 1.0);
	a = max(a, ring * (150.0 + 80.0 * pulse) / 255.0);
	finalColor = vec4(glow.rgb, a * params.y);
}

// The header and footer strips (their rect runs off the screen edges).
// Same inputs as every glass element: tint (a = frost), glow (a = focus), params = radius, alpha, light, refraction.
#include "glass.glsl"

void main() {
	finalColor = glass_pane();
}

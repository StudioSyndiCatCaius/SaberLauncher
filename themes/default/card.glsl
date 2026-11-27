// Game / app / movie cards on Home, GAMES, APPS, MOVIES (the art is drawn on top).
// Same inputs as every glass element: tint (a = frost), glow (a = focus), params = radius, alpha, light, refraction.
#include "glass.glsl"

void main() {
	finalColor = glass_pane();
}

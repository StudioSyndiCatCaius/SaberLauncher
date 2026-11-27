// Panels: dialogs, settings rows, lists, detail panes, plugin / channel panels.
// Same inputs as every glass element: tint (a = frost), glow (a = focus), params = radius, alpha, light, refraction.
#include "glass.glsl"

void main() {
	finalColor = glass_pane();
}

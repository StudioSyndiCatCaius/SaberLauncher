// Liquid glass pane, shared by panel / card / button / bar: #include "glass.glsl", then
// finalColor = glass_pane();
// The backdrop is sampled through a rounded-rect lens (bent at the rim), tinted by `tint`
// (a = frost), and the edge is lit; `glow` (a = focus strength) colours rim and bezel.
// params: x = corner radius px, y = alpha, z = light theme, w = refraction px.
#include "common.glsl"

vec4 glass_pane() {
	float radius = params.x;
	vec2 px = ui_px();
	vec2 hb = rect.zw * 0.5;
	vec2 p = px - (rect.xy + hb);
	float d = sd_round(p, hb, radius);
	float cover = clamp(0.5 - d, 0.0, 1.0);
	if (cover <= 0.0) discard;

	// outward normal of the rounded rect
	vec2 q = abs(p) - hb + radius;
	vec2 n = (q.x > 0.0 || q.y > 0.0) ? normalize(max(q, vec2(0.0))) : (q.x > q.y ? vec2(1.0, 0.0) : vec2(0.0, 1.0));
	n *= vec2(p.x < 0.0 ? -1.0 : 1.0, p.y < 0.0 ? -1.0 : 1.0);

	// bezel: 0 across the flat middle, 1 at the rim; the backdrop bends inward there
	float bezel = max(min(min(hb.x, hb.y), radius * 1.5 + 10.0), 1.0);
	float e = clamp(1.0 + d / bezel, 0.0, 1.0);
	float bend = e * e * e;
	vec2 off = -n * bend * params.w;
	vec3 col = vec3(behind(px + off * 1.12).r, behind(px + off).g, behind(px + off * 0.88).b);

	float lum = dot(col, vec3(0.299, 0.587, 0.114));
	col = mix(vec3(lum), col, 1.35);
	col = mix(col, tint.rgb, tint.a);

	vec3 white = vec3(1.0);
	float v = clamp((px.y - rect.y) / max(rect.w, 1.0), 0.0, 1.0);
	col = mix(col, white, (1.0 - v) * (0.05 + 0.05 * params.z));
	col = mix(col, white, bend * (0.10 + 0.08 * params.z));

	// specular rim: bright where the edge faces the light (top-left) and its opposite corner
	vec2 L = normalize(vec2(-0.55, -0.85));
	float spec = pow(abs(dot(n, L)), 2.0);
	float rim = clamp(1.0 + d / 1.6, 0.0, 1.0);
	float inner = clamp(1.0 + (d + 1.6) / 2.0, 0.0, 1.0) * (1.0 - rim);
	col *= 1.0 - inner * 0.10;
	col = mix(col, white, rim * (0.16 + 0.64 * spec));

	col = mix(col, glow.rgb, rim * glow.a * 0.85);
	col += glow.rgb * bend * 0.22 * glow.a;

	return vec4(col, cover * params.y);
}

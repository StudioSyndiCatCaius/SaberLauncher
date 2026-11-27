# Saber UI shader themes

Every folder here is a theme. Pick one in **Settings > UI shaders** (Saber.ini `ui_shaders=<folder>`).
Colours still come from **Settings > UI theme**; a shader theme decides *how* things are drawn,
and it gets the active colours as uniforms.

Shipped themes:

- `default`: liquid glass. The blurred backdrop bends at the rims, with specular edges and a pulsing focus halo.
- `Neon`: a sci-fi HUD. Chamfered (cut-corner) smoked panes with scanlines, corner brackets and
  glowing edges; pill buttons become hexagons. Focus is a targeting reticle whose brackets breathe in
  and out. Progress bars are segmented LED meters. Header and footer carry ruler ticks, and the
  no-wallpaper background is a grid horizon. Ships `neon.glsl` (shape helpers), `glass.glsl`
  (restyling panel / card / button at once), `bar`, `shadow`, `focus`, `progress`, `background`.
- `Matte`: flat paper / neo-brutalist. Opaque grainy panes with small corners and ink borders,
  hard offset block shadows (no blur), and a solid outline focus with a hatched offset copy behind
  it. Progress bars are chunky and striped, header and footer get a thick accent rule, and the
  background is dot-grid paper with flat shapes. Ships `matte.glsl` (helpers), `glass.glsl`,
  `button`, `bar`, `shadow`, `focus`, `progress`, `background`.

Neither ships `blur.glsl`, so both use default's.

A theme only needs the files it changes. For each element, Saber looks for
`themes/<theme>/<element>.glsl` (or `.frag` / `.fs`), then `themes/default/<element>.glsl`, then the
copy of `themes/default` built into Saber.exe. If a file doesn't compile, Saber falls back the
same way and writes the error to `APP/themes.log`. To reload a shader you edited, step the
setting away and back.

GLSL 3.30 only. Saber draws through OpenGL, so HLSL files can't be used.

## Elements

| File             | Draws                                                                |
|------------------|----------------------------------------------------------------------|
| `panel.glsl`     | dialogs, settings rows, lists, detail panes, plugin / channel panels |
| `card.glsl`      | game / app / movie cards and plugin-view tiles (art goes on top)     |
| `button.glsl`    | buttons, the header's sliding tab lens, slider knobs                 |
| `bar.glsl`       | the header and footer strips (their rect runs off the screen edges)  |
| `shadow.glsl`    | the soft shadow under panels and cards                               |
| `focus.glsl`     | the ring around the focused card / row                               |
| `progress.glsl`  | progress bars                                                        |
| `background.glsl`| the backdrop when no wallpaper is set                                |
| `blur.glsl`      | the blur of what sits behind the glass                               |

`common.glsl` and `glass.glsl` aren't elements. They hold shared code that other files pull in with
`#include "file.glsl"`. Includes resolve the same way: the theme's own copy first, then default's.
Each file is included only once. A theme can restyle all four glass elements just by shipping its
own `glass.glsl` with a `vec4 glass_pane()`.

## The model: same inputs for every element

Saber puts this before every file, so don't write a `#version` line (one is ignored if present):

```glsl
#version 330
in vec2 fragTexCoord;        // raylib's quad uv (blur uses it; others use gl_FragCoord)
in vec4 fragColor;
out vec4 finalColor;         // write the result here
uniform sampler2D texture0;  // blur: the image being blurred
uniform sampler2D backdrop;  // the blurred wallpaper (+ menus under an open dialog)
uniform vec2  screen;        // framebuffer size, px
uniform vec4  rect;          // the element: x, y, w, h in px, top-left origin
uniform vec4  tint;          // fill colour rgb; a = how much of it (frost / fill alpha)
uniform vec4  glow;          // highlight rgb; a = strength (focus); progress: the track colour
uniform vec4  params;        // x = corner radius px, y = alpha (fade), z = 1 on light UI themes,
                             // w = per element (see below)
uniform vec4  accent;        // the UI theme's accent colour
uniform vec4  warn;          // the UI theme's second colour
uniform float time;          // seconds
```

`params.w` depends on the element. Glass elements: refraction in px. `progress`: the fraction
0..1 (< 0 means unknown: draw something indeterminate). `blur`: `params.xy` is the
blur direction (one texel step; 0 means copy).

Quad sizes: glass elements and `progress` draw their `rect` plus 1 px. `shadow` and `focus` draw `rect`
grown by 32 px on every side, so they can paint outside it. `background` covers the screen.
`discard` / alpha 0 anything outside your shape.

`common.glsl` gives `ui_px()` (this pixel, same space as `rect`), `ui_local()` (relative to the
rect's centre), `sd_round(p, half_size, radius)`, `ui_dist(radius)`, `behind(px)` (the backdrop
at a pixel) and `ui_light()`.

## Example: flat panels

`themes/flat/panel.glsl`. Everything else stays default:

```glsl
#include "common.glsl"

void main() {
	float d = ui_dist(params.x);
	if (d > 0.5) discard;
	vec3 col = mix(behind(ui_px()), tint.rgb, 0.85);
	col = mix(col, glow.rgb, glow.a * clamp(1.0 + d / 2.0, 0.0, 1.0));  // focus outline
	finalColor = vec4(col, clamp(0.5 - d, 0.0, 1.0) * params.y);
}
```

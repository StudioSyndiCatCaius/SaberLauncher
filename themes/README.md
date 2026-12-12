# Saber UI shader themes

Every folder here is a theme. Pick one in **Settings > UI shaders** (Saber.ini `ui_shaders=<folder>`).
Colours still come from **Settings > UI theme**; a shader theme decides *how* things are drawn:
its shaders draw the elements, and its `theme.css` sets the layout Saber draws around them
(corners, blur, card style, header tabs, headings...), the way CSS styles a page. Saber has no
manual layout settings: a theme can offer options of its own (`@option`), which show up in
**Settings > Shader options**.

Themes are read from `themes/` next to Saber.exe (where the store installs them) and, in dev, the
repo's `themes/` one folder up. A theme in both comes from the first.

Shipped themes:

- `Minimal`: flat, quiet panes with hairline edges, inspired by modern launcher storefronts. Art-first
  cards (the box art fills the card, the title sits under it, centred), crisp non-pulsing focus rings,
  no refraction. Options: pane opacity, hairline edges, focus style (Ring / Glow / Fill), accent
  buttons, backdrop (Gradient / Flat / Dots), film grain. Pairs well with the **Midnight** UI theme.
  Ships `info.toml`, `theme.css`, `minimal.glsl` (helpers), `glass.glsl`, `focus`, `shadow`, `background`.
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

None of them ships `blur.glsl`, so they all use default's.

A theme only needs the files it changes. For each element, Saber looks for
`themes/<theme>/<element>.glsl` (or `.frag` / `.fs`), then `themes/default/<element>.glsl`, then the
copy of `themes/default` built into Saber.exe. If a file doesn't compile, Saber falls back the
same way and writes the error to `APP/themes.log`. Saved edits are picked up on their own: Saber
checks the theme folders in use once a second and reloads when a file changes (or use **Reload
shaders** in Shader options).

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

## info.toml: name and description

```toml
name = "Minimal"
description = "One line shown in the UI shaders picker and at the top of Shader options."
author = "You"
version = "1.0"
```

## theme.css: layout and options

A small CSS dialect: `selector { property: value; }`, `/* comments */`, `a, b { }` for several
selectors, `px` optional on numbers. No nesting, no cascade beyond what's listed, and no `;` inside
values. Anything left out keeps Saber's default (`themes/default/theme.css` lists every property
at its default value).

| Selector    | Property      | Values (default)                                                      |
|-------------|---------------|-----------------------------------------------------------------------|
| `:root`     | `radius`      | px (18): corners of panels, cards, buttons, dialogs                   |
|             | `blur`        | 0..3 (1): blur of the backdrop behind panes; 0 = sharp                |
|             | `refraction`  | 0..3 (1): scales the glass bending passed as `params.w`               |
|             | `shadow`      | 0..3 (1): scales shadow strength                                      |
| `wallpaper` | `dim`         | 0..2 (1): the shading over the wallpaper                              |
| `header`    | `tab-style`   | `lens` (glass lens) / `underline` (accent bar) / `plain`              |
|             | `logo`        | `bar` / `none`: the accent bar left of SABER                          |
| `heading`   | `color`       | `accent` / `text` / `muted`: section titles (SETTINGS, INSERTED...)   |
|             | `font-size`   | px (15)                                                               |
| `panel`     | `radius`      | px (`:root` radius)                                                   |
| `button`    | `radius`      | `pill` / px (pill)                                                    |
| `card`      | `radius`      | px (`:root` radius)                                                   |
|             | `padding`     | px (8): the art's inset; 0 = the art fills the card                   |
|             | `title`       | `inside` / `below` (inside); below: the card's pane is just the art   |
|             | `text-align`  | `left` / `center` (left)                                              |
|             | `title-size`  | px (17)                                                               |
|             | `tint`        | `type` / `none` (type): colour game cards by how they run             |
|             | `lift`        | px (6): how far the focused card rises                                |
|             | `focus-scale` | 1..1.2 (1): how much the focused card grows                           |

### Options

```css
@option grain {
	label: "Film grain";
	type: slider;            /* slider | toggle | choice */
	min: 0; max: 1; step: 0.05; default: 0.2;
	help: "One line shown under the list.";
}
@option focus {
	label: "Focus style";
	type: choice; values: Ring, Glow, Fill;   /* the value is the index: 0, 1, 2 */
	default: 0;
}
```

Up to 16. Each reaches the theme's shaders as a `#define`: `@option grain` becomes `OPT_GRAIN`
(a float: the slider value, 0 / 1 for a toggle, the index for a choice). Values update live, with
no recompile, and are saved per theme in `APP/ui_shaders.ini` (`<folder>.<option>=`). Wrap
helpers in `#ifndef OPT_X / #define OPT_X <default> / #endif` so they still compile without the
option.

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
uniform vec4  ink;           // the UI theme's text colour
uniform vec4  paper;         // the UI theme's background colour
uniform vec2  mouse;         // the mouse, px (same space as rect)
uniform float opts[16];      // the theme's options (use the OPT_* names)
#define EL_BLUR 0 ... EL_BACKGROUND 8   // one per element, in the table's order below
#define UI_ELEMENT <n>       // which element this file is being compiled for
```

`UI_ELEMENT` lets one shared file treat elements differently, e.g. in a `glass.glsl`:
`#if UI_ELEMENT == EL_BUTTON ... #endif`. (`EL_BLUR 0, EL_PANEL 1, EL_CARD 2, EL_BUTTON 3,
EL_BAR 4, EL_SHADOW 5, EL_FOCUS 6, EL_PROGRESS 7, EL_BACKGROUND 8`.)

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

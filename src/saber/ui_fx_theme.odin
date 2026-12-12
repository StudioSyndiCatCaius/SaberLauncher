package saber

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import rl "vendor:raylib"

// ======== UI shader themes: stylesheet, options, metadata, live reload ========
//
// A theme folder (themes/README.md documents it all):
//   *.glsl       the element shaders (theme.odin, ui_fx_load)
//   theme.css    the layout Saber draws itself, CSS style (selectors { property: value; }), and the
//                theme's tunable options (@option <key> { label: ...; type: ...; ... }), which its
//                shaders read as OPT_<KEY>
//   info.toml    name, description, author, version (the store's format)
// Nothing about the look is set by hand in Saber: the theme decides; the user only tunes the
// options a theme offers (Settings > Shader options, saved in APP/ui_shaders.ini as
// <folder>.<option>=value). Saved theme files are picked up on their own (fx_watch_update).

FX_MAX_OPTS :: 16

FX_OFF_ON := [2]string{"Off", "On"} // a choice option without values

Fx_Opt_Kind :: enum {
	Slider,
	Toggle,
	Choice,
}

Fx_Opt :: struct {
	key, label, help: string,
	kind:             Fx_Opt_Kind,
	min, max, step:   f32,
	def:              f32,
	values:           []string, // choice labels
}

Fx_Manifest :: struct {
	folder:             string, // the themes/ folder
	name, author, desc: string,
	css:                map[string]string, // "selector.property" -> value, from theme.css
	opts:               []Fx_Opt,
	vals:               [FX_MAX_OPTS]f32, // the options' current values (user's, else defaults)
}

// ---------------------------------------------------------------------------
// The computed style: theme.css over these defaults (Saber's classic look).

Tab_Style :: enum {
	Lens,      // a glass lens slides under the active tab
	Underline, // an accent bar under it
	Plain,     // only its brighter label
}

Heading_Color :: enum {
	Accent,
	Text,
	Muted,
}

Ui_Css :: struct {
	radius, blur, refraction, shadow: f32, // :root
	dim:                              f32, // wallpaper { dim } (1 = the usual shading)
	tab_style:                        Tab_Style, // header { tab-style }
	logo_bar:                         bool, // header { logo }
	heading_color:                    Heading_Color, // heading { color }
	heading_size:                     f32, // heading { font-size }
	panel_radius:                     f32, // panel { radius }
	button_radius:                    f32, // button { radius }; < 0 = pill
	card_radius:                      f32, // card { radius }
	card_padding:                     f32, // card { padding }: the art's inset
	card_lift:                        f32, // card { lift }
	card_scale:                       f32, // card { focus-scale }
	card_title_size:                  f32, // card { title-size }
	card_title_below:                 bool, // card { title: below }
	card_center:                      bool, // card { text-align: center }
	card_tint:                        bool, // card { tint: type | none }
}

UI_CSS_DEFAULT :: Ui_Css {
	radius           = 18,
	blur             = 1,
	refraction       = 1,
	shadow           = 1,
	dim              = 1,
	tab_style        = .Lens,
	logo_bar         = true,
	heading_color    = .Accent,
	heading_size     = 15,
	panel_radius     = 18,
	button_radius    = -1,
	card_radius      = 18,
	card_padding     = 8,
	card_lift        = 6,
	card_scale       = 1,
	card_title_size  = 17,
	card_title_below = false,
	card_center      = false,
	card_tint        = true,
}

ui_css := UI_CSS_DEFAULT

Fx_State :: struct {
	arena:      virtual.Arena, // manifests and their strings; freed on every reload
	ready:      bool,
	themes:     [dynamic]Fx_Manifest, // loaded manifests (the chosen theme)
	main:       int, // index of the chosen theme in themes (-1 = not loaded)
	user:       string, // APP/ui_shaders.ini as text (heap)
	user_read:  bool,
	descs:      map[string]string, // folder -> description, for the theme picker (arena)
	reload:     bool, // reload the shaders from the main loop (fx_watch_update)
	watch_sig:  u64,
	watch_next: f64,
}

fx_state := Fx_State{main = -1}

fx_alloc :: proc() -> mem.Allocator {
	if !fx_state.ready {
		_ = virtual.arena_init_growing(&fx_state.arena)
		fx_state.ready = true
	}
	return virtual.arena_allocator(&fx_state.arena)
}

// ---------------------------------------------------------------------------
// Theme folders: Saber's own themes/ (store installs land here) and, in dev, the repo's one
// folder up. A theme in both comes from the first.

themes_dirs :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for d in ([]string{tjoin({app.exe_dir, "themes"}), tjoin({app.exe_dir, "..", "themes"})}) do if os.is_dir(d) do append(&out, d)
	return out[:]
}

// The folder of a theme ("" = in no themes/ folder).
theme_path :: proc(folder: string) -> string {
	for d in themes_dirs() {
		p := tjoin({d, folder})
		if os.is_dir(p) do return p
	}
	return ""
}

// ---------------------------------------------------------------------------
// User values (APP/ui_shaders.ini): only the themes' own options

fx_user_path :: proc() -> string {
	return tjoin({app.exe_dir, "ui_shaders.ini"})
}

fx_user_get :: proc(key: string) -> (string, bool) {
	if !fx_state.user_read {
		fx_state.user_read = true
		if data, err := os.read_entire_file(fx_user_path(), context.allocator); err == nil do fx_state.user = string(data)
	}
	return ini_get(fx_state.user, key)
}

// value "" removes the key.
fx_user_set :: proc(key, value: string) {
	_, _ = fx_user_get(key) // loads the file once
	next := strings.clone(ini_set(fx_state.user, key, value))
	delete(fx_state.user)
	fx_state.user = next
	_ = os.write_entire_file(fx_user_path(), transmute([]u8)fx_state.user)
}

fx_fmt_num :: proc(v: f32) -> string {
	s := fmt.tprintf("%.3f", v)
	s = strings.trim_right(s, "0")
	return strings.trim_right(s, ".")
}

// ---------------------------------------------------------------------------
// Reading a theme

// A file of a theme folder: its own, then (default only) the copy built into Saber.exe.
fx_theme_file :: proc(folder, file: string) -> string {
	if p := theme_path(folder); p != "" {
		if data, err := os.read_entire_file(tjoin({p, file}), context.temp_allocator); err == nil do return string(data)
	}
	if eq_fold(folder, UI_FX_DEFAULT) {
		if text, ok := ui_fx_read(folder, 2, file); ok do return text
	}
	return ""
}

// A CSS value without quotes; numbers lose a "px" unit.
css_value :: proc(v: string) -> string {
	v := strings.trim_space(v)
	if len(v) >= 2 && (v[0] == '"' || v[0] == '\'') && v[len(v) - 1] == v[0] do return v[1:len(v) - 1]
	if strings.has_suffix(v, "px") {
		if _, ok := strconv.parse_f32(v[:len(v) - 2]); ok do return v[:len(v) - 2]
	}
	return v
}

// theme.css: rules into m.css ("selector.property"), @option blocks into m.opts.
fx_parse_css :: proc(m: ^Fx_Manifest, text: string) {
	a := fx_alloc()
	m.css = make(map[string]string, 32, a)
	opts := make([dynamic]Fx_Opt, a)

	// drop /* comments */
	b := strings.builder_make(context.temp_allocator)
	rest := text
	for {
		i := strings.index(rest, "/*")
		if i < 0 {
			strings.write_string(&b, rest)
			break
		}
		strings.write_string(&b, rest[:i])
		j := strings.index(rest[i + 2:], "*/")
		if j < 0 do break
		rest = rest[i + 2 + j + 2:]
	}
	src := strings.to_string(b)

	for {
		open := strings.index_byte(src, '{')
		if open < 0 do break
		close := strings.index_byte(src[open:], '}')
		if close < 0 do break
		selectors := strings.trim_space(src[:open])
		body := src[open + 1:][:close - 1]
		src = src[open + close + 1:]

		if strings.has_prefix(selectors, "@option") {
			key := ascii_lower(strings.trim_space(selectors[len("@option"):]), a)
			if key == "" || len(opts) >= FX_MAX_OPTS do continue
			o := Fx_Opt{key = key, label = key, max = 1, step = 0.05}
			fx_parse_option(&o, body, a)
			append(&opts, o)
			continue
		}
		// "a, b { }" sets both
		sel_it := selectors
		for sel in strings.split_iterator(&sel_it, ",") {
			s := ascii_lower(strings.trim_space(sel), context.temp_allocator)
			if s == "" do continue
			decl_it := body
			for decl in strings.split_iterator(&decl_it, ";") {
				colon := strings.index_byte(decl, ':')
				if colon < 0 do continue
				prop := ascii_lower(strings.trim_space(decl[:colon]), context.temp_allocator)
				if prop == "" do continue
				m.css[fmt.aprintf("%s.%s", s, prop, allocator = a)] = strings.clone(css_value(decl[colon + 1:]), a)
			}
		}
	}

	for &o in opts {
		switch o.kind {
		case .Toggle:
			o.min, o.max, o.step = 0, 1, 1
		case .Choice:
			if len(o.values) == 0 do o.values = FX_OFF_ON[:]
			o.min, o.max, o.step = 0, f32(len(o.values) - 1), 1
		case .Slider:
			if o.max <= o.min do o.max = o.min + 1
			if o.step <= 0 do o.step = (o.max - o.min) / 20
		}
		o.def = clamp(o.def, o.min, o.max)
	}
	m.opts = opts[:]
}

fx_parse_option :: proc(o: ^Fx_Opt, body: string, a: mem.Allocator) {
	it := body
	for decl in strings.split_iterator(&it, ";") {
		colon := strings.index_byte(decl, ':')
		if colon < 0 do continue
		prop := ascii_lower(strings.trim_space(decl[:colon]), context.temp_allocator)
		raw := strings.trim_space(decl[colon + 1:])
		val := css_value(raw)
		num, is_num := strconv.parse_f32(val)
		switch prop {
		case "label": o.label = strings.clone(val, a)
		case "help":  o.help = strings.clone(val, a)
		case "type":
			switch ascii_lower(val, context.temp_allocator) {
			case "toggle", "bool", "switch": o.kind = .Toggle
			case "choice", "list", "enum":   o.kind = .Choice
			case:                            o.kind = .Slider
			}
		case "min":  if is_num do o.min = num
		case "max":  if is_num do o.max = num
		case "step": if is_num do o.step = num
		case "default":
			if is_num {
				o.def = num
			} else {
				switch ascii_lower(val, context.temp_allocator) {
				case "on", "true", "yes": o.def = 1
				}
			}
		case "values":
			vs := make([dynamic]string, a)
			rest := raw
			for part in strings.split_iterator(&rest, ",") {
				if p := css_value(part); p != "" do append(&vs, strings.clone(p, a))
			}
			o.values = vs[:]
		}
	}
}

fx_load_manifest :: proc(folder: string) -> (m: Fx_Manifest) {
	a := fx_alloc()
	m.folder = strings.clone(folder, a)
	m.name = m.folder
	info := fx_theme_file(folder, "info.toml")
	if v, ok := ini_get(info, "name"); ok && v != "" do m.name = strings.clone(v, a)
	if v, ok := ini_get(info, "author"); ok do m.author = strings.clone(v, a)
	if v, ok := ini_get(info, "description"); ok do m.desc = strings.clone(v, a)
	fx_parse_css(&m, fx_theme_file(folder, "theme.css"))
	for o, i in m.opts {
		m.vals[i] = o.def
		if v, ok := fx_user_get(fmt.tprintf("%s.%s", m.folder, o.key)); ok {
			if f, fok := strconv.parse_f32(v); fok do m.vals[i] = clamp(f, o.min, o.max)
		}
	}
	return
}

// The chosen theme's manifest (default when its folder is gone).
fx_main :: proc() -> ^Fx_Manifest {
	if fx_state.main < 0 || fx_state.main >= len(fx_state.themes) {
		_ = fx_alloc()
		if fx_state.themes == nil do fx_state.themes = make([dynamic]Fx_Manifest, virtual.arena_allocator(&fx_state.arena))
		name := ui_fx_theme_name()
		if !contains_fold(ui_fx_themes(), name) do name = UI_FX_DEFAULT
		append(&fx_state.themes, fx_load_manifest(name))
		fx_state.main = len(fx_state.themes) - 1
	}
	return &fx_state.themes[fx_state.main]
}

// A theme's one-line description, for the picker ("" = none). Cached until the next reload.
fx_theme_desc :: proc(folder: string) -> string {
	if d, ok := fx_state.descs[folder]; ok do return d
	a := fx_alloc()
	if fx_state.descs == nil do fx_state.descs = make(map[string]string, 16, a)
	desc, _ := ini_get(fx_theme_file(folder, "info.toml"), "description")
	desc = strings.clone(desc, a)
	fx_state.descs[strings.clone(folder, a)] = desc
	return desc
}

// Forgets every manifest (the next use re-reads the files). Called by ui_fx_load.
fx_manifests_reset :: proc() {
	if fx_state.ready do virtual.arena_free_all(&fx_state.arena)
	fx_state.themes = nil
	fx_state.descs = nil
	fx_state.main = -1
}

// ---------------------------------------------------------------------------
// The stylesheet → ui_css

css_get :: proc(m: ^Fx_Manifest, sel, prop: string) -> (string, bool) {
	return m.css[fmt.tprintf("%s.%s", sel, prop)]
}

css_num :: proc(m: ^Fx_Manifest, sel, prop: string, def, lo, hi: f32) -> f32 {
	v, ok := css_get(m, sel, prop)
	if !ok do return def
	f, fok := strconv.parse_f32(v)
	return fok ? clamp(f, lo, hi) : def
}

css_word :: proc(m: ^Fx_Manifest, sel, prop: string) -> string {
	v, _ := css_get(m, sel, prop)
	return ascii_lower(v, context.temp_allocator)
}

// Computes ui_css from the chosen theme's stylesheet; RADIUS follows.
fx_css_apply :: proc() {
	m := fx_main()
	c := UI_CSS_DEFAULT
	c.radius = css_num(m, ":root", "radius", c.radius, 0, 40)
	c.blur = css_num(m, ":root", "blur", c.blur, 0, 3)
	c.refraction = css_num(m, ":root", "refraction", c.refraction, 0, 3)
	c.shadow = css_num(m, ":root", "shadow", c.shadow, 0, 3)
	c.dim = css_num(m, "wallpaper", "dim", c.dim, 0, 2)

	switch css_word(m, "header", "tab-style") {
	case "underline":             c.tab_style = .Underline
	case "plain", "none", "text": c.tab_style = .Plain
	}
	if w := css_word(m, "header", "logo"); w == "none" || w == "hidden" do c.logo_bar = false
	switch css_word(m, "heading", "color") {
	case "text":  c.heading_color = .Text
	case "muted": c.heading_color = .Muted
	}
	c.heading_size = css_num(m, "heading", "font-size", c.heading_size, 10, 28)

	c.panel_radius = css_num(m, "panel", "radius", c.radius, 0, 40)
	c.card_radius = css_num(m, "card", "radius", c.radius, 0, 40)
	c.button_radius = css_word(m, "button", "radius") == "pill" ? -1 : css_num(m, "button", "radius", -1, 0, 40)
	c.card_padding = css_num(m, "card", "padding", c.card_padding, 0, 24)
	c.card_lift = css_num(m, "card", "lift", c.card_lift, 0, 24)
	c.card_scale = css_num(m, "card", "focus-scale", c.card_scale, 1, 1.2)
	c.card_title_size = css_num(m, "card", "title-size", c.card_title_size, 11, 24)
	c.card_title_below = css_word(m, "card", "title") == "below"
	c.card_center = css_word(m, "card", "text-align") == "center"
	if w := css_word(m, "card", "tint"); w == "none" || w == "off" do c.card_tint = false
	ui_css = c
	RADIUS = max(c.radius, 1)
}

// The corner radius of a button-like shape of height h (a pill unless the theme says otherwise).
button_radius :: proc(h: f32) -> f32 {
	return ui_css.button_radius < 0 ? h * 0.5 : min(ui_css.button_radius, h * 0.5)
}

// ---------------------------------------------------------------------------
// Options

fx_opt_set :: proc(m: ^Fx_Manifest, i: int, v: f32, save := true) {
	o := m.opts[i]
	v := clamp(v, o.min, o.max)
	if o.kind == .Slider && o.step > 0 do v = clamp(o.min + f32(int((v - o.min) / o.step + 0.5)) * o.step, o.min, o.max)
	m.vals[i] = v
	if save do fx_user_set(fmt.tprintf("%s.%s", m.folder, o.key), abs(v - o.def) < 0.0001 ? "" : fx_fmt_num(v))
}

// "#define OPT_<KEY> opts[i]" for a theme's options, put before its shaders.
fx_opt_defines :: proc(m: ^Fx_Manifest) -> string {
	b := strings.builder_make(context.temp_allocator)
	for o, i in m.opts {
		strings.write_string(&b, "#define OPT_")
		for ch in transmute([]u8)ascii_upper(o.key, context.temp_allocator) {
			ok := (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')
			strings.write_byte(&b, ok ? ch : '_')
		}
		fmt.sbprintfln(&b, " opts[%d]", i)
	}
	return strings.to_string(b)
}

// Puts the chosen theme's options back as it ships.
fx_reset_options :: proc() {
	m := fx_main()
	for o, i in m.opts do fx_opt_set(m, i, o.def)
}

// ---------------------------------------------------------------------------
// Reloading

// Asks for the shaders to be rebuilt between frames (never mid-draw).
ui_fx_request_reload :: proc() {
	fx_state.reload = true
}

// Main loop, outside drawing: a requested reload, and once a second a check of the theme
// folders in use; any file added, removed or saved reloads the theme.
fx_watch_update :: proc() {
	if fx_state.reload {
		fx_state.reload = false
		ui_fx_load()
		fx_state.watch_sig = fx_watch_signature()
		return
	}
	now := rl.GetTime()
	if now < fx_state.watch_next || !ui_fx_loaded do return
	fx_state.watch_next = now + 1
	sig := fx_watch_signature()
	if fx_state.watch_sig != 0 && sig != fx_state.watch_sig {
		ui_fx_load()
		set_status("Reloaded UI shaders \"%s\"", ui_fx_theme_name())
	}
	fx_state.watch_sig = sig
}

fx_watch_signature :: proc() -> u64 {
	h: u64 = 1469598103934665603
	mix :: proc(h: ^u64, v: u64) {h^ = (h^ ~ v) * 1099511628211}
	for f in ([]string{UI_FX_DEFAULT, ui_fx_theme_name()}) {
		p := theme_path(f)
		if p == "" do continue
		fis, ok := list_dir(p)
		if !ok do continue
		for fi in fis {
			for ch in transmute([]u8)fi.name do mix(&h, u64(ch))
			mix(&h, u64(fi.size))
			mix(&h, u64(time.to_unix_nanoseconds(fi.modification_time)))
		}
	}
	return h
}

package saber

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import rl "vendor:raylib"
import "vendor:raylib/rlgl"
import "platforms"

Theme :: struct {
	bkg_dir:     string,
	bgm_dir:     string,
	sfx_dir:     string,
	bkg_files:   [dynamic]string,
	bgm_files:   [dynamic]string,
	bkg_tex:     rl.Texture2D,
	has_bkg:     bool,
	bkg_shader:  Thumb_Shader,
	music:       rl.Music,
	has_music:   bool,
	sfx:         [Sfx]rl.Sound,
	has_sfx:     [Sfx]bool,
	hover_id:    string,
}

theme: Theme

// the menu music begins 0.5 s after the first menu frame
theme_music_since: f64
theme_music_ready: bool

// Active palette; set by apply_ui_theme from UI_THEMES.
COL_BG: rl.Color
COL_PANEL: rl.Color
COL_PANEL_HI: rl.Color
COL_PANEL_SOLID: rl.Color // menus, dropdowns, detail panel
COL_ACCENT: rl.Color
COL_ACCENT_SOFT: rl.Color
COL_TEXT: rl.Color
COL_MUTED: rl.Color
COL_FAINT: rl.Color // hairline borders
COL_TINT: rl.Color  // base for subtle fills: white on dark themes, black on light
COL_SHADE: rl.Color // header/footer/vignette/dim tint
COL_WARN: rl.Color
COL_SHADOW: rl.Color

Ui_Theme :: struct {
	name:                       string,
	bg, panel, panel_hi, solid: rl.Color,
	accent, text, muted:        rl.Color,
	shade, warn:                rl.Color,
	light:                      bool,
}

// Each inspired by a console's menu.
UI_THEMES := [?]Ui_Theme {
	// Liquid Glass: clear panes over a deep indigo, ice-blue light
	{"Liquid Glass", {10, 12, 30, 255}, {40, 48, 80, 190}, {70, 84, 130, 220}, {24, 28, 52, 244}, {140, 200, 255, 255}, {248, 250, 255, 255}, {176, 186, 214, 255}, {8, 10, 24, 255}, {255, 120, 190, 255}, false},
	{"Saber", {8, 10, 18, 255}, {14, 18, 32, 196}, {22, 30, 52, 226}, {14, 18, 32, 244}, {92, 204, 255, 255}, {238, 242, 250, 255}, {148, 160, 186, 255}, {6, 8, 16, 255}, {255, 128, 150, 255}, false},
	// Dreamcast: deep blue with the orange swirl
	{"Dreamcast", {10, 18, 52, 255}, {18, 32, 84, 200}, {30, 52, 120, 230}, {16, 30, 78, 246}, {255, 122, 34, 255}, {244, 246, 255, 255}, {150, 168, 210, 255}, {6, 12, 36, 255}, {255, 90, 90, 255}, false},
	// PS2: black void with soft blue light
	{"PlayStation 2", {2, 3, 10, 255}, {10, 14, 34, 190}, {20, 32, 78, 226}, {8, 12, 30, 246}, {96, 140, 255, 255}, {220, 228, 255, 255}, {120, 134, 176, 255}, {0, 0, 6, 255}, {255, 110, 130, 255}, false},
	// PS3 XMB: charcoal with a white glow
	{"PlayStation 3", {18, 18, 22, 255}, {36, 36, 42, 180}, {64, 64, 74, 220}, {28, 28, 34, 246}, {235, 238, 245, 255}, {250, 250, 252, 255}, {160, 162, 172, 255}, {10, 10, 14, 255}, {255, 120, 120, 255}, false},
	// PS Vita: LiveArea blue on deep navy
	{"PS Vita", {6, 16, 40, 255}, {12, 34, 78, 196}, {22, 64, 140, 228}, {10, 30, 70, 246}, {38, 160, 255, 255}, {240, 248, 255, 255}, {140, 176, 220, 255}, {4, 12, 30, 255}, {255, 110, 150, 255}, false},
	// Wii: white channels, Wii blue
	{"Wii", {232, 234, 238, 255}, {250, 250, 252, 220}, {255, 255, 255, 245}, {248, 248, 250, 250}, {52, 190, 237, 255}, {70, 72, 80, 255}, {140, 144, 154, 255}, {214, 218, 226, 255}, {220, 60, 70, 255}, true},
	// Wii U: soft grey-white, teal-cyan accent
	{"Wii U", {220, 226, 232, 255}, {244, 247, 250, 222}, {255, 255, 255, 246}, {242, 245, 248, 250}, {0, 168, 206, 255}, {50, 56, 66, 255}, {124, 134, 148, 255}, {200, 208, 218, 255}, {226, 70, 60, 255}, true},
	// Switch: basic black, neon blue focus
	{"Switch", {45, 45, 45, 255}, {60, 60, 60, 210}, {74, 74, 74, 236}, {52, 52, 52, 248}, {0, 194, 228, 255}, {255, 255, 255, 255}, {170, 170, 170, 255}, {35, 35, 35, 255}, {255, 70, 85, 255}, false},
	// Midnight: storefront navy with a teal accent (pairs with the Minimal shader theme)
	{"Midnight", {9, 13, 22, 255}, {20, 26, 38, 206}, {30, 38, 54, 232}, {15, 20, 30, 250}, {45, 212, 191, 255}, {236, 241, 248, 255}, {140, 152, 172, 255}, {5, 8, 14, 255}, {244, 114, 182, 255}, false},
	// Switch: basic white
	{"Switch Light", {235, 235, 235, 255}, {250, 250, 250, 225}, {255, 255, 255, 248}, {245, 245, 245, 250}, {0, 168, 220, 255}, {45, 45, 45, 255}, {130, 130, 130, 255}, {215, 215, 215, 255}, {230, 0, 18, 255}, true},
}

ui_theme_light: bool

index_of_ui_theme :: proc(name: string) -> int {
	for t, i in UI_THEMES do if eq_fold(t.name, name) do return i
	return 0
}

with_alpha :: proc(c: rl.Color, a: u8) -> rl.Color {
	return {c.r, c.g, c.b, a}
}

apply_ui_theme :: proc(name: string) {
	t := UI_THEMES[index_of_ui_theme(name)]
	app.settings.ui_theme = t.name
	ui_theme_light = t.light
	COL_BG = t.bg
	COL_PANEL = t.panel
	COL_PANEL_HI = t.panel_hi
	COL_PANEL_SOLID = t.solid
	COL_ACCENT = t.accent
	COL_ACCENT_SOFT = with_alpha(t.accent, 70)
	COL_TEXT = t.text
	COL_MUTED = t.muted
	COL_SHADE = t.shade
	COL_WARN = t.warn
	COL_TINT = t.light ? rl.Color{0, 0, 0, 255} : rl.Color{255, 255, 255, 255}
	COL_FAINT = with_alpha(COL_TINT, t.light ? 30 : 22)
	COL_SHADOW = rl.Color{0, 0, 0, t.light ? 40 : 90}
}

cycle_ui_theme :: proc(delta: int) {
	apply_ui_theme(UI_THEMES[cycle(index_of_ui_theme(app.settings.ui_theme), delta, len(UI_THEMES))].name)
	save_settings()
	sfx_click()
}

IMG_EXTS :: []string{".png", ".jpg", ".jpeg", ".webp", ".bmp", ".gif"}
SHADER_EXTS :: []string{".glsl", ".frag", ".fs"}
BKG_EXTS :: []string{".png", ".jpg", ".jpeg", ".webp", ".bmp", ".gif", ".glsl", ".frag", ".fs"}
MUS_EXTS :: []string{".mp3", ".ogg", ".wav", ".flac"}

// Card art is drawn well below its native size; mipmaps keep it from shimmering.
load_texture_smooth :: proc(path: string, max_px: i32 = 1024) -> (rl.Texture2D, bool) {
	img, ok := load_image_smooth(path, max_px)
	if !ok do return {}, false
	defer rl.UnloadImage(img)
	return texture_from_image(img)
}

// CPU-side decode only, so it can run off the main thread (drive scans).
load_image_smooth :: proc(path: string, max_px: i32 = 1024) -> (rl.Image, bool) {
	if path == "" || !os.exists(path) do return {}, false
	if has_ext(path, ".png", ".bmp", ".gif", ".tga", ".qoi") {
		img := rl.LoadImage(text_cs(path))
		if img.data != nil do return img, true
	}
	// this raylib build has no JPG/WebP decoder; let the OS decode it
	return platforms.shell_image(path, max_px, max_px, still = true)
}

texture_from_image :: proc(img: rl.Image) -> (rl.Texture2D, bool) {
	tex := rl.LoadTextureFromImage(img)
	if tex.id == 0 do return {}, false
	rl.GenTextureMipmaps(&tex)
	rl.SetTextureFilter(tex, .TRILINEAR)
	return tex, true
}

first_existing_dir :: proc(candidates: []string) -> string {
	for c in candidates do if os.exists(c) do return c
	return candidates[0]
}

theme_init :: proc() {
	theme.bkg_dir = first_existing_dir({
		path_join({app.exe_dir, "assets", "bkg"}),
		path_join({app.exe_dir, "bkg"}),
	})
	theme.bgm_dir = first_existing_dir({
		path_join({app.exe_dir, "assets", "bgm"}),
		path_join({app.exe_dir, "bgm"}),
	})
	theme.sfx_dir = path_join({app.exe_dir, "assets", "sounds"})

	apply_ui_theme(app.settings.ui_theme)
	refresh_media_lists()
	theme_apply_bkg(app.settings.bkg)
	theme_apply_bgm(app.settings.bgm)
	load_sfx()
}

theme_shutdown :: proc() {
	unload_tex(&theme.bkg_tex, &theme.has_bkg)
	thumb_shader_unload(&theme.bkg_shader)
	unload_bgm()
	for s, i in theme.sfx do if theme.has_sfx[i] do rl.UnloadSound(s)
	glass_shutdown()
}

refresh_media_lists :: proc() {
	clear(&theme.bkg_files)
	clear(&theme.bgm_files)
	collect_media(&theme.bkg_files, theme.bkg_dir, BKG_EXTS)
	collect_media(&theme.bgm_files, theme.bgm_dir, MUS_EXTS)
	slice.sort_by(theme.bkg_files[:], proc(a, b: string) -> bool { return a < b })
	slice.sort_by(theme.bgm_files[:], proc(a, b: string) -> bool { return a < b })
}

collect_media :: proc(out: ^[dynamic]string, dir: string, exts: []string) {
	fis, _ := list_dir(dir)
	for fi in fis do if fi.type != .Directory && has_ext(fi.name, ..exts) do append(out, strings.clone(fi.name))
}

index_of_name :: proc(list: []string, name: string) -> int {
	for f, i in list do if eq_fold(f, name) do return i
	return 0
}

// Frees a texture that may not have loaded.
unload_tex :: proc(tex: ^rl.Texture2D, has: ^bool) {
	if has^ do rl.UnloadTexture(tex^)
	has^ = false
}

// Music streams (theme bgm, channel bgm / jingle, explorer previews): `ok` says one is loaded.
music_load :: proc(m: ^rl.Music, ok: ^bool, path: string, loop := true) -> bool {
	music_unload(m, ok)
	m^ = rl.LoadMusicStream(text_cs(path))
	ok^ = rl.IsMusicValid(m^)
	if ok^ {
		m.looping = loop
		rl.SetMusicVolume(m^, app.settings.volume)
	}
	return ok^
}

music_unload :: proc(m: ^rl.Music, ok: ^bool) {
	if !ok^ do return
	rl.StopMusicStream(m^)
	rl.UnloadMusicStream(m^)
	ok^ = false
}

unload_bgm :: proc() {
	music_unload(&theme.music, &theme.has_music)
}

theme_apply_bkg :: proc(name: string) {
	unload_tex(&theme.bkg_tex, &theme.has_bkg)
	thumb_shader_unload(&theme.bkg_shader)
	if len(theme.bkg_files) == 0 {
		app.settings.bkg = ""
		return
	}
	idx := index_of_name(theme.bkg_files[:], name)
	app.settings.bkg = theme.bkg_files[idx]
	path := path_join({theme.bkg_dir, app.settings.bkg})
	if has_ext(path, ..SHADER_EXTS) {
		theme.bkg_shader = thumb_shader_load(path, wallpaper = true)
	} else {
		theme.bkg_tex, theme.has_bkg = load_texture_smooth(path, 2560)
	}
}


theme_apply_bgm :: proc(name: string) {
	unload_bgm()
	if len(theme.bgm_files) == 0 {
		app.settings.bgm = ""
		return
	}
	idx := index_of_name(theme.bgm_files[:], name)
	app.settings.bgm = theme.bgm_files[idx]
	path := path_join({theme.bgm_dir, app.settings.bgm})
	if music_load(&theme.music, &theme.has_music, path) && theme_music_ready do rl.PlayMusicStream(theme.music)
}

// Steps the wallpaper / music through its folder.
cycle_bkg :: proc(delta: int) {
	cycle_media(theme.bkg_files[:], app.settings.bkg, delta, theme_apply_bkg)
}

cycle_bgm :: proc(delta: int) {
	cycle_media(theme.bgm_files[:], app.settings.bgm, delta, theme_apply_bgm)
}

cycle_media :: proc(files: []string, current: string, delta: int, apply: proc(name: string)) {
	if len(files) == 0 do return
	apply(files[cycle(index_of_name(files, current), delta, len(files))])
	save_settings()
	sfx_click()
}

// themes/ to install UI shader themes into: the existing one, else created next to Saber.exe. Temp.
themes_dir_make :: proc() -> string {
	if dir := themes_dir(); dir != "" do return dir
	dir := tjoin({app.exe_dir, "themes"})
	os.make_directory_all(dir)
	return dir
}

Style_Kind :: enum {
	Wallpaper,
	Music,
	Ui_Shaders,
	Palette,
}

STYLE_KIND_NAMES := [Style_Kind]string {
	.Wallpaper  = "wallpaper",
	.Music      = "music",
	.Ui_Shaders = "ui_shaders",
	.Palette    = "ui_theme",
}

// The active value of a style setting (file name in bkg_dir / bgm_dir, themes/ folder, palette name).
style_current :: proc(k: Style_Kind) -> string {
	switch k {
	case .Wallpaper:  return app.settings.bkg
	case .Music:      return app.settings.bgm
	case .Ui_Shaders: return ui_fx_theme_name()
	case .Palette:    return app.settings.ui_theme
	}
	return ""
}

// Style requests from Lua (Style_Set): checked at once, applied by style_update outside drawing
// (unloading the wallpaper texture / UI shaders mid-frame would break the batch being drawn).
style_pending: [Style_Kind]Maybe(string)

// Re-reads the wallpaper / music folders (files added or removed by a channel / plugin) and queues
// `name` (empty = keep the current one, or the first / default if it's gone). false = no such
// file / theme.
style_set :: proc(k: Style_Kind, name: string) -> bool {
	switch k {
	case .Wallpaper, .Music:
		refresh_media_lists()
		if name != "" && !contains_fold(k == .Wallpaper ? theme.bkg_files[:] : theme.bgm_files[:], name) do return false
	case .Ui_Shaders:
		if name != "" && !contains_fold(ui_fx_themes(), name) do return false
	case .Palette:
		found := false
		for t in UI_THEMES do if eq_fold(t.name, name) do found = true
		if !found do return false
	}
	if old, ok := style_pending[k].?; ok do delete(old)
	style_pending[k] = strings.clone(name)
	return true
}

contains_fold :: proc(list: []string, name: string) -> bool {
	for s in list do if eq_fold(s, name) do return true
	return false
}

// Applies queued style requests; from the main loop, outside drawing. Only reloads what changed.
style_update :: proc() {
	for &req, k in style_pending {
		name, ok := req.?
		if !ok do continue
		req = nil
		defer delete(name)
		switch k {
		case .Wallpaper, .Music:
			files := k == .Wallpaper ? theme.bkg_files[:] : theme.bgm_files[:]
			want := name != "" ? name : style_current(k)
			loaded := k == .Wallpaper ? (theme.has_bkg || theme.bkg_shader.ok) : theme.has_music
			if name == "" && loaded && contains_fold(files, want) do continue // still there and showing / playing
			if k == .Wallpaper {
				theme_apply_bkg(want)
			} else {
				theme_apply_bgm(want)
				// a channel (or the explorer) owns the speakers: the menu music waits until it closes
				if theme.has_music && (channel_running() || explorer.has_music) do rl.PauseMusicStream(theme.music)
			}
		case .Ui_Shaders:
			want := name != "" ? name : ui_fx_theme_name()
			pick := UI_FX_DEFAULT // the current theme's folder was removed
			for n in ui_fx_themes() do if eq_fold(n, want) do pick = n
			if eq_fold(pick, ui_fx_theme_name()) && name == "" && ui_fx_loaded do continue
			delete(app.settings.ui_shaders)
			app.settings.ui_shaders = strings.clone(pick)
			ui_fx_load()
		case .Palette:
			apply_ui_theme(name)
		}
		save_settings()
	}
}

Sfx :: enum {
	Click,
	Back,
	Over,
	Start,
}

SFX_FILES := [Sfx]string {
	.Click = "click.mp3",
	.Back  = "back.mp3",
	.Over  = "rollover.mp3",
	.Start = "gamestart.ogg",
}

load_sfx :: proc() {
	for name, s in SFX_FILES {
		p := path_join({theme.sfx_dir, name})
		if !os.exists(p) do continue
		theme.sfx[s] = rl.LoadSound(text_cs(p))
		theme.has_sfx[s] = theme.sfx[s].frameCount > 0
	}
}

play_sfx :: proc(s: Sfx) {
	if theme.has_sfx[s] do rl.PlaySound(theme.sfx[s])
}

sfx_click :: proc() { play_sfx(.Click) }
sfx_back :: proc() { play_sfx(.Back) }
sfx_start :: proc() { play_sfx(.Start) }

hover_enter :: proc(id: string) -> bool {
	if theme.hover_id == id do return false
	delete(theme.hover_id)
	theme.hover_id = strings.clone(id)
	play_sfx(.Over)
	return true
}

theme_update :: proc() {
	if !theme_music_ready {
		if theme_music_since == 0 do theme_music_since = rl.GetTime()
		if rl.GetTime() - theme_music_since < 0.5 do return
		theme_music_ready = true
	}
	if theme.has_music && !explorer.has_music && !chan.has_music { // a channel plays its own
		rl.UpdateMusicStream(theme.music)
		if !rl.IsMusicStreamPlaying(theme.music) do rl.PlayMusicStream(theme.music)
	}
}

theme_pause_for_game :: proc() {
	if theme.has_music do rl.PauseMusicStream(theme.music)
	if chan.has_music do rl.PauseMusicStream(chan.music)
}

theme_resume_after_game :: proc() {
	if chan.has_music {
		rl.ResumeMusicStream(chan.music)
	} else if theme.has_music {
		rl.ResumeMusicStream(theme.music)
	}
}

// Wallpaper and its shading; also captured as the glass backdrop.
draw_wallpaper :: proc(w, h: f32) {
	rl.ClearBackground(COL_BG)
	if theme.bkg_shader.ok {
		thumb_shader_draw(&theme.bkg_shader, {0, 0, w, h})
	} else if !theme.has_bkg {
		draw_ambient_orbs(w, h)
	} else {
		// slow drift; one quad per frame
		t := f32(rl.GetTime())
		zoom := 1.05 + 0.02 * math.sin(t * 0.1)
		tw := f32(theme.bkg_tex.width)
		th := f32(theme.bkg_tex.height)
		scale := max(w / tw, h / th) * zoom
		dw := tw * scale
		dh := th * scale
		ox := (w - dw) * 0.5 + math.sin(t * 0.06) * 14
		oy := (h - dh) * 0.5 + math.cos(t * 0.045) * 8
		rl.DrawTexturePro(theme.bkg_tex, {0, 0, tw, th}, {ox, oy, dw, dh}, {}, 0, rl.WHITE)
	}
	// darken for legibility, heavier at the edges
	// Wallpaper opacity: 0.5 = this shading as designed, 1 = none, 0 = twice as dark
	k := 2 * (1 - app.settings.bkg_opacity) * ui_css.dim // theme.css wallpaper { dim }
	sa :: proc(a, k: f32) -> u8 { return u8(clamp(a * k, 0, 255)) }
	rl.DrawRectangle(0, 0, i32(w), i32(h), with_alpha(COL_SHADE, sa(ui_theme_light ? 140 : 110, k)))
	band := i32(h * 0.35)
	rl.DrawRectangleGradientV(0, 0, i32(w), band, with_alpha(COL_SHADE, sa(170, k)), with_alpha(COL_SHADE, 0))
	rl.DrawRectangleGradientV(0, i32(h) - band, i32(w), band, with_alpha(COL_SHADE, 0), with_alpha(COL_SHADE, sa(190, k)))
}

// ======== ui shaders ========

// The menus' GUI elements are GLSL fragment shaders from themes/<name>/ (Saber.ini ui_shaders=,
// Settings > UI shaders; themes/ sits next to Saber.exe, else ..\themes in dev). Each element is one
// file (<element>.glsl|frag|fs); one the chosen theme lacks, or that doesn't compile, comes from
// themes/default/, then from the copy of themes/default built into Saber.exe, so a theme only
// ships what it changes. `#include "file.glsl"` resolves theme first too (so a theme's glass.glsl
// restyles default's panel.glsl; each file once); if that doesn't compile, default's includes are
// tried, then the built-in copy alone (attempts in ui_fx_load). Every element is compiled after UI_FX_HEAD: the same uniforms for
// all of them (the contract in themes/README.md). Failures go to APP/themes.log.

Ui_Fx :: enum {
	Blur,       // backdrop blur passes for the glass
	Panel,      // draw_panel / draw_glass: dialogs, rows, lists
	Card,       // game / app / movie cards
	Button,     // ui_button, the tab lens, slider knobs
	Bar,        // header and footer strips
	Shadow,     // draw_soft_shadow
	Focus,      // draw_focus_ring
	Progress,   // draw_progress_bar
	Background, // the backdrop when no wallpaper is set
}

UI_FX_NAMES := [Ui_Fx]string {
	.Blur       = "blur",
	.Panel      = "panel",
	.Card       = "card",
	.Button     = "button",
	.Bar        = "bar",
	.Shadow     = "shadow",
	.Focus      = "focus",
	.Progress   = "progress",
	.Background = "background",
}

// shadow / focus quads cover the element's rect grown by this much on every side
FX_MARGIN :: 32

UI_FX_DEFAULT :: "default"

ui_fx_builtin := #load_directory("../../themes/default")

UI_FX_HEAD :: `#version 330
in vec2 fragTexCoord;
in vec4 fragColor;
out vec4 finalColor;
uniform sampler2D texture0;
uniform sampler2D backdrop;
uniform vec2 screen;
uniform vec4 rect;
uniform vec4 tint;
uniform vec4 glow;
uniform vec4 params;
uniform vec4 accent;
uniform vec4 warn;
uniform float time;
uniform vec4 ink;
uniform vec4 paper;
uniform vec2 mouse;
uniform float opts[16];
#define EL_BLUR 0
#define EL_PANEL 1
#define EL_CARD 2
#define EL_BUTTON 3
#define EL_BAR 4
#define EL_SHADOW 5
#define EL_FOCUS 6
#define EL_PROGRESS 7
#define EL_BACKGROUND 8
`

Fx_Uniform :: enum {
	Screen,
	Rect,
	Tint,
	Glow,
	Params,
	Accent,
	Warn,
	Time,
	Backdrop,
	Ink,
	Paper,
	Mouse,
	Opts,
}

FX_UNIFORM_NAMES := [Fx_Uniform]cstring {
	.Screen   = "screen",
	.Rect     = "rect",
	.Tint     = "tint",
	.Glow     = "glow",
	.Params   = "params",
	.Accent   = "accent",
	.Warn     = "warn",
	.Time     = "time",
	.Backdrop = "backdrop",
	.Ink      = "ink",
	.Paper    = "paper",
	.Mouse    = "mouse",
	.Opts     = "opts",
}

Fx_Shader :: struct {
	sh:  rl.Shader,
	ok:  bool,
	loc: [Fx_Uniform]i32,
	src: int, // fx_state.themes index of the theme it came from (its options feed `opts`)
}

ui_fx: [Ui_Fx]Fx_Shader
ui_fx_loaded: bool

// The first themes/ folder: next to Saber.exe, else the repo's one folder up (dev); "" = none
// (built-in default only). Where plugins install themes; themes are read from every folder
// (themes_dirs, theme_path in ui_fx_theme.odin).
themes_dir :: proc() -> string {
	for d in ([]string{tjoin({app.exe_dir, "themes"}), tjoin({app.exe_dir, "..", "themes"})}) do if os.is_dir(d) do return d
	return ""
}

// The theme folders, "default" first (always listed, it's built in). Temp-allocated.
ui_fx_themes :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, UI_FX_DEFAULT)
	for dir in themes_dirs() {
		fis, _ := list_dir(dir)
		for fi in fis do if fi.type == .Directory && fi.name[0] != '.' && !contains_fold(out[:], fi.name) do append(&out, fi.name)
	}
	slice.sort_by(out[1:], proc(a, b: string) -> bool {return ascii_lower(a, context.temp_allocator) < ascii_lower(b, context.temp_allocator)})
	return out[:]
}

ui_fx_theme_name :: proc() -> string {
	return app.settings.ui_shaders != "" ? app.settings.ui_shaders : UI_FX_DEFAULT
}

cycle_ui_shaders :: proc(delta: int) {
	names := ui_fx_themes()
	cur := 0
	for n, i in names do if eq_fold(n, ui_fx_theme_name()) do cur = i
	next := strings.clone(names[cycle(cur, delta, len(names))])
	delete(app.settings.ui_shaders)
	app.settings.ui_shaders = next
	ui_fx_request_reload() // between frames: this can run mid-draw (a click)
	save_settings()
	sfx_click()
}

// Levels a file is looked up at: 0 = the chosen theme, 1 = themes/default, 2 = built in.
UI_FX_LEVEL_NAMES := [3]string{"theme", "themes/default", "built-in default"}

ui_fx_read :: proc(theme_name: string, level: int, file: string) -> (text: string, ok: bool) {
	switch level {
	case 0, 1:
		if level == 0 && eq_fold(theme_name, UI_FX_DEFAULT) do return // same folder as level 1
		dir := theme_path(level == 0 ? theme_name : UI_FX_DEFAULT)
		if dir == "" do return
		data, err := os.read_entire_file(tjoin({dir, file}), context.temp_allocator)
		if err != nil || len(data) == 0 do return
		return string(data), true
	case 2:
		for f in ui_fx_builtin do if eq_fold(f.name, file) do return string(f.data), true
	}
	return
}

// Writes `text` with its #include lines replaced by the files they name (looked up from level
// `inc` down, so a theme's glass.glsl also reaches default's panel.glsl; each file once), dropping #version lines (UI_FX_HEAD has it). `files` collects every file
// used, indexed like the GLSL source-string numbers in the #line directives, for the log.
ui_fx_expand :: proc(b: ^strings.Builder, theme_name: string, inc: int, text: string, files: ^[dynamic]string, depth: int, log: ^strings.Builder) -> bool {
	src := len(files) - 1
	line_no := 0
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		line_no += 1
		t := strings.trim_space(line)
		if strings.has_prefix(t, "#version") {
			strings.write_string(b, "\n")
			continue
		}
		if !strings.has_prefix(t, "#include") {
			strings.write_string(b, line)
			strings.write_string(b, "\n")
			continue
		}
		q0 := strings.index_byte(t, '"')
		q1 := q0 < 0 ? -1 : strings.index_byte(t[q0 + 1:], '"')
		if q1 <= 0 || depth >= 8 {
			fmt.sbprintfln(log, "  %s:%d: bad #include (or nested too deep)", files[src], line_no)
			return false
		}
		name := t[q0 + 1:][:q1]
		seen := false
		for f in files do if eq_fold(filepath.base(f), name) do seen = true
		if !seen {
			found := false
			for lv in inc ..= 2 {
				inc_text, ok := ui_fx_read(theme_name, lv, name)
				if !ok do continue
				append(files, fmt.tprintf("%s/%s", UI_FX_LEVEL_NAMES[lv], name))
				fmt.sbprintfln(b, "#line 1 %d", len(files) - 1)
				if !ui_fx_expand(b, theme_name, inc, inc_text, files, depth + 1, log) do return false
				found = true
				break
			}
			if !found {
				fmt.sbprintfln(log, "  %s:%d: #include \"%s\" not found", files[src], line_no, name)
				return false
			}
		}
		fmt.sbprintfln(b, "#line %d %d", line_no + 1, src)
	}
	return true
}

ui_fx_compile :: proc(fx: ^Fx_Shader, e: Ui_Fx, theme_name: string, level, inc: int, file, text, defines: string, log: ^strings.Builder) -> bool {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, UI_FX_HEAD)
	fmt.sbprintfln(&b, "#define UI_ELEMENT %d", int(e))
	strings.write_string(&b, defines)
	strings.write_string(&b, "#line 1 0\n")
	files := make([dynamic]string, context.temp_allocator)
	append(&files, fmt.tprintf("%s/%s", UI_FX_LEVEL_NAMES[level], file))
	if !ui_fx_expand(&b, theme_name, inc, text, &files, 0, log) do return false
	sh := rl.LoadShaderFromMemory(nil, text_cs(strings.to_string(b)))
	if !rl.IsShaderValid(sh) || sh.id == rlgl.GetShaderIdDefault() {
		fmt.sbprintfln(log, "  %s didn't compile (GLSL 330; source strings 0..: %v)", files[0], files[:])
		return false
	}
	fx.sh, fx.ok = sh, true
	for u in Fx_Uniform do fx.loc[u] = rl.GetShaderLocation(sh, FX_UNIFORM_NAMES[u])
	return true
}

ui_fx_unload :: proc() {
	for &fx in ui_fx {
		if fx.ok do rl.UnloadShader(fx.sh)
		fx = {}
	}
	ui_fx_loaded = false
	glass.ok = false
}

// (Re)loads every element for the chosen theme. Needs the GL context (runs on the first draw).
ui_fx_load :: proc() {
	ui_fx_unload()
	ui_fx_loaded = true
	fx_manifests_reset()
	m := fx_main()
	name := m.folder
	main_name := name
	src := fx_state.main
	defines := fx_opt_defines(m)
	log := strings.builder_make(context.temp_allocator)
	failed := 0
	for e in Ui_Fx {
		fx := &ui_fx[e]
		// (file level, include level): the theme's file; default's file with the theme's includes,
		// then with default's; the built-in copy on its own (always compiles)
		attempts := [4][2]int{{0, 0}, {1, 0}, {1, 1}, {2, 2}}
		tries: for at, ai in attempts {
			level, inc := at[0], at[1]
			if ai == 2 && eq_fold(name, UI_FX_DEFAULT) do continue // same as {1, 0}
			exts := level == 2 ? []string{".glsl"} : SHADER_EXTS
			for ext in exts {
				file := strings.concatenate({UI_FX_NAMES[e], ext}, context.temp_allocator)
				text, ok := ui_fx_read(name, level, file)
				if !ok do continue
				if ui_fx_compile(fx, e, name, level, inc, file, text, defines, &log) {
					fx.src = src
					break tries
				}
				failed += 1
				continue tries // broken: the next attempt, not another extension
			}
		}
		if !fx.ok do fmt.sbprintfln(&log, "  %s: no shader compiled, drawn without one", UI_FX_NAMES[e])
	}
	glass.ok = ui_fx[.Panel].ok && ui_fx[.Blur].ok
	fx_css_apply()
	log_path := tjoin({app.exe_dir, "themes.log"})
	if strings.builder_len(log) == 0 {
		if os.exists(log_path) do _ = os.remove(log_path)
		return
	}
	_ = os.write_entire_file(log_path, transmute([]u8)fmt.tprintf("UI shaders \"%s\":\n%s", main_name, strings.to_string(log)))
	if failed > 0 do set_status("UI shaders: %d file(s) of \"%s\" failed, using default (see themes.log)", failed, main_name)
}

// Begins drawing with element e's shader and sets the shared uniforms (rect follows the swipe
// offset); false = no shader for it (draw the plain fallback). Pair with rl.EndShaderMode().
fx_begin :: proc(e: Ui_Fx, r: rl.Rectangle, tint, glow, params: [4]f32) -> bool {
	if !ui_fx_loaded do ui_fx_load()
	fx := &ui_fx[e]
	if !fx.ok do return false
	sh := fx.sh
	screen := glass.w > 0 ? [2]f32{f32(glass.w), f32(glass.h)} : [2]f32{f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())}
	rect := [4]f32{r.x + draw_dx, r.y, r.width, r.height}
	tint, glow, params := tint, glow, params
	accent := color_vec4(COL_ACCENT, 1)
	warn := color_vec4(COL_WARN, 1)
	t := f32(rl.GetTime())
	rl.BeginShaderMode(sh)
	rl.SetShaderValue(sh, fx.loc[.Screen], &screen, .VEC2)
	rl.SetShaderValue(sh, fx.loc[.Rect], &rect, .VEC4)
	rl.SetShaderValue(sh, fx.loc[.Tint], &tint, .VEC4)
	rl.SetShaderValue(sh, fx.loc[.Glow], &glow, .VEC4)
	rl.SetShaderValue(sh, fx.loc[.Params], &params, .VEC4)
	rl.SetShaderValue(sh, fx.loc[.Accent], &accent, .VEC4)
	rl.SetShaderValue(sh, fx.loc[.Warn], &warn, .VEC4)
	rl.SetShaderValue(sh, fx.loc[.Time], &t, .FLOAT)
	if glass.w > 0 && fx.loc[.Backdrop] >= 0 do rl.SetShaderValueTexture(sh, fx.loc[.Backdrop], glass.layers[glass.source].texture)
	ink := color_vec4(COL_TEXT, 1)
	paper := color_vec4(COL_BG, 1)
	mouse := rl.GetMousePosition()
	rl.SetShaderValue(sh, fx.loc[.Ink], &ink, .VEC4)
	rl.SetShaderValue(sh, fx.loc[.Paper], &paper, .VEC4)
	rl.SetShaderValue(sh, fx.loc[.Mouse], &mouse, .VEC2)
	if fx.loc[.Opts] >= 0 && fx.src >= 0 && fx.src < len(fx_state.themes) {
		rl.SetShaderValueV(sh, fx.loc[.Opts], &fx_state.themes[fx.src].vals, .FLOAT, FX_MAX_OPTS)
	}
	return true
}

fx_light :: proc() -> f32 {
	return ui_theme_light ? 1 : 0
}

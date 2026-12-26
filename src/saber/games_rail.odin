package saber

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import rl "vendor:raylib"

// ---------------------------------------------------------------------------
// GAMES tab platform filter: a rail of platform icons left of the grid, "All" on top, then each
// platform the library has (PC first, then Steam, then Retro_Platform order). Narrow it shows icons and short
// tags; hovered, or focused with Left from the grid's first column, it widens with names and counts,
// pushing the grid right (the info panel gives up the room). Moving through it filters at once.
//
// Icons: Saber's own device drawings (BIOS_STYLE), unless a plugin supplies a picture for the
// platform with Set_Platform_Icon (EasyGameCovers links console photos / libretro icons; Saber bundles none).
//
// app.selected_lib stays an index into app.library_games, so the actions menu, play, rescans and
// plugins never see the filter: only the grid's drawing and navigation go through lib_view.

LIB_RAIL_W :: 72       // narrow
LIB_RAIL_OPEN_W :: 210 // widened: the grid moves over by the difference
LIB_RAIL_ROW :: 62

lib_rail: struct {
	filtered: bool,           // false = All
	platform: Retro_Platform, // the filter when filtered (.None = PC)
	steam:    bool,           // the filter is Steam's games (platform .None)
	focus:    bool,           // the pad / keys are in the rail
	sel:      int,            // focused row (0 = All)
	open_t:   f32,            // 0 narrow .. 1 wide
	scroll:   f32,
}

Lib_Rail_Row :: struct {
	all:      bool,
	platform: Retro_Platform,
	steam:    bool,
	count:    int,
}

// Saber's PC games: a monitor, in the PC card green (CARD_KIND_COL.Pc).
PC_STYLE := Bios_Style{.Monitor, {72, 204, 110, 255}, "PC"}

// Games Steam starts: their own category, never PC. The banner is navy; icons and highlights use a
// lighter blue, which shows on the dark glass.
STEAM_STYLE := Bios_Style{.Monitor, {92, 134, 224, 255}, "STEAM"}
STEAM_NAVY :: rl.Color{24, 44, 92, 255}

// A game platform's icon, colour and short tag (.None = PC, or Steam).
platform_style :: proc(p: Retro_Platform, steam := false) -> Bios_Style {
	if steam do return STEAM_STYLE
	return p == .None ? PC_STYLE : BIOS_STYLE[p]
}

platform_name :: proc(p: Retro_Platform, steam := false) -> string {
	if steam do return "Steam"
	return p == .None ? "PC" : RETRO_PLATFORM_NAME[p]
}

lib_rail_rows :: proc() -> []Lib_Rail_Row {
	counts: [Retro_Platform]int
	steam := 0
	for &g in app.library_games {
		if game_is_steam(&g) do steam += 1
		else do counts[g.platform] += 1
	}
	rows := make([dynamic]Lib_Rail_Row, 0, len(Retro_Platform) + 1, context.temp_allocator)
	append(&rows, Lib_Rail_Row{all = true, count = len(app.library_games)})
	for p in Retro_Platform {
		if counts[p] > 0 do append(&rows, Lib_Rail_Row{platform = p, count = counts[p]})
		if p == .None && steam > 0 do append(&rows, Lib_Rail_Row{steam = true, count = steam})
	}
	return rows[:]
}

// The row of the active filter.
lib_rail_current :: proc(rows: []Lib_Rail_Row) -> int {
	if !lib_rail.filtered do return 0
	for r, i in rows do if !r.all && r.platform == lib_rail.platform && r.steam == lib_rail.steam do return i
	return 0
}

// Indices into app.library_games the grid shows. A filter whose platform left the library
// (deleted, rescanned) falls back to All.
lib_view :: proc() -> []int {
	view := make([dynamic]int, 0, len(app.library_games), context.temp_allocator)
	for &g, i in app.library_games do if !lib_rail.filtered || (g.platform == lib_rail.platform && game_is_steam(&g) == lib_rail.steam) do append(&view, i)
	if lib_rail.filtered && len(view) == 0 && len(app.library_games) > 0 {
		lib_rail.filtered = false
		return lib_view()
	}
	return view[:]
}

// The selection's place in view; a selection the filter hides moves to the first shown game.
lib_view_pos :: proc(view: []int) -> int {
	for idx, k in view do if idx == app.selected_lib do return k
	if len(view) > 0 do app.selected_lib = view[0]
	return 0
}

lib_rail_set :: proc(r: Lib_Rail_Row) {
	lib_rail.filtered, lib_rail.platform, lib_rail.steam = !r.all, r.platform, r.steam
	lib_view_pos(lib_view()) // keeps the selection when it's still shown
}

// GAMES tab pad / keys: the rail while it has focus, else the grid over the filtered view.
handle_library_input :: proc() {
	if lib_rail.focus {
		rows := lib_rail_rows()
		if nav_list(&lib_rail.sel, len(rows)) do lib_rail_set(rows[lib_rail.sel])
		if input.right || input.confirm {
			lib_rail.focus = false
			sfx_click()
		}
		return
	}
	view := lib_view()
	if len(view) == 0 do return
	cols := grid_layout(.Library).cols
	pos := lib_view_pos(view)
	if input.left && pos % cols == 0 {
		lib_rail.focus = true
		lib_rail.sel = lib_rail_current(lib_rail_rows())
		sfx_click()
		return
	}
	if nav_grid(&pos, len(view), cols) do app.selected_lib = view[pos]
	if input.confirm {
		activate_item(.Library, app.selected_lib)
	} else if input.action {
		game_menu_open(.Library, app.selected_lib)
	}
}

// How far the rail is widened past LIB_RAIL_W right now (the grid moves over by this).
lib_rail_extra :: proc() -> f32 {
	return (LIB_RAIL_OPEN_W - LIB_RAIL_W) * ease_out(lib_rail.open_t)
}

// Opens / closes the rail for this frame; call before laying out the page. `r` = its narrow slot.
lib_rail_update :: proc(r: rl.Rectangle) {
	if !input.using_pad do lib_rail.focus = false // the mouse took over
	hovered := mouse_over({r.x, r.y, r.width + lib_rail_extra(), r.height})
	lib_rail.open_t = smooth_to(lib_rail.open_t, lib_rail.focus || hovered ? 1 : 0, 16)
}

// `r` is the rail's narrow slot (lib_rail_update ran this frame).
draw_lib_rail :: proc(r: rl.Rectangle) {
	rows := lib_rail_rows()
	cur := lib_rail_current(rows)
	t := ease_out(lib_rail.open_t)
	box := rl.Rectangle{r.x, r.y, r.width + lib_rail_extra(), r.height}
	hovered := mouse_over(box)
	draw_panel(box, false, with_alpha(COL_PANEL_SOLID, u8(170 + 66 * t)))

	inner := rl.Rectangle{box.x, box.y + 8, box.width, box.height - 16}
	content := f32(len(rows)) * LIB_RAIL_ROW
	target := lib_rail.scroll
	if lib_rail.focus {
		ry := f32(lib_rail.sel) * LIB_RAIL_ROW
		if ry < target do target = ry
		if ry + LIB_RAIL_ROW > target + inner.height do target = ry + LIB_RAIL_ROW - inner.height
	} else if hovered {
		target -= rl.GetMouseWheelMove() * LIB_RAIL_ROW
	}
	target = clamp(target, 0, max(0, content - inner.height))
	lib_rail.scroll = hovered && !lib_rail.focus ? target : smooth_to(lib_rail.scroll, target, 14)

	name_a := clamp((t - 0.35) / 0.65, 0, 1) // names fade in once there's room
	push_clip(inner)
	for row, i in rows {
		rr := rl.Rectangle{inner.x + 8, inner.y + f32(i) * LIB_RAIL_ROW - lib_rail.scroll, box.width - 16, LIB_RAIL_ROW - 4}
		if rr.y + rr.height < inner.y || rr.y > inner.y + inner.height do continue
		st := row.all ? Bios_Style{color = COL_ACCENT, tag = "ALL"} : platform_style(row.platform, row.steam)
		active := i == cur

		if mouse_over(rr) && mouse_over(inner) {
			hover_enter(fmt.tprintf("lib-rail-%d", i))
			rl.DrawRectangleRounded(rr, 0.3, 8, with_alpha(COL_TINT, 14))
			if rl.IsMouseButtonPressed(.LEFT) && !active {
				lib_rail_set(row)
				sfx_click()
			}
		}
		if active {
			rl.DrawRectangleRounded(rr, 0.3, 8, with_alpha(st.color, 52))
			rl.DrawRectangleRounded({rr.x, rr.y + 12, 3, rr.height - 24}, 1, 4, st.color)
		}

		tw := row.all ? 34 : min(platform_tile_w(row.platform, 34, row.steam), LIB_RAIL_W - 20)
		tile := rl.Rectangle{rr.x + (LIB_RAIL_W - 16 - tw) * 0.5, rr.y + 4, tw, 34}
		if row.all {
			rl.DrawRectangleRounded(tile, 0.32, 8, with_alpha(st.color, 46))
			rl.DrawRectangleRoundedLinesEx(tile, 0.32, 8, 1.5, with_alpha(st.color, 120))
			q := tile.width * 0.22 // 2 x 2 squares
			for k in 0 ..< 4 {
				sx := tile.x + tile.width * 0.5 + (k % 2 == 0 ? -q - 2 : 2)
				sy := tile.y + tile.height * 0.5 + (k / 2 == 0 ? -q - 2 : 2)
				rl.DrawRectangleRounded({sx, sy, q, q}, 0.3, 4, st.color)
			}
		} else {
			draw_platform_tile(row.platform, tile, row.steam)
		}
		draw_t_fit(st.tag, rr.x + (LIB_RAIL_W - 16) * 0.5 - min(measure_t(st.tag, 10), LIB_RAIL_W - 20) * 0.5, tile.y + tile.height + 3, LIB_RAIL_W - 20, 10, active ? COL_TEXT : COL_MUTED, false)

		if name_a > 0 {
			nx := rr.x + LIB_RAIL_W - 8
			count := fmt.tprintf("%d", row.count)
			cw := measure_t(count, 14)
			name := row.all ? "All games" : platform_name(row.platform, row.steam)
			draw_t_fit(name, nx, rr.y + rr.height * 0.5 - 10, rr.x + rr.width - nx - cw - 18, 17, fade_color(active ? COL_TEXT : COL_MUTED, name_a), false)
			draw_t(count, rr.x + rr.width - cw - 10, rr.y + rr.height * 0.5 - 8, 14, fade_color(COL_MUTED, name_a))
		}
		if lib_rail.focus && i == lib_rail.sel do draw_focus_ring(rr)
	}
	pop_clip()
}

// ---------------------------------------------------------------------------
// Platform banner: a strip in the platform's colour across the top (or bottom) of a card's art,
// where most box art already has its console banner (Settings > Platform banner). It carries the
// platform's logo when a plugin gave one, else its tag.

Platform_Banner :: enum {
	Top,
	Bottom,
	Off,
}

PLATFORM_BANNER_NAMES := [Platform_Banner]string {
	.Top    = "Top",
	.Bottom = "Bottom",
	.Off    = "Off",
}

PLATFORM_BANNER_KEYS := [Platform_Banner]string {
	.Top    = "top",
	.Bottom = "bottom",
	.Off    = "off",
}

// `img` is the picture as drawn (contain-fitted covers keep their own shape); `radius` rounds the
// band's outer corners to match art drawn with round corners.
draw_platform_ribbon :: proc(p: Retro_Platform, img: rl.Rectangle, alpha: f32, where_: Platform_Banner, radius: f32 = 0, steam := false) {
	if where_ == .Off do return
	st := platform_style(p, steam)
	if steam do st.color = STEAM_NAVY
	h := clamp(img.height * 0.11, 16, 40)
	if h > img.height * 0.3 do return
	top := where_ == .Top
	band := rl.Rectangle{img.x, top ? img.y : img.y + img.height - h, img.width, h}
	if rad := min(radius, h * 0.5); rad > 0.5 {
		// round all four corners, then square the inner two off again
		rl.DrawRectangleRounded(band, roundness(band, rad), 8, fade_color(st.color, alpha))
		rl.DrawRectangleRec({band.x, top ? band.y + h * 0.5 : band.y, band.width, h * 0.5}, fade_color(st.color, alpha))
	} else {
		rl.DrawRectangleRec(band, fade_color(st.color, alpha))
	}
	edge := fade_color(rl.Color{255, 255, 255, 70}, alpha)
	ey := top ? band.y + band.height : band.y
	rl.DrawLineEx({band.x, ey}, {band.x + band.width, ey}, 1, edge)

	lum := (int(st.color.r) * 3 + int(st.color.g) * 6 + int(st.color.b)) / 10
	ink := fade_color(lum > 150 ? rl.Color{16, 18, 24, 255} : rl.WHITE, alpha)
	room := band.width - h * 0.6
	if tex, ok := platform_banner_logo(p); ok && !steam {
		lh := h * 0.7
		draw_texture_contain(tex, {band.x + (band.width - room) * 0.5, band.y + (h - lh) * 0.5, room, lh}, ink)
	} else {
		size := h * 0.62
		tw := measure_t(st.tag, size)
		if tw > room {
			size *= room / tw
			tw = measure_t(st.tag, size)
		}
		draw_t(st.tag, band.x + (band.width - tw) * 0.5, band.y + (h - size) * 0.5, size, ink)
	}
}

// ---------------------------------------------------------------------------
// Plugin platform icons

// Pictures a plugin gave for a platform (Set_Platform_Icon). Textures load on first draw: the Lua
// call may come while a deferred scan runs, so it only records the paths.
Platform_Icon :: struct {
	owner:    ^lua_State, // dropped with that plugin's state (lua_state_forget)
	path:     string,     // the tile picture
	wide:     string,     // optional one-line logo for the banner ("" = the tile picture)
	tint:     bool,       // white glyphs: drawn in the platform's colour
	dirty:    bool,       // paths changed, (re)load on next draw
	tex:      rl.Texture2D,
	has:      bool,
	wide_tex: rl.Texture2D,
	has_wide: bool,
}

platform_icons: [Retro_Platform]Platform_Icon

platform_from_dir :: proc(name: string) -> (Retro_Platform, bool) {
	if eq_fold(name, "pc") do return .None, true
	for d, p in RETRO_PLATFORM_DIR do if p != .None && eq_fold(d, name) do return p, true
	return .None, false
}

platform_icon_set :: proc(p: Retro_Platform, path, wide: string, tint: bool, owner: ^lua_State) {
	ic := &platform_icons[p]
	if ic.path == path && ic.wide == wide && ic.tint == tint && ic.owner == owner do return
	delete(ic.path)
	delete(ic.wide)
	ic.path, ic.wide = strings.clone(path), strings.clone(wide)
	ic.tint, ic.owner, ic.dirty = tint, owner, true
}

@(private = "file")
platform_icon_load :: proc(p: Retro_Platform) -> ^Platform_Icon {
	ic := &platform_icons[p]
	if ic.dirty {
		ic.dirty = false
		unload_tex(&ic.tex, &ic.has)
		unload_tex(&ic.wide_tex, &ic.has_wide)
		if ic.path != "" do ic.tex, ic.has = load_texture_smooth(ic.path, 256)
		if ic.wide != "" do ic.wide_tex, ic.has_wide = load_texture_smooth(ic.wide, 512)
	}
	return ic
}

// The platform's plugin tile picture (main thread).
platform_icon :: proc(p: Retro_Platform) -> (tex: rl.Texture2D, tint, ok: bool) {
	ic := platform_icon_load(p)
	return ic.tex, ic.tint, ic.has
}

// A logo for the banner: white glyphs only (drawn in the band's ink), the wide one first.
platform_banner_logo :: proc(p: Retro_Platform) -> (rl.Texture2D, bool) {
	ic := platform_icon_load(p)
	if !ic.tint do return {}, false
	if ic.has_wide do return ic.wide_tex, true
	return ic.tex, ic.has
}

// A plugin's state is closing: its pictures go back to Saber's drawings.
platform_icons_forget :: proc(L: ^lua_State) {
	for &ic, p in platform_icons do if ic.owner == L do platform_icon_set(p, "", "", false, nil)
}

// A platform tile's width for height h: a plugin picture's own shape (square up to 1.6 wide),
// Saber's drawings square.
platform_tile_w :: proc(p: Retro_Platform, h: f32, steam := false) -> f32 {
	tex, _, ok := platform_icon(p)
	if steam || !ok || tex.height <= 0 do return h
	return f32(int(h * clamp(f32(tex.width) / f32(tex.height), 1, 1.6)))
}

// A rounded tile in the platform's colour: the plugin picture when there is one, else Saber's drawing.
draw_platform_tile :: proc(p: Retro_Platform, r: rl.Rectangle, steam := false) {
	st := platform_style(p, steam)
	tex, tint, ok := platform_icon(p)
	if !ok || steam {
		draw_bios_tile(st, r)
		return
	}
	pad := min(r.width, r.height) * (tint ? 0.1 : 0.06)
	ink := rl.WHITE
	if tint {
		// solid platform-colour tile with the logo knocked out in white (dark on light colours),
		// same rule as the card banner, so it stands out instead of blending into a dim tint
		c := st.color
		rl.DrawRectangleRounded(r, 0.32, 8, c)
		rl.DrawRectangleRoundedLinesEx(r, 0.32, 8, 1.5, rl.Color{255, 255, 255, 70})
		lum := 0.299 * f32(c.r) + 0.587 * f32(c.g) + 0.114 * f32(c.b)
		if lum > 150 do ink = rl.Color{20, 20, 28, 255}
	} else {
		rl.DrawRectangleRounded(r, 0.32, 8, with_alpha(st.color, 46))
		rl.DrawRectangleRoundedLinesEx(r, 0.32, 8, 1.5, with_alpha(st.color, 120))
	}
	draw_texture_contain(tex, {r.x + pad, r.y + pad, r.width - pad * 2, r.height - pad * 2}, ink)
}

// Set_Platform_Icon(platform, path | nil [, tint [, wide]]) -> true when the platform is known.
// platform = a RETRO_PLATFORM_DIR name ("ps2", "3ds"...) or "pc"; nil / "" path = Saber's drawing
// again; tint = white glyphs to draw in the platform's colour; wide = a one-line logo for the
// card banner (tinted pictures only).
lua_set_platform_icon :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	p, ok := platform_from_dir(lua_string(L, 1))
	if ok {
		path := lua_type(L, 2) == LUA_TSTRING ? lua_plugin_path(L, lua_string(L, 2)) : ""
		wide := path != "" && lua_type(L, 4) == LUA_TSTRING ? lua_plugin_path(L, lua_string(L, 4)) : ""
		platform_icon_set(p, path, wide, lua_toboolean(L, 3) != 0, path != "" ? L : nil)
	}
	lua_pushboolean(L, ok ? 1 : 0)
	return 1
}

// Draw_Platform_Icon(platform, x, y, h) -> the tile's width, or nil for an unknown platform.
// A channel's view of the GAMES rail tile: a plugin picture (Set_Platform_Icon) or Saber's drawing,
// in the platform's colour. platform = a RETRO_PLATFORM_DIR name ("wii", "3ds"...) or "pc".
lua_ch_draw_platform_icon :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !ch_in_frame(L, "Draw_Platform_Icon") do return lua_error(L)
	p, ok := platform_from_dir(lua_string(L, 1))
	if !ok || lua_string(L, 1) == "" {
		lua_pushnil(L)
		return 1
	}
	h := max(ch_num(L, 4, 34), 4)
	w := platform_tile_w(p, h)
	draw_platform_tile(p, {ch_num(L, 2), ch_num(L, 3), w, h})
	lua_pushnumber(L, f64(w))
	return 1
}

// Y on GAMES: enter the platform rail at the current filter, or leave it.
lib_rail_toggle :: proc() {
	lib_rail.focus = !lib_rail.focus
	if lib_rail.focus {
		lib_rail.sel = lib_rail_current(lib_rail_rows())
		sfx_click()
	} else {
		sfx_back()
	}
}

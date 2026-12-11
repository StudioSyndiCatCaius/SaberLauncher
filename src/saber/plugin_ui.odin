package saber

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:unicode/utf8"
import rl "vendor:raylib"
import "platforms"
import "consoles"

// Plugin views: a full-screen page a Lua plugin draws itself, immediate-mode style.
//
//   UI_Open(frame [, on_close])   opens the view; frame() runs once per frame and calls the UI_ widgets
//                                 below, top to bottom. B / Esc closes it (unless a search bar is typing),
//                                 then on_close() runs. Opening another view replaces the current one.
//   UI_Close()                    closes it (takes effect after the current frame).
//   Play_Rom(path [, platform])   plays a ROM file in Saber's libretro host right after this frame
//                                 (platform from the extension unless given, e.g. "nes"). Works anywhere.
//
// Widgets (only inside frame):
//   UI_Title(text [, sub])
//   UI_Text(text [, color])       color: "muted" (default) | "text" | "accent" | "warn"
//   text, changed, submitted = UI_SearchBar(id, text [, placeholder])
//       A / Enter / click starts typing: the keyboard types directly, a pad gets an on-screen keyboard
//       (A type, X delete, Y space, B done). Enter / Esc / Done stops typing (submitted = true then).
//   picked, focused = UI_Grid(id, count, opts, tile)
//       a scrolling tile grid filling the rest of the page. tile(i) is called only for the visible
//       tiles and returns { title=, sub=, image=<png/jpg path>, badge=, progress=0..1 }.
//       opts: { cols = 6, aspect = 1.0 (art height / width), cover = false (fill + crop the art) }. picked = the 1-based index activated
//       this frame (A / click on the selected tile), else nil; focused = the selected index (nil if empty).
//       The selection resets to the first tile whenever count changes.
//   UI_Hints({ {"A", "Play"}, {"B", "Close"} })   footer hints for this frame.
//   picked = UI_Sidebar(id, items [, { width = 320 }])
//       a scrolling column on the left of the rest of the page (widgets after it go to its right).
//       items: { { text = "Genre", header = true }, { text = "Action", checked = true, count = 12, radio = false }, ... }
//       picked = the 1-based index of the row activated this frame (A / click), else nil.
//       Right moves to the page; Left from the page's first column comes back.
//   pressed = UI_Button(id, label)  a full-width button (A / click).
//   UI_Image(path [, { height = 240, cover = true }])   a picture across the page.
//   UI_Progress(fraction [, label])   a progress bar (fraction < 0 = unknown, animated).
//   UI_Back() -> true when B / Esc was pressed this frame; the view then stays open (sub-pages).
//   sel, changed = UI_Tabs(id, { "Play", "Browse" }, sel)   a tab bar (sel is 1-based); LB / RB or a click
//       switch tabs. In a channel it is drawn as a full header above the page (channel name left, clock
//       right, like Saber's own header); in a plugin view on the menus, as a row at the top of the page.
//   Open_Url(url)  opens a web page in the default browser.   Clipboard() -> the clipboard's text ("" if none).
//
// Up / Down move between widgets; images are loaded a few per frame and cached until the view closes.

View_Grid :: struct {
	sel:    int,
	count:  int,
	scroll: f32,
	target: f32,
	follow: bool,
}

View_Image :: struct {
	tex:  rl.Texture2D,
	ok:   bool,
	sh:   Thumb_Shader, // .glsl/.frag/.fs "images": live Shadertoy-style shaders (ok stays false)
	used: u64, // frame it was last drawn
}

Plugin_View :: struct {
	open:      bool,
	t:         f32,
	L:         ^lua_State,
	frame:     c.int, // registry refs
	on_close:  c.int,
	name:      string, // plugin name (heap)
	close_req: bool,
	in_frame:  bool,
	inp:        Input, // this frame's input, stashed by plugin_view_input
	focus:     string, // id of the focused widget (heap)
	order:     [dynamic]string, // focusable ids drawn this frame (temp strings)
	move:      int, // -1 / +1: focus the previous / next widget after the frame
	// search bar typing
	editing:   bool,
	edit_new:  bool, // typing started this frame: skip the key that started it
	osk:       bool, // on-screen keyboard (pad)
	osk_sel:   int,
	osk_bar:   Maybe(rl.Rectangle), // search bar typing with the on-screen keyboard: drawn after the frame, on top
	// layout of the current frame
	x, y, w:   f32,
	bottom:    f32,
	hints:     [dynamic]Hint, // temp
	grids:     map[string]View_Grid,
	images:    map[string]View_Image,
	loads:     int,
	frames:    u64,
	play:      string, // Play_Rom path (heap), started by handle_app_input
	back_req:    bool, // B / Esc this frame: closes the view unless the frame called UI_Back
	back_caught: bool,
	side_id:   string, // this frame's sidebar (temp): Left from the page focuses it
	focus_req: string, // focus this widget after the frame (temp)
	play_plat: string,
	screen_w:  f32,
	tab_x, tab_w: f32, // UI_Tabs lens animation
}

pview: Plugin_View

// The Game a plugin's Play_Rom builds (kept for the session's splash, records and art).
plugin_rom_game: Game

plugin_view_input :: proc() {
	pview.inp = input
	if pview.editing && !pview.osk do pview.inp = {} // the keyboard is typing: WASD, Backspace, Esc are text keys
	if pview.editing do return
	if input.cancel || input.power do pview.back_req = true // handled after the frame (UI_Back)
}

plugin_view_open :: proc(L: ^lua_State, frame, on_close: c.int) {
	plugin_view_close()
	pview.open = true
	pview.L = L
	pview.frame = frame
	pview.on_close = on_close
	pview.name = strings.clone(lua_owner_name(L))
	sfx_click()
}

// Closes the view now (outside a frame): on_close runs, images are freed.
plugin_view_close :: proc() {
	if !pview.open && pview.L == nil do return
	L := pview.L
	on_close := pview.on_close
	pview.open = false
	pview.close_req = false
	pview.editing = false
	if L != nil {
		if pview.frame != LUA_NOREF do luaL_unref(L, LUA_REGISTRYINDEX, pview.frame)
		if on_close != LUA_NOREF {
			lua_rawgeti(L, LUA_REGISTRYINDEX, i64(on_close))
			if lua_pcall(L, 0, 0, 0) != LUA_OK {
				plugin_logf("%s: UI on_close: %s", pview.name, lua_string(L, -1))
				lua_pop(L, 1)
			}
			luaL_unref(L, LUA_REGISTRYINDEX, on_close)
		}
	}
	pview.L = nil
	pview.tab_x, pview.tab_w = 0, 0
	pview.frame, pview.on_close = LUA_NOREF, LUA_NOREF
	delete(pview.name)
	delete(pview.focus)
	pview.name, pview.focus = "", ""
	for k in pview.grids do delete(k)
	clear(&pview.grids)
	for k, &img in pview.images {
		if img.ok do rl.UnloadTexture(img.tex)
		thumb_shader_unload(&img.sh)
		delete(k)
	}
	clear(&pview.images)
	eat_input()
}

// A plugin's Lua state is about to close.
plugin_view_forget :: proc(L: ^lua_State) {
	if pview.L != L do return
	pview.on_close = LUA_NOREF // don't call into a state that's going away
	plugin_view_close()
}

// Play_Rom's request, run by handle_app_input outside drawing (the game session blocks).
plugin_view_play_pending :: proc() -> bool {
	if pview.play == "" do return false
	path, plat_name := pview.play, pview.play_plat
	defer {
		delete(path)
		delete(plat_name)
	}
	pview.play, pview.play_plat = "", ""
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil {
		set_status("Couldn't find %s", path)
		return true
	}
	plat, ok := consoles.rom_platform(ascii_lower(filepath.ext(path), context.temp_allocator))
	if plat_name != "" {
		ok = false
		for p in Retro_Platform do if p != .None && eq_fold(RETRO_PLATFORM_DIR[p], plat_name) do plat, ok = p, true
	}
	if !ok {
		set_status("%s isn't a ROM Saber can play", filepath.base(path))
		return true
	}
	if plugin_rom_game.rom_path != "" do game_unload_art(&plugin_rom_game)
	// as the library scan makes it (scan_rom_dir): a Switch dump's title ID from its name, and no
	// hashing of an external emulator's multi-GB image
	serial := plat == .SWITCH ? consoles.switch_title_id(fi.name) : ""
	plugin_rom_game = rom_game(fi, pview.name != "" ? pview.name : "Plugin", plat, serial, hash = !platform_external(plat))
	game_load_art(&plugin_rom_game)
	play_game(&plugin_rom_game)
	return true
}

// Registers a focusable widget; true when it has the focus.
view_focusable :: proc(id: string) -> bool {
	append(&pview.order, strings.clone(id, context.temp_allocator))
	if pview.focus == "" do pview.focus = strings.clone(id)
	return pview.focus == id
}

view_set_focus :: proc(id: string) {
	if pview.focus == id do return
	delete(pview.focus)
	pview.focus = strings.clone(id)
	pview.editing = false
}

// Cached texture of an image file; a few are loaded per frame. A .glsl/.frag/.fs path gives a shader
// instead (draw it with thumb_shader_draw).
view_image :: proc(path: string) -> (rl.Texture2D, bool, ^Thumb_Shader) {
	if path == "" do return {}, false, nil
	if is_url(path) {
		tex, ok := url_image(path) // in memory only, never saved
		return tex, ok, nil
	}
	if img, found := &pview.images[path]; found {
		img.used = pview.frames
		return img.tex, img.ok, img.sh.ok ? &img.sh : nil
	}
	if pview.loads >= 4 do return {}, false, nil
	pview.loads += 1
	if has_ext(path, ".glsl", ".frag", ".fs") {
		pview.images[strings.clone(path)] = {sh = thumb_shader_load(path), used = pview.frames}
	} else {
		tex, ok := load_texture_smooth(path, 384)
		pview.images[strings.clone(path)] = {tex = tex, ok = ok, used = pview.frames}
	}
	img := &pview.images[path]
	return img.tex, img.ok, img.sh.ok ? &img.sh : nil
}

// Drops images not drawn for a while once the cache gets big.
view_images_trim :: proc() {
	if len(pview.images) < 400 do return
	old := make([dynamic]string, context.temp_allocator)
	for k, img in pview.images do if pview.frames - img.used > 300 do append(&old, k)
	for k in old {
		img := pview.images[k]
		if img.ok do rl.UnloadTexture(img.tex)
		thumb_shader_unload(&img.sh)
		delete_key(&pview.images, k)
		delete(k)
	}
}

draw_plugin_view :: proc(w, h: f32) {
	if !modal_fade(&pview.t, pview.open) do return
	page := rl.Rectangle{0, HEADER_H, w, h - HEADER_H - FOOTER_H}
	// in a channel, wider margins so more of the channel's background shows around the page
	mx, my: f32 = 48, 32
	if scene == .Channel do mx, my = max(48, w * 0.08), 64
	r := modal_panel(page, w - mx, page.height - my, pview.t)
	if pview.t < 0.5 || !pview.open do return

	pview.screen_w = w
	pview.x = r.x + 28
	pview.y = r.y + 24
	pview.w = r.width - 56
	pview.bottom = r.y + r.height - 20
	pview.order = make([dynamic]string, context.temp_allocator)
	pview.hints = make([dynamic]Hint, context.temp_allocator)
	pview.move = 0
	pview.side_id, pview.focus_req = "", ""
	pview.loads = 0
	pview.osk_bar = nil

	L := pview.L
	top := lua_gettop(L)
	pview.in_frame = true
	lua_rawgeti(L, LUA_REGISTRYINDEX, i64(pview.frame))
	lua_watch_begin(L)
	frame_status := lua_pcall(L, 0, 0, 0)
	lua_watch_end()
	if frame_status != LUA_OK {
		msg := lua_string(L, -1)
		plugin_logf("%s: UI frame: %s", pview.name, msg)
		set_status("%s: %s", pview.name, msg)
		pview.close_req = true
	}
	lua_settop(L, top)
	pview.in_frame = false
	if bar, ok := pview.osk_bar.?; ok && pview.editing && pview.osk do draw_osk(bar)
	pview.inp = {}
	pview.frames += 1
	if pview.back_req {
		if !pview.back_caught {
			sfx_back()
			pview.close_req = true
		}
		pview.back_req, pview.back_caught = false, false
	}
	pview.edit_new = false

	// focus: step between widgets, or fall back to the first one
	at := -1
	for id, i in pview.order do if id == pview.focus do at = i
	if pview.focus_req != "" && pview.focus_req != pview.focus {
		view_set_focus(pview.focus_req)
		sfx_click()
	} else if len(pview.order) > 0 {
		if at < 0 {
			view_set_focus(pview.order[0])
		} else if pview.move != 0 {
			next := clamp(at + pview.move, 0, len(pview.order) - 1)
			if next != at {
				view_set_focus(pview.order[next])
				sfx_click()
			}
		}
	}

	if len(pview.hints) > 0 {
		draw_hints(w, h, pview.hints[:])
	} else if pview.editing && pview.osk {
		draw_hints(w, h, []Hint{{"A", "Type"}, {"X", "Delete"}, {"Y", "Space"}, {"B", "Done"}})
	} else if pview.editing {
		draw_hints(w, h, []Hint{{"Enter", "Done"}})
	} else {
		draw_hints(w, h, []Hint{{"A", "Select"}, {"B", "Close"}})
	}

	if pview.close_req do plugin_view_close()
	else do view_images_trim()
}

// ---------------------------------------------------------------------------
// Search bar

OSK_ROWS :: [4]string{"1234567890", "QWERTYUIOP", "ASDFGHJKL-", "ZXCVBNM'.&"}
OSK_SPACE :: 40
OSK_DEL :: 41
OSK_DONE :: 42

// Moves the on-screen keyboard selection (40 character keys, then Space / Delete / Done).
osk_nav :: proc(sel: int, dx, dy: int) -> int {
	row, col: int
	if sel < 40 {
		row, col = sel / 10, sel % 10
	} else {
		cols := [3]int{1, 5, 8}
		row, col = 4, cols[sel - 40]
	}
	if dy != 0 do row = clamp(row + dy, 0, 4)
	if dx != 0 {
		if row == 4 {
			k := clamp(sel - 40 + dx, 0, 2) if sel >= 40 else 0
			return 40 + k
		}
		col = cycle(col, dx, 10)
	}
	if row == 4 do return col < 4 ? OSK_SPACE : col < 7 ? OSK_DEL : OSK_DONE
	return row * 10 + col
}

search_backspace :: proc(text: string) -> string {
	if text == "" do return text
	_, n := utf8.decode_last_rune_in_string(text)
	return text[:len(text) - n]
}

lua_ui_search_bar :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_SearchBar")
	id := strings.clone(lua_string(L, 1), context.temp_allocator)
	text := strings.clone(lua_string(L, 2), context.temp_allocator)
	placeholder := lua_type(L, 3) == LUA_TSTRING ? strings.clone(lua_string(L, 3), context.temp_allocator) : "Search"
	r := rl.Rectangle{pview.x, pview.y, pview.w, 56}
	pview.y += 56 + 18
	focused := view_focusable(id)
	inp := pview.inp
	old := text
	submitted := false

	if mouse_over(r, true) {
		hover_enter(fmt.tprintf("pview-%s", id))
		if rl.IsMouseButtonPressed(.LEFT) && !(focused && pview.editing) {
			view_set_focus(id)
			focused = true
			pview.editing, pview.edit_new, pview.osk = true, true, false
			sfx_click()
		}
	} else if focused && pview.editing && !pview.osk && rl.IsMouseButtonPressed(.LEFT) {
		pview.editing = false
		submitted = true
	}

	if focused && !pview.editing {
		switch {
		case inp.confirm:
			pview.editing, pview.edit_new, pview.osk = true, true, inp.using_pad
			pview.osk_sel = 0
			sfx_click()
		case inp.down: pview.move = 1
		case inp.up:   pview.move = -1
		case inp.left && pview.side_id != "": pview.focus_req = pview.side_id
		}
	} else if focused && pview.editing && !pview.edit_new {
		// keyboard
		for ch := rl.GetCharPressed(); ch != 0; ch = rl.GetCharPressed() {
			if ch < 32 do continue
			text = fmt.tprintf("%s%c", text, ch)
			pview.osk = false
		}
		if rl.IsKeyPressed(.BACKSPACE) || rl.IsKeyPressedRepeat(.BACKSPACE) {
			text = search_backspace(text)
			pview.osk = false
		}
		if (rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)) && rl.IsKeyPressed(.V) {
			if clip := rl.GetClipboardText(); clip != nil do text = fmt.tprintf("%s%s", text, strings.trim_space(string(clip)))
		}
		if rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) || rl.IsKeyPressed(.ESCAPE) {
			pview.editing = false
			submitted = true
			sfx_click()
		}
		// pad: on-screen keyboard
		if pview.editing && pview.osk {
			dx := int(inp.right) - int(inp.left)
			dy := int(inp.down) - int(inp.up)
			if dx != 0 || dy != 0 {
				pview.osk_sel = osk_nav(pview.osk_sel, dx, dy)
				sfx_click()
			}
			switch {
			case inp.cancel || inp.power || (inp.confirm && pview.osk_sel == OSK_DONE):
				pview.editing = false
				submitted = true
				sfx_back()
			case inp.action || (inp.confirm && pview.osk_sel == OSK_DEL):
				text = search_backspace(text)
				sfx_click()
			case inp.extra || (inp.confirm && pview.osk_sel == OSK_SPACE):
				text = fmt.tprintf("%s ", text)
				sfx_click()
			case inp.confirm:
				rows := OSK_ROWS
				ch := rows[pview.osk_sel / 10][pview.osk_sel % 10]
				if ch >= 'A' && ch <= 'Z' do ch += 'a' - 'A'
				text = fmt.tprintf("%s%c", text, ch)
				sfx_click()
			}
		}
	}

	// draw
	editing := focused && pview.editing
	if editing || focused {
		draw_glass(r, r.height * 0.5, mix_color(COL_PANEL_HI, COL_ACCENT, 0.2), 0.45, COL_ACCENT, editing ? 0.9 : 0.6, refract = 4)
	} else {
		draw_glass(r, r.height * 0.5, COL_PANEL_SOLID, 0.4, refract = 4)
	}
	icon_col := focused ? COL_TEXT : COL_MUTED
	c0 := rl.Vector2{r.x + 32, r.y + r.height * 0.5 - 2}
	rl.DrawRing(c0, 7, 9.5, 0, 360, 24, icon_col)
	rl.DrawLineEx(c0 + {6, 6}, c0 + {13, 13}, 3, icon_col)
	tx := r.x + 60
	tw := r.width - 60 - 24
	if text == "" {
		draw_t_fit(placeholder, tx, r.y + (r.height - 20) * 0.5, tw, 20, COL_MUTED, false)
	} else {
		// keep the end of a long query in view
		shown := text
		for len(shown) > 0 && measure_t(shown, 20) > tw - 12 {
			_, n := utf8.decode_rune_in_string(shown)
			shown = shown[n:]
		}
		draw_t(shown, tx, r.y + (r.height - 20) * 0.5, 20, COL_TEXT)
		tx += measure_t(shown, 20)
	}
	if editing && int(rl.GetTime() * 2) % 2 == 0 do rl.DrawRectangleRec({text == "" ? r.x + 60 : tx + 2, r.y + 16, 2, r.height - 32}, COL_ACCENT)
	if editing && pview.osk do pview.osk_bar = r

	lua_pushstring(L, text_cs(text))
	lua_pushboolean(L, text != old ? 1 : 0)
	lua_pushboolean(L, submitted ? 1 : 0)
	return 3
}

// On-screen keyboard, floating under the search bar (over whatever is below it).
draw_osk :: proc(bar: rl.Rectangle) {
	KEY :: 54
	GAP :: 8
	kw := f32(10 * KEY + 9 * GAP)
	r := rl.Rectangle{bar.x + (bar.width - kw - 40) * 0.5, bar.y + bar.height + 12, kw + 40, 5 * KEY + 4 * GAP + 40}
	draw_soft_shadow(r, RADIUS, 1.4)
	draw_glass(r, RADIUS, COL_PANEL_SOLID, 0.85, COL_ACCENT, 0.3, refract = 2)
	rows := OSK_ROWS
	key :: proc(kr: rl.Rectangle, label: string, hot: bool) {
		if hot {
			draw_glass(kr, 12, mix_color(COL_PANEL_HI, COL_ACCENT, 0.35), 0.5, COL_ACCENT, 0.8, refract = 2)
		} else {
			rl.DrawRectangleRounded(kr, roundness(kr, 12), 6, with_alpha(COL_TINT, 22))
		}
		draw_t_center(label, kr.x + kr.width * 0.5, kr.y + (kr.height - 20) * 0.5, 20, hot ? COL_TEXT : COL_MUTED)
	}
	for row, ri in rows {
		for i in 0 ..< len(row) {
			kr := rl.Rectangle{r.x + 20 + f32(i) * (KEY + GAP), r.y + 20 + f32(ri) * (KEY + GAP), KEY, KEY}
			key(kr, row[i:i + 1], pview.osk_sel == ri * 10 + i)
		}
	}
	y := r.y + 20 + 4 * (KEY + GAP)
	x := r.x + 20
	spans := [3]int{4, 3, 3}
	labels := [3]string{"Space", "Delete", "Done"}
	for span, i in spans {
		kw := f32(span) * (KEY + GAP) - GAP
		key({x, y, kw, KEY}, labels[i], pview.osk_sel == 40 + i)
		x += kw + GAP
	}
}

// ---------------------------------------------------------------------------
// Grid

lua_ui_grid :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Grid")
	id := strings.clone(lua_string(L, 1), context.temp_allocator)
	count := max(int(lua_tonumberx(L, 2, nil)), 0)
	cols := 6
	aspect: f32 = 1
	cover := false
	if lua_type(L, 3) == LUA_TTABLE {
		cols = clamp(int(lua_field_num(L, 3, "cols", f64(cols))), 1, 16)
		aspect = clamp(f32(lua_field_num(L, 3, "aspect", f64(aspect))), 0.3, 3)
		cover = lua_field_bool(L, 3, "cover")
	}
	has_fn := lua_type(L, 4) == LUA_TFUNCTION

	area := rl.Rectangle{pview.x, pview.y, pview.w, pview.bottom - pview.y}
	pview.y = pview.bottom
	focused := view_focusable(id)
	gs, found := &pview.grids[id]
	if !found {
		pview.grids[strings.clone(id)] = {}
		gs = &pview.grids[id]
	}
	if gs.count != count do gs^ = {count = count}
	inp := pview.inp
	picked := -1
	if focused && !pview.editing {
		if count > 0 {
			i := clamp(gs.sel, 0, count - 1)
			if inp.left && i % cols > 0 do i -= 1
			else if inp.left && pview.side_id != "" do pview.focus_req = pview.side_id
			if inp.right && i + 1 < count && (i + 1) % cols != 0 do i += 1
			if inp.up {
				if i - cols >= 0 do i -= cols
				else do pview.move = -1
			}
			if inp.down {
				if i + cols < count do i += cols
				else if i / cols < (count - 1) / cols do i = count - 1
			}
			if i != gs.sel {
				gs.sel = i
				gs.follow = true
				sfx_click()
			}
			if inp.confirm do picked = gs.sel
		} else if inp.up {
			pview.move = -1
		} else if inp.left && pview.side_id != "" {
			pview.focus_req = pview.side_id
		}
	}

	gap: f32 = 18
	sb: f32 = 14 // scrollbar lane
	cell_w := (area.width - sb - gap * f32(cols - 1)) / f32(cols)
	art_h := (cell_w - 16) * aspect
	cell_h := art_h + 16 + TITLE_STRIP + 22 // title + subtitle lines
	row_h := cell_h + gap
	rows := (count + cols - 1) / cols
	content := f32(rows) * row_h - gap
	max_scroll := max(content - area.height + 12, 0)

	if mouse_over(area, true) {
		if wheel := rl.GetMouseWheelMove(); wheel != 0 {
			gs.target -= wheel * row_h * 0.6
			gs.follow = false
		}
	}
	if gs.follow {
		row_y := f32(gs.sel / cols) * row_h
		if row_y < gs.target do gs.target = row_y
		if row_y + cell_h + 12 > gs.target + area.height do gs.target = row_y + cell_h + 12 - area.height
	}
	gs.target = clamp(gs.target, 0, max_scroll)
	gs.scroll = smooth_to(gs.scroll, gs.target, 14)

	push_clip({area.x - 16, area.y - 10, area.width + 32, area.height + 10})
	first_row := max(int((gs.scroll - 10) / row_h), 0)
	last_row := min(int((gs.scroll + area.height) / row_h) + 1, rows)
	for i in first_row * cols ..< min(last_row * cols, count) {
		r := rl.Rectangle{
			area.x + f32(i % cols) * (cell_w + gap),
			area.y + 6 + f32(i / cols) * row_h - gs.scroll,
			cell_w,
			cell_h,
		}
		if r.y + r.height < area.y - 10 || r.y > area.y + area.height do continue
		hi := focused && i == gs.sel
		if !(pview.editing && pview.osk) && mouse_over(r, true) && mouse_over(area, true) {
			hover_enter(fmt.tprintf("pview-%s-%d", id, i))
			if rl.IsMouseButtonPressed(.LEFT) {
				if hi {
					picked = i
				} else {
					view_set_focus(id)
					gs.sel = i
					sfx_click()
				}
			}
		}
		title, sub, image, badge: string
		progress: f32 = -1
		if has_fn {
			lua_pushvalue(L, 4)
			lua_pushinteger(L, i64(i + 1))
			if lua_pcall(L, 1, 1, 0) != LUA_OK {
				pop_clip()
				return lua_error(L) // the frame's pcall reports it
			}
			if lua_type(L, -1) == LUA_TTABLE {
				title = lua_field_string(L, -1, "title")
				sub = lua_field_string(L, -1, "sub")
				image = lua_field_string(L, -1, "image")
				badge = lua_field_string(L, -1, "badge")
				progress = f32(lua_field_num(L, -1, "progress", f64(progress)))
			}
			lua_pop(L, 1)
		}
		tex, has_tex, sh := view_image(image)
		art := draw_view_tile(r, hi, title, sub, badge, tex, has_tex, cover, sh)
		if progress >= 0 {
			t := clamp(progress, 0, 1)
			rl.DrawRectangleRounded(art, roundness(art, RADIUS - 4), 6, with_alpha(COL_SHADE, 160))
			bar := rl.Rectangle{art.x + 14, art.y + art.height - 22, art.width - 28, 6}
			draw_progress_bar(bar, t > 0 ? t : -1, track = with_alpha(COL_TINT, 40), segs = 6) // 0 = unknown
		}
	}
	pop_clip()
	if rows > 0 {
		vis := area.height / row_h
		if f32(rows) > vis {
			track := rl.Rectangle{area.x + area.width - 4, area.y, 4, area.height}
			rl.DrawRectangleRounded(track, 1, 4, COL_FAINT)
			th := max(track.height * vis / f32(rows), 24)
			ty := track.y + (track.height - th) * (max_scroll > 0 ? gs.scroll / max_scroll : 0)
			rl.DrawRectangleRounded({track.x, ty, track.width, th}, 1, 4, COL_ACCENT)
		}
	}

	if picked >= 0 {
		sfx_click()
		lua_pushinteger(L, i64(picked + 1))
	} else {
		lua_pushnil(L)
	}
	if count > 0 do lua_pushinteger(L, i64(gs.sel + 1))
	else do lua_pushnil(L)
	return 2
}

// ---------------------------------------------------------------------------
// Other Lua globals

view_in_frame :: proc(L: ^lua_State) -> bool {
	return pview.in_frame && pview.L == L
}

view_frame_error :: proc(L: ^lua_State, name: string) -> c.int {
	lua_pushstring(L, text_cs(fmt.tprintf("%s: only works inside the UI_Open frame function", name)))
	return lua_error(L)
}

// UI_Open(frame [, on_close])
lua_ui_open :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if lua_type(L, 1) != LUA_TFUNCTION {
		lua_pushstring(L, "UI_Open: frame must be a function")
		return lua_error(L)
	}
	if pview.in_frame {
		lua_pushstring(L, "UI_Open: can't open a view from inside a frame")
		return lua_error(L)
	}
	plugin_view_open(L, dialog_ref_arg(L, 1), dialog_ref_arg(L, 2))
	return 0
}

lua_ui_close :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if pview.L == L do pview.close_req = true
	if !pview.in_frame && pview.L == L do plugin_view_close()
	return 0
}

// UI_Title(text [, sub])
lua_ui_title :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Title")
	draw_t_fit(lua_string(L, 1), pview.x, pview.y, pview.w, 34, COL_TEXT, true)
	pview.y += 46
	if lua_type(L, 2) == LUA_TSTRING || lua_type(L, 2) == LUA_TNUMBER {
		draw_t_fit(lua_string(L, 2), pview.x, pview.y, pview.w, 19, COL_MUTED, false)
		pview.y += 30
	}
	pview.y += 10
	return 0
}

// UI_Text(text [, color])
lua_ui_text :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Text")
	col := COL_MUTED
	switch lua_string(L, 2) {
	case "text":   col = COL_TEXT
	case "accent": col = COL_ACCENT
	case "warn":   col = COL_WARN
	}
	for line in wrap_text(lua_string(L, 1), 19, pview.w) {
		draw_t(line, pview.x, pview.y, 19, col)
		pview.y += 28
	}
	pview.y += 8
	return 0
}

// A grid tile: glass card, art (fit or cover), title + subtitle under it. Returns the art rect.
draw_view_tile :: proc(r: rl.Rectangle, hi: bool, title, sub, badge: string, tex: rl.Texture2D, has_tex, cover: bool, sh: ^Thumb_Shader = nil) -> rl.Rectangle {
	box := r
	if hi do box.y -= 6
	draw_panel(box, hi, fx = .Card)
	art := rl.Rectangle{box.x + 8, box.y + 8, box.width - 16, box.height - 16 - TITLE_STRIP - 22}
	if sh != nil {
		thumb_shader_draw(sh, art, RADIUS - 6)
	} else if has_tex {
		if !cover do rl.DrawRectangleRounded(art, roundness(art, RADIUS - 4), 6, with_alpha(COL_SHADE, 70))
		draw_texture_rounded(tex, art, RADIUS - 6, cover ? 1 : 2)
	} else {
		draw_initials_tile(title, art)
	}
	if badge != "" {
		tw := min(measure_t(badge, 13), art.width - 28)
		pill := rl.Rectangle{art.x + art.width - tw - 24, art.y + 8, tw + 16, 24}
		rl.DrawRectangleRounded(pill, 1, 8, with_alpha(COL_ACCENT, 235))
		draw_t_fit(badge, pill.x + 8, pill.y + 5, tw, 13, rl.Color{16, 18, 24, 255}, false)
	}
	ty := art.y + art.height + 10
	draw_t_fit(title, box.x + 14, ty, box.width - 28, 19, hi ? COL_TEXT : with_alpha(COL_TEXT, 220), hi)
	if sub != "" do draw_t_fit(sub, box.x + 14, ty + 26, box.width - 28, 15, COL_MUTED, false)
	if hi do draw_focus_ring(box)
	return art
}

Side_Row :: struct {
	text:    string,
	header:  bool,
	checked: bool,
	radio:   bool,
	count:   int,
}

side_first_option :: proc(rows: []Side_Row, from, dir: int) -> int {
	for i := from; i >= 0 && i < len(rows); i += dir do if !rows[i].header do return i
	return -1
}

// UI_Sidebar(id, items [, { width = 320 }]) -> picked
lua_ui_sidebar :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Sidebar")
	id := strings.clone(lua_string(L, 1), context.temp_allocator)
	rows := make([dynamic]Side_Row, context.temp_allocator)
	if lua_type(L, 2) == LUA_TTABLE {
		for i in 1 ..= int(lua_rawlen(L, 2)) {
			if lua_rawgeti(L, 2, i64(i)) == LUA_TTABLE {
				r := Side_Row{text = lua_field_string(L, -1, "text"), count = -1}
				r.header = lua_field_bool(L, -1, "header")
				r.checked = lua_field_bool(L, -1, "checked")
				r.radio = lua_field_bool(L, -1, "radio")
				r.count = int(lua_field_num(L, -1, "count", f64(r.count)))
				append(&rows, r)
			} else {
				append(&rows, Side_Row{header = true})
			}
			lua_pop(L, 1)
		}
	}
	width: f32 = 320
	if lua_type(L, 3) == LUA_TTABLE do width = f32(lua_field_num(L, 3, "width", f64(width)))
	width = clamp(width, 160, pview.w * 0.45)

	area := rl.Rectangle{pview.x, pview.y, width, pview.bottom - pview.y}
	pview.x += width + 28
	pview.w -= width + 28
	pview.side_id = id
	focused := view_focusable(id)
	gs, found := &pview.grids[id]
	if !found {
		pview.grids[strings.clone(id)] = {sel = -1}
		gs = &pview.grids[id]
	}
	n := len(rows)
	if gs.sel < 0 || gs.sel >= n || rows[gs.sel].header {
		gs.sel = side_first_option(rows[:], clamp(gs.sel, 0, max(n - 1, 0)), 1)
		if gs.sel < 0 do gs.sel = side_first_option(rows[:], n - 1, -1)
	}
	picked := -1
	inp := pview.inp
	if focused && !pview.editing {
		if inp.up && gs.sel >= 0 {
			if j := side_first_option(rows[:], gs.sel - 1, -1); j >= 0 {
				gs.sel = j
				gs.follow = true
				sfx_click()
			} else {
				pview.move = -1
			}
		}
		if inp.down && gs.sel >= 0 {
			if j := side_first_option(rows[:], gs.sel + 1, 1); j >= 0 {
				gs.sel = j
				gs.follow = true
				sfx_click()
			}
		}
		if inp.right do pview.move = 1
		if inp.confirm && gs.sel >= 0 do picked = gs.sel
	}

	draw_glass(area, RADIUS, COL_PANEL_SOLID, 0.5, COL_ACCENT, focused ? 0.25 : 0, refract = 4)
	HEAD_H :: 40
	ROW_H :: 44
	content: f32 = 12
	ys := make([]f32, n, context.temp_allocator)
	for r, i in rows {
		ys[i] = content
		content += r.header ? HEAD_H : ROW_H
	}
	content += 12
	view_h := area.height
	max_scroll := max(content - view_h, 0)
	if mouse_over(area, true) {
		if wheel := rl.GetMouseWheelMove(); wheel != 0 {
			gs.target -= wheel * ROW_H * 2
			gs.follow = false
		}
	}
	if gs.follow && gs.sel >= 0 {
		y := ys[gs.sel]
		top := y // keep the group's header in view with its first option
		if gs.sel > 0 && rows[gs.sel - 1].header do top = ys[gs.sel - 1]
		if top < gs.target do gs.target = top
		if y + ROW_H + 12 > gs.target + view_h do gs.target = y + ROW_H + 12 - view_h
	}
	gs.target = clamp(gs.target, 0, max_scroll)
	gs.scroll = smooth_to(gs.scroll, gs.target, 14)

	push_clip({area.x, area.y + 4, area.width, area.height - 8})
	for r, i in rows {
		y := area.y + ys[i] - gs.scroll
		if y + ROW_H < area.y || y > area.y + area.height do continue
		if r.header {
			if r.text != "" do draw_t(ascii_upper(r.text, context.temp_allocator), area.x + 20, y + 16, 15, COL_ACCENT)
			continue
		}
		row := rl.Rectangle{area.x + 8, y, area.width - 16, ROW_H - 4}
		hi := focused && i == gs.sel
		if mouse_over(row, true) && mouse_over(area, true) {
			hover_enter(fmt.tprintf("pside-%s-%d", id, i))
			if rl.IsMouseButtonPressed(.LEFT) {
				view_set_focus(id)
				gs.sel = i
				picked = i
			}
		}
		if hi do draw_glass(row, 12, mix_color(COL_PANEL_HI, COL_ACCENT, 0.3), 0.45, COL_ACCENT, 0.6, refract = 2)
		bx := row.x + 14
		cy := row.y + row.height * 0.5
		box_col := r.checked ? COL_ACCENT : COL_MUTED
		if r.radio {
			rl.DrawRing({bx + 9, cy}, 7.5, 9.5, 0, 360, 24, box_col)
			if r.checked do rl.DrawCircleV({bx + 9, cy}, 4.5, COL_ACCENT)
		} else {
			b := rl.Rectangle{bx, cy - 9, 18, 18}
			if r.checked {
				dark := rl.Color{16, 18, 24, 255}
				rl.DrawRectangleRounded(b, 0.35, 6, COL_ACCENT)
				rl.DrawLineEx({b.x + 4, b.y + 9.5}, {b.x + 7.5, b.y + 13}, 2.5, dark)
				rl.DrawLineEx({b.x + 7.5, b.y + 13}, {b.x + 14, b.y + 5}, 2.5, dark)
			} else {
				rl.DrawRectangleRoundedLinesEx(b, 0.35, 6, 1.5, box_col)
			}
		}
		count_w: f32 = 0
		if r.count >= 0 {
			cs := fmt.tprintf("%d", r.count)
			count_w = measure_t(cs, 15) + 12
			draw_t_right(cs, row.x + row.width - 12, cy - 8, 15, COL_MUTED)
		}
		draw_t_fit(r.text, bx + 30, cy - 10, row.x + row.width - (bx + 30) - count_w - 8, 18, hi || r.checked ? COL_TEXT : with_alpha(COL_TEXT, 200), hi)
	}
	pop_clip()
	if max_scroll > 0 {
		track := rl.Rectangle{area.x + area.width - 6, area.y + 14, 3, area.height - 28}
		th := max(track.height * view_h / content, 24)
		rl.DrawRectangleRounded({track.x, track.y + (track.height - th) * gs.scroll / max_scroll, track.width, th}, 1, 4, with_alpha(COL_ACCENT, 160))
	}

	if picked >= 0 {
		sfx_click()
		lua_pushinteger(L, i64(picked + 1))
	} else {
		lua_pushnil(L)
	}
	return 1
}

// UI_Image(path [, { height = 240, cover = true }])
lua_ui_image :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Image")
	height: f32 = 240
	cover := true
	if lua_type(L, 2) == LUA_TTABLE {
		height = f32(lua_field_num(L, 2, "height", f64(height)))
		if lua_getfield(L, 2, "cover") == LUA_TBOOLEAN do cover = lua_toboolean(L, -1) != 0
		lua_pop(L, 1)
	}
	height = clamp(height, 20, max(pview.bottom - pview.y, 20))
	r := rl.Rectangle{pview.x, pview.y, pview.w, height}
	pview.y += height + 18
	tex, ok, sh := view_image(lua_string(L, 1))
	if sh != nil {
		thumb_shader_draw(sh, r, RADIUS)
	} else if ok {
		if !cover do rl.DrawRectangleRounded(r, roundness(r, RADIUS), 8, with_alpha(COL_SHADE, 90))
		draw_texture_rounded(tex, r, RADIUS, cover ? 1 : 2)
	} else {
		rl.DrawRectangleRounded(r, roundness(r, RADIUS), 8, with_alpha(COL_TINT, 14))
	}
	return 0
}

// UI_Progress(fraction [, label])
lua_ui_progress :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Progress")
	frac := f32(lua_tonumberx(L, 1, nil))
	w := min(pview.w, 720)
	if lua_type(L, 2) == LUA_TSTRING || lua_type(L, 2) == LUA_TNUMBER {
		draw_t_fit(lua_string(L, 2), pview.x, pview.y, w, 18, COL_TEXT, false)
		pview.y += 28
	}
	bar := rl.Rectangle{pview.x, pview.y, w, 10}
	pview.y += 10 + 20
	draw_progress_bar(bar, frac)
	return 0
}

// UI_Back() -> true when B / Esc was pressed this frame (and keeps the view open)
lua_ui_back :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Back")
	hit := pview.back_req && !pview.editing
	if hit && !pview.back_caught {
		pview.back_caught = true
		sfx_back()
	}
	lua_pushboolean(L, hit ? 1 : 0)
	return 1
}

// UI_Button(id, label) -> pressed
lua_ui_button :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Button")
	id := strings.clone(lua_string(L, 1), context.temp_allocator)
	label := strings.clone(lua_string(L, 2), context.temp_allocator)
	r := rl.Rectangle{pview.x, pview.y, min(pview.w, 520), 54}
	pview.y += 54 + 14
	focused := view_focusable(id)
	pressed := false
	if focused && !pview.editing {
		switch {
		case pview.inp.confirm:
			pressed = true
			sfx_click()
		case pview.inp.down: pview.move = 1
		case pview.inp.up:   pview.move = -1
		}
	}
	if mouse_over(r, true) && !focused && rl.GetMouseDelta() != {} do view_set_focus(id)
	if ui_button(fmt.tprintf("pview-btn-%s", id), r, label, focused, true) do pressed = true
	lua_pushboolean(L, pressed ? 1 : 0)
	return 1
}

// sel, changed = UI_Tabs(id, labels, sel)
lua_ui_tabs :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Tabs")
	labels := make([dynamic]string, context.temp_allocator)
	if lua_type(L, 2) == LUA_TTABLE {
		for i in 1 ..= int(lua_rawlen(L, 2)) {
			lua_rawgeti(L, 2, i64(i))
			append(&labels, strings.clone(lua_string(L, -1), context.temp_allocator))
			lua_pop(L, 1)
		}
	}
	if len(labels) == 0 {
		lua_pushinteger(L, 1)
		lua_pushboolean(L, 0)
		return 2
	}
	sel := clamp(int(lua_tonumberx(L, 3, nil)) - 1, 0, len(labels) - 1)
	old := sel
	if !pview.editing {
		if pview.inp.menu_l && sel > 0 do sel -= 1
		if pview.inp.menu_r && sel < len(labels) - 1 do sel += 1
	}

	hit := -1
	if scene == .Channel {
		// a full header strip in the channel's empty header area
		w := pview.screen_w
		a := clamp(pview.t, 0, 1)
		draw_soft_shadow({0, 0, w, HEADER_H}, 0, 0.8 * a)
		draw_glass({-60, -60, w + 120, HEADER_H + 60}, 0, COL_PANEL_SOLID, ui_theme_light ? 0.40 : 0.28, refract = 10, fx = .Bar)
		rl.DrawRectangleRounded({PAD, 28, 4, 28}, 1, 4, COL_ACCENT)
		draw_t_fit(pview.name, PAD + 16, 24, w * 0.5 - 220 - PAD, 32, COL_TEXT, true)
		hit = draw_tab_row(labels[:], sel, w * 0.5, 33, &pview.tab_x, &pview.tab_w)
		draw_t_right(clock_label(), w - PAD, 26, 26, COL_TEXT)
	} else {
		hit = draw_tab_row(labels[:], sel, pview.x + pview.w * 0.5, pview.y + 17, &pview.tab_x, &pview.tab_w)
		pview.y += 64
	}
	if hit >= 0 do sel = hit
	if sel != old do sfx_click()
	lua_pushinteger(L, i64(sel + 1))
	lua_pushboolean(L, sel != old ? 1 : 0)
	return 2
}

lua_open_url :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	url := lua_string(L, 1)
	if !strings.has_prefix(url, "https://") && !strings.has_prefix(url, "http://") {
		lua_pushstring(L, "Open_Url: only http(s) links")
		return lua_error(L)
	}
	platforms.open_url(url)
	return 0
}

lua_clipboard :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	clip := rl.GetClipboardText()
	lua_pushstring(L, clip != nil ? clip : "")
	return 1
}

// UI_Hints({ {"A", "Play"}, ... })
lua_ui_hints :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !view_in_frame(L) do return view_frame_error(L, "UI_Hints")
	if lua_type(L, 1) != LUA_TTABLE do return 0
	clear(&pview.hints)
	for i in 1 ..= int(lua_rawlen(L, 1)) {
		if lua_rawgeti(L, 1, i64(i)) == LUA_TTABLE {
			lua_rawgeti(L, -1, 1)
			b := strings.clone(lua_string(L, -1), context.temp_allocator)
			lua_pop(L, 1)
			lua_rawgeti(L, -1, 2)
			label := strings.clone(lua_string(L, -1), context.temp_allocator)
			lua_pop(L, 1)
			if b != "" do append(&pview.hints, Hint{b, label})
		}
		lua_pop(L, 1)
	}
	return 0
}

// Play_Rom(path [, platform])
lua_play_rom :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path := lua_plugin_path(L, lua_string(L, 1))
	if path == "" {
		lua_pushstring(L, "Play_Rom: missing path")
		return lua_error(L)
	}
	delete(pview.play)
	delete(pview.play_plat)
	pview.play = strings.clone(path)
	pview.play_plat = strings.clone(lua_string(L, 2))
	return 0
}

// ======== plugins_ui ========

// Plugins page: installed plugins on the left, the selected one's info and actions on the right.
// Second page (Y / click the heading): GET PLUGINS, the plugin store (plugin_store.odin).

PLUGIN_ROW_H :: 64
PLUGIN_LIST_W :: 380
ACTION_ROW_H :: 58

// Y flips between the installed plugins and the store.
plugins_toggle_page :: proc() {
	app.plugin_page = 1 - app.plugin_page
	app.plugin_focus = 0
	if app.plugin_page == 1 do store_on_open()
	sfx_click()
}

handle_plugins_input :: proc() {
	if app.plugin_page == 1 {
		handle_store_input()
		return
	}
	n := len(plugins)
	if n == 0 do return
	app.plugin_sel = clamp(app.plugin_sel, 0, n - 1)
	p := &plugins[app.plugin_sel]
	if app.plugin_focus == 0 {
		if input.up && app.plugin_sel > 0 {
			app.plugin_sel -= 1
			app.plugin_action = 0
			sfx_click()
		}
		if input.down && app.plugin_sel < n - 1 {
			app.plugin_sel += 1
			app.plugin_action = 0
			sfx_click()
		}
		if input.right || input.confirm {
			app.plugin_focus = 1
			app.plugin_action = 0
			app.plugin_delete_armed = false
			sfx_click()
		}
		return
	}
	// right column: the on/off switch, then actions, then settings, then Delete (store plugins), as one list
	items := plugin_items(p)
	del := plugin_delete_row(p)
	// left steps a setting's value; everywhere else it goes back to the list
	on_setting := app.plugin_action > len(p.actions) && app.plugin_action != del
	if input.left && !on_setting {
		app.plugin_focus = 0
		sfx_back()
		return
	}
	app.plugin_action = clamp(app.plugin_action, 0, items - 1)
	if input.up && app.plugin_action > 0 {
		app.plugin_action -= 1
		app.plugin_delete_armed = false
		sfx_click()
	}
	if input.down && app.plugin_action < items - 1 {
		app.plugin_action += 1
		app.plugin_delete_armed = false
		sfx_click()
	}
	if app.plugin_action == del {
		if input.confirm do plugin_delete_press(app.plugin_sel)
	} else if app.plugin_action == 0 {
		if input.confirm {
			plugin_set_enabled(p, !p.enabled)
			sfx_click()
		}
	} else if app.plugin_action <= len(p.actions) {
		if input.confirm do run_plugin_action(p, &p.actions[app.plugin_action - 1])
	} else {
		s := &p.settings[app.plugin_action - 1 - len(p.actions)]
		if input.left do plugin_change_setting(p, s, -1)
		else if input.right || input.confirm do plugin_change_setting(p, s, 1)
	}
}

plugin_items :: proc(p: ^Plugin) -> int {
	n := p.L == nil ? 1 : 1 + len(p.actions) + len(p.settings) // off: only the switch
	if plugin_is_downloaded(p) do n += 1
	return n
}

// Row index of "Delete Plugin" (last row), -1 for built-in plugins.
plugin_delete_row :: proc(p: ^Plugin) -> int {
	return plugin_is_downloaded(p) ? plugin_items(p) - 1 : -1
}

// First press arms, second press deletes.
plugin_delete_press :: proc(idx: int) {
	if !confirm_twice(&app.plugin_delete_armed) {
		set_status("Press again to delete %s", plugins[idx].name)
		return
	}
	app.plugin_delete_armed = false
	plugin_delete(idx)
}

draw_delete_row :: proc(p: ^Plugin, x, y, iw: f32) {
	idx := plugin_delete_row(p)
	focused := app.plugin_focus == 1 && app.plugin_action == idx
	armed := focused && app.plugin_delete_armed
	desc := armed ? "Press A again to delete its folder (settings and data too)" : "Downloaded from the store: removes it from APP/plugins"
	if draw_action_row({x, y, iw, ACTION_ROW_H}, armed ? "Delete Plugin?" : "Delete Plugin", desc, focused, !focused ? "" : armed ? "Confirm" : "Delete", title_col = armed ? COL_WARN : {}) {
		if !focused do app.plugin_delete_armed = false
		app.plugin_focus = 1
		app.plugin_action = idx
		plugin_delete_press(app.plugin_sel)
	}
}

run_plugin_action :: proc(p: ^Plugin, a: ^Plugin_Action) {
	if msg := plugin_run_action(p, a); msg != "" do set_status("%s", msg)
	if a.runnable && (!a.online || online_enabled()) {
		sfx_click()
	} else {
		sfx_back()
	}
}

// "memory_card" -> "Memory card"
pretty_key :: proc(key: string) -> string {
	s, _ := strings.replace_all(key, "_", " ", context.temp_allocator)
	if s == "" do return s
	return strings.concatenate({ascii_upper(s[:1], context.temp_allocator), s[1:]}, context.temp_allocator)
}

draw_plugins :: proc(w, h: f32) {
	top := f32(HEADER_H + 28)
	draw_plugin_tabs(top)
	y0 := top + 36
	bottom := h - FOOTER_H - 24
	if app.plugin_page == 1 {
		draw_store(w, h, y0, bottom)
		return
	}
	if len(plugins) == 0 {
		draw_t("No plugins. Put .lua files in APP/plugins.", PAD, y0 + 8, 18, COL_MUTED)
		return
	}
	app.plugin_sel = clamp(app.plugin_sel, 0, len(plugins) - 1)

	// list
	for &p, i in plugins {
		r := rl.Rectangle{PAD, y0 + f32(i) * (PLUGIN_ROW_H + ROW_GAP), PLUGIN_LIST_W, PLUGIN_ROW_H}
		if r.y + r.height > bottom do break
		sel := i == app.plugin_sel
		if mouse_over(r) && rl.IsMouseButtonPressed(.LEFT) {
			app.plugin_sel = i
			app.plugin_focus = 0
			app.plugin_action = 0
			sfx_click()
		}
		sub := p.file
		if !p.enabled do sub = fmt.tprintf("%s  ·  OFF", p.file)
		if p.platform != "" do sub = fmt.tprintf("%s  ·  %s", p.file, ascii_upper(p.platform, context.temp_allocator))
		draw_list_row(r, sel, p.name, sub, p.icon, p.has_icon, hi = app.plugin_focus == 0)
	}

	// detail
	p := &plugins[app.plugin_sel]
	r := rl.Rectangle{PAD + PLUGIN_LIST_W + 24, y0, w - PAD * 2 - PLUGIN_LIST_W - 24, bottom - y0}
	draw_panel(r, false, with_alpha(COL_PANEL_SOLID, 214))
	x := r.x + 28
	iw := r.width - 56
	y := draw_detail_head(x, r.y + 24, iw, p.name, byline(p.version, p.author, p.file), p.icon, p.has_icon)
	if p.description != "" {
		draw_t_fit(p.description, x, y, iw, 16, COL_TEXT, false)
		y += 30
	}

	kv :: proc(label, value: string, x: f32, y: ^f32, w: f32) {
		draw_t(label, x, y^, 15, COL_MUTED)
		draw_t_fit(value, x + 150, y^ - 1, w - 150, 16, COL_TEXT, false)
		y^ += 26
	}
	// enabled checkbox
	{
		sr := rl.Rectangle{x, y, iw, ACTION_ROW_H - 6}
		focused := app.plugin_focus == 1 && app.plugin_action == 0
		draw_panel(sr, focused)
		draw_t_fit("Enabled", sr.x + 18, sr.y + 7, iw * 0.5, 18, focused ? COL_TEXT : COL_MUTED, false)
		note := "Turning a plugin on or off needs a Saber restart."
		if p.enabled != (p.L != nil) do note = "Restart Saber to apply (Settings > Restart Saber)."
		draw_t_fit(note, sr.x + 18, sr.y + 30, iw * 0.53, 13, COL_MUTED, false)
		if draw_checkbox(sr, p.enabled, focused) {
			app.plugin_focus = 1
			app.plugin_action = 0
			plugin_set_enabled(p, !p.enabled)
			sfx_click()
		}
		y += ACTION_ROW_H + 8
	}
	if p.L == nil {
		draw_t("This plugin is off.", x, y, 16, COL_MUTED)
		if plugin_is_downloaded(p) do draw_delete_row(p, x, y + 36, iw)
		return
	}

	if p.platform != "" do kv("Platform", ascii_upper(p.platform, context.temp_allocator), x, &y, iw)
	if p.game_count > 0 do kv("Games", fmt.tprintf("%d known serials", p.game_count), x, &y, iw)
	for line in p.system {
		if y > r.y + r.height * 0.55 do break
		kv(pretty_key(line.label), line.value, x, &y, iw)
	}

	// actions
	y += 14
	draw_t("ACTIONS", x, y, 15, COL_ACCENT)
	y += 28
	if len(p.actions) == 0 {
		draw_t("This plugin has no actions.", x, y, 16, COL_MUTED)
		y += 30
	}
	for &a, i in p.actions {
		ar := rl.Rectangle{x, y, iw, ACTION_ROW_H}
		if ar.y + ar.height > r.y + r.height - 16 do break
		focused := app.plugin_focus == 1 && app.plugin_action == i + 1
		desc := a.description
		if !a.runnable do desc = desc != "" ? fmt.tprintf("%s  (not implemented)", desc) : "Not implemented yet"
		if a.online && !online_enabled() do desc = "Needs Online Mode (Settings)"
		if draw_action_row(ar, a.name, desc, focused, focused ? "Run" : "") {
			app.plugin_focus = 1
			app.plugin_action = i + 1
			run_plugin_action(p, &a)
		}
		y += ACTION_ROW_H + ROW_GAP
	}

	// settings
	defer if plugin_is_downloaded(p) && y + ACTION_ROW_H < r.y + r.height - 16 do draw_delete_row(p, x, y + 14, iw)
	if len(p.settings) == 0 do return
	y += 14
	draw_t("SETTINGS", x, y, 15, COL_ACCENT)
	y += 28
	for &s, i in p.settings {
		sr := rl.Rectangle{x, y, iw, ACTION_ROW_H - 6}
		if sr.y + sr.height > r.y + r.height - 16 do break
		idx := 1 + len(p.actions) + i
		focused := app.plugin_focus == 1 && app.plugin_action == idx
		draw_panel(sr, focused)
		if s.description != "" {
			draw_t_fit(s.name, sr.x + 18, sr.y + 7, iw * 0.5, 18, focused ? COL_TEXT : COL_MUTED, false)
			draw_t_fit(s.description, sr.x + 18, sr.y + 30, iw * 0.53, 13, COL_MUTED, false)
		} else {
			draw_t_fit(s.name, sr.x + 18, sr.y + (sr.height - 18) * 0.5, iw * 0.5, 18, focused ? COL_TEXT : COL_MUTED, false)
		}
		val := rl.Rectangle{sr.x + iw * 0.55, sr.y + 6, iw * 0.45 - 12, sr.height - 12}
		count := s.kind == .Bool ? 2 : len(s.options)
		if d := draw_stepper(val, setting_value_label(&s), s.value, count, focused); d != 0 {
			app.plugin_focus = 1
			app.plugin_action = idx
			plugin_change_setting(p, &s, d)
		}
		y += ACTION_ROW_H
	}
}

// "PLUGINS 4   GET PLUGINS": the current page is accent colored; clicking the other one switches.
draw_plugin_tabs :: proc(y: f32) {
	if draw_page_tabs(y, {fmt.tprintf("PLUGINS  %d", len(plugins)), "GET PLUGINS"}, app.plugin_page) do plugins_toggle_page()
}

// Two page tabs + the Y glyph; true when the other tab was clicked.
draw_page_tabs :: proc(y: f32, labels: [2]string, page: int) -> (switch_page: bool) {
	x := f32(PAD)
	for text, i in labels {
		tw := measure_t(text, 15)
		col := i == page ? COL_ACCENT : COL_MUTED
		draw_t(text, x, y, 15, col)
		if i == page do rl.DrawRectangleRounded({x, y + 22, tw, 2}, 1, 4, COL_ACCENT)
		if i != page && mouse_over({x - 6, y - 6, tw + 12, 30}) && rl.IsMouseButtonPressed(.LEFT) do switch_page = true
		x += tw + 36
	}
	draw_glyph("Y", x + 4, y + 9)
	return
}

// Checkbox at the right end of a row; returns true when the row is clicked.
draw_checkbox :: proc(row: rl.Rectangle, checked, focused: bool) -> bool {
	size := row.height - 18
	box := rl.Rectangle{row.x + row.width - size - 16, row.y + (row.height - size) * 0.5, size, size}
	if checked {
		draw_glass(box, 8, mix_color(COL_PANEL_HI, COL_ACCENT, 0.55), 0.6, COL_ACCENT, focused ? 0.7 : 0.4, refract = 4)
		// tick
		a := rl.Vector2{box.x + size * 0.24, box.y + size * 0.52}
		b := rl.Vector2{box.x + size * 0.43, box.y + size * 0.70}
		c := rl.Vector2{box.x + size * 0.77, box.y + size * 0.31}
		rl.DrawLineEx(a, b, 3, COL_TEXT)
		rl.DrawLineEx(b, c, 3, COL_TEXT)
		rl.DrawCircleV(b, 1.5, COL_TEXT)
	} else {
		draw_glass(box, 8, COL_PANEL, 0.2, COL_ACCENT, focused ? 0.5 : 0, refract = 4)
	}
	if focused do draw_t_right(checked ? "On" : "Off", box.x - 12, row.y + (row.height - 17) * 0.5, 17, COL_TEXT)
	return mouse_over(row) && rl.IsMouseButtonPressed(.LEFT)
}

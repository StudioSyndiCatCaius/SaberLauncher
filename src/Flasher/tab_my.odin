package flasher

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import rl "vendor:raylib"

// My Configs tab: games marked as mine on the left; on the right the selected game with its
// flash configs (chips) and the selected config's editor: source + patches, artwork, sticker,
// 3D case (stub). Flash / Print open modals (draw_my_modals); the flash job shows an overlay.

my_cur: ^My_Game
my_list_scroll: Scroll
my_scroll: Scroll

preview_sig: string
preview_tex: rl.Texture2D

open_my_game :: proc(m: ^My_Game) {
	my_cur = m
	my_scroll = {}
	tab = .My
}

my_index :: proc(m: ^My_Game) -> int {
	for g, i in my_games do if g == m do return i
	return -1
}

// Cover shown for a game in lists: its first config's cover.
my_cover :: proc(m: ^My_Game) -> string {
	for c in m.configs do if p := cfg_path(m, &c.cover); p != "" do return p
	return ""
}

draw_my_tab :: proc(r: rl.Rectangle) {
	if my_cur != nil && my_index(my_cur) < 0 do my_cur = nil
	if my_cur == nil && len(my_games) > 0 do my_cur = my_games[0]

	LIST_W :: 300
	list := rl.Rectangle{r.x, r.y, LIST_W, r.height}
	rl.DrawRectangleRec(list, COL_SIDEBAR)
	rl.DrawRectangleRec({list.x + LIST_W - 1, list.y, 1, list.height}, COL_BORDER)
	draw_text("MY GAMES", list.x + 24, list.y + 22, 13, COL_MUTED, true)
	if icon_button({list.x + LIST_W - 50, list.y + 14, 32, 32}, IC_ADD, COL_ACCENT, "New game") {
		open_my_game(my_game_new("New game"))
		save_my_game(my_cur)
		sort_my_games()
		focused = &my_cur.title
		focused.caret = focused.n
	}
	rows := rl.Rectangle{list.x + 12, list.y + 52, LIST_W - 24, list.height - 52}
	off := scroll_begin(&my_list_scroll, rows)
	for m, i in my_games {
		rr := rl.Rectangle{rows.x, rows.y + f32(i) * 76 - off, rows.width, 70}
		if rr.y + rr.height < rows.y || rr.y > rows.y + rows.height do continue
		my_row(rr, m)
	}
	scroll_end(&my_list_scroll, rows, f32(len(my_games)) * 76)

	right := rl.Rectangle{r.x + LIST_W, r.y, r.width - LIST_W, r.height}
	if my_cur == nil {
		draw_my_empty(right)
		return
	}
	draw_my_game(right, my_cur)
}

my_row :: proc(r: rl.Rectangle, m: ^My_Game) {
	sel := m == my_cur
	h := hovered(r)
	if h do cursor = .POINTING_HAND
	a := anim(rect_id(r, 41) ~ str_id(m.slug), h || sel)
	if sel {
		rounded(r, 10, alpha(COL_ACCENT, 28))
	} else if a > 0.01 {
		rounded(r, 10, alpha(COL_TEXT, u8(a * 12)))
	}
	th := rl.Rectangle{r.x + 8, r.y + 7, 42, 56}
	if tex, ok := image_tex(my_cover(m)); ok {
		rounded(th, 5, COL_CARD_HI)
		draw_image(tex, th, true)
	} else {
		art_placeholder(th, IC_GAME)
	}
	draw_text_fit(my_title(m), r.x + 62, r.y + 14, 15, COL_TEXT, r.width - 72, true)
	n := len(m.configs)
	sub := fmt.tprintf("%d config%s", n, n == 1 ? "" : "s")
	if p := platform_name(m.platform); p != "" do sub = fmt.tprintf("%s · %s", sub, p)
	if m.adding {
		spinner(r.x + 68, r.y + 45, 5, COL_ACCENT)
		draw_text("Fetching art…", r.x + 80, r.y + 37, 12, COL_ACCENT)
	} else {
		draw_text_fit(sub, r.x + 62, r.y + 37, 12, COL_MUTED, r.width - 72)
	}
	if clicked(r) do open_my_game(m)
}

draw_my_empty :: proc(r: rl.Rectangle) {
	cx := r.x + r.width / 2
	cy := r.y + r.height / 2 - 40
	draw_icon(IC_STAR, cx, cy - 40, 48, COL_FAINT)
	t := "No games marked as yours yet"
	draw_text(t, cx - text_w(t, 22, true) / 2, cy, 22, COL_TEXT, true)
	h := "Add games from the Games tab, drop a game folder or ROM here, or start an empty one."
	draw_text(h, cx - text_w(h, 15) / 2, cy + 36, 15, COL_MUTED)
	if button({cx - 210, cy + 80, 200, 44}, "Browse games", .Primary, IC_LIBRARY) do tab = .Games
	if button({cx + 10, cy + 80, 200, 44}, "New empty game", .Secondary, IC_ADD) {
		open_my_game(my_game_new("New game"))
		save_my_game(my_cur)
	}
}

// ======== game page ========

draw_my_game :: proc(r: rl.Rectangle, m: ^My_Game) {
	FOOT_H :: 76
	x := r.x + 36
	w := min(r.width - 72, 980)

	// header
	y := r.y + 22
	th := rl.Rectangle{x, y, 78, 104}
	if tex, ok := image_tex(my_cover(m)); ok {
		rounded(th, 8, COL_CARD_HI)
		draw_image(tex, th, true)
	} else {
		art_placeholder(th, IC_GAME)
	}
	text_input(&m.title, {x + 96, y + 2, w - 96 - 52, 46}, "Game title", 22)
	if icon_button({x + w - 40, y + 8, 34, 34}, IC_DELETE, COL_DANGER, "Delete this game from My Configs") do modal = .Delete_Game
	px := x + 96
	if s := source_by_id(m.source); s != nil do px += pill(px, y + 60, s.name, COL_ACCENT, IC_PLUG) + 6
	else if m.source == "" do px += pill(px, y + 60, "manual", COL_MUTED) + 6
	if p := platform_name(m.platform); p != "" do px += pill(px, y + 60, p, COL_MUTED) + 6
	if m.year != "" do px += pill(px, y + 60, m.year, COL_MUTED) + 6
	if m.adding {
		spinner(px + 12, y + 70, 6, COL_ACCENT)
		draw_text("Fetching details and art…", px + 26, y + 61, 13, COL_ACCENT)
	}

	// config chips
	y += 122
	draw_text("FLASH CONFIGS", x, y, 12, COL_FAINT, true)
	y += 20
	cx := x
	for c, i in m.configs {
		name := field_str(&c.name)
		if name == "" do name = "Untitled"
		cw, hit := chip(cx, y, name, i == m.sel, c.kind == .Roms ? IC_GAME : IC_FOLDER)
		if hit && m.sel != i {
			m.sel = i
			my_scroll = {}
		}
		cx += cw + 8
	}
	if aw, hit := chip(cx, y, "Add config", false, IC_ADD); hit {
		nc := config_clone(my_config(m))
		field_set(&nc.name, fmt.tprintf("Config %d", len(m.configs) + 1))
		append(&m.configs, nc)
		m.sel = len(m.configs) - 1
		m.dirty = true
		focused = &nc.name
		focused.caret = focused.n
		_ = aw
	}
	y += 46
	rl.DrawRectangleRec({r.x, y, r.width, 1}, COL_BORDER)

	// body
	c := my_config(m)
	body := rl.Rectangle{r.x, y + 1, r.width, r.height - (y + 1 - r.y) - FOOT_H}
	off := scroll_begin(&my_scroll, body)
	by := body.y + 24 - off
	by = section_config(m, c, x, by, w) + 18
	by = section_source(m, c, x, by, w) + 18
	by = section_art(m, c, x, by, w) + 18
	by = section_sticker(m, c, x, by, w) + 18
	by = section_case(m, c, x, by, w) + 30
	scroll_end(&my_scroll, body, by + off - body.y)

	// footer
	fy := r.y + r.height - FOOT_H
	rl.DrawRectangleRec({r.x, fy, r.width, FOOT_H}, COL_SIDEBAR)
	rl.DrawRectangleRec({r.x, fy, r.width, 1}, COL_BORDER)
	problem := flash_problem(m, c)
	if problem != "" {
		draw_icon(IC_WARN, x + 8, fy + FOOT_H / 2, 15, COL_WARN)
		draw_text_fit(problem, x + 26, fy + (FOOT_H - 15) / 2 - 1, 15, COL_WARN, w - 260)
	} else {
		draw_icon(IC_CHECK, x + 8, fy + FOOT_H / 2, 15, COL_OK)
		draw_text_fit(fmt.tprintf("Ready to flash \"%s\" as %s", field_str(&c.name), flash_install_name(m, c)), x + 26, fy + (FOOT_H - 15) / 2 - 1, 15, COL_MUTED, w - 260)
	}
	if button({x + w - 200, fy + (FOOT_H - 46) / 2, 200, 46}, "Flash…", .Primary, IC_FLASH, problem != "") {
		refresh_drives()
		flash_target = .Drive
		flash_drive = -1
		// prefer an empty removable drive, then any removable one; fixed drives are never preselected
		for d, i in drives do if flash_drive < 0 && d.removable && !d.other do flash_drive = i
		for d, i in drives do if flash_drive < 0 && d.removable do flash_drive = i
		flash_drive_icon = flash_drive >= 0 && drive_icon_default(drives[flash_drive])
		modal = .Flash
	}
}

section_card :: proc(x, y, w, h: f32, title: string, ic: rune) {
	card({x, y, w, h})
	section_title(x + 24, y + 20, title, ic)
}

// ======== config ========

section_config :: proc(m: ^My_Game, c: ^Flash_Config, x, y, w: f32) -> f32 {
	h: f32 = 158
	section_card(x, y, w, h, "Config", IC_SETTINGS)
	if len(m.configs) > 1 && button({x + w - 24 - 110, y + 16, 110, 32}, "Delete", .Danger, IC_DELETE) do modal = .Delete_Config
	if button({x + w - 24 - (len(m.configs) > 1 ? 230 : 110), y + 16, 110, 32}, "Duplicate", .Ghost, IC_COPY) {
		nc := config_clone(c)
		field_set(&nc.name, fmt.tprintf("%s copy", field_str(&c.name)))
		append(&m.configs, nc)
		m.sel = len(m.configs) - 1
		m.dirty = true
	}
	col := (w - 48 - 32) / 3
	fx := x + 24
	fy := y + 66
	field_label(fx, fy, "NAME")
	text_input(&c.name, {fx, fy + 20, col, 40}, "Default")
	field_label(fx + col + 16, fy, "INSTALL AS")
	text_input(&c.install_name, {fx + col + 16, fy + 20, col, 40}, my_title(m))
	field_label(fx + 2 * (col + 16), fy, "TAGS")
	text_input(&c.tags, {fx + 2 * (col + 16), fy + 20, col, 40}, "RPG, Classic")
	return y + h
}

// ======== source + patches ========

section_source :: proc(m: ^My_Game, c: ^Flash_Config, x, y, w: f32) -> f32 {
	start := y
	ix := x + 24
	iw := w - 48
	yy := y + 64
	kind := int(c.kind)
	// card is drawn after measuring: reserve by drawing contents into a deferred height
	h := source_height(c)
	section_card(x, y, w, h, "Game source", IC_GAME)
	if segmented({x + w - 24 - 320, y + 14, 320, 38}, {"Game folder", "ROM files"}, &kind, {IC_FOLDER, IC_GAME}) {
		c.kind = Source_Kind(kind)
		m.dirty = true
	}
	switch c.kind {
	case .Folder:
		field_label(ix, yy, "GAME FOLDER")
		drop_rects[.Folder] = {x, y, w, h}
		if path_input(&c.folder, {ix, yy + 20, iw, 40}, "Drop the game's folder here or browse") {
			if dir, ok := pick_folder("Game folder"); ok {
				field_set(&c.folder, dir)
				m.dirty = true
			}
		}
		yy += 72
		half := (iw - 16) / 2
		field_label(ix, yy, "PROGRAM (relative to the folder)")
		if path_input(&c.exe, {ix, yy + 20, half, 40}, "Game.exe", IC_FILE) {
			if f, ok := pick_file(EXE_FILTER, cfg_path(m, &c.folder)); ok {
				field_set(&c.exe, exe_relative(f, cfg_path(m, &c.folder)))
				m.dirty = true
			}
		}
		field_label(ix + half + 16, yy, "ARGUMENTS")
		text_input(&c.args, {ix + half + 16, yy + 20, half, 40}, "optional")
		yy += 72
	case .Roms:
		drop_rects[.Roms] = {x, y, w, h - patches_height(c)}
		field_label(ix, yy, "PLATFORM")
		plat := c.platform
		if dropdown({ix, yy + 20, 300, 40}, PLATFORM_NAMES[:], &plat) {
			c.platform = plat
			m.dirty = true
		}
		if button({ix + iw - 170, yy + 20, 170, 40}, "Add ROM files…", .Secondary, IC_ADD) {
			for f in pick_files(ROM_FILTER) do append(&c.roms, strings.clone(f))
			m.dirty = true
		}
		yy += 72
		field_label(ix, yy, fmt.tprintf("ROM / DISC FILES (%d)", len(c.roms)))
		yy += 22
		if len(c.roms) == 0 {
			draw_text("Drop ROMs or disc images here (.cue / .gdi bring their tracks along).", ix, yy + 6, 14, COL_FAINT)
			yy += 34
		} else {
			yy = file_rows(m, &c.roms, ix, yy, iw, IC_GAME)
		}
		yy += 10
	}

	// patches
	drop_rects[.Patches] = {x, yy - 6, w, patches_height(c)}
	rl.DrawRectangleRec({ix, yy, iw, 1}, COL_BORDER)
	yy += 16
	draw_icon(IC_PATCH, ix + 8, yy + 9, 15, COL_ACCENT)
	draw_text(fmt.tprintf("Patches (%d)", len(c.patches)), ix + 26, yy, 15, COL_TEXT, true)
	if button({ix + iw - 150, yy - 6, 150, 32}, "Add folder…", .Ghost, IC_FOLDER) {
		if dir, ok := pick_folder("Patch folder (copied over the game)"); ok {
			append(&c.patches, strings.clone(dir))
			m.dirty = true
		}
	}
	if button({ix + iw - 150 - 8 - 140, yy - 6, 140, 32}, "Add files…", .Ghost, IC_ADD) {
		for f in pick_files(PATCH_FILTER) do append(&c.patches, strings.clone(f))
		m.dirty = true
	}
	yy += 28
	draw_text("IPS / BPS patch the ROM with the same name (else the first ROM). Folders and .zip files are copied over the game, in order.", ix, yy, 12, COL_FAINT)
	yy += 24
	if len(c.patches) > 0 do yy = file_rows(m, &c.patches, ix, yy, iw, IC_PATCH, reorder = true)
	_ = start
	return y + h
}

patches_height :: proc(c: ^Flash_Config) -> f32 {
	return 16 + 28 + 24 + f32(len(c.patches)) * 40 + 16
}

source_height :: proc(c: ^Flash_Config) -> f32 {
	h: f32 = 64
	switch c.kind {
	case .Folder:
		h += 144
	case .Roms:
		h += 72 + 22 + (len(c.roms) == 0 ? 34 : f32(len(c.roms)) * 40) + 10
	}
	return h + patches_height(c)
}

// Removable rows of paths (patches can move up / down: they apply in order).
file_rows :: proc(m: ^My_Game, list: ^[dynamic]string, x, y, w: f32, ic: rune, reorder := false) -> f32 {
	yy := y
	remove := -1
	swap := -1
	for p, i in list {
		rr := rl.Rectangle{x, yy, w, 34}
		if hovered(rr) do rounded(rr, 8, alpha(COL_TEXT, 10))
		full := abs_path(p, m.dir)
		exists := os.exists(full)
		draw_icon(os.is_dir(full) ? IC_FOLDER : ic, x + 16, yy + 17, 14, exists ? COL_MUTED : COL_DANGER)
		name := filepath.base(p)
		draw_text_fit(name, x + 34, yy + 8, 14, exists ? COL_TEXT : COL_DANGER, w * 0.45, true)
		dir := filepath.dir(full)
		nw := min(text_w(name, 14, true), w * 0.45)
		draw_text_fit(exists ? dir : "missing", x + 34 + nw + 12, yy + 9, 12, COL_FAINT, w - nw - 34 - 12 - 110)
		bx := x + w - 34
		if icon_button({bx, yy + 2, 30, 30}, IC_CLOSE, COL_MUTED, "Remove") do remove = i
		if reorder && len(list) > 1 {
			if i > 0 && icon_button({bx - 34, yy + 2, 30, 30}, IC_UP, COL_MUTED, "Move up") {
				swap = i - 1
			}
		}
		yy += 40
	}
	if remove >= 0 {
		delete(list[remove])
		ordered_remove(list, remove)
		m.dirty = true
	}
	if swap >= 0 {
		list[swap], list[swap + 1] = list[swap + 1], list[swap]
		m.dirty = true
	}
	return yy
}

// ======== artwork ========

section_art :: proc(m: ^My_Game, c: ^Flash_Config, x, y, w: f32) -> f32 {
	h: f32 = 64 + 240 + 64
	section_card(x, y, w, h, "Artwork", IC_PICTURE)
	draw_text("Drop pictures onto a tile, or click it to browse.", x + 190, y + 23, 13, COL_FAINT)
	tx := x + 24
	ty := y + 64
	art_tile(m, &c.cover, {tx, ty, 180, 240}, "Cover", "box art · SSD sticker", .Cover, "cover")
	tx += 180 + 24
	art_tile(m, &c.logo, {tx, ty, 300, 140}, "Logo", "flash drive sticker", .Logo, "logo")
	tx += 300 + 24
	art_tile(m, &c.icon, {tx, ty, 140, 140}, "Icon", "drive / folder icon (png or ico)", .Icon, "icon")
	if field_str(&c.icon) == "" do draw_wrapped("No icon: the cover is used, cropped square.", tx, ty + 196, 160, 12, COL_FAINT, 3)
	return y + h
}

art_tile :: proc(m: ^My_Game, f: ^Field, r: rl.Rectangle, title, hint: string, zone: Drop_Zone, base: string) {
	drop_rects[zone] = r
	path := cfg_path(m, f)
	h := hovered(r)
	dropping := zone_under_mouse() == zone && rl.IsFileDropped()
	if h do cursor = .POINTING_HAND
	if tex, ok := image_tex(path); ok {
		rounded(r, 10, COL_INPUT)
		draw_image(tex, inset(r, 6))
	} else {
		rounded(r, 10, COL_INPUT)
		draw_icon(IC_PICTURE, r.x + r.width / 2, r.y + r.height / 2 - 10, 26, COL_FAINT)
		t := path != "" && !os.exists(path) ? "missing" : "drop or click"
		draw_text(t, r.x + (r.width - text_w(t, 12)) / 2, r.y + r.height / 2 + 14, 12, path != "" ? COL_DANGER : COL_FAINT)
	}
	rounded_line(r, 10, h || dropping ? 2 : 1, h || dropping ? COL_ACCENT : COL_BORDER)
	draw_text(title, r.x, r.y + r.height + 10, 14, COL_TEXT, true)
	draw_text_fit(hint, r.x, r.y + r.height + 30, 12, COL_FAINT, max(r.width, 140))
	if path != "" && icon_button({r.x + r.width - 30, r.y + r.height + 6, 28, 28}, IC_CLOSE, COL_MUTED, "Clear") {
		field_set(f, "")
		m.dirty = true
		return
	}
	if clicked(r) {
		filter := zone == .Icon ? ICON_FILTER : IMAGE_FILTER
		if p, ok := pick_file(filter); ok do set_art(m, f, p, base)
	}
}

set_art :: proc(m: ^My_Game, f: ^Field, src, base: string) {
	rel := import_art(m, src, base)
	image_forget(abs_path(rel, m.dir))
	field_set(f, rel)
	m.dirty = true
}

// ======== sticker ========

section_sticker :: proc(m: ^My_Game, c: ^Flash_Config, x, y, w: f32) -> f32 {
	h: f32 = 330
	section_card(x, y, w, h, "Printable sticker", IC_PRINT)
	t := sheet_templates[c.sticker]
	ix := x + 24
	ly := y + 66
	kind := int(c.sticker)
	if segmented({ix, ly, 420, 40}, {"SSD · box art", "Flash drive · logo"}, &kind, {IC_DRIVE, IC_USB}) {
		c.sticker = Sticker_Kind(kind)
		m.dirty = true
	}
	ly += 54
	draw_text_fit(t.product, ix, ly, 13, COL_MUTED, 420)
	ly += 30
	if c.sticker == .SSD {
		if toggle(ix, ly, &c.sticker_fill, "Fill the label (crop the art)") do m.dirty = true
		ly += 34
	}
	if toggle(ix, ly, &c.sticker_dark, "Black background") do m.dirty = true
	ly += 34
	if toggle(ix, ly, &c.sticker_title, "Print the title when there's no art") do m.dirty = true
	ly += 44
	bx := ix
	if button({bx, ly, 150, 40}, "Print sheet…", .Primary, IC_PRINT) {
		print_start = 0
		print_copies = c.sticker == .SSD ? 1 : 8
		modal = .Print
	}
	bx += 158
	if button({bx, ly, 120, 40}, "Save PNG", .Secondary, IC_SAVE) {
		if err := save_sticker_png(m, c); err != "" do set_status(err, COL_DANGER)
	}
	bx += 128
	if button({bx, ly, 130, 40}, "Test sheet", .Ghost, IC_FILE) {
		if err := print_test_sheet(c.sticker); err != "" do set_status(err, COL_DANGER)
		else do set_status("Test sheet: print at 100% on plain paper and lay it over a label sheet. Adjust APP\\flasher\\stickers.ini if it's off.", COL_MUTED)
	}

	// preview, drawn at real proportions
	pv := rl.Rectangle{x + w - 24 - 330, y + 24, 330, h - 48}
	rounded(pv, 12, COL_INPUT)
	update_sticker_preview(m, c)
	if preview_tex.id != 0 {
		tw, th := f32(preview_tex.width), f32(preview_tex.height)
		maxw, maxh := pv.width - 48, pv.height - 64
		s := min(maxw / tw, maxh / th)
		dw, dh := tw * s, th * s
		d := rl.Rectangle{pv.x + (pv.width - dw) / 2, pv.y + (pv.height - 30 - dh) / 2, dw, dh}
		rounded({d.x + 2, d.y + 4, d.width, d.height}, 6, {0, 0, 0, 120})
		rl.DrawTexturePro(preview_tex, {0, 0, tw, th}, d, {}, 0, rl.WHITE)
		// the label's real edge (inside the bleed)
		bl := t.bleed / (t.label_w + 2 * t.bleed) * dw
		if bl > 0.5 do rl.DrawRectangleLinesEx(inset(d, bl), 1, {255, 255, 255, 90})
	}
	cap := fmt.tprintf("%v × %v in · %d per sheet", t.label_w, t.label_h, t.cols * t.rows)
	draw_text(cap, pv.x + (pv.width - text_w(cap, 12)) / 2, pv.y + pv.height - 26, 12, COL_FAINT)
	return y + h
}

update_sticker_preview :: proc(m: ^My_Game, c: ^Flash_Config) {
	sig := sticker_signature(m, c)
	if sig == preview_sig && preview_tex.id != 0 do return
	delete(preview_sig)
	preview_sig = strings.clone(sig)
	if preview_tex.id != 0 do rl.UnloadTexture(preview_tex)
	t := sheet_templates[c.sticker]
	// ~400 px on the long side is plenty for the preview
	dpi := 400 / max(t.label_w, t.label_h)
	img := render_sticker(m, c, dpi)
	preview_tex = rl.LoadTextureFromImage(img)
	rl.UnloadImage(img)
	rl.SetTextureFilter(preview_tex, .BILINEAR)
}

// ======== 3D case (stub) ========

section_case :: proc(m: ^My_Game, c: ^Flash_Config, x, y, w: f32) -> f32 {
	h: f32 = 170
	section_card(x, y, w, h, "3D printed case", IC_CUBE)
	pill(x + 220, y + 22, "coming soon", COL_WARN)
	ix := x + 24
	kind := int(c.case_kind)
	if segmented({ix, y + 66, 380, 40}, {CASE_NAMES[.SSD], CASE_NAMES[.Flash]}, &kind, {IC_DRIVE, IC_USB}) {
		c.case_kind = Case_Kind(kind)
		m.dirty = true
	}
	bx := ix
	by := y + 118
	if button({bx, by, 140, 36}, "Export STL", .Secondary, IC_CUBE, true) do set_status(export_case_stl(m, c), COL_WARN)
	bx += 148
	if button({bx, by, 140, 36}, "Print cover", .Secondary, IC_PRINT, true) do set_status(print_case_cover(m, c), COL_WARN)
	bx += 148
	if button({bx, by, 140, 36}, "Print label", .Secondary, IC_PRINT, true) do set_status(print_case_label(m, c), COL_WARN)
	draw_wrapped("A custom box for the drive, plus its printable cover and label.", ix + 420, y + 74, w - 420 - 48, 13, COL_FAINT, 3)
	return y + h
}

// ======== drops ========

my_tab_drop :: proc(paths: []string) {
	zone := zone_under_mouse()
	m := my_cur
	if m == nil {
		// nothing open: the drop starts a new game
		name := filepath.stem(paths[0])
		m = my_game_new(name)
		open_my_game(m)
	}
	c := my_config(m)
	for p in paths {
		low := ext_lower(p)
		switch {
		case zone == .Cover && is_image(p): set_art(m, &c.cover, p, "cover")
		case zone == .Logo && is_image(p): set_art(m, &c.logo, p, "logo")
		case zone == .Icon && (is_image(p) || low == ".ico"): set_art(m, &c.icon, p, "icon")
		case zone == .Patches || low == ".ips" || low == ".bps":
			append(&c.patches, strings.clone(p))
		case os.is_dir(p):
			c.kind = .Folder
			field_set(&c.folder, p)
		case low == ".exe" || low == ".bat" || low == ".lnk":
			c.kind = .Folder
			if field_str(&c.folder) == "" do field_set(&c.folder, filepath.dir(p))
			field_set(&c.exe, exe_relative(p, cfg_path(m, &c.folder)))
		case is_image(p) || low == ".ico":
			if low == ".ico" do set_art(m, &c.icon, p, "icon")
			else if field_str(&c.cover) == "" do set_art(m, &c.cover, p, "cover")
			else do set_art(m, &c.logo, p, "logo")
		case low == ".zip" && c.kind == .Folder:
			append(&c.patches, strings.clone(p))
		case:
			c.kind = .Roms
			append(&c.roms, strings.clone(p))
		}
	}
	m.dirty = true
	set_status(fmt.tprintf("Added %d dropped item%s to %s", len(paths), len(paths) == 1 ? "" : "s", my_title(m)), COL_OK)
}

// ======== modals ========

flash_target: Flash_Target
flash_drive: int
flash_drive_icon: bool
flash_folder: Field

print_start: int
print_copies: int

draw_my_modals :: proc() {
	if modal == .None do return
	drawing_modal = true
	defer drawing_modal = false
	m := my_cur
	if m == nil {
		modal = .None
		return
	}
	c := my_config(m)
	switch modal {
	case .None:
	case .Flash: draw_flash_modal(m, c)
	case .Print: draw_print_modal(m, c)
	case .Delete_Game:
		r := modal_panel(480, 210, "Delete this game?", IC_DELETE)
		draw_wrapped(fmt.tprintf("\"%s\" and its %d flash config(s) are removed from My Configs, with their art. Game files elsewhere aren't touched.", my_title(m), len(m.configs)), r.x + 28, r.y + 66, r.width - 56, 14, COL_MUTED, 3)
		if button({r.x + r.width - 28 - 130, r.y + r.height - 66, 130, 42}, "Delete", .Danger, IC_DELETE) {
			set_status(fmt.tprintf("Deleted %s", my_title(m)), COL_MUTED)
			delete_my_game(m)
			my_cur = nil
			modal = .None
		}
		if button({r.x + r.width - 28 - 130 - 10 - 110, r.y + r.height - 66, 110, 42}, "Cancel", .Ghost) || rl.IsKeyPressed(.ESCAPE) do modal = .None
	case .Delete_Config:
		r := modal_panel(460, 190, "Delete this config?", IC_DELETE)
		draw_wrapped(fmt.tprintf("The \"%s\" config of %s is removed.", field_str(&c.name), my_title(m)), r.x + 28, r.y + 66, r.width - 56, 14, COL_MUTED, 3)
		if button({r.x + r.width - 28 - 130, r.y + r.height - 66, 130, 42}, "Delete", .Danger, IC_DELETE) && len(m.configs) > 1 {
			config_free(c)
			ordered_remove(&m.configs, m.sel)
			m.sel = max(0, m.sel - 1)
			m.dirty = true
			modal = .None
		}
		if button({r.x + r.width - 28 - 130 - 10 - 110, r.y + r.height - 66, 110, 42}, "Cancel", .Ghost) || rl.IsKeyPressed(.ESCAPE) do modal = .None
	}
}

// The drive icon / label is only offered by default on a drive with nothing else on it.
drive_icon_default :: proc(d: Drive) -> bool {
	return d.games == 0 && !d.other
}

flash_base :: proc() -> (base: string, drive_root: string, ok: bool) {
	switch flash_target {
	case .Drive:
		if flash_drive < 0 || flash_drive >= len(drives) do return "", "", false
		root := fmt.tprintf("%c:\\", drives[flash_drive].letter)
		return root, flash_drive_icon ? root : "", true
	case .Folder:
		f := field_str(&flash_folder)
		return f, "", f != ""
	case .Library:
		return fmt.tprintf("%s\\games", app_dir), "", true
	}
	return "", "", false
}

draw_flash_modal :: proc(m: ^My_Game, c: ^Flash_Config) {
	MAX_DRIVES :: 5
	ph: f32 = 420
	if flash_target == .Drive do ph = 380 + f32(max(1, min(len(drives), MAX_DRIVES))) * 64 + 64
	r := modal_panel(640, min(ph, H - 40), fmt.tprintf("Flash %s", my_title(m)), IC_FLASH)
	x := r.x + 28
	w := r.width - 56
	y := r.y + 70
	t := int(flash_target)
	segmented({x, y, w, 40}, {"Drive", "Folder", "Saber library"}, &t, {IC_USB, IC_FOLDER, IC_LIBRARY})
	flash_target = Flash_Target(t)
	y += 58
	switch flash_target {
	case .Drive:
		if len(drives) == 0 {
			draw_text("No drives found. Plug in a USB drive or SSD.", x, y + 10, 15, COL_MUTED)
		}
		for d, i in drives {
			if i >= MAX_DRIVES do break
			dr := rl.Rectangle{x, y, w, 56}
			sel := i == flash_drive
			h := hovered(dr)
			if h do cursor = .POINTING_HAND
			rounded(dr, 10, sel ? alpha(COL_ACCENT, 34) : (h ? COL_CARD_HI : COL_INPUT))
			rounded_line(dr, 10, 1, sel ? COL_ACCENT : COL_BORDER)
			draw_icon(d.removable ? IC_USB : IC_DRIVE, x + 26, y + 28, 20, sel ? COL_ACCENT : COL_MUTED)
			draw_text(fmt.tprintf("%c:  %s", d.letter, d.label == "" ? "No label" : d.label), x + 52, y + 9, 15, COL_TEXT, true)
			info := fmt.tprintf("%s free of %s · %s", fmt_size(d.free), fmt_size(d.total), d.fs)
			if d.games > 0 do info = fmt.tprintf("%s · %d Saber game%s", info, d.games, d.games == 1 ? "" : "s")
			draw_text(info, x + 52, y + 31, 12, COL_MUTED)
			if d.other do pill(x + w - 120, y + 18, "other files", COL_WARN, IC_WARN)
			if clicked(dr) {
				flash_drive = i
				flash_drive_icon = drive_icon_default(d)
			}
			y += 64
		}
		if button({x, y, 130, 34}, "Refresh", .Ghost, IC_REFRESH) do refresh_drives()
		y += 46
		if flash_drive >= 0 {
			toggle(x, y, &flash_drive_icon, "Make it this game's drive (icon + name on Windows, macOS, Linux)")
			y += 30
			if flash_drive_icon && drives[flash_drive].other {
				draw_text("This drive has other files: its autorun.inf / volume icon will be replaced.", x + 50, y, 12, COL_WARN)
			}
		} else if len(drives) > 0 {
			draw_text("Pick a drive.", x, y + 4, 14, COL_MUTED)
		}
		y += 34
	case .Folder:
		field_label(x, y, "FOLDER")
		if path_input(&flash_folder, {x, y + 20, w, 40}, "Pick where to put the game") {
			if dir, ok := pick_folder("Flash into this folder"); ok do field_set(&flash_folder, dir)
		}
		y += 80
	case .Library:
		draw_wrapped(fmt.tprintf("Installs into Saber's own library: %s\\games", app_dir), x, y, w, 14, COL_MUTED, 3)
		y += 50
	}
	base, root, ok := flash_base()
	dest := ok ? fmt.tprintf("%s\\%s", strings.trim_right(base, "\\/"), flash_install_name(m, c)) : "—"
	field_label(x, r.y + r.height - 132, "DESTINATION")
	draw_text_fit(dest, x, r.y + r.height - 112, 15, ok ? COL_TEXT : COL_FAINT, w)
	if ok && os.exists(dest) do draw_text("Already there: files are overwritten, extra files kept.", x, r.y + r.height - 90, 12, COL_WARN)
	by := r.y + r.height - 66
	if button({r.x + r.width - 28 - 150, by, 150, 44}, "Flash", .Primary, IC_FLASH, !ok) {
		modal = .None
		start_flash(m, c, base, root)
	}
	if button({r.x + r.width - 28 - 150 - 10 - 110, by, 110, 44}, "Cancel", .Ghost) || rl.IsKeyPressed(.ESCAPE) do modal = .None
}

draw_print_modal :: proc(m: ^My_Game, c: ^Flash_Config) {
	t := sheet_templates[c.sticker]
	total := t.cols * t.rows
	r := modal_panel(620, 600, "Print stickers", IC_PRINT)
	x := r.x + 28
	w := r.width - 56
	y := r.y + 66
	draw_text_fit(t.product, x, y, 14, COL_MUTED, w)
	y += 30
	// copies stepper
	draw_text("Copies", x, y + 9, 15, COL_TEXT, true)
	if button({x + 120, y, 36, 36}, "", .Secondary, IC_MINUS) do print_copies -= 1
	cs_ := fmt.tprintf("%d", print_copies)
	draw_text(cs_, x + 176 - text_w(cs_, 16, true) / 2, y + 8, 16, COL_TEXT, true)
	if button({x + 196, y, 36, 36}, "", .Secondary, IC_ADD) do print_copies += 1
	if button({x + 250, y, 110, 36}, "Fill sheet", .Ghost) do print_copies = total - print_start
	print_start = clamp(print_start, 0, total - 1)
	print_copies = clamp(print_copies, 1, total - print_start)
	y += 50
	draw_text("Click the first free label on your sheet:", x, y, 13, COL_MUTED)
	y += 24
	// sheet map at scale
	area := rl.Rectangle{x, y, w, r.y + r.height - 90 - y}
	s := min(area.width / t.page_w, area.height / t.page_h)
	pw, ph := t.page_w * s, t.page_h * s
	page := rl.Rectangle{area.x + (area.width - pw) / 2, area.y, pw, ph}
	rl.DrawRectangleRec(page, {235, 236, 240, 255})
	for i in 0 ..< total {
		col, row := i % t.cols, i / t.cols
		cell := rl.Rectangle{page.x + (t.left + f32(col) * t.pitch_x) * s, page.y + (t.top + f32(row) * t.pitch_y) * s, t.label_w * s, t.label_h * s}
		fill := rl.Color{205, 208, 216, 255}
		if i < print_start do fill = {150, 152, 160, 255}
		if i >= print_start && i < print_start + print_copies do fill = COL_ACCENT
		rl.DrawRectangleRec(inset(cell, 0.5), fill)
		if hovered(cell) {
			cursor = .POINTING_HAND
			rl.DrawRectangleLinesEx(cell, 1, {20, 20, 30, 255})
			if rl.IsMouseButtonPressed(.LEFT) do print_start = i
		}
	}
	by := r.y + r.height - 66
	if button({r.x + r.width - 28 - 170, by, 170, 44}, "Create PDF", .Primary, IC_PRINT) {
		if err := print_stickers(m, c, print_start, print_copies); err != "" {
			set_status(err, COL_DANGER)
		} else {
			set_status("Sticker sheet created. Print it at 100% (Actual size), paper type Labels.", COL_OK)
		}
		modal = .None
	}
	if button({r.x + r.width - 28 - 170 - 10 - 110, by, 110, 44}, "Cancel", .Ghost) || rl.IsKeyPressed(.ESCAPE) do modal = .None
	draw_text(fmt.tprintf("%d skipped · %d printed", print_start, print_copies), x, by + 13, 13, COL_FAINT)
}

// ======== flash progress overlay ========

draw_flash_overlay :: proc() {
	if !job_overlay || job == nil do return
	drawing_modal = true
	defer drawing_modal = false
	running := sync.atomic_load(&job.running)
	r := modal_panel(620, 470, running ? "Flashing…" : (job.failed ? "Flash failed" : "Flashed"), IC_FLASH)
	x := r.x + 28
	w := r.width - 56
	y := r.y + 70
	draw_text_fit(job.dest, x, y, 13, COL_MUTED, w)
	y += 30
	sync.lock(&job.mu)
	for st in job.steps {
		ic, col := IC_CHECK, COL_OK
		switch st.state {
		case .Running: ic, col = IC_REFRESH, COL_ACCENT
		case .Failed: ic, col = IC_WARN, COL_DANGER
		case .Cancelled: ic, col = IC_CLOSE, COL_WARN
		case .Done:
		}
		if st.state == .Running {
			spinner(x + 9, y + 10, 7, COL_ACCENT)
		} else {
			draw_icon(ic, x + 9, y + 10, 14, col)
		}
		draw_text(st.name, x + 28, y + 1, 15, COL_TEXT, st.state == .Running)
		if st.detail != "" do draw_text_fit(st.detail, x + 28 + text_w(st.name, 15, st.state == .Running) + 12, y + 3, 13, st.state == .Failed ? COL_DANGER : COL_MUTED, w - 300)
		y += 26
		if st.state == .Running && st.progress >= 0 {
			rounded({x + 28, y, w - 28, 6}, 3, COL_INPUT)
			rounded({x + 28, y, (w - 28) * clamp(st.progress, 0, 1), 6}, 3, COL_ACCENT)
			y += 16
		}
	}
	for l in job.log {
		draw_text_fit(l, x + 28, y, 12, COL_FAINT, w - 28)
		y += 18
	}
	msg := job.message
	failed := job.failed
	sync.unlock(&job.mu)
	if !running && msg != "" do draw_wrapped(msg, x, r.y + r.height - 120, w, 14, failed ? COL_DANGER : COL_OK, 2)

	by := r.y + r.height - 66
	if running {
		if button({r.x + r.width - 28 - 130, by, 130, 44}, "Cancel", .Danger, IC_CLOSE) do sync.atomic_store(&job.cancel, true)
	} else {
		if button({r.x + r.width - 28 - 120, by, 120, 44}, "Close", .Primary) || rl.IsKeyPressed(.ESCAPE) do job_overlay = false
		if !failed && button({r.x + r.width - 28 - 120 - 10 - 150, by, 150, 44}, "Open folder", .Secondary, IC_OPEN) do shell_open(job.dest)
	}
}

package burner

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import rl "vendor:raylib"

// A game's editor, on top of the Installed tab: its setups (chips) and the selected one's name,
// files + patches and artwork, with the printable sticker / case folded away at the bottom.
// Also the modals (draw_modals): print and delete here, burning in burn_dialog.odin.

my_cur: ^My_Game // the game being edited, or the one the open modal is about
editing: bool
my_scroll: Scroll

preview_sig: string
preview_tex: rl.Texture2D

open_editor :: proc(m: ^My_Game) {
	my_cur = m
	my_scroll = {}
	editing = true
	tab = .Installed
}

my_index :: proc(m: ^My_Game) -> int {
	for g, i in my_games do if g == m do return i
	return -1
}

// Cover shown for a game in lists: its first setup's cover.
my_cover :: proc(m: ^My_Game) -> string {
	for c in m.configs do if p := cfg_path(m, &c.cover); p != "" do return p
	return ""
}

draw_editor :: proc(r: rl.Rectangle, m: ^My_Game) {
	if focused == nil && interactive() && rl.IsKeyPressed(.ESCAPE) {
		editing = false
		return
	}
	FOOT_H :: 76
	w := min(r.width - 72, 1040)
	x := r.x + f32(i32((r.width - w) / 2))

	// header
	y := r.y + 20
	if icon_button({x - 4, y + 4, 38, 38}, IC_BACK, COL_TEXT, "Back to Installed") do editing = false
	hx := x + 48
	draw_cover({hx, y, 72, cover_h(72)}, my_cover(m), my_platform(m), 7)
	text_input(&m.title, {hx + 96, y, w - 48 - 96 - 48, 46}, "Game title", 22)
	if icon_button({x + w - 36, y + 6, 34, 34}, IC_DELETE, COL_DANGER, "Delete this setup") do modal = .Delete_Game
	px := hx + 96
	if s := source_by_id(m.source); s != nil do px += pill(px, y + 58, s.name, COL_ACCENT, IC_PLUG) + 6
	else if m.source == "" do px += pill(px, y + 58, "added by hand", COL_MUTED) + 6
	if m.year != "" do px += pill(px, y + 58, m.year, COL_MUTED) + 6
	if m.adding {
		spinner(px + 12, y + 68, 6, COL_ACCENT)
		draw_text("Fetching details and art…", px + 26, y + 59, 13, COL_ACCENT)
	}

	// setups
	cx := hx + 96
	cy := y + 86
	if len(m.configs) > 1 do for c, i in m.configs {
		name := field_str(&c.name)
		if name == "" do name = "Untitled"
		cw, hit := chip(cx, cy, name, i == m.sel)
		if hit && m.sel != i {
			m.sel = i
			m.dirty = true
			my_scroll = {}
		}
		cx += cw + 8
	}
	if _, hit := chip(cx, cy, len(m.configs) > 1 ? "Add" : "Add another setup", false, IC_ADD); hit {
		nc := config_clone(my_config(m))
		field_set(&nc.name, fmt.tprintf("Setup %d", len(m.configs) + 1))
		append(&m.configs, nc)
		m.sel = len(m.configs) - 1
		m.dirty = true
		focused = &nc.name
		focused.caret = focused.n
		click_hit_input = true
	}
	y += 132
	rl.DrawRectangleRec({r.x, y, r.width, 1}, COL_BORDER)

	// body
	c := my_config(m)
	body := rl.Rectangle{r.x, y + 1, r.width, r.height - (y + 1 - r.y) - FOOT_H}
	off := scroll_begin(&my_scroll, body)
	by := body.y + 24 - off
	by = section_source(m, c, x, by, w) + 18
	by = section_art(m, c, x, by, w) + 18
	by = section_config(m, c, x, by, w) + 18
	by = section_printables(m, c, x, by, w) + 30
	scroll_end(&my_scroll, body, by + off - body.y)

	// footer
	fy := r.y + r.height - FOOT_H
	rl.DrawRectangleRec({r.x, fy, r.width, FOOT_H}, COL_SIDEBAR)
	rl.DrawRectangleRec({r.x, fy, r.width, 1}, COL_BORDER)
	problem := burn_problem(m, c)
	line := problem != "" ? problem : fmt.tprintf("Ready to burn as %s", burn_name(m, c))
	draw_icon(problem != "" ? IC_WARN : IC_CHECK, x + 8, fy + FOOT_H / 2, 15, problem != "" ? COL_WARN : COL_OK)
	draw_text_fit(line, x + 26, fy + (FOOT_H - 15) / 2 - 1, 15, problem != "" ? COL_WARN : COL_MUTED, w - 260)
	if button({x + w - 200, fy + (FOOT_H - 46) / 2, 200, 46}, "Burn…", .Burn, IC_BURN, problem != "") do burn_open(m)
}

section_card :: proc(x, y, w, h: f32, title: string, ic: rune) {
	card({x, y, w, h})
	section_title(x + 24, y + 20, title, ic)
}

// ======== config ========

section_config :: proc(m: ^My_Game, c: ^Burn_Config, x, y, w: f32) -> f32 {
	h: f32 = 158
	section_card(x, y, w, h, "Setup", IC_SETTINGS)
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
	field_label(fx + col + 16, fy, "NAME ON THE DRIVE")
	text_input(&c.install_name, {fx + col + 16, fy + 20, col, 40}, my_title(m))
	field_label(fx + 2 * (col + 16), fy, "TAGS")
	text_input(&c.tags, {fx + 2 * (col + 16), fy + 20, col, 40}, "RPG, Classic")
	return y + h
}

// ======== source + patches ========

section_source :: proc(m: ^My_Game, c: ^Burn_Config, x, y, w: f32) -> f32 {
	ix := x + 24
	iw := w - 48
	yy := y + 64
	h := source_height(m, c, iw)
	section_card(x, y, w, h, "Game", IC_GAME)
	switcher := rl.Rectangle{x + w - 24 - 320, y + 14, 320, 38}
	if m.source == "steam" {
		pc := c.kind == .Folder ? 1 : 0
		if segmented(switcher, {"Steam game", "PC game"}, &pc, {IC_LINK, IC_FOLDER}) {
			if pc == 1 && m.drm == .Protected {
				set_status("This game is locked by Steam's DRM. It only runs through Steam.", COL_WARN)
			} else {
				c.kind = pc == 1 ? .Folder : .Steam
				m.dirty = true
			}
		}
	} else {
		kind := c.kind == .Roms ? 1 : 0
		if segmented(switcher, {"Game folder", "ROM files"}, &kind, {IC_FOLDER, IC_GAME}) {
			c.kind = kind == 1 ? .Roms : .Folder
			m.dirty = true
		}
	}
	if m.source == "steam" do yy += verdict_box(ix, yy, iw, my_platform(m), m.drm, steam_note(m, c)) + 18
	switch c.kind {
	case .Steam:
		field_label(ix, yy, "INSTALLED IN")
		draw_text_fit(cfg_path(m, &c.folder), ix, yy + 20, 14, COL_MUTED, iw)
		return y + h // Steam checks its own files: no patches
	case .Folder:
		field_label(ix, yy, "GAME FOLDER")
		drop_rects[.Folder] = {x, y, w, h - patches_height(c)}
		if path_input(&c.folder, {ix, yy + 20, iw, 40}, "Drop the game's folder here or browse") {
			if dir, ok := pick_folder("Game folder"); ok {
				field_set(&c.folder, dir)
				m.dirty = true
			}
		}
		yy += 72
		half := (iw - 16) / 2
		field_label(ix, yy, "PROGRAM (inside the folder)")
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
		console := c.platform - FIRST_CONSOLE // negative = not picked yet
		if dropdown({ix, yy + 20, 300, 40}, PLATFORM_NAMES[FIRST_CONSOLE:], &console) {
			c.platform = console + FIRST_CONSOLE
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
	draw_text("IPS / BPS patch the file with the same name. Folders and .zip files are copied over the game, in order.", ix, yy, 12, COL_FAINT)
	yy += 24
	if len(c.patches) > 0 do yy = file_rows(m, &c.patches, ix, yy, iw, IC_PATCH, reorder = true)
	return y + h
}

patches_height :: proc(c: ^Burn_Config) -> f32 {
	return 16 + 28 + 24 + f32(len(c.patches)) * 40 + 16
}

source_height :: proc(m: ^My_Game, c: ^Burn_Config, iw: f32) -> f32 {
	h: f32 = 64
	if m.source == "steam" do h += verdict_height(iw, my_platform(m), m.drm, steam_note(m, c)) + 18
	switch c.kind {
	case .Steam:
		return h + 56
	case .Folder:
		h += 144
	case .Roms:
		h += 72 + 22 + (len(c.roms) == 0 ? 34 : f32(len(c.roms)) * 40) + 10
	}
	return h + patches_height(c)
}

// The verdict's reason, or what the user's own choice against it means.
steam_note :: proc(m: ^My_Game, c: ^Burn_Config) -> string {
	if c.kind == .Folder && !drm_is_pc(m.drm) do return "You chose this. The game may still refuse to start unless Steam is running."
	if c.kind == .Steam && drm_is_pc(m.drm) do return "You chose this. It would also burn as a PC game."
	return m.note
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

section_art :: proc(m: ^My_Game, c: ^Burn_Config, x, y, w: f32) -> f32 {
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

// ======== printables (optional) ========

// Folded by default: a header that opens the sticker and case sections.
section_printables :: proc(m: ^My_Game, c: ^Burn_Config, x, y, w: f32) -> f32 {
	r := rl.Rectangle{x, y, w, 60}
	h := hovered(r)
	if h do cursor = .POINTING_HAND
	card(r)
	draw_icon(IC_PRINT, x + 33, y + 30, 17, COL_MUTED)
	draw_text("Printables", x + 52, y + 19, 18, h ? COL_TEXT : COL_MUTED, true)
	draw_text("Optional: a label sticker and a case for the drive", x + 160, y + 23, 13, COL_FAINT)
	draw_icon(prefs.printables ? IC_UP : IC_DOWN, x + w - 34, y + 30, 13, COL_MUTED)
	if clicked(r) {
		prefs.printables = !prefs.printables
		save_prefs()
	}
	if !prefs.printables do return y + 60
	yy := section_sticker(m, c, x, y + 74, w) + 18
	return section_case(m, c, x, yy, w)
}

// ======== sticker ========

section_sticker :: proc(m: ^My_Game, c: ^Burn_Config, x, y, w: f32) -> f32 {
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
		else do set_status("Test sheet: print at 100% on plain paper and lay it over a label sheet. Adjust APP\\burner\\stickers.ini if it's off.", COL_MUTED)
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

update_sticker_preview :: proc(m: ^My_Game, c: ^Burn_Config) {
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

section_case :: proc(m: ^My_Game, c: ^Burn_Config, x, y, w: f32) -> f32 {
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

// Files dropped on the Installed tab: onto the open game, else they start a new one.
editor_drop :: proc(paths: []string) {
	zone := zone_under_mouse()
	if !editing || my_cur == nil do open_editor(my_game_new(filepath.stem(paths[0])))
	m := my_cur
	c := my_config(m)
	art_only := c.kind == .Steam
	skipped := false
	for p in paths {
		low := ext_lower(p)
		switch {
		case zone == .Cover && is_image(p): set_art(m, &c.cover, p, "cover")
		case zone == .Logo && is_image(p): set_art(m, &c.logo, p, "logo")
		case zone == .Icon && (is_image(p) || low == ".ico"): set_art(m, &c.icon, p, "icon")
		case is_image(p) || low == ".ico":
			if low == ".ico" do set_art(m, &c.icon, p, "icon")
			else if field_str(&c.cover) == "" do set_art(m, &c.cover, p, "cover")
			else do set_art(m, &c.logo, p, "logo")
		case art_only: skipped = true
		case zone == .Patches || low == ".ips" || low == ".bps" || low == ".ups":
			append(&c.patches, strings.clone(p))
		case os.is_dir(p):
			c.kind = .Folder
			field_set(&c.folder, p)
		case low == ".exe" || low == ".bat" || low == ".lnk":
			c.kind = .Folder
			if field_str(&c.folder) == "" do field_set(&c.folder, filepath.dir(p))
			field_set(&c.exe, exe_relative(p, cfg_path(m, &c.folder)))
		case low == ".zip" && c.kind == .Folder:
			append(&c.patches, strings.clone(p))
		case:
			c.kind = .Roms
			append(&c.roms, strings.clone(p))
		}
	}
	m.dirty = true
	if skipped {
		set_status("Steam looks after this game's files: only artwork can be dropped here.", COL_WARN)
		return
	}
	set_status(fmt.tprintf("Added %d dropped item%s to %s", len(paths), len(paths) == 1 ? "" : "s", my_title(m)), COL_OK)
}

// ======== modals ========

print_start: int
print_copies: int

draw_modals :: proc() {
	if modal == .None do return
	drawing_modal = true
	defer drawing_modal = false
	if modal == .Burn {
		draw_burn_modal()
		return
	}
	#partial switch modal {
	case .Remove_Burned:
		draw_remove_modal()
		return
	case .Ask:
		draw_ask_modal()
		return
	case .Remove_Mod:
		draw_remove_mod_modal()
		return
	case .Make_Hack:
		draw_make_hack_modal()
		return
	}
	m := my_cur
	if m == nil || my_index(m) < 0 {
		modal = .None
		return
	}
	c := my_config(m)
	switch modal {
	case .None, .Burn, .Remove_Burned, .Ask, .Remove_Mod, .Make_Hack:
	case .Print: draw_print_modal(m, c)
	case .Delete_Game:
		r := modal_panel(480, 210, "Delete this setup?", IC_DELETE)
		draw_wrapped(fmt.tprintf("Your changes to \"%s\" are removed, with their art. The game itself isn't touched: if it's installed, it stays in the list.", my_title(m)), r.x + 28, r.y + 66, r.width - 56, 14, COL_MUTED, 3)
		if button({r.x + r.width - 28 - 130, r.y + r.height - 66, 130, 42}, "Delete", .Danger, IC_DELETE) {
			set_status(fmt.tprintf("Deleted %s", my_title(m)), COL_MUTED)
			delete_my_game(m)
			my_cur = nil
			editing = false
			modal = .None
		}
		if button({r.x + r.width - 28 - 130 - 10 - 110, r.y + r.height - 66, 110, 42}, "Cancel", .Ghost) || rl.IsKeyPressed(.ESCAPE) do modal = .None
	case .Delete_Config:
		r := modal_panel(460, 190, "Delete this setup?", IC_DELETE)
		draw_wrapped(fmt.tprintf("The \"%s\" setup of %s is removed.", field_str(&c.name), my_title(m)), r.x + 28, r.y + 66, r.width - 56, 14, COL_MUTED, 3)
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

draw_print_modal :: proc(m: ^My_Game, c: ^Burn_Config) {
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

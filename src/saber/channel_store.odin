package saber

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import rl "vendor:raylib"

// Channel store (CHANNELS > Y "GET CHANNELS"), on top of the plugin store (stores.odin): the same repos
// (public/pluginrepos.lua), lists, downloads and staging. It replaced the Channel Shop channel.
//
// A repo's `Channels/<Folder>/` with a (non-empty) channel.lua is a channel. Its info.toml gives name,
// description, author and version, plus two keys for the store:
//   private = true                 not listed (work in progress)
//   shop_exclude = "mods, a/b"     sub-folders left out of the install (or a TOML array)
// so a channel is only listed once its info.toml was read. Tile art: thumbnail picture, else
// thumbnail.glsl|frag|fs (drawn live), else logo picture.
//
// Install: files are staged like a plugin's, then moved into APP/channels/<Folder>/ (local-only files are
// kept) and the .saber_shop marker (source, version) is written; the CHANNELS grid is rescanned right
// away. The move waits while a channel runs or its preview is open, as their files are in use.
// Only marked channels are updated or removed: one put there by hand is never touched.

CHANNEL_STORE_COLS :: 3
CHANNEL_STORE_TITLE :: 30 // height of the name under a tile

channel_store_scroll: f32

channel_by_folder :: proc(folder: string) -> ^Channel {
	for &ch in chan.list do if eq_fold(ch.folder, folder) do return &ch
	return nil
}

// Installed by GET CHANNELS (or the old Channel Shop), so it may be replaced / deleted.
channel_from_store :: proc(ch: ^Channel) -> bool {
	return ch != nil && ch.source != "" && ch.updater == ""
}

// ---------------------------------------------------------------------------
// Catalog

// A repo tree has this channel: pick its art and read its info.toml.
channel_store_found :: proc(idx: int) {
	p := &store.plugins[idx]
	info, picture, shader, logo: string
	for f in p.files {
		rel := store_rel(p, f)
		if strings.contains(rel, "/") do continue
		ext := ext_lower(rel)
		stem := ascii_lower(rel[:len(rel) - len(ext)], context.temp_allocator)
		is_pic := has_ext(rel, ..IMG_EXTS)
		switch {
		case eq_fold(rel, "info.toml"):   info = f
		case stem == "thumbnail" && is_pic: picture = f
		case stem == "thumbnail" && has_ext(rel, ".glsl", ".frag", ".fs"): shader = f
		case stem == "logo" && is_pic:    logo = f
		}
	}
	p.art = strings.clone(picture != "" ? picture : shader != "" ? shader : logo)
	if info == "" {
		channel_store_list_it(idx)
		return
	}
	store.infos += 1
	http_start_native(store_raw_url(&store.repos[p.repo], info), "", channel_store_on_info, {store.gen, idx})
}

channel_store_on_info :: proc(req: ^Http_Request) {
	if req.user[0] != store.gen do return
	store.infos -= 1
	p := &store.plugins[req.user[1]]
	if !req.ok { // without it `private` and `shop_exclude` aren't known
		plugin_logf("store: channel %s: info.toml: %s", p.folder, req.err)
		return
	}
	text := string(req.body)
	if ini_bool(text, "private", false) do return
	if name, _ := ini_get(text, "name"); name != "" {
		delete(p.name)
		p.name = strings.clone(name)
	}
	ini_str(text, "description", &p.description)
	ini_str(text, "author", &p.author)
	ini_str(text, "version", &p.version)
	if exclude, _ := ini_get(text, "shop_exclude"); exclude != "" {
		for part in strings.split(strings.trim(exclude, "[]"), ",", context.temp_allocator) {
			dir := strings.trim(part, " \t\"'/")
			if dir == "" do continue
			#reverse for f, i in p.files {
				if !strings.has_prefix(store_rel(p, f), fmt.tprintf("%s/", dir)) do continue
				delete(f)
				ordered_remove(&p.files, i)
			}
		}
	}
	channel_store_list_it(req.user[1])
}

channel_store_list_it :: proc(idx: int) {
	p := &store.plugins[idx]
	p.listed = true
	store_count_message()
	if p.art == "" do return
	ext := ascii_lower(filepath.ext(p.art), context.temp_allocator)
	is_pic := has_ext(p.art, ..IMG_EXTS)
	http_start_native(store_raw_url(&store.repos[p.repo], p.art), store_art_cache(idx, "thumb", ext), is_pic ? store_on_thumb : channel_store_on_shader, {store.gen, idx})
}

channel_store_on_shader :: proc(req: ^Http_Request) {
	if req.user[0] != store.gen || !req.ok do return
	p := &store.plugins[req.user[1]]
	thumb_shader_unload(&p.shader)
	p.shader = thumb_shader_load(req.path)
}

channel_store_status :: proc(p: ^Store_Plugin) -> string {
	switch p.state {
	case .Installing: return p.staged ? "Installing" : fmt.tprintf("Downloading %d/%d", min(p.done + 1, len(p.files)), len(p.files))
	case .Failed:     return "Failed"
	case .Installed:  return "Installed"
	case .Available:
	}
	ch := channel_by_folder(p.folder)
	if ch == nil do return ""
	if !channel_from_store(ch) do return "Installed (local)"
	if p.version != "" && p.version != ch.version do return ch.version != "" ? fmt.tprintf("Update (v%s)", ch.version) : "Update"
	return "Installed"
}

// ---------------------------------------------------------------------------
// Install / update / remove

channel_store_install :: proc(idx: int) {
	p := &store.plugins[idx]
	if ch := channel_by_folder(p.folder); ch != nil && !channel_from_store(ch) {
		set_status("APP/channels/%s wasn't installed from here, so it's left alone", ch.folder)
		sfx_back()
		return
	}
	store.armed = -1
	store_install(idx)
}

// Main loop: moves downloaded channels in, and starts the install a channel's Update button asked for.
channel_store_update :: proc() {
	if !channel_running() && !chan.preview && chan.start_req < 0 && !scene_fading() {
		for &p in store.plugins do if p.kind == .Channel && p.staged do channel_store_finish(&p)
	}
	if store.want == "" || store.pending > 0 || store.infos > 0 do return
	want := store.want
	store.want = ""
	defer delete(want)
	source := ""
	if ch := channel_by_folder(want); ch != nil do source = ch.source
	if i := strings.last_index_byte(source, '@'); i >= 0 do source = source[:i]
	row := -1 // in the list; the repo it came from wins over another one's channel of that name
	list := store_list(.Channel)
	for idx, i in list {
		p := &store.plugins[idx]
		if !eq_fold(p.folder, want) do continue
		from_source := eq_fold(store_repo_name(p.repo), source)
		if row < 0 || from_source do row = i
		if from_source do break
	}
	if row < 0 {
		set_status("Couldn't find %s in the plugin repos", want)
		sfx_back()
		return
	}
	store.sel[.Channel] = row
	channel_store_install(list[row])
}

channel_store_finish :: proc(p: ^Store_Plugin) {
	p.staged = false
	old := channel_by_folder(p.folder)
	if old != nil && !channel_from_store(old) { // put there by hand while this one downloaded
		p.state = .Available
		os.remove_all(store_stage_dir(p))
		set_status("APP/channels/%s wasn't installed from here, so it's left alone", p.folder)
		return
	}
	dest := path_join({chan.dir, p.folder})
	if !store_move_staged(p, dest) do return
	repo := &store.repos[p.repo]
	_ = os.write_entire_file(tjoin({dest, CHANNEL_MARKER}), transmute([]u8)fmt.tprintf("source = %s/%s@%s\nversion = %s\n", repo.owner, repo.name, repo.branch, p.version))
	p.state = .Installed
	set_status(old != nil ? "%s is up to date now" : "%s installed  ·  it's on CHANNELS now", p.name)
	plugin_logf("store: installed channel %s from %s/%s", p.folder, repo.owner, repo.name)
	chan.rescan_req = true
}

// A channel's Update button: opens GET CHANNELS, reloads the lists and downloads it again.
channel_store_update_req :: proc(ch: ^Channel) {
	if !online_enabled() {
		set_status("Turn on Online Mode (Settings) to update %s", ch.name)
		sfx_back()
		return
	}
	if !store_refresh() { // it says what it waits for
		sfx_back()
		return
	}
	store.want = strings.clone(ch.folder)
	set_status("Looking for %s...", ch.name)
	channel_preview_close(false)
	app.channels_page = 1
	sfx_click()
}

channel_store_can_remove :: proc(p: ^Store_Plugin) -> bool {
	return p.state != .Installing && channel_from_store(channel_by_folder(p.folder))
}

// X on an installed channel: the first press arms, the second deletes its folder (SAVE_DIR stays).
channel_store_remove_press :: proc(idx: int) {
	p := &store.plugins[idx]
	if !channel_store_can_remove(p) {
		sfx_back()
		return
	}
	if store.armed != idx {
		store.armed = idx
		set_status("Press X again to remove %s", p.name)
		sfx_click()
		return
	}
	store.armed = -1
	err := os.remove_all(channel_by_folder(p.folder).dir)
	p.state = .Available
	set_status(err == nil ? "%s removed" : "%s removed, but some files couldn't be deleted", p.name)
	plugin_logf("store: removed channel %s", p.folder)
	chan.rescan_req = true
	sfx_back()
}

// ---------------------------------------------------------------------------
// UI: a grid of channel tiles ending in Refresh, the focused one's details on the right

// Selection: 0 ..< channels = a channel, channels = the Refresh tile.
handle_channel_store_input :: proc() {
	list := store_list(.Channel)
	n := len(list) + 1
	sel := &store.sel[.Channel]
	sel^ = clamp(sel^, 0, n - 1)
	if nav_grid(sel, n, CHANNEL_STORE_COLS) do store.armed = -1
	if input.confirm {
		channel_store_activate(sel^)
	} else if input.action && sel^ < len(list) {
		channel_store_remove_press(list[sel^])
	}
}

channel_store_activate :: proc(i: int) {
	list := store_list(.Channel)
	if i >= len(list) {
		store_refresh()
		sfx_click()
		return
	}
	channel_store_install(list[i])
}

// The focused channel, nil on the Refresh tile.
channel_store_selected :: proc() -> ^Store_Plugin {
	list := store_list(.Channel)
	i := store.sel[.Channel]
	return i >= 0 && i < len(list) ? &store.plugins[list[i]] : nil
}

channel_store_action_label :: proc(p: ^Store_Plugin) -> string {
	st := channel_store_status(p)
	switch {
	case p.state == .Installing:           return st
	case strings.has_prefix(st, "Update"): return "Update"
	case st == "Installed":                return "Reinstall"
	}
	return "Install"
}

draw_channel_store :: proc(w, h: f32) {
	top := f32(HEADER_H + 28)
	draw_channels_tabs(top)
	grid_top := top + 40
	bottom := h - FOOTER_H - 20
	left_w := math.round(w * 0.6)
	area := rl.Rectangle{PAD, grid_top, left_w - PAD - 16, bottom - grid_top}

	list := store_list(.Channel)
	n := len(list) + 1
	sel := clamp(store.sel[.Channel], 0, n - 1)
	store.sel[.Channel] = sel

	gap: f32 = 22
	cell_w := (area.width - gap * f32(CHANNEL_STORE_COLS - 1)) / f32(CHANNEL_STORE_COLS)
	tile_h := cell_w * CHANNEL_ASPECT
	cell_h := tile_h + CHANNEL_STORE_TITLE
	row_h := cell_h + gap
	// keep the focused row in view
	row_y := f32(sel / CHANNEL_STORE_COLS) * row_h
	target := channel_store_scroll
	if row_y < target do target = row_y
	if row_y + cell_h + 10 > target + area.height do target = row_y + cell_h + 10 - area.height
	channel_store_scroll = smooth_to(channel_store_scroll, max(target, 0), 14)

	push_clip({0, area.y - 12, left_w, area.height + 12})
	for i in 0 ..< n {
		r := rl.Rectangle {
			area.x + f32(i % CHANNEL_STORE_COLS) * (cell_w + gap),
			area.y + f32(i / CHANNEL_STORE_COLS) * row_h - channel_store_scroll,
			cell_w,
			tile_h,
		}
		if r.y + cell_h < area.y - 12 || r.y > area.y + area.height do continue
		if mouse_over({r.x, r.y, r.width, cell_h}) {
			hover_enter(fmt.tprintf("store-chan-%d", i))
			if rl.IsMouseButtonPressed(.LEFT) {
				if i == sel {
					channel_store_activate(i)
					if i == len(list) do break // Refresh emptied store.plugins: `list` is stale
				} else {
					store.sel[.Channel] = i
					store.armed = -1
					sfx_click()
				}
			}
		}
		if i < len(list) do draw_channel_store_tile(&store.plugins[list[i]], r, i == sel)
		else do draw_channel_store_refresh(r, i == sel)
	}
	pop_clip()

	detail := rl.Rectangle{left_w + 8, grid_top, w - left_w - 8 - PAD, area.height}
	draw_channel_store_detail(detail, sel < len(list) ? list[sel] : -1)
}

// The channel's art, as the CHANNELS grid draws it.
draw_channel_store_art :: proc(p: ^Store_Plugin, r: rl.Rectangle) {
	ch := Channel{name = p.name, shader = p.shader, thumb = p.thumb, has_thumb = p.has_thumb}
	draw_channel_thumb(&ch, r, RADIUS)
}

draw_channel_store_tile :: proc(p: ^Store_Plugin, r: rl.Rectangle, hi: bool) {
	draw_soft_shadow(r, RADIUS, hi ? 1.3 : 0.8)
	draw_channel_store_art(p, r)
	if p.state == .Installing {
		t := clamp(store_progress(p), 0, 1)
		rl.DrawRectangleRounded(r, roundness(r, RADIUS), 8, with_alpha(COL_SHADE, 160))
		draw_t_center(fmt.tprintf("%d%%", int(t * 100)), r.x + r.width * 0.5, r.y + r.height * 0.5 - 14, 26, COL_TEXT)
		bar := rl.Rectangle{r.x + 16, r.y + r.height - 20, r.width - 32, 6}
		rl.DrawRectangleRounded(bar, 1, 6, with_alpha(COL_TINT, 40))
		if t > 0 do rl.DrawRectangleRounded({bar.x, bar.y, max(bar.height, bar.width * t), bar.height}, 1, 6, COL_STORE_OK)
	} else if store_is_installed(p) || p.state == .Installed {
		draw_store_badge(r.x + r.width - 20, r.y + 20, p)
	}
	rl.DrawRectangleRoundedLinesEx(r, roundness(r, RADIUS), 8, hi ? 2 : 1.5, with_alpha(rl.WHITE, hi ? 150 : 70))
	if hi do draw_focus_ring(r)

	st := channel_store_status(p)
	note := p.state == .Failed ? "Failed" : strings.has_prefix(st, "Update") ? "Update" : ""
	note_w := note != "" ? measure_t(note, 14) + 10 : 0
	draw_t_fit(p.name, r.x + 4, r.y + r.height + 9, r.width - 8 - note_w, 17, hi ? COL_TEXT : COL_MUTED, hi)
	if note != "" do draw_t_right(note, r.x + r.width - 4, r.y + r.height + 11, 14, COL_ACCENT)
}

draw_channel_store_refresh :: proc(r: rl.Rectangle, hi: bool) {
	rl.DrawRectangleRounded(r, roundness(r, RADIUS), 8, with_alpha(COL_TINT, 10))
	rl.DrawRectangleRoundedLinesEx(r, roundness(r, RADIUS), 8, 1.5, COL_FAINT)
	if hi do draw_focus_ring(r)
	loading := store.pending > 0 || store.infos > 0
	c := rl.Vector2{r.x + r.width * 0.5, r.y + r.height * 0.5}
	R := r.height * 0.16
	spin := loading ? f32(rl.GetTime()) * 300 : 0
	rl.DrawRing(c, R - 4, R, spin + 40, spin + 330, 32, hi ? COL_TEXT : COL_MUTED)
	draw_t_center(loading ? "Loading..." : "Refresh", c.x, r.y + r.height + 9, 17, hi ? COL_TEXT : COL_MUTED)
}

draw_channel_store_detail :: proc(r: rl.Rectangle, idx: int) {
	draw_panel(r, false, with_alpha(COL_PANEL_SOLID, 214))
	x := r.x + 28
	iw := r.width - 56
	y := r.y + 28

	if idx < 0 {
		draw_t("GET CHANNELS", x, y, 28, COL_TEXT)
		y += 46
		for line in wrap_text("Channels from the GitHub repos in public/pluginrepos.lua. Pick one to install it: it goes to APP/channels and shows up on CHANNELS right away.", 16, iw) {
			draw_t(line, x, y, 16, COL_TEXT)
			y += 24
		}
		draw_t_fit(store.message, x, y + 8, iw, 15, COL_MUTED, false)
		draw_store_repos(.Channel, x, y + 42, iw, r.y + r.height)
		return
	}

	p := &store.plugins[idx]
	ch := channel_by_folder(p.folder)
	can_remove := channel_store_can_remove(p)
	rows := can_remove ? 2 : 1
	actions_y := r.y + r.height - 24 - f32(rows) * (ACTION_ROW_H + 10) + 10

	banner_h := min(iw * CHANNEL_ASPECT, r.height * 0.34)
	banner := rl.Rectangle{x, r.y + 24, banner_h / CHANNEL_ASPECT, banner_h}
	banner.x = r.x + (r.width - banner.width) * 0.5
	draw_channel_store_art(p, banner)
	y = banner.y + banner.height + 18

	draw_t_fit(p.name, x, y, iw, 28, COL_TEXT, true)
	y += 38
	if by := byline(p.version, p.author); by != "" {
		draw_t_fit(by, x, y, iw, 15, COL_ACCENT, false)
		y += 28
	}
	// as much of the description as fits above the facts and the buttons
	for line in wrap_text(p.description, 16, iw) {
		if y + 24 > actions_y - 12 - 28 * 4 do break
		draw_t(line, x, y, 16, COL_TEXT)
		y += 24
	}
	y += 10
	facts := [4][2]string {
		{"Files", fmt.tprintf("%d, to APP/channels/%s", len(p.files), p.folder)},
		{"Installed", ch == nil ? "" : !channel_from_store(ch) ? "Yes, not from here" : ch.version != "" ? fmt.tprintf("v%s", ch.version) : "Yes"},
		{"Repo", store_repo_name(p.repo)},
		{"Error", p.state == .Failed ? p.err : ""},
	}
	for f in facts {
		if y + 24 > actions_y do break
		draw_kv(f[0], f[1], x, &y, iw, f[0] == "Error" ? COL_ACCENT : COL_TEXT)
	}

	ar := rl.Rectangle{x, actions_y, iw, ACTION_ROW_H}
	label := channel_store_action_label(p)
	desc := "Downloads the channel and adds it to CHANNELS"
	switch {
	case ch != nil && !channel_from_store(ch): desc = "Already in APP/channels, put there by hand: left alone"
	case !online_enabled():                    desc = "Needs Online Mode (Settings)"
	}
	if draw_action_row(ar, label, desc, true, p.state == .Installing ? "" : label) do channel_store_install(idx)
	if p.state == .Installing {
		t := clamp(store_progress(p), 0, 1)
		rl.DrawRectangleRounded({ar.x + 2, ar.y + ar.height - 6, (ar.width - 4) * t, 4}, 1, 6, COL_STORE_OK)
	}
	if can_remove {
		armed := store.armed == idx
		rm := fmt.tprintf("Deletes APP/channels/%s (its saved data stays)", p.folder)
		if draw_action_row({x, ar.y + ACTION_ROW_H + 10, iw, ACTION_ROW_H}, armed ? "Press X again to remove" : "Remove", rm, armed, "Remove", "X", armed ? COL_ACCENT : COL_TEXT) {
			channel_store_remove_press(idx)
		}
	}
}

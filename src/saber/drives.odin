package saber

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import rl "vendor:raylib"
import "platforms"
import "consoles"

// Drive scans run on a worker thread: spinning up a disc, listing folders, hashing ROMs
// and decoding cover art used to freeze the UI for a moment on every insert. The worker
// builds a fresh game list (scan_deferred skips GL and Lua); the main thread then uploads
// the art, runs the plugins and swaps the list in. A small glass card shows meanwhile.

Drive_Scan_Kind :: enum {
	Drive,
	Disc,
}

Drive_Scan :: struct {
	worker:     ^thread.Thread,
	games:      [dynamic]Game, // owned by the worker until done
	done:       bool,          // atomic
	running:    bool,
	pending:    bool,          // a change arrived mid-scan: scan again afterwards
	kind:       Drive_Scan_Kind,
	started:    f64,
	label_lock: sync.Mutex,
	label_buf:  [64]u8,
	label:      string, // drive being read; view into label_buf, under label_lock
	// card
	card_t:     f32,
	shown_at:   f64,
	card_kind:  Drive_Scan_Kind,
}

drive_scan: Drive_Scan

DRIVE_CARD_DELAY :: 0.2 // quick scans never show the card
DRIVE_CARD_MIN :: 0.6   // once shown, stays at least this long

drive_scan_start :: proc(kind: Drive_Scan_Kind) {
	if drive_scan.running {
		drive_scan.pending = true
		if kind == .Disc do drive_scan.kind = .Disc
		return
	}
	drive_scan.running = true
	drive_scan.pending = false
	drive_scan.kind = kind
	drive_scan.started = rl.GetTime()
	drive_scan_note("")
	sync.atomic_store(&drive_scan.done, false)
	drive_scan.games = make([dynamic]Game)
	drive_scan.worker = thread.create_and_start_with_data(&drive_scan, drive_scan_worker)
}

drive_scan_worker :: proc(data: rawptr) {
	s := (^Drive_Scan)(data)
	context = runtime.default_context()
	defer sync.atomic_store(&s.done, true)
	defer free_all(context.temp_allocator)
	scan_deferred = true
	scan_portable_drives(&s.games)
}

// Called by scan_portable_drives as it reaches each drive (any thread).
drive_scan_note :: proc(label: string) {
	sync.mutex_lock(&drive_scan.label_lock)
	defer sync.mutex_unlock(&drive_scan.label_lock)
	drive_scan.label = fmt.bprint(drive_scan.label_buf[:], label)
}

drive_scan_label :: proc() -> string {
	sync.mutex_lock(&drive_scan.label_lock)
	defer sync.mutex_unlock(&drive_scan.label_lock)
	return fmt.tprint(drive_scan.label)
}

// Main loop: picks up a finished scan.
drive_scan_update :: proc() {
	if !bios_art_ok do for g in app.drive_games do if g.bios_dir != "" {
		bios_art_ensure() // outside the frame's drawing; the startup scan doesn't come through here
		break
	}
	if !drive_scan.running || !sync.atomic_load(&drive_scan.done) do return
	thread_end(&drive_scan.worker)
	drive_scan.running = false

	// keep the focus on the same game if it is still there
	keep := ""
	if sel := app.selected_drive; sel >= 0 && sel < len(app.drive_games) do keep = fmt.tprint(app.drive_games[sel].root)
	old := app.drive_games
	app.drive_games = drive_scan.games
	drive_scan.games = nil
	for &g in app.drive_games do game_finish_scan(&g)
	group_discs(&app.drive_games) // after the plugins ran: they may name the discs

	// games still present keep their animation state; gone ones fade out as ghosts
	for &o in old {
		found := false
		for &g in app.drive_games {
			if g.root != o.root do continue
			g.anim_t, g.slot_x, g.has_slot = o.anim_t, o.slot_x, o.has_slot
			found = true
			break
		}
		if !found && app.screen == .Main && o.anim_t > 0.05 {
			append(&drive_ghosts, o) // keeps its textures until the fade ends
		} else {
			game_unload_art(&o)
		}
	}
	delete(old)

	clamp_selection(.Main)
	for g, i in app.drive_games {
		if keep != "" && g.root == keep {
			app.selected_drive = i
			break
		}
	}
	// a freshly inserted device: focus its first game
	if app.jump_mask != 0 {
		jumped := false
		for g, i in app.drive_games {
			if g.drive_letter >= 'A' && g.drive_letter <= 'Z' && app.jump_mask & (u32(1) << (g.drive_letter - 'A')) != 0 {
				app.selected_drive = i
				jumped = true
				break
			}
		}
		if jumped && app.screen != .Main && !dialog_visible() do go_screen(.Main)
		if jumped || !drive_scan.pending do app.jump_mask = 0
	}
	update_scan_message()
	plugins_discs_changed()
	set_status("Drives updated  ·  %d inserted", len(app.drive_games))

	if drive_scan.pending do drive_scan_start(drive_scan.kind)
}

drive_scan_shutdown :: proc() {
	if drive_scan.worker == nil do return
	thread_end(&drive_scan.worker)
	for &g in drive_scan.games do game_unload_art(&g)
	delete(drive_scan.games)
}

// Insertable drives in `mask` (USB sticks, SD cards, optical, external disks).
portable_drive_mask :: proc(mask: u32) -> u32 {
	out: u32
	for i in 0 ..< u32(26) {
		if mask & (1 << i) != 0 && is_insertable_drive(rune('A' + i)) do out |= 1 << i
	}
	return out
}

// Optical drives holding a disc, from the media watcher (never blocks).
disc_presence_mask :: proc() -> u32 {
	out: u32
	for i in 0 ..< u32(26) {
		if _, present, ok := media_volume(u8('A' + i)); ok && present do out |= 1 << i
	}
	return out
}

// ---------------------------------------------------------------------------
// Cards that vanish from the Home carousel after their device left

drive_ghosts: [dynamic]Game

drive_ghosts_clear :: proc() {
	for &g in drive_ghosts do game_unload_art(&g)
	clear(&drive_ghosts)
}

// Drawn by draw_main where the cards were; each shrinks, sinks and fades.
draw_drive_ghosts :: proc() {
	for i := len(drive_ghosts) - 1; i >= 0; i -= 1 {
		g := &drive_ghosts[i]
		g.anim_t -= rl.GetFrameTime() * 3
		if g.anim_t <= 0 {
			game_unload_art(g)
			ordered_remove(&drive_ghosts, i)
			continue
		}
		t := g.anim_t
		s := 0.75 + 0.25 * t
		r := g.last_rect
		cx, cy := r.x + r.width * 0.5, r.y + r.height * 0.5 + (1 - t) * 50
		draw_card(game_card(g), {cx - r.width * s * 0.5, cy - r.height * s * 0.5, r.width * s, r.height * s}, false, 18, t * t)
	}
}

// ---------------------------------------------------------------------------
// Drive card: "Reading Disc…" while scanning, "Disc Ejected" / "Drive Removed" on removal

DRIVE_NOTICE_SEC :: 2.0

Drive_Notice :: struct {
	at:        f64,
	kind:      Drive_Scan_Kind,
	label_buf: [64]u8,
	label:     string,
}

drive_notice: Drive_Notice

drive_notice_removed :: proc(kind: Drive_Scan_Kind, letters: u32) {
	letter: u8
	for i in 0 ..< u8(26) {
		if letters & (1 << i) != 0 {
			letter = 'A' + i
			break
		}
	}
	label := fmt.tprintf("%c:", letter)
	for g in app.drive_games {
		if g.drive_letter == letter && g.drive_label != "" {
			label = g.drive_label
			break
		}
	}
	drive_notice.at = rl.GetTime()
	drive_notice.kind = kind
	drive_notice.label = fmt.bprint(drive_notice.label_buf[:], label)
	sfx_back()
}

draw_drive_scan_card :: proc(w, h: f32) {
	now := rl.GetTime()
	notice := drive_notice.at > 0 && now - drive_notice.at < DRIVE_NOTICE_SEC
	reading := drive_scan.running && now - drive_scan.started >= DRIVE_CARD_DELAY
	if reading && drive_scan.card_t < 0.02 do drive_scan.shown_at = now
	if drive_scan.card_t > 0.02 && now - drive_scan.shown_at < DRIVE_CARD_MIN do reading = true
	if reading do drive_scan.card_kind = drive_scan.kind
	if !modal_fade(&drive_scan.card_t, notice || reading, 14) do return
	t := drive_scan.card_t
	r := toast_card(w, h, 380, 92, t, notice)
	if t < 0.5 do return

	icon := rl.Vector2{r.x + 52, r.y + r.height * 0.5}
	time := f32(now)
	tx := r.x + 100
	if notice {
		// a removal wins over a scan running behind it
		k := clamp(f32(now - drive_notice.at) / 0.7, 0, 1)
		e := 1 - (1 - k) * (1 - k) * (1 - k)
		disc := drive_notice.kind == .Disc
		if disc {
			draw_ejected_disc(icon, 30, time, e)
		} else {
			draw_unplugged_stick(icon, 30, e)
		}
		draw_t(disc ? "Disc Ejected" : "Drive Removed", tx, r.y + 22, 21, COL_TEXT)
		draw_t_fit(drive_notice.label, tx, r.y + 52, r.width - (tx - r.x) - 20, 15, COL_MUTED, false)
		return
	}

	disc := drive_scan.card_kind == .Disc
	if disc {
		draw_spinning_disc(icon, 30, time)
	} else {
		draw_usb_stick(icon, 30, time)
	}
	dots := "..."
	title := disc ? "Reading Disc" : "Reading Drive"
	draw_t(fmt.tprintf("%s%s", title, dots[:int(time * 3) % 4]), tx, r.y + 22, 21, COL_TEXT)
	label := drive_scan_label()
	if label == "" do label = disc ? "Spinning up…" : "Looking for games…"
	draw_t_fit(label, tx, r.y + 52, r.width - (tx - r.x) - 20, 15, COL_MUTED, false)
}

// The disc rises out of the tray (e: 0 -> 1) under an eject symbol.
draw_ejected_disc :: proc(c: rl.Vector2, radius, time, e: f32) {
	draw_spinning_disc({c.x - 4, c.y + 8 - e * 14}, radius * (1 - 0.15 * e), time * 0.08)
	// tray slot the disc came out of
	rl.DrawRectangleRounded({c.x - radius - 6, c.y + radius - 2, radius * 2 + 4, 6}, 1, 6, rl.Color{0, 0, 0, 110})
	// eject badge
	b := rl.Vector2{c.x + radius * 0.75, c.y + radius * 0.55}
	rl.DrawCircleV(b, 11, COL_WARN)
	rl.DrawTriangle({b.x - 6, b.y + 1}, {b.x + 6, b.y + 1}, {b.x, b.y - 6}, rl.WHITE)
	rl.DrawRectangle(i32(b.x - 6), i32(b.y + 3), 12, 3, rl.WHITE)
}

// The stick slides out of its port (e: 0 -> 1).
draw_unplugged_stick :: proc(c: rl.Vector2, size, e: f32) {
	port := rl.Rectangle{c.x + size * 0.75, c.y - size * 0.45, size * 0.3, size * 0.9}
	rl.DrawRectangleRounded(port, 0.3, 6, rl.Color{0, 0, 0, 90})
	rl.DrawRectangleRoundedLinesEx(port, 0.3, 6, 1.5, with_alpha(COL_TEXT, 90))
	sx := c.x - e * size * 0.35
	body := rl.Rectangle{sx - size * 0.7, c.y - size * 0.38, size * 1.0, size * 0.76}
	plug := rl.Rectangle{body.x + body.width, c.y - size * 0.27, size * 0.42, size * 0.54}
	rl.DrawRectangleRounded(plug, 0.15, 4, rl.Color{200, 206, 218, 255})
	rl.DrawRectangleRounded(body, 0.4, 8, COL_ACCENT)
	rl.DrawRectangleRounded({body.x + 3, body.y + 3, body.width - 6, body.height * 0.4}, 0.5, 8, rl.Color{255, 255, 255, 60})
	rl.DrawCircleV({body.x + size * 0.22, c.y}, 3, rl.Color{0, 0, 0, 90}) // LED off
	// a little spark where it came loose
	if e < 0.9 {
		a := u8(220 * (1 - e))
		px := port.x - 2
		rl.DrawLineEx({px, c.y - 10}, {px - 6, c.y - 16}, 2, with_alpha(COL_WARN, a))
		rl.DrawLineEx({px, c.y + 10}, {px - 6, c.y + 16}, 2, with_alpha(COL_WARN, a))
	}
}

// A CD: silver face, a rainbow sheen that turns with the disc, the hub and a laser glint.
draw_spinning_disc :: proc(c: rl.Vector2, radius, time: f32) {
	spin := time * 420
	rl.DrawCircleV({c.x, c.y + 3}, radius, rl.Color{0, 0, 0, 60})
	rl.DrawCircleV(c, radius, rl.Color{206, 212, 224, 255})
	// two opposing rainbow fans of thin sectors
	steps :: 14
	for side in 0 ..< 2 {
		base := spin + f32(side) * 180
		for i in 0 ..< steps {
			hue := f32(i) / f32(steps) * 300 + time * 40
			col := rl.ColorFromHSV(math.mod(hue, 360), 0.55, 1)
			a0 := base + f32(i) * 5
			rl.DrawCircleSector(c, radius - 1, a0, a0 + 5.5, 4, with_alpha(col, 120))
		}
	}
	// soft white highlight that stays put while the disc turns under it
	rl.DrawCircleSector(c, radius - 1, -130, -100, 8, rl.Color{255, 255, 255, 90})
	rl.DrawRing(c, radius - 1.5, radius, 0, 360, 48, rl.Color{255, 255, 255, 140})
	// printed label arc, so the spin reads clearly
	rl.DrawRing(c, radius * 0.48, radius * 0.56, spin, spin + 70, 12, with_alpha(COL_ACCENT, 200))
	// hub
	rl.DrawCircleV(c, radius * 0.34, rl.Color{232, 236, 244, 255})
	rl.DrawRing(c, radius * 0.30, radius * 0.34, 0, 360, 32, rl.Color{160, 168, 184, 255})
	rl.DrawCircleV(c, radius * 0.14, COL_BG)
	// laser glint sweeping across the tracks
	lr := radius * (0.45 + 0.45 * (0.5 + 0.5 * math.sin(time * 2.3)))
	gp := rl.Vector2{c.x + lr * 0.7, c.y + lr * 0.7}
	rl.DrawCircleV(gp, 5, with_alpha(COL_WARN, 60))
	rl.DrawCircleV(gp, 2.2, rl.Color{255, 240, 245, 255})
}

// A USB stick with a blinking LED and data dots streaming out of its plug.
draw_usb_stick :: proc(c: rl.Vector2, size, time: f32) {
	body := rl.Rectangle{c.x - size * 1.1, c.y - size * 0.42, size * 1.3, size * 0.84}
	plug := rl.Rectangle{body.x + body.width, c.y - size * 0.3, size * 0.5, size * 0.6}
	rl.DrawRectangleRounded({body.x, body.y + 3, body.width, body.height}, 0.4, 8, rl.Color{0, 0, 0, 60})
	rl.DrawRectangleRounded(plug, 0.15, 4, rl.Color{200, 206, 218, 255})
	rl.DrawRectangle(i32(plug.x + plug.width * 0.25), i32(c.y - size * 0.14), i32(size * 0.1), i32(size * 0.1), rl.Color{120, 128, 144, 255})
	rl.DrawRectangle(i32(plug.x + plug.width * 0.6), i32(c.y - size * 0.14), i32(size * 0.1), i32(size * 0.1), rl.Color{120, 128, 144, 255})
	rl.DrawRectangleRounded(body, 0.4, 8, with_alpha(COL_ACCENT, 255))
	rl.DrawRectangleRounded({body.x + 3, body.y + 3, body.width - 6, body.height * 0.4}, 0.5, 8, rl.Color{255, 255, 255, 60})
	// LED: blinks irregularly, like real activity
	on := math.sin(time * 17) + math.sin(time * 7.3) > 0.2
	led := rl.Vector2{body.x + size * 0.22, c.y}
	if on {
		rl.DrawCircleV(led, 6, with_alpha(COL_WARN, 70))
		rl.DrawCircleV(led, 3, rl.Color{255, 236, 240, 255})
	} else {
		rl.DrawCircleV(led, 3, rl.Color{0, 0, 0, 90})
	}
	// data dots leaving the plug
	for i in 0 ..< 3 {
		k := math.mod(time * 1.4 + f32(i) / 3, 1)
		x := plug.x + plug.width + 4 + k * size * 0.5
		rl.DrawCircleV({x, c.y}, 2.6, with_alpha(COL_TEXT, u8(230 * (1 - k))))
	}
}

// ======== drive_ignore ========

// Settings > Ignored drives: fixed (hard) drives besides the system drive that the game scan skips.

Drive_Entry :: struct {
	letter: rune,
	label:  string,
}

drives_menu: struct {
	open:    bool,
	sel:     int,
	t:       f32,
	changed: bool,
	list:    [dynamic]Drive_Entry,
}

// Read by the drive-scan worker too; a u32 store is atomic enough for a skip flag.
drive_ignored :: proc(letter: rune) -> bool {
	if letter < 'A' || letter > 'Z' do return false
	return app.settings.ignore_drives & (1 << u32(letter - 'A')) != 0
}

// "DE" / "D, E" (temp)
drive_letters :: proc(mask: u32, sep := "") -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< u32(26) {
		if mask & (1 << i) == 0 do continue
		if strings.builder_len(b) > 0 do strings.write_string(&b, sep)
		strings.write_rune(&b, rune('A' + i))
	}
	return strings.to_string(b)
}

drives_menu_clear :: proc() {
	for d in drives_menu.list do delete(d.label)
	clear(&drives_menu.list)
}

drives_menu_open :: proc() {
	drives_menu_clear()
	mask := platforms.current_drive_mask()
	for i in 0 ..< u32(26) {
		letter := rune('A' + i)
		if mask & (1 << i) == 0 || platforms.is_system_drive(letter) || platforms.drive_type(letter) != DRIVE_FIXED do continue
		append(&drives_menu.list, Drive_Entry{letter, strings.clone(platforms.volume_label(letter))})
	}
	// keep ignored drives that are unplugged right now, so they can still be un-ignored
	for i in 0 ..< u32(26) {
		if app.settings.ignore_drives & (1 << i) != 0 && mask & (1 << i) == 0 {
			append(&drives_menu.list, Drive_Entry{rune('A' + i), strings.clone("(not connected)")})
		}
	}
	drives_menu.open = true
	drives_menu.sel = 0
	drives_menu.t = 0
	drives_menu.changed = false
	app.settings_focus = int(Settings_Row.Ignored_Drives)
	sfx_click()
}

drives_menu_close :: proc() {
	drives_menu.open = false
	sfx_back()
	if !drives_menu.changed do return
	save_settings()
	app.portable_mask = portable_drive_mask(app.drive_mask)
	drive_scan_start(.Drive)
	set_status("Ignored drives changed, rescanning…")
}

drives_menu_toggle :: proc(i: int) {
	if i < 0 || i >= len(drives_menu.list) do return
	app.settings.ignore_drives ~= 1 << u32(drives_menu.list[i].letter - 'A')
	drives_menu.changed = true
	sfx_click()
}

drives_menu_input :: proc() {
	toggle, close := check_modal_input(&drives_menu.sel, len(drives_menu.list))
	if close do drives_menu_close()
	else if toggle do drives_menu_toggle(drives_menu.sel)
}

drives_menu_draw :: proc(w, h: f32) {
	if !modal_fade(&drives_menu.t, drives_menu.open, 18) do return
	rows := make([]Check_Row, len(drives_menu.list), context.temp_allocator)
	for d, i in drives_menu.list do rows[i] = {fmt.tprintf("%c:  %s", d.letter, d.label), drive_ignored(d.letter), false}
	toggle, close := draw_check_modal("igdrive", "Ignored drives", "Checked drives are not scanned for games. The system drive is always skipped.",
		"No other hard drives found.", rows, &drives_menu.sel, drives_menu.t, drives_menu.open, w, h)
	if toggle >= 0 do drives_menu_toggle(toggle)
	if close do drives_menu_close()
}

// ======== fileexplorer ========

// File explorer: a controller-friendly browser for an inserted drive, opened from a drive
// card's actions menu ("Browse Files"). A opens folders / previews files, B goes up a level
// (closes at the drive root), Y adds a picture to Saber's backgrounds (bkg) or a sound to its
// music (bgm). Pictures open in a full-screen viewer (Left / Right flip through the folder),
// sounds play in place of the menu music until stopped.

EFileType :: enum {
	Directory,
	File_Sound,
	File_Video,
	File_Image,
	File_Rom,
	File_Other,
}

Explorer_Entry :: struct {
	name: string, // heap
	type: EFileType,
	size: i64,
	thumb: Thumb_State,
	tex:   rl.Texture2D, // .Ready
	channel: bool, // a folder holding channel.lua: Y installs it as a channel
}

Thumb_State :: enum u8 {
	None,
	Queued,
	Ready,
	Failed,
}

File_Explorer :: struct {
	open:      bool,
	t:         f32,
	letter:    u8, // the drive being browsed; closes when it goes away
	root:      string, // heap, "F:\"
	dir:       string, // heap, current folder
	label_buf: [128]u8,
	label:     string,
	entries:   [dynamic]Explorer_Entry,
	sel:       int,
	scroll:    int,
	err:       string, // listing failed (static text)
	follow:    bool, // keep the selection in view (pad / keys moved it)
	// sound preview
	music:     rl.Music,
	has_music: bool,
	music_idx: int,
	// picture viewer
	viewing:   bool,
	view_t:    f32,
	view_idx:  int,
	view_tex:  rl.Texture2D,
	has_tex:   bool,
	// channel install: a second Y confirms a channel without info.toml
	chan_confirm: int,
}

explorer: File_Explorer

EXPLORER_SKIP :: []string{"$RECYCLE.BIN", "System Volume Information"}

explorer_type :: proc(name: string) -> EFileType {
	switch {
	case has_ext(name, ..MUS_EXTS):   return .File_Sound
	case has_ext(name, ..IMG_EXTS):   return .File_Image
	case has_ext(name, ..VIDEO_EXTS): return .File_Video
	case has_ext(name, ".cue", ".gdi", ".iso", ".chd", ".m3u", ".ecm"): return .File_Rom
	}
	if _, ok := consoles.rom_platform(ext_lower(name)); ok do return .File_Rom
	return .File_Other
}

// ---------------------------------------------------------------------------
// Open / close / navigation

explorer_open :: proc(g: ^Game) {
	if g.drive_letter < 'A' || g.drive_letter > 'Z' do return
	explorer_free()
	explorer.letter = g.drive_letter
	explorer.root = fmt.aprintf("%c:\\", g.drive_letter)
	explorer.label = fmt.bprint(explorer.label_buf[:], g.drive_label != "" ? g.drive_label : fmt.tprintf("Drive %c", g.drive_letter))
	explorer_cd(explorer.root, "")
	explorer.open = true
	sfx_click()
}

explorer_close :: proc() {
	explorer_stop_sound()
	explorer_view_close()
	explorer.open = false
	sfx_back()
}

explorer_free :: proc() {
	explorer_stop_sound()
	explorer_unload_tex()
	explorer.viewing = false
	thumbs_reset()
	for e in explorer.entries do delete(e.name)
	clear(&explorer.entries)
	delete(explorer.root)
	delete(explorer.dir)
	explorer.root, explorer.dir = "", ""
}

explorer_shutdown :: proc() {
	explorer_free()
	thumbs_shutdown()
	delete(explorer.entries)
}

// Lists `dir`; focuses the entry named `focus` (coming back up from it).
explorer_cd :: proc(dir: string, focus: string) {
	new_dir := strings.clone(dir)
	delete(explorer.dir)
	explorer.dir = new_dir
	thumbs_reset()
	for e in explorer.entries do delete(e.name)
	clear(&explorer.entries)
	explorer.sel, explorer.scroll = 0, 0
	explorer.follow = true
	explorer.err = ""
	explorer.chan_confirm = -1

	fis, ok := list_dir(explorer.dir)
	if !ok {
		explorer.err = "Couldn't read this folder"
		return
	}
	outer: for fi in fis {
		for s in EXPLORER_SKIP do if eq_fold(fi.name, s) do continue outer
		type := fi.type == .Directory ? EFileType.Directory : explorer_type(fi.name)
		is_chan := type == .Directory && os.exists(tjoin({fi.fullpath, "channel.lua"}))
		append(&explorer.entries, Explorer_Entry{name = strings.clone(fi.name), type = type, size = fi.size, channel = is_chan})
	}
	slice.sort_by(explorer.entries[:], proc(a, b: Explorer_Entry) -> bool {
		da, db := a.type == .Directory, b.type == .Directory
		if da != db do return da
		return ascii_lower(a.name, context.temp_allocator) < ascii_lower(b.name, context.temp_allocator)
	})
	// first row of every subfolder: back up one level
	if !explorer_at_root() do inject_at(&explorer.entries, 0, Explorer_Entry{name = strings.clone(".."), type = .Directory})
	for e, i in explorer.entries do if e.name == focus do explorer.sel = i
}

explorer_at_root :: proc() -> bool {
	return len(explorer.dir) <= len(explorer.root)
}

explorer_up :: proc() {
	if explorer_at_root() {
		explorer_close()
		return
	}
	// copies: base / dir are views into explorer.dir, which explorer_cd frees
	trimmed := strings.trim_right(explorer.dir, "\\/")
	child := strings.clone(filepath.base(trimmed), context.temp_allocator)
	parent := strings.clone(filepath.dir(trimmed), context.temp_allocator)
	if len(parent) < len(explorer.root) do parent = explorer.root
	explorer_cd(parent, child)
	sfx_back()
}

explorer_path :: proc(i: int) -> string {
	return tjoin({explorer.dir, explorer.entries[i].name})
}

explorer_drive_present :: proc() -> bool {
	for g in app.drive_games do if g.drive_letter == explorer.letter do return true
	return false
}

// ---------------------------------------------------------------------------
// Actions

explorer_activate :: proc(i: int) {
	if i < 0 || i >= len(explorer.entries) do return
	e := explorer.entries[i]
	switch e.type {
	case .Directory:
		if e.name == ".." {
			explorer_up()
			return
		}
		explorer_cd(explorer_path(i), "")
		sfx_click()
	case .File_Sound:
		if explorer.has_music && explorer.music_idx == i {
			explorer_stop_sound()
			sfx_back()
		} else {
			explorer_play_sound(i)
		}
	case .File_Image: explorer_view(i)
	case .File_Video, .File_Rom, .File_Other:
		set_status("%s  ·  nothing to preview", e.name)
		sfx_back()
	}
}

explorer_play_sound :: proc(i: int) {
	explorer_stop_sound()
	path := explorer_path(i)
	platforms.crash_note("explorer: loading sound %s", path)
	if !music_load(&explorer.music, &explorer.has_music, path) {
		set_status("Couldn't play %s", explorer.entries[i].name)
		sfx_back()
		return
	}
	explorer.music_idx = i
	theme_pause_for_game()
	rl.PlayMusicStream(explorer.music)
}

explorer_stop_sound :: proc() {
	if !explorer.has_music do return
	platforms.crash_note("explorer: stopping sound preview")
	music_unload(&explorer.music, &explorer.has_music)
	platforms.crash_note("explorer: resuming menu music")
	theme_resume_after_game()
	platforms.crash_note("explorer: sound preview stopped")
}

// Copies a picture into Saber's backgrounds or a sound into its music.
explorer_add :: proc(i: int) {
	if i < 0 || i >= len(explorer.entries) do return
	e := explorer.entries[i]
	dir, what: string
	#partial switch e.type {
	case .File_Image: dir, what = theme.bkg_dir, "background"
	case .File_Sound: dir, what = theme.bgm_dir, "music"
	case:
		sfx_back()
		return
	}
	dst := tjoin({dir, e.name})
	if os.exists(dst) {
		set_status("%s is already in Saber's %s", e.name, what)
		sfx_back()
		return
	}
	os.make_directory_all(dir)
	if os.copy_file(dst, explorer_path(i)) != nil {
		os.remove(dst)
		set_status("Couldn't copy %s  ·  is APP writable?", e.name)
		sfx_back()
		return
	}
	refresh_media_lists()
	set_status("Added %s to Saber's %s  ·  choose it in Settings", e.name, what)
	sfx_click()
}

// The folder that Y installs as a channel for row i: a channel folder row, or the current
// folder when row i is its channel.lua. "" = none.
explorer_channel_src :: proc(i: int) -> string {
	if i < 0 || i >= len(explorer.entries) do return ""
	e := explorer.entries[i]
	if e.channel do return explorer_path(i)
	if e.type != .Directory && eq_fold(e.name, "channel.lua") && !explorer_at_root() do return strings.trim_right(explorer.dir, "\\/")
	return ""
}

// Installs the channel folder for row i into APP/channels/<folder>/.
explorer_install_channel :: proc(i: int) {
	src := explorer_channel_src(i)
	if src == "" do return
	name := strings.clone(filepath.base(src), context.temp_allocator)
	if name == "" || name == "." || name == ".." {
		set_status("This folder can't be installed as a channel")
		sfx_back()
		return
	}
	if chan.dir == "" do channels_scan()
	dst := tjoin({chan.dir, name})
	if os.exists(dst) {
		set_status("A channel named %s is already installed", name)
		sfx_back()
		return
	}
	no_info := !os.exists(tjoin({src, "info.toml"}))
	if no_info && explorer.chan_confirm != i {
		explorer.chan_confirm = i
		set_status("%s has no info.toml (no name / description)  ·  press Y again to install anyway", name)
		sfx_back()
		return
	}
	explorer.chan_confirm = -1
	part := tjoin({chan.dir, ".explorer_stage", name})
	os.remove_all(part)
	if !copy_tree(src, part) || os.rename(part, dst) != nil {
		os.remove_all(part)
		set_status("Couldn't install %s  ·  is APP writable?", name)
		sfx_back()
		return
	}
	os.remove(tjoin({chan.dir, ".explorer_stage"}))
	chan.rescan_req = true
	set_status("Installed channel %s%s", name, no_info ? "  ·  no info.toml" : "")
	sfx_click()
}

explorer_can_add :: proc(i: int) -> bool {
	return i >= 0 && i < len(explorer.entries) && (explorer.entries[i].type == .File_Image || explorer.entries[i].type == .File_Sound)
}

// ---------------------------------------------------------------------------
// Picture viewer

explorer_unload_tex :: proc() {
	unload_tex(&explorer.view_tex, &explorer.has_tex)
}

explorer_view :: proc(i: int) {
	explorer_unload_tex()
	explorer.view_tex, explorer.has_tex = load_texture_smooth(explorer_path(i), 2560)
	explorer.view_idx = i
	explorer.sel = i
	if !explorer.viewing do explorer.view_t = 0
	explorer.viewing = true
	if !explorer.has_tex do set_status("Couldn't open %s", explorer.entries[i].name)
	sfx_click()
}

explorer_view_close :: proc() {
	explorer.viewing = false
	explorer_unload_tex()
}

// Next / previous picture in the folder.
explorer_view_step :: proc(delta: int) {
	n := len(explorer.entries)
	for k in 1 ..< n {
		j := cycle(explorer.view_idx, delta * k, n)
		if explorer.entries[j].type == .File_Image {
			explorer_view(j)
			return
		}
	}
}

// ---------------------------------------------------------------------------
// Input

explorer_rows_visible: int = 8 // set by the draw pass

explorer_input :: proc() {
	if !explorer_drive_present() {
		explorer_free()
		explorer.open = false // the drive was pulled
		return
	}
	if explorer.viewing {
		switch {
		case input.left:   explorer_view_step(-1)
		case input.right:  explorer_view_step(1)
		case input.extra:  explorer_add(explorer.view_idx)
		case input.cancel, input.confirm:
			explorer_view_close()
			sfx_back()
		case input.action, input.power: explorer_close()
		}
		return
	}
	n := len(explorer.entries)
	if n > 0 {
		page := max(explorer_rows_visible - 1, 1)
		step := 0
		if input.up do step = -1
		if input.down do step = 1
		if input.left do step = -page
		if input.right do step = page
		if step != 0 {
			if abs(step) == 1 {
				explorer.sel = cycle(explorer.sel, step, n)
			} else {
				explorer.sel = clamp(explorer.sel + step, 0, n - 1)
			}
			explorer.follow = true
			sfx_click()
		}
		if wheel := rl.GetMouseWheelMove(); wheel != 0 {
			explorer.scroll = clamp(explorer.scroll - int(wheel) * 3, 0, max(n - explorer_rows_visible, 0))
		}
	}
	switch {
	case input.cancel: explorer_up()
	case input.action, input.power: explorer_close()
	case input.confirm: explorer_activate(explorer.sel)
	case input.extra:
		if explorer_channel_src(explorer.sel) != "" {
			explorer_install_channel(explorer.sel)
		} else if explorer_can_add(explorer.sel) {
			explorer_add(explorer.sel)
		}
	}
}

explorer_hints :: proc(w, h: f32) {
	if explorer.viewing {
		draw_hints(w, h, []Hint{{"LEFT / RIGHT", "Pictures"}, {"Y", "Add to Backgrounds"}, {"B", "Back"}})
		return
	}
	a := "Open"
	if explorer.sel >= 0 && explorer.sel < len(explorer.entries) {
		#partial switch explorer.entries[explorer.sel].type {
		case .File_Image: a = "View"
		case .File_Sound: a = explorer.has_music && explorer.music_idx == explorer.sel ? "Stop" : "Play"
		}
	}
	hints := make([dynamic]Hint, context.temp_allocator)
	append(&hints, Hint{"A", a})
	if explorer_channel_src(explorer.sel) != "" {
		append(&hints, Hint{"Y", "Install Channel"})
	} else if explorer_can_add(explorer.sel) {
		append(&hints, Hint{"Y", explorer.entries[explorer.sel].type == .File_Image ? "Add to Backgrounds" : "Add to Music"})
	}
	append(&hints, Hint{"B", explorer_at_root() ? "Close" : "Up"})
	append(&hints, Hint{"X", "Close"})
	draw_hints(w, h, hints[:])
}

// ---------------------------------------------------------------------------
// Drawing

draw_file_explorer :: proc(w, h: f32) {
	if explorer.has_music do rl.UpdateMusicStream(explorer.music)
	if !modal_fade(&explorer.t, explorer.open) do return
	t := explorer.t
	interactive := explorer.open && !explorer.viewing

	thumbs_collect()
	ROW_H :: 56
	GAP :: 6
	HEAD :: 112
	// dims only the page: the header and the footer (hints, status) stay readable
	page := rl.Rectangle{0, HEADER_H, w, h - HEADER_H - FOOTER_H}
	r := modal_panel(page, min(f32(1000), w - 48), min(page.height - 32, f32(760)), t)
	if t < 0.5 do return

	// header: drive icon, label, current path
	draw_usb_stick({r.x + 56, r.y + 54}, 26, 0)
	draw_t_fit(fmt.tprintf("Browse  ·  %s", explorer.label), r.x + 102, r.y + 26, r.width - 330, 28, COL_TEXT, true)
	draw_t_fit(explorer.dir, r.x + 102, r.y + 64, r.width - 330, 15, COL_MUTED, true)
	if explorer.has_music && explorer.music_idx < len(explorer.entries) {
		draw_t_right(fmt.tprintf("Playing  %s", explorer.entries[explorer.music_idx].name), r.x + r.width - 30, r.y + 42, 15, COL_ACCENT)
	}
	rl.DrawRectangle(i32(r.x + 24), i32(r.y + HEAD - 14), i32(r.width - 48), 1, COL_FAINT)

	if interactive && rl.IsMouseButtonPressed(.RIGHT) do explorer_up()
	list := rl.Rectangle{r.x + 24, r.y + HEAD, r.width - 48, r.height - HEAD - 22}
	n := len(explorer.entries)
	if explorer.err != "" || n == 0 {
		draw_t_center(explorer.err != "" ? explorer.err : "This folder is empty", r.x + r.width * 0.5, list.y + 60, 18, COL_MUTED)
		return
	}
	visible := max(1, int((list.height + GAP) / (ROW_H + GAP)))
	explorer_rows_visible = visible
	explorer.sel = clamp(explorer.sel, 0, n - 1)
	if explorer.follow {
		explorer.follow = false
		scroll_follow(&explorer.scroll, explorer.sel, visible, n)
	}
	explorer.scroll = clamp(explorer.scroll, 0, max(n - visible, 0))

	clicked := -1
	for i in explorer.scroll ..< min(n, explorer.scroll + visible) {
		e := explorer.entries[i]
		br := rl.Rectangle{list.x, list.y + f32(i - explorer.scroll) * (ROW_H + GAP), list.width - (n > visible ? 14 : 0), ROW_H}
		if interactive && list_row_mouse("explorer", i, br, &explorer.sel) do clicked = i
		focused := i == explorer.sel
		if focused {
			rl.DrawRectangleRounded(br, 0.3, 8, COL_ACCENT_SOFT)
			rl.DrawRectangleRoundedLinesEx(br, 0.3, 8, 2, COL_ACCENT)
		}
		playing := explorer.has_music && explorer.music_idx == i
		if e.thumb == .None && (e.type == .File_Image || e.type == .File_Video) do thumbs_request(i)
		if e.thumb == .Ready {
			draw_thumb(e.tex, {br.x + 6, br.y + 6, 50, ROW_H - 12})
		} else if e.name != ".." {
			if e.channel {
				draw_channel_icon({br.x + 31, br.y + ROW_H * 0.5}, focused)
			} else {
				draw_file_icon(e.type, {br.x + 31, br.y + ROW_H * 0.5}, playing)
			}
		}
		size_w: f32 = 0
		if e.type != .Directory {
			sz := fmt_bytes(e.size)
			size_w = measure_t(sz, 15) + 20
			draw_t_right(sz, br.x + br.width - 18, br.y + 19, 15, COL_MUTED)
		}
		if e.name == ".." {
			draw_up_icon({br.x + 31, br.y + ROW_H * 0.5}, focused)
			draw_t("Up one folder", br.x + 68, br.y + 17, 19, COL_TEXT)
			continue
		}
		if e.channel {
			tag := "Channel"
			size_w = measure_t(tag, 15) + 20
			draw_t_right(tag, br.x + br.width - 18, br.y + 19, 15, COL_ACCENT)
		}
		draw_t_fit(e.name, br.x + 68, br.y + 17, br.width - 68 - size_w - 18, 19, playing ? COL_ACCENT : COL_TEXT, focused)
	}
	draw_scrollbar({list.x + list.width - 5, list.y, 5, f32(visible) * (ROW_H + GAP) - GAP}, f32(explorer.scroll), visible, n, with_alpha(COL_ACCENT, 200))
	if clicked >= 0 do explorer_activate(clicked)

	draw_explorer_viewer(w, h)
}

draw_explorer_viewer :: proc(w, h: f32) {
	explorer.view_t = smooth_to(explorer.view_t, explorer.viewing ? 1 : 0, 14)
	if !explorer.viewing do return
	t := explorer.view_t
	rl.DrawRectangle(0, 0, i32(w), i32(h - FOOTER_H), {0, 0, 0, u8(235 * t)})
	area := rl.Rectangle{PAD, 70, w - PAD * 2, h - 70 - FOOTER_H - 16}
	if explorer.has_tex {
		tw, th := f32(explorer.view_tex.width), f32(explorer.view_tex.height)
		sc := min(area.width / tw, area.height / th)
		dw, dh := tw * sc, th * sc
		rl.DrawTexturePro(explorer.view_tex, {0, 0, tw, th}, {area.x + (area.width - dw) * 0.5, area.y + (area.height - dh) * 0.5, dw, dh}, {}, 0, with_alpha(rl.WHITE, u8(255 * t)))
		draw_t_right(fmt.tprintf("%d × %d", explorer.view_tex.width, explorer.view_tex.height), w - PAD, 26, 16, COL_MUTED)
	} else {
		draw_t_center("Couldn't open this picture", w * 0.5, h * 0.5 - 10, 20, COL_MUTED)
	}
	if explorer.view_idx < len(explorer.entries) do draw_t_fit(explorer.entries[explorer.view_idx].name, PAD, 24, w * 0.6, 22, rl.WHITE, true)
	if rl.IsMouseButtonPressed(.LEFT) || rl.IsMouseButtonPressed(.RIGHT) {
		explorer_view_close()
		sfx_back()
	}
}

// A channel folder: a small TV tile (antenna + play glyph) in the accent colour.
draw_channel_icon :: proc(c: rl.Vector2, active: bool) {
	col := active ? COL_ACCENT : with_alpha(COL_ACCENT, 200)
	rl.DrawLineEx({c.x - 6, c.y - 15}, {c.x, c.y - 8}, 2, col)
	rl.DrawLineEx({c.x + 6, c.y - 15}, {c.x, c.y - 8}, 2, col)
	tv := rl.Rectangle{c.x - 15, c.y - 8, 30, 19}
	rl.DrawRectangleRounded(tv, 0.3, 6, with_alpha(COL_ACCENT, 60))
	rl.DrawRectangleRoundedLinesEx(tv, 0.3, 6, 2, col)
	rl.DrawTriangle({c.x - 4, c.y - 3}, {c.x - 4, c.y + 7}, {c.x + 5, c.y + 2}, col)
}

draw_file_icon :: proc(type: EFileType, c: rl.Vector2, active: bool) {
	col := active ? COL_ACCENT : COL_MUTED
	switch type {
	case .Directory:
		fc := rl.Color{232, 192, 76, 255}
		rl.DrawRectangleRounded({c.x - 14, c.y - 11, 12, 6}, 0.5, 4, fc)
		rl.DrawRectangleRounded({c.x - 14, c.y - 8, 28, 19}, 0.2, 4, fc)
	case .File_Sound:
		rl.DrawCircleV({c.x - 5, c.y + 7}, 5, col)
		rl.DrawRectangleV({c.x - 1, c.y - 11}, {3, 18}, col)
		rl.DrawTriangle({c.x + 2, c.y - 11}, {c.x + 2, c.y - 4}, {c.x + 10, c.y - 7}, col)
	case .File_Image:
		rl.DrawRectangleRoundedLinesEx({c.x - 14, c.y - 11, 28, 22}, 0.2, 4, 2, col)
		rl.DrawTriangle({c.x - 10, c.y + 8}, {c.x + 2, c.y + 8}, {c.x - 4, c.y - 2}, col)
		rl.DrawTriangle({c.x - 1, c.y + 8}, {c.x + 10, c.y + 8}, {c.x + 5, c.y + 1}, col)
		rl.DrawCircleV({c.x + 6, c.y - 5}, 2.5, col)
	case .File_Video:
		rl.DrawRectangleRoundedLinesEx({c.x - 14, c.y - 11, 28, 22}, 0.2, 4, 2, col)
		rl.DrawTriangle({c.x - 4, c.y - 6}, {c.x - 4, c.y + 6}, {c.x + 6, c.y}, col)
	case .File_Rom: draw_spinning_disc(c, 13, 0)
	case .File_Other:
		rl.DrawRectangleRoundedLinesEx({c.x - 10, c.y - 13, 20, 26}, 0.15, 4, 2, col)
		for k in 0 ..< 3 do rl.DrawRectangleV({c.x - 5, c.y - 6 + f32(k) * 5}, {10, 2}, col)
	}
}

// ---------------------------------------------------------------------------
// Thumbnails: decoded on a worker thread through the Windows thumbnail cache (fast, and
// it reads JPG/WebP and video frames), uploaded to textures on the main thread.
// Only rows that get drawn are requested; changing folder bumps `gen`, so stale work is dropped.

THUMB_PX :: 112
THUMB_UPLOADS_PER_FRAME :: 6

Thumb_Job :: struct {
	gen:   int,
	idx:   int,
	path:  string, // heap
	video: bool,
}

Thumb_Done :: struct {
	gen: int,
	idx: int,
	img: rl.Image,
	ok:  bool,
}

Thumbs :: struct {
	lock:   sync.Mutex,
	sema:   sync.Sema,
	jobs:   [dynamic]Thumb_Job,
	done:   [dynamic]Thumb_Done,
	gen:    int, // under lock
	stop:   bool,
	worker: ^thread.Thread,
}

thumbs: Thumbs

thumbs_request :: proc(i: int) {
	if thumbs.worker == nil do thumbs.worker = thread.create_and_start_with_data(&thumbs, thumbs_worker)
	explorer.entries[i].thumb = .Queued
	sync.mutex_lock(&thumbs.lock)
	append(&thumbs.jobs, Thumb_Job{gen = thumbs.gen, idx = i, path = path_join({explorer.dir, explorer.entries[i].name}), video = explorer.entries[i].type == .File_Video})
	sync.mutex_unlock(&thumbs.lock)
	sync.sema_post(&thumbs.sema)
}

// Main thread: uploads finished thumbnails.
thumbs_collect :: proc() {
	sync.mutex_lock(&thumbs.lock)
	defer sync.mutex_unlock(&thumbs.lock)
	n := 0
	for len(thumbs.done) > 0 && n < THUMB_UPLOADS_PER_FRAME {
		d := pop_front(&thumbs.done)
		if d.gen != thumbs.gen || d.idx >= len(explorer.entries) {
			if d.ok do rl.UnloadImage(d.img)
			continue
		}
		e := &explorer.entries[d.idx]
		e.thumb = .Failed
		if d.ok {
			if tex, ok := texture_from_image(d.img); ok {
				e.tex = tex
				e.thumb = .Ready
			}
			rl.UnloadImage(d.img)
			n += 1
		}
	}
}

// Drops queued work and the current folder's textures (before the entry list changes).
thumbs_reset :: proc() {
	sync.mutex_lock(&thumbs.lock)
	thumbs.gen += 1
	for j in thumbs.jobs do delete(j.path)
	clear(&thumbs.jobs)
	for d in thumbs.done do if d.ok do rl.UnloadImage(d.img)
	clear(&thumbs.done)
	sync.mutex_unlock(&thumbs.lock)
	for &e in explorer.entries {
		if e.thumb == .Ready do rl.UnloadTexture(e.tex)
		e.thumb = .None
	}
}

thumbs_shutdown :: proc() {
	if thumbs.worker == nil do return
	sync.mutex_lock(&thumbs.lock)
	thumbs.stop = true
	sync.mutex_unlock(&thumbs.lock)
	sync.sema_post(&thumbs.sema)
	thread_end(&thumbs.worker)
	thumbs_reset()
	delete(thumbs.jobs)
	delete(thumbs.done)
}

thumbs_worker :: proc(data: rawptr) {
	t := (^Thumbs)(data)
	platforms.thumbs_com_init()
	for {
		sync.sema_wait(&t.sema)
		sync.mutex_lock(&t.lock)
		if t.stop {
			sync.mutex_unlock(&t.lock)
			return
		}
		if len(t.jobs) == 0 {
			sync.mutex_unlock(&t.lock)
			continue
		}
		job := pop_front(&t.jobs)
		sync.mutex_unlock(&t.lock)

		img, ok := thumb_decode(job.path, job.video)
		delete(job.path)
		free_all(context.temp_allocator)

		sync.mutex_lock(&t.lock)
		if job.gen == t.gen {
			append(&t.done, Thumb_Done{gen = job.gen, idx = job.idx, img = img, ok = ok})
		} else if ok {
			rl.UnloadImage(img)
		}
		sync.mutex_unlock(&t.lock)
	}
}

thumb_decode :: proc(path: string, video: bool) -> (rl.Image, bool) {
	// the shell's thumbnail cache first: fast, small, and it handles every format Explorer does
	img, ok := platforms.shell_image(path, THUMB_PX, THUMB_PX, still = !video)
	if !ok && !video do img, ok = load_image_smooth(path, THUMB_PX)
	if !ok do return {}, false
	if img.width > THUMB_PX || img.height > THUMB_PX {
		sc := f32(THUMB_PX) / f32(max(img.width, img.height))
		rl.ImageResize(&img, max(i32(f32(img.width) * sc), 1), max(i32(f32(img.height) * sc), 1))
	}
	return img, true
}

// Thumbnail cropped to fill `r`, in a thin frame.
draw_thumb :: proc(tex: rl.Texture2D, r: rl.Rectangle) {
	draw_texture_cover(tex, r)
	rl.DrawRectangleLinesEx(r, 1, COL_FAINT)
}

draw_up_icon :: proc(c: rl.Vector2, active: bool) {
	col := active ? COL_ACCENT : COL_MUTED
	rl.DrawTriangle({c.x, c.y - 12}, {c.x - 10, c.y - 2}, {c.x + 10, c.y - 2}, col)
	rl.DrawRectangleV({c.x - 2.5, c.y - 3}, {5, 10}, col)
	rl.DrawRectangleV({c.x - 2.5, c.y + 5}, {14, 5}, col)
}

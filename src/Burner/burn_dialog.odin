package burner

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import rl "vendor:raylib"

// The burn dialog (one game, or all the ticked ones), the queue that burns several one after the
// other, and the progress overlay.

burn_target: Burn_Target
burn_letter: u8        // the drive, 0 = none picked
burn_prefer: u8        // where the user is putting games: the last drive burned to, or picked in Drives
burn_drive_icon: bool
burn_folder: Field
burn_many: bool        // the ticked games instead of my_cur
burn_list_scroll: Scroll

// The burn dialog for a game, from any tab or its editor.
burn_open :: proc(m: ^My_Game, letter: u8 = 0) {
	if tab != .Installed do editing = false // the dialog borrows my_cur
	my_cur = m
	burn_many = false
	burn_dialog_open(letter)
}

burn_open_picks :: proc() {
	burn_many = true
	burn_dialog_open(0)
}

@(private = "file")
burn_dialog_open :: proc(letter: u8) {
	refresh_drives()
	burn_target = .Drive
	burn_list_scroll = {}
	burn_letter = 0
	if letter != 0 && drive_at(letter) != nil do burn_letter = letter
	else if burn_prefer != 0 && drive_at(burn_prefer) != nil do burn_letter = burn_prefer
	// else the drive most likely meant: made for this, then any flash drive. One with other files
	// on it is only preselected when it's a flash drive; built-in ones never are.
	for d in drives do if burn_letter == 0 && d.external && d.games > 0 do burn_letter = d.letter
	for d in drives do if burn_letter == 0 && d.external && !d.other do burn_letter = d.letter
	for d in drives do if burn_letter == 0 && d.flash do burn_letter = d.letter
	d := drive_at(burn_letter)
	burn_drive_icon = !burn_many && d != nil && drive_icon_default(d^)
	modal = .Burn
}

// The drive icon / label is only offered by default on a drive with nothing else on it.
drive_icon_default :: proc(d: Drive) -> bool {
	return len(d.list) == 0 && !d.other
}

burn_base :: proc() -> (base: string, drive_root: string, ok: bool) {
	switch burn_target {
	case .Drive:
		if drive_at(burn_letter) == nil do return "", "", false
		root := fmt.tprintf("%c:\\", burn_letter)
		return root, burn_drive_icon && !burn_many ? root : "", true
	case .Folder:
		f := field_str(&burn_folder)
		return f, "", f != ""
	case .Library:
		return fmt.tprintf("%s\\games", app_dir), "", true
	}
	return "", "", false
}

// What will be written, MEASURING while a game's size isn't known. steam: some of it is a Steam game.
burn_need :: proc() -> (bytes: i64, steam: bool) {
	add :: proc(total: ^i64, b: i64) {
		if b == MEASURING || total^ == MEASURING do total^ = MEASURING
		else do total^ += b
	}
	files := burn_target == .Drive && prefs.steam_files
	if !burn_many {
		c := my_config(my_cur)
		steam = c.kind == .Steam
		if !steam || files do add(&bytes, config_bytes(my_cur, c))
		return
	}
	for e in inst_all do if entry_key(e) in picks {
		if e.platform == "steam" do steam = true
		if e.platform != "steam" || files do add(&bytes, e.bytes)
	}
	return
}

draw_burn_modal :: proc() {
	MAX_ROWS :: 4
	m := my_cur
	c: ^Burn_Config
	if burn_many {
		if len(picks) == 0 {
			modal = .None
			return
		}
	} else {
		if m == nil || my_index(m) < 0 {
			modal = .None
			return
		}
		c = my_config(m)
	}
	problem := burn_many ? "" : burn_problem(m, c)
	need, steam := burn_need()
	base, root, ok := burn_base()
	dest := ""
	if ok do dest = burn_many ? strings.trim_right(base, "\\/") : fmt.tprintf("%s\\%s", strings.trim_right(base, "\\/"), burn_name(m, c))
	there := ok && !burn_many && os.exists(dest)
	setups := !burn_many && len(m.configs) > 1

	rows := f32(clamp(len(drives), 1, MAX_ROWS))
	ph: f32 = 66 + 56 + 150
	switch burn_target {
	case .Drive: ph += rows * 68 + 8 + (burn_many ? 0 : 48) + (steam ? 60 : 0)
	case .Folder: ph += 76
	case .Library: ph += 40
	}
	if steam && burn_target != .Drive do ph += 30
	if setups do ph += 46
	title := burn_many ? fmt.tprintf("Burn %s", count_of(len(picks), "game")) : fmt.tprintf("Burn %s", my_title(m))
	r := modal_panel(680, min(ph, H - 40), title, IC_BURN)
	x := r.x + 28
	w := r.width - 56
	y := r.y + 66
	if setups {
		cx := x
		for o, i in m.configs {
			cw, hit := chip(cx, y, field_str(&o.name) == "" ? "Untitled" : field_str(&o.name), i == m.sel)
			if hit && i != m.sel {
				m.sel = i
				m.dirty = true
			}
			cx += cw + 8
		}
		y += 46
	}
	t := int(burn_target)
	segmented({x, y, w, 40}, {"Drive", "Folder", "Saber library"}, &t, {IC_USB, IC_FOLDER, IC_LIBRARY})
	burn_target = Burn_Target(t)
	y += 56
	short := false // the picked drive can't hold it
	switch burn_target {
	case .Drive:
		area := rl.Rectangle{x, y, w, rows * 68}
		if len(drives) == 0 {
			draw_text(drives_ready ? "No drives found. Plug in a USB drive or SSD: it shows up here by itself." : "Looking for drives…", x, y + 22, 15, COL_MUTED)
		} else {
			off := scroll_begin(&burn_list_scroll, area)
			for d, i in drives {
				dr := rl.Rectangle{x, y + f32(i) * 68 - off, w - (len(drives) > MAX_ROWS ? 12 : 0), 60}
				full := need > 0 && u64(need) > d.free
				if d.letter == burn_letter do short = full && !there
				note, col := "", COL_WARN
				switch {
				case !burn_many && drive_has(d, m): note, col = "Already on it", COL_EMBER_HI
				case full: note = "Not enough room"
				case d.other && d.external: note, col = "Has other files", COL_MUTED
				}
				if drive_row(dr, d, d.letter == burn_letter, note, col) {
					burn_letter = d.letter
					burn_drive_icon = !burn_many && drive_icon_default(d)
				}
			}
			scroll_end(&burn_list_scroll, area, f32(len(drives)) * 68 - 8)
		}
		y += rows * 68 + 8
		if !burn_many {
			if d := drive_at(burn_letter); d != nil {
				toggle(x, y + 4, &burn_drive_icon, "Make it this game's drive (icon and name)")
				if burn_drive_icon && (d.other || len(d.list) > 0) do draw_text("Replaces the icon it has now.", x + 50, y + 28, 12, COL_WARN)
			}
			y += 48
		}
		if steam {
			if toggle(x, y, &prefs.steam_files, burn_many ? "Copy the Steam games' files too" : "Copy the game files too") do save_prefs()
			hint := prefs.steam_files ? "Steam plays from this drive once you add its SteamLibrary folder in Steam > Settings > Storage." : "Only a card for Saber: Steam plays the copy installed on the PC."
			draw_text_fit(hint, x + 50, y + 24, 12, COL_FAINT, w - 50)
			y += 60
		}
	case .Folder:
		field_label(x, y, "FOLDER")
		if path_input(&burn_folder, {x, y + 20, w, 40}, burn_many ? "Pick where to put the games" : "Pick where to put the game") {
			if dir, picked := pick_folder("Burn into this folder"); picked do field_set(&burn_folder, dir)
		}
		y += 76
	case .Library:
		draw_text_fit(fmt.tprintf("Into Saber's own library: %s\\games", app_dir), x, y + 8, 14, COL_MUTED, w)
		y += 40
	}
	if steam && burn_target != .Drive do draw_text("Steam games only get a card for Saber. Their files stay where Steam has them.", x, y, 13, COL_FAINT)

	by := r.y + r.height - 66
	rl.DrawRectangleRec({r.x, by - 74, r.width, 1}, COL_BORDER)
	if problem != "" {
		draw_text_fit(problem, x, by - 46, 14, COL_WARN, w)
	} else {
		field_label(x, by - 60, "DESTINATION")
		size := need == 0 ? "" : need == MEASURING ? "Measuring…" : fmt.tprintf("%s to copy", fmt_size(u64(need)))
		sw := text_w(size, 14, true)
		draw_text(size, x + w - sw, by - 40, 14, short ? COL_WARN : COL_MUTED, true)
		draw_text_fit(ok ? dest : "Pick a drive or folder", x, by - 40, 15, ok ? COL_TEXT : COL_FAINT, w - sw - 16)
		if there do draw_text("Already there: files are overwritten, extra files kept.", x + 100, by - 59, 12, COL_WARN)
	}
	adding := !burn_many && m.adding
	if adding {
		spinner(x + 9, by + 22, 7, COL_ACCENT)
		draw_text("Fetching the art…", x + 26, by + 14, 13, COL_MUTED)
	} else if short {
		draw_text("Not enough room on this drive.", x, by + 13, 14, COL_WARN)
	}
	label := burn_many ? fmt.tprintf("Burn %d", len(picks)) : "Burn"
	if button({r.x + r.width - 28 - 150, by, 150, 44}, label, .Burn, IC_BURN, !ok || problem != "" || adding || short || job_thread != nil) {
		modal = .None
		if burn_target == .Drive do burn_prefer = burn_letter
		files := steam && burn_target == .Drive && prefs.steam_files
		if burn_many do queue_start(base, files)
		else do start_burn(m, c, base, root, files)
		return
	}
	if button({r.x + r.width - 28 - 150 - 10 - 110, by, 110, 44}, "Cancel", .Ghost) || rl.IsKeyPressed(.ESCAPE) do modal = .None
}

drive_has :: proc(d: Drive, m: ^My_Game) -> bool {
	e := Entry{my = m, platform = my_platform(m)}
	title := squash(my_title(m))
	for g in d.list do if !g.loose && burned_from(g, e, title) do return true
	return false
}

// One drive to pick: name, room, what's on it.
drive_row :: proc(r: rl.Rectangle, d: Drive, sel: bool, note: string, note_col: rl.Color) -> bool {
	h := hovered(r)
	if h do cursor = .POINTING_HAND
	rounded(r, 10, sel ? alpha(COL_ACCENT, 34) : (h ? COL_CARD_HI : COL_INPUT))
	rounded_line(r, 10, 1, sel ? COL_ACCENT : COL_BORDER)
	draw_icon(d.external ? IC_USB : IC_DRIVE, r.x + 26, r.y + 30, 20, sel ? COL_ACCENT : COL_MUTED)
	nw := note != "" ? text_w(note, 12, true) + 18 : 0
	draw_text_fit(drive_name(d), r.x + 52, r.y + 9, 15, COL_TEXT, r.width - 76 - nw, true)
	info := fmt.tprintf("%s free of %s · %s", fmt_size(d.free), fmt_size(d.total), d.fs)
	if d.games > 0 do info = fmt.tprintf("%s · %s", info, count_of(d.games, "Saber game"))
	draw_text_fit(info, r.x + 52, r.y + 30, 12, COL_MUTED, r.width - 76)
	used := d.total > 0 ? f32(f64(d.total - min(d.free, d.total)) / f64(d.total)) : 0
	bar := rl.Rectangle{r.x + 52, r.y + 49, r.width - 72, 4}
	rounded(bar, 2, alpha(COL_TEXT, 24))
	rounded({bar.x, bar.y, bar.width * used, 4}, 2, used > 0.92 ? COL_WARN : COL_ACCENT)
	if note != "" do pill(r.x + r.width - nw - 14, r.y + 8, note, note_col)
	return clicked(r)
}

// ======== several games ========

Queue :: struct {
	active, burning, stop: bool,
	keys:        [dynamic]string,
	at, done:    int,
	base:        string,
	steam_files: bool,
	failed:      [dynamic]string, // "Title: why"
	title:       string,
}
queue: Queue

queue_start :: proc(base: string, steam_files: bool) {
	for k in queue.keys do delete(k)
	for f in queue.failed do delete(f)
	clear(&queue.keys)
	clear(&queue.failed)
	delete(queue.base); delete(queue.title)
	queue.base, queue.title = strings.clone(base), ""
	queue.steam_files = steam_files
	queue.at, queue.done, queue.burning, queue.stop = 0, 0, false, false
	// in the order they're shown, whatever isn't shown after that
	for list in ([][]Entry{inst_shown[:], inst_all[:]}) {
		outer: for e in list {
			key := entry_key(e)
			if key not_in picks do continue
			for k in queue.keys do if k == key do continue outer
			append(&queue.keys, strings.clone(key))
		}
	}
	queue.active = true
	job_overlay = true
}

// Main thread, every frame, after poll_job: one game done, start the next.
poll_queue :: proc() {
	q := &queue
	if !q.active || job_thread != nil do return
	fail :: proc(title, why: string) {
		append(&queue.failed, fmt.aprintf("%s: %s", title, why))
	}
	if q.burning {
		q.burning = false
		if job.failed {
			if sync.atomic_load(&job.cancel) do q.stop = true
			else do fail(job.title, job.message)
		} else {
			q.done += 1
			if q.keys[q.at] in picks do pick_toggle(q.keys[q.at])
		}
		q.at += 1
	}
	if q.stop || q.at >= len(q.keys) {
		q.active = false
		return
	}
	e := inst_entry(q.keys[q.at])
	if !entry_ok(e) {
		fail(q.keys[q.at], "it's no longer on this PC")
		q.at += 1
		return
	}
	delete(q.title)
	q.title = strings.clone(entry_title(e))
	m := entry_setup(e)
	if m.adding do return // its art is on the way
	c := my_config(m)
	if p := burn_problem(m, c); p != "" {
		fail(q.title, p)
		q.at += 1
		return
	}
	start_burn(m, c, q.base, "", q.steam_files && c.kind == .Steam)
	q.burning = true
}

// ======== progress overlay ========

burn_rate: struct {
	at:   f64,
	done: i64,
	bps:  f64, // smoothed
}

// "85 MB/s · 2 min left"
burn_speed :: proc(done, all: i64) -> string {
	now := rl.GetTime()
	if done < burn_rate.done || now - burn_rate.at > 5 do burn_rate = {now, done, 0}
	if now - burn_rate.at >= 0.5 {
		bps := f64(done - burn_rate.done) / (now - burn_rate.at)
		burn_rate = {now, done, burn_rate.bps == 0 ? bps : burn_rate.bps * 0.8 + bps * 0.2}
	}
	if burn_rate.bps < 1024 do return ""
	left := f64(all - done) / burn_rate.bps
	t := left < 60 ? "under a minute left" : left < 5400 ? fmt.tprintf("%d min left", int(left / 60 + 0.5)) : fmt.tprintf("%.1f hours left", left / 3600)
	return fmt.tprintf("%s/s · %s", fmt_size(u64(burn_rate.bps)), t)
}

draw_burn_overlay :: proc() {
	if !job_overlay do return
	many := len(queue.keys) > 0 && (queue.active || queue.at > 0)
	if job == nil && !many {
		job_overlay = false
		return
	}
	drawing_modal = true
	defer drawing_modal = false
	running := queue.active || (job != nil && sync.atomic_load(&job.running))
	title: string
	switch {
	case running && many: title = fmt.tprintf("Burning %d of %d", min(queue.at + 1, len(queue.keys)), len(queue.keys))
	case running: title = "Burning…"
	case many: title = fmt.tprintf("Burned %d of %d", queue.done, len(queue.keys))
	case: title = job.failed ? "Burn failed" : "Burned"
	}
	ph: f32 = 480
	if many && !running do ph = min(210 + f32(len(queue.failed)) * 46 + (queue.stop ? 40 : 0), 480)
	r := modal_panel(640, ph, title, IC_BURN)
	x := r.x + 28
	w := r.width - 56
	y := r.y + 66
	if many {
		if running do draw_text_fit(queue.title, x, y, 16, COL_TEXT, w, true)
		y += running ? 28 : 0
	}
	if many && !running {
		// the summary
		if queue.stop do y += draw_wrapped("Stopped. The games burned so far are fine; what was half copied is still there.", x, y, w, 14, COL_WARN, 2) + 6
		if len(queue.failed) == 0 && !queue.stop do y += draw_wrapped(fmt.tprintf("Everything is on %s", queue.base), x, y, w, 15, COL_OK, 2) + 6
		for f, i in queue.failed {
			if y > r.y + r.height - 150 {
				draw_text(fmt.tprintf("…and %d more", len(queue.failed) - i), x + 28, y, 13, COL_MUTED)
				break
			}
			draw_icon(IC_WARN, x + 9, y + 9, 14, COL_DANGER)
			y += draw_wrapped(f, x + 28, y, w - 28, 14, COL_TEXT, 2) + 8
		}
	} else if job == nil || (many && !queue.burning) {
		spinner(x + 9, y + 10, 7, COL_ACCENT)
		draw_text("Fetching its art and details…", x + 28, y + 1, 15, COL_TEXT)
	} else {
		draw_job_steps(x, y, w)
	}

	msg, failed := "", false
	if job != nil && !many {
		sync.guard(&job.mu)
		msg, failed = strings.clone(job.message, context.temp_allocator), job.failed
	}
	if !running && msg != "" do draw_wrapped(msg, x, r.y + r.height - 138, w, 14, failed ? COL_DANGER : COL_OK, 3)

	by := r.y + r.height - 66
	if running {
		stopping := queue.active ? queue.stop : sync.atomic_load(&job.cancel)
		if button({r.x + r.width - 28 - 130, by, 130, 44}, stopping ? "Stopping…" : "Cancel", .Danger, IC_CLOSE, stopping) {
			if queue.active do queue.stop = true
			if job != nil do sync.atomic_store(&job.cancel, true)
		}
		return
	}
	bx := r.x + r.width - 28 - 110
	if button({bx, by, 110, 44}, "Close", .Primary) || rl.IsKeyPressed(.ESCAPE) || rl.IsKeyPressed(.ENTER) {
		job_overlay = false
		queue.at = 0
	}
	dest := many ? queue.base : job.dest
	if failed || (many && queue.done == 0) do return
	bx -= 146
	if button({bx, by, 138, 44}, "Open folder", .Secondary, IC_OPEN) do shell_open(dest)
	d := len(dest) > 1 && dest[1] == ':' ? drive_at(dest[0]) : nil
	if d == nil do return
	bx -= 136
	if button({bx, by, 128, 44}, "Show drive", .Ghost, IC_USB) {
		job_overlay = false
		queue.at = 0
		show_drive(d.letter)
	}
	if d.external && drive_job == nil {
		bx -= 108
		if button({bx, by, 100, 44}, "Eject", .Ghost, IC_EJECT) {
			job_overlay = false
			queue.at = 0
			start_drive_job({eject = true, letter = d.letter, name = drive_name(d^)})
		}
	}
}

draw_job_steps :: proc(x, y0, w: f32) {
	y := y0
	sync.guard(&job.mu)
	draw_text_fit(job.dest, x, y, 13, COL_MUTED, w)
	y += 30
	for st in job.steps {
		ic, col := IC_CHECK, COL_OK
		switch st.state {
		case .Running: ic, col = IC_REFRESH, COL_ACCENT
		case .Failed: ic, col = IC_WARN, COL_DANGER
		case .Cancelled: ic, col = IC_CLOSE, COL_WARN
		case .Done:
		}
		if st.state == .Running do spinner(x + 9, y + 10, 7, COL_ACCENT)
		else do draw_icon(ic, x + 9, y + 10, 14, col)
		draw_text(st.name, x + 28, y + 1, 15, COL_TEXT, st.state == .Running)
		if st.detail != "" do draw_text_fit(st.detail, x + 28 + text_w(st.name, 15, st.state == .Running) + 12, y + 3, 13, st.state == .Failed ? COL_DANGER : COL_MUTED, w - 300)
		y += 26
		if st.state == .Running && st.progress != -1 {
			frac := st.progress
			if frac == COPYING {
				done, all := sync.atomic_load(&job.bytes_done), sync.atomic_load(&job.bytes_all)
				frac = all > 0 ? f32(f64(done) / f64(all)) : 0
				t := fmt.tprintf("%s of %s", fmt_size(u64(done)), fmt_size(u64(all)))
				if sp := burn_speed(done, all); sp != "" do t = fmt.tprintf("%s · %s", t, sp)
				draw_text(t, x + w - text_w(t, 13), y - 23, 13, COL_MUTED)
			}
			progress_bar({x + 28, y, w - 28, 6}, frac, COL_EMBER)
			y += 16
		}
	}
	for l in job.log {
		draw_text_fit(l, x + 28, y, 12, COL_FAINT, w - 28)
		y += 18
	}
}

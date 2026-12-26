package burner

import "core:strconv"
import "core:strings"
import rl "vendor:raylib"
import win "core:sys/windows"
import "core:fmt"
import "core:os"

// The Burner's own settings (APP\burner\burner.ini); the sources keep theirs in sources.ini.

prefs := struct {
	printables:  bool, // the editor's stickers / case section is open
	steam_files: bool, // burning a Steam game to a drive copies the game along
	sort:        Sort,
	window:      [4]i32, // x, y, width, height when it isn't maximized; 0 = not saved yet
} {
	steam_files = true,
}

load_prefs :: proc() {
	secs, ok := ini_load(data_path("burner.ini"))
	if !ok do return
	s := ini_find(secs, "burner")
	if s == nil do return
	prefs.printables = ini_get(s, "printables", "0") == "1"
	prefs.steam_files = ini_get(s, "steam_files", "1") == "1"
	sort, _ := strconv.parse_int(ini_get(s, "sort", "0"))
	prefs.sort = Sort(clamp(sort, 0, len(Sort) - 1))
	for part, i in strings.split(ini_get(s, "window"), ",", context.temp_allocator) {
		if i < 4 {
			n, _ := strconv.parse_int(part)
			prefs.window[i] = i32(n)
		}
	}
}

save_prefs :: proc() {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "[burner]\n")
	ini_kv(&sb, "printables", prefs.printables ? "1" : "0")
	ini_kv(&sb, "steam_files", prefs.steam_files ? "1" : "0")
	ini_kv(&sb, "sort", fmt.tprintf("%d", int(prefs.sort)))
	if w := prefs.window; w[2] > 0 do ini_kv(&sb, "window", fmt.tprintf("%d,%d,%d,%d", w[0], w[1], w[2], w[3]))
	write_file(data_path("burner.ini"), transmute([]u8)strings.to_string(sb))
}

// Always starts maximized; un-maximized it goes back to where it was, if that place is still on a screen.
restore_window :: proc() {
	w := prefs.window
	if w[2] >= 1080 && w[3] >= 680 {
		for i in 0 ..< rl.GetMonitorCount() {
			p := rl.GetMonitorPosition(i)
			on := rl.Rectangle{p.x, p.y, f32(rl.GetMonitorWidth(i)), f32(rl.GetMonitorHeight(i))}
			// enough of the title bar to grab it
			if !rl.CheckCollisionRecs(on, {f32(w[0]) + 100, f32(w[1]), f32(w[2]) - 200, 40}) do continue
			rl.SetWindowSize(w[2], w[3])
			rl.SetWindowPosition(w[0], w[1])
			break
		}
	}
	rl.MaximizeWindow()
}

// Every frame; written on exit.
remember_window :: proc() {
	if rl.IsWindowMaximized() || rl.IsWindowMinimized() do return
	p := rl.GetWindowPosition()
	prefs.window = {i32(p.x), i32(p.y), rl.GetScreenWidth(), rl.GetScreenHeight()}
}

// Coming from Saber Flasher: its folder becomes the Burner's (configs, logins, sticker sheets).
migrate_flasher_data :: proc() {
	old := fmt.tprintf("%s\\flasher", app_dir)
	if !os.exists(data_dir) && os.is_dir(old) do move_path(old, data_dir)
	if !os.exists(data_path("configs")) && os.is_dir(data_path("my")) do move_path(data_path("my"), data_path("configs"))
}

move_path :: proc(from, to: string) -> bool {
	return bool(win.MoveFileExW(win.utf8_to_wstring(from), win.utf8_to_wstring(to), 0))
}

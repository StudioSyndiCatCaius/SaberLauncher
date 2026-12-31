package platforms

import "core:c"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Saber's operating-system layer. Everything that talks to the OS directly (processes, windows,
// optical drives, the registry, HTTP transport, GL contexts...) lives in this package, one file per
// OS (windows.odin, linux.odin...); the rest of Saber only calls the procs listed below. This file
// holds what every OS shares.
//
// The package never imports Saber's own packages: anything Saber-specific (a Game, a Session, the
// settings) comes in as plain values.
//
// Contract. Each <os>.odin provides these; Odin has no prototypes, so a missing one shows up as an
// undefined symbol when building for that OS. Keep signatures identical across OSes.
//
// Types:
//   Disc_Handle, Proc_Info, Proc_Handle, Window_Handle, Http_Conn, Ws_Conn, Hw_Gl
//
// Process / shell
//   quote_arg(s: string) -> string
//   exe_command(exe_path, args: string) -> string
//   bat_command(bat_path: string) -> string
//   exe_full_path() -> string
//   open_url(url: string)
//   open_steam_big_picture()
//   steam_running_app() -> u32   (app id of the game Steam runs right now, 0 = none)
//   sleep_ms(ms: u32)
//   timer_resolution_restore()
//   net_sockets_init()
//   single_instance() -> bool
//   restart_self(supervised: bool) -> bool
//   load_snprintf() -> Snprintf_Proc
//   core_file_name(name: string) -> string
//   SYSTEM_CORE_DIRS :: []string
//   updater_path() -> string
//   run_hidden_wait(exe, args: string) -> (code: u32, ok: bool)
//   run_and_wait(exe, args, dir: string, timeout_ms: u32) -> (code: u32, ran: bool)
//   start_updater(args: string) -> bool
//   app_locate(candidates: []string, exe: string) -> string
//   last_error() -> int
//   paths_equal(a, b: string) -> bool
//
// Crash log / supervisor
//   crash_init(supervised: bool)
//   crash_note(format: string, args: ..any)
//   crash_log_line(format: string, args: ..any)
//   shutting_down() -> bool
//
// Optical drives
//   disc_open(letter: u8) -> (Disc_Handle, bool)
//   disc_close(h: Disc_Handle)
//   disc_read_toc_raw(h: Disc_Handle, raw: []u8) -> bool
//   disc_read_full_toc_raw(h: Disc_Handle, raw: []u8) -> (got: int, ok: bool)
//   disc_read_user(h: Disc_Handle, lba: int, buf: []u8) -> bool
//   disc_read_raw(h: Disc_Handle, lba, n: int, mode: u32, dst: []u8) -> bool
//   disc_profile(h: Disc_Handle) -> u16
//
// Drives / volumes
//   current_drive_mask() -> u32
//   is_system_drive(letter: rune) -> bool
//   drive_type(letter: rune) -> u32
//   drive_root(letter: rune) -> string
//   drive_path(letter: rune, parts: ..string) -> string
//   volume_label(letter: rune) -> string
//   volume_serial(letter: u8) -> (serial: u32, present: bool)
//   volume_fs_name(letter: u8) -> string
//   disk_free_bytes(dir: string) -> (i64, bool)
//
// Libretro hardware rendering
//   hw_gl_prepare_driver()
//   hw_gl_proc_address "contextless" (g: ^Hw_Gl, sym: cstring) -> rawptr
//   hw_gl_bind_main(g: ^Hw_Gl) -> bool
//   hw_gl_create(g: ^Hw_Gl, major, minor: i32, core: bool) -> bool
//   hw_gl_use_core(g: ^Hw_Gl)
//   hw_gl_use_main(g: ^Hw_Gl)
//   hw_gl_destroy(g: ^Hw_Gl)
//
// Movies / pictures
//   MOVIE_PLAYER_HINT :: string
//   extract_thumb_shell(video_path, dest_png: string) -> bool
//   shell_image(path: string, w, h: i32, still := false) -> (rl.Image, bool)
//   thumbs_com_init()
//   find_ffmpeg_exe() -> (string, bool)
//   find_vlc_exe() -> (string, bool)
//   run_hidden_process(exe, cmd: string, timeout_ms: u32) -> bool
//   movie_player() -> (exe, args_prefix, name: string, ok: bool)
//
// HTTP transport (net.odin runs the transfers)
//   http_open(url, headers: string) -> (conn: Http_Conn, err: string)
//   http_status(conn: Http_Conn) -> int
//   http_length(conn: Http_Conn) -> i64
//   http_read(conn: Http_Conn, buf: []u8) -> (n: int, ok: bool)
//   http_close(conn: Http_Conn)
//   ws_open(url: string, timeout_ms: u32) -> (conn: Ws_Conn, err: string)   (net.odin Ws_Exchange)
//   ws_send(conn: Ws_Conn, text: string) -> bool
//   ws_receive(conn: Ws_Conn, out: ^[dynamic]u8, max_bytes: int) -> (closed: bool, err: string)
//   ws_abort(conn: Ws_Conn)   (another thread: unblocks ws_receive)
//   ws_close(conn: Ws_Conn)
//
// Processes (library.odin sessions)
//   spawn_process(exe, cmd, work_dir: string, no_console := false) -> (Proc_Info, bool)
//   spawn_hidden(exe, cmd, work_dir: string) -> (Proc_Info, bool)
//   proc_handle(pi: Proc_Info) -> Proc_Handle
//   proc_pid(pi: Proc_Info) -> u32
//   proc_release(pi: Proc_Info)
//   proc_alive(h: Proc_Handle) -> bool
//   proc_wait(h: Proc_Handle) -> u32
//   proc_exit_code(h: Proc_Handle) -> (code: u32, done: bool)
//   snapshot_processes(rows: []Proc_Row, match_name: string) -> int
//   pids_main_window(pids: []u32) -> Window_Handle
//   pids_window_titles(pids: []u32) -> []string   (temp; visible windows, e.g. an error box)
//   pids_close(pids: []u32)
//   pids_kill(pids: []u32, root: Proc_Handle)
//   ensure_commit(mb: int) -> bool   (commits and frees mb MiB: grows a too-small page file now)
//   pids_freeze(pids: []u32, freeze: bool)
//   xinput_init()
//   xinput_guide_down() -> bool
//   xinput_pad() -> (pad: Pad_State, ok: bool)
//   pad_rumble(nth: int, heavy, light: u16)   (nth = among the connected XInput pads)
//
// Synthetic mouse (virtual cursor)
//   mouse_move(dx, dy: int)
//   mouse_button(button: Mouse_Button, down: bool)
//   mouse_wheel(notches: int, horizontal := false)
//   screen_keyboard_open() -> bool
//   screen_keyboard_close()
//   screen_keyboard_visible() -> bool
//   capture_screen() -> (rl.Texture2D, bool)
//
// Launch mode / power / session
//   LAUNCH_MODE_HELP :: [Launch_Mode]string
//   detect_launch_mode() -> Launch_Mode
//   is_acting_as_shell() -> bool
//   apply_launch_mode(mode: Launch_Mode) -> (ok: bool, err: string)
//   once_per_login(name: string) -> bool
//   run_startup_programs(self_exe: string)
//   local_date() -> (year, month, day, weekday: int)
//   system_logoff() -> bool
//   system_restart() -> bool
//   system_shutdown() -> bool
//   gamebar_guide_block(block: bool)
//   open_desktop()
//
// Saber's window
//   native_hwnd() -> Window_Handle
//   foreground_window() -> Window_Handle
//   window_pid(hwnd: Window_Handle) -> u32
//   force_foreground(hwnd: Window_Handle)
//   allow_foreground()
//   hide_for_child()
//   show_window_on_top(topmost: bool)
//   restore_after_child()
//   keep_fullscreen()
//   msg_wait(handle: Proc_Handle, ms: u32)
//   send_keys(seq: string) -> bool
//
// Folder links
//   dir_link(link, target: string) -> bool
//   dir_link_target(path: string) -> (target: string, ok: bool)
//   dir_unlink(path: string) -> bool
//   file_link(link, target: string) -> bool   a hard link (same volume)

// CD / DVD sector sizes: user data (ISO9660) and raw (2352 bytes with sync / header / EDC / ECC).
ISO_SECTOR :: 2048
RAW_SECTOR :: 2352

// The shell supervisor (main.odin shell_supervise) starts the real Saber with SUPERVISED_ARG; a
// supervised Saber that exits with SUPERVISED_RESTART is started again ("Restart Saber").
SUPERVISED_ARG :: "--supervised"
SUPERVISED_RESTART :: 75

Launch_Mode :: enum {
	Standalone,
	Autorun, // starts with the user's desktop session, the desktop still runs
	Shell,   // replaces the desktop for this account
}

// A game pad's state (xinput_pad): XInput's button bits whatever the OS, sticks -1..1 with y
// pointing down (screen-like), triggers 0..1.
Pad_State :: struct {
	buttons:        u16,
	lx, ly, rx, ry: f32,
	lt, rt:         f32,
}

PAD_UP :: 0x0001
PAD_DOWN :: 0x0002
PAD_LEFT :: 0x0004
PAD_RIGHT :: 0x0008
PAD_START :: 0x0010
PAD_BACK :: 0x0020
PAD_LSTICK :: 0x0040
PAD_RSTICK :: 0x0080
PAD_LB :: 0x0100
PAD_RB :: 0x0200
PAD_GUIDE :: 0x0400
PAD_A :: 0x1000
PAD_B :: 0x2000
PAD_X :: 0x4000
PAD_Y :: 0x8000

Mouse_Button :: enum {
	Left,
	Right,
	Middle,
}

// One running process, from snapshot_processes.
Proc_Row :: struct {
	pid, ppid: u32,
	named:     bool, // exe name matched `match_name`
}

// The C runtime's snprintf, for libretro log callbacks (load_snprintf).
Snprintf_Proc :: #type proc "c" (buf: [^]u8, n: c.size_t, format: cstring, #c_vararg args: ..any) -> c.int

// Saber's folder (heap, the same string every call; "." when unknown).
exe_directory :: proc() -> string {
	@(static) dir: string
	if dir == "" {
		full := exe_full_path()
		dir = full == "" ? "." : strings.clone(filepath.dir(full), context.allocator)
	}
	return dir
}

// ---------------------------------------------------------------------------
// File-name helpers shared by every package (Saber's util.odin re-exports them).
// Case-insensitive compares are ASCII-only on purpose: everything compared is a file name,
// extension, serial or ini key, and core's Unicode tables cost exe size.

lower_byte :: #force_inline proc(c: u8) -> u8 { return c >= 'A' && c <= 'Z' ? c | 0x20 : c }
upper_byte :: #force_inline proc(c: u8) -> u8 { return c >= 'a' && c <= 'z' ? c &~ 0x20 : c }

eq_fold :: proc(a, b: string) -> bool {
	if len(a) != len(b) do return false
	for i in 0 ..< len(a) do if lower_byte(a[i]) != lower_byte(b[i]) do return false
	return true
}

ascii_lower :: proc(s: string, allocator := context.allocator) -> string {
	b := transmute([]u8)strings.clone(s, allocator)
	for &c in b do c = lower_byte(c)
	return string(b)
}

ascii_upper :: proc(s: string, allocator := context.allocator) -> string {
	b := transmute([]u8)strings.clone(s, allocator)
	for &c in b do c = upper_byte(c)
	return string(b)
}

// Lower-case extension of a file name or path (".png"), temp-allocated.
ext_lower :: proc(name: string) -> string {
	return ascii_lower(filepath.ext(name), context.temp_allocator)
}

has_ext :: proc(name: string, exts: ..string) -> bool {
	e := filepath.ext(name)
	for x in exts do if eq_fold(e, x) do return true
	return false
}

path_join :: proc(parts: []string) -> string {
	p, _ := filepath.join(parts)
	return p
}

// Temp-allocated path join (workers join a lot of paths).
tjoin :: proc(parts: []string) -> string {
	p, _ := filepath.join(parts, context.temp_allocator)
	return p
}

// A folder's entries, temp-allocated (nothing to free); ok = false when it can't be read.
list_dir :: proc(dir: string) -> ([]os.File_Info, bool) {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	return fis, err == nil
}

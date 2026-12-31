#+build windows
package platforms

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:time"
import rl "vendor:raylib"

// Windows implementation of the platform contract (see platforms.odin).

// ======== process / shell helpers ========

// One quoted command-line argument.
quote_arg :: proc(s: string) -> string {
	return fmt.tprintf("\"%s\"", s)
}

// Command line that starts a program with its arguments.
exe_command :: proc(exe_path, args: string) -> string {
	return args != "" ? fmt.tprintf("\"%s\" %s", exe_path, args) : fmt.tprintf("\"%s\"", exe_path)
}

// Command line that runs a game's PLAY.bat.
bat_command :: proc(bat_path: string) -> string {
	return fmt.tprintf("cmd.exe /c \"%s\"", bat_path)
}

open_steam_big_picture :: proc() {
	win.ShellExecuteW(nil, win.L("open"), win.L("steam://open/bigpicture"), nil, nil, win.SW_SHOWNORMAL)
}

// App id of the game Steam runs right now, 0 = none (Steam keeps it in the registry).
steam_running_app :: proc() -> u32 {
	id: u32
	size := u32(size_of(id))
	if win.RegGetValueW(win.HKEY_CURRENT_USER, win.L("Software\\Valve\\Steam"), win.L("RunningAppID"), win.RRF_RT_REG_DWORD, nil, &id, &size) != 0 do return 0
	return id
}

sleep_ms :: proc(ms: u32) {
	win.Sleep(ms)
}

// Puts Saber's 1 ms timer resolution back after a libretro core ran in the process. raylib asks
// for it once at start (timeBeginPeriod) and paces the menu with Sleep; some cores release it
// when they shut down (Dolphin calls timeEndPeriod more than timeBeginPeriod, PCSX2 / melonDS
// set it through ntdll themselves). Without it Sleep rounds up to the 15.6 ms tick: the menu
// drops from 60 to ~37 fps and the next game's audio pacing stutters. The request is per
// process and a plain on / off, so asking again is harmless.
timer_resolution_restore :: proc() {
	Set_Timer_Resolution :: proc "system" (desired: u32, set: win.BOOLEAN, current: ^u32) -> i32
	@(static) set_res: Set_Timer_Resolution
	if set_res == nil {
		nt := win.GetModuleHandleW(win.L("ntdll.dll"))
		if nt == nil do return
		set_res = auto_cast win.GetProcAddress(nt, "NtSetTimerResolution")
		if set_res == nil do return
	}
	current: u32
	set_res(10_000, true, &current) // 100 ns units: 1 ms
}

// Starts Winsock once per process. RetroArch does it for every core and some cores (RPCS3)
// open sockets without ever calling WSAStartup themselves (the game then dies on 10093).
net_sockets_init :: proc() {
	@(static) started: bool
	if started do return
	data: win.WSADATA
	started = win.WSAStartup(0x0202, &data) == 0
}

// One Saber per session: a hidden second copy would keep reacting to the pad.
single_instance :: proc() -> bool {
	instance_mutex = CreateMutexW(nil, true, win.L("Local\\SaberLauncher"))
	return win.GetLastError() != win.ERROR_ALREADY_EXISTS
}

instance_mutex: win.HANDLE

// Starts a fresh Saber; call last, after everything is shut down. A supervised Saber exits with
// SUPERVISED_RESTART instead: the supervisor starts the new copy.
restart_self :: proc(supervised: bool) -> bool {
	if supervised do win.ExitProcess(SUPERVISED_RESTART)
	if instance_mutex != nil { // last handle closed = mutex gone, so the new copy passes single_instance
		win.CloseHandle(instance_mutex)
		instance_mutex = nil
	}
	r := win.ShellExecuteW(nil, win.L("open"), win.utf8_to_wstring(exe_full_path()), nil, win.utf8_to_wstring(exe_directory()), win.SW_SHOWNORMAL)
	return uintptr(rawptr(r)) > 32
}

// ntdll's _snprintf: linking a CRT printf clashes with static raylib's CRT.
load_snprintf :: proc() -> Snprintf_Proc {
	if nt := win.GetModuleHandleW(win.L("ntdll.dll")); nt != nil do return auto_cast win.GetProcAddress(nt, "_snprintf")
	return nil
}

// RETRO_CORES names are Windows file names; the same name on this platform.
core_file_name :: proc(name: string) -> string {
	return name
}

// Folders searched for cores after APP/libretro/cores and APP/libretro.
SYSTEM_CORE_DIRS :: []string{}

updater_path :: proc() -> string {
	return path_join({exe_directory(), "SaberUpdater.exe"})
}

run_hidden_wait :: proc(exe, args: string) -> (code: u32, ok: bool) {
	cmd := win.utf8_to_wstring(strings.concatenate({"\"", exe, "\" ", args}, context.temp_allocator))
	si := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW)}
	pi: win.PROCESS_INFORMATION
	if !win.CreateProcessW(nil, cmd, nil, nil, false, win.CREATE_NO_WINDOW, nil, win.utf8_to_wstring(exe_directory()), &si, &pi) do return 0, false
	defer win.CloseHandle(pi.hProcess)
	defer win.CloseHandle(pi.hThread)
	win.WaitForSingleObject(pi.hProcess, win.INFINITE)
	exit: win.DWORD
	if !win.GetExitCodeProcess(pi.hProcess, &exit) do return 0, false
	return u32(exit), true
}

// Starts the updater without waiting for it.
start_updater :: proc(args: string) -> bool {
	r := win.ShellExecuteW(nil, win.L("open"), win.utf8_to_wstring(updater_path()), win.utf8_to_wstring(args), win.utf8_to_wstring(exe_directory()), win.SW_SHOWNORMAL)
	return uintptr(rawptr(r)) > 32
}

// Same file path (case-insensitive, either slash, surrounding quotes / spaces ignored).
paths_equal :: proc(a, b: string) -> bool {
	if a == "" || b == "" do return false
	norm :: proc(p: string) -> string {
		c, _ := filepath.clean(strings.trim(strings.trim_space(p), `"`), context.temp_allocator)
		c, _ = strings.replace_all(c, "/", "\\", context.temp_allocator)
		return c
	}
	return eq_fold(norm(a), norm(b))
}

// A web page in the default browser.
open_url :: proc(url: string) {
	win.ShellExecuteW(nil, win.L("open"), win.utf8_to_wstring(url), nil, nil, win.SW_SHOWNORMAL)
}

// ======== app_locate ========

// Finds an app that's already installed on this PC (app.lua `locate`, see stores.odin).
// Each candidate is either
//   "reg:HKCU\Software\Valve\Steam\SteamExe"      registry value (last part = value name; HKLM also
//                                                  tries the 32-bit view), or
//   "%ProgramFiles(x86)%\Steam\steam.exe"          a path, environment variables expanded.
// A candidate may name the exe itself or the folder holding `exe`. First existing file wins.

app_locate :: proc(candidates: []string, exe: string) -> string {
	for cand in candidates {
		c := strings.trim_space(cand)
		values: [2]string
		if strings.has_prefix(c, "reg:") {
			values = reg_locate_values(c[4:])
		} else {
			values[0] = expand_env(c)
		}
		for v in values {
			p := strings.trim(strings.trim_space(v), "\"")
			if p == "" do continue
			p, _ = strings.replace_all(p, "/", "\\", context.temp_allocator)
			if os.is_file(p) do return p
			if exe != "" {
				full := path_join({p, filepath.base(exe)})
				if os.is_file(full) do return full
			}
		}
	}
	return ""
}

// "HKLM\SOFTWARE\Valve\Steam\InstallPath" -> the value (HKLM: 64-bit view, then 32-bit view).
reg_locate_values :: proc(spec: string) -> (out: [2]string) {
	s, _ := strings.replace_all(spec, "/", "\\", context.temp_allocator)
	first := strings.index_byte(s, '\\')
	last := strings.last_index_byte(s, '\\')
	if first < 0 || last <= first do return
	root_name := ascii_upper(s[:first], context.temp_allocator)
	subkey, name := s[first + 1:last], s[last + 1:]
	switch root_name {
	case "HKCU", "HKEY_CURRENT_USER": out[0] = reg_read_value(win.HKEY_CURRENT_USER, subkey, name, 0)
	case "HKLM", "HKEY_LOCAL_MACHINE":
		out[0] = reg_read_value(win.HKEY_LOCAL_MACHINE, subkey, name, RRF_SUBKEY_WOW6464KEY)
		out[1] = reg_read_value(win.HKEY_LOCAL_MACHINE, subkey, name, RRF_SUBKEY_WOW6432KEY)
	}
	return
}

RRF_RT_REG_EXPAND_SZ :: 0x00000004
RRF_SUBKEY_WOW6464KEY :: 0x00010000
RRF_SUBKEY_WOW6432KEY :: 0x00020000

// REG_SZ / REG_EXPAND_SZ (expanded) value, "" when missing.
reg_read_value :: proc(root: win.HKEY, subkey, name: string, view: u32) -> string {
	buf: [1024]u16
	size := u32(size_of(buf))
	status := win.RegGetValueW(root, win.utf8_to_wstring(subkey), win.utf8_to_wstring(name), win.RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | view, nil, raw_data(buf[:]), &size)
	if status != 0 do return ""
	n := int(size / 2)
	if n > 0 && buf[n - 1] == 0 do n -= 1
	return wide_to_utf8(raw_data(buf[:]), n)
}

expand_env :: proc(s: string) -> string {
	if strings.index_byte(s, '%') < 0 do return s
	buf: [1024]u16
	n := win.ExpandEnvironmentStringsW(win.utf8_to_wstring(s), raw_data(buf[:]), len(buf))
	if n == 0 || n > len(buf) do return s
	return wide_to_utf8(raw_data(buf[:]), int(n) - 1)
}

// Runs exe with args in dir and waits (up to timeout_ms) for it to exit. Used for app installers /
// uninstallers; safe on worker threads. ran = false when it couldn't start or timed out.
run_and_wait :: proc(exe, args, dir: string, timeout_ms: u32) -> (code: u32, ran: bool) {
	cmd := args != "" ? fmt.tprintf("\"%s\" %s", exe, args) : fmt.tprintf("\"%s\"", exe)
	si := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW)}
	pi: win.PROCESS_INFORMATION
	if !win.CreateProcessW(win.utf8_to_wstring(exe), win.utf8_to_wstring(cmd), nil, nil, false, 0, nil, win.utf8_to_wstring(dir), &si, &pi) {
		return 0, false
	}
	defer win.CloseHandle(pi.hProcess)
	defer win.CloseHandle(pi.hThread)
	if win.WaitForSingleObject(pi.hProcess, timeout_ms) != win.WAIT_OBJECT_0 do return 0, false
	win.GetExitCodeProcess(pi.hProcess, &code)
	return code, true
}

// ======== crash log ========

// Crash log (APP/crash.log): an unhandled exception writes its code, faulting module + offset
// and the last crash_note() step; Odin panics / bounds errors print their source location to
// stderr, which is pointed at the same file. The shell supervisor (main.odin shell_supervise)
// restarts a Saber that died this way.

CRASH_LOG :: "crash.log"
SM_SHUTTINGDOWN :: 0x2000

foreign import kernel32_crash "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32_crash {
	SetStdHandle :: proc(nStdHandle: win.DWORD, hHandle: win.HANDLE) -> win.BOOL ---
	GetModuleHandleExW :: proc(dwFlags: win.DWORD, lpModuleName: rawptr, phModule: ^win.HMODULE) -> win.BOOL ---
	SetErrorMode :: proc(uMode: win.UINT) -> win.UINT ---
	RtlCaptureStackBackTrace :: proc(FramesToSkip, FramesToCapture: win.DWORD, BackTrace: [^]rawptr, BackTraceHash: ^win.DWORD) -> win.WORD ---
	GetCurrentThreadId :: proc() -> win.DWORD ---
}

SEM_NOGPFAULTERRORBOX :: 0x0002

GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS :: 0x4
GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT :: 0x2
STD_ERROR_HANDLE :: ~win.DWORD(0) - 12 + 1

// Last thing Saber started doing; written into the crash log. Fixed buffer: the
// exception handler must not allocate.
crash_step_buf: [160]u8
crash_step_len: int
crash_log_handle: win.HANDLE

crash_note :: proc(format: string, args: ..any) {
	s := fmt.bprintf(crash_step_buf[:], format, ..args)
	crash_step_len = len(s)
}

crash_log_path :: proc() -> string {
	return path_join({exe_directory(), CRASH_LOG})
}

// Appends one timestamped line (normal code paths only, it allocates).
crash_log_line :: proc(format: string, args: ..any) {
	now := time.now()
	y, mo, d := time.date(now)
	hh, mm, ss := time.clock(now)
	line := fmt.tprintf("%04d-%02d-%02d %02d:%02d:%02d  %s\r\n", y, int(mo), d, hh, mm, ss, fmt.tprintf(format, ..args))
	if crash_log_handle != nil {
		n: win.DWORD
		win.WriteFile(crash_log_handle, raw_data(line), win.DWORD(len(line)), &n, nil)
		return
	}
	f, err := os.open(crash_log_path(), {.Write, .Create, .Append})
	if err != nil do return
	defer os.close(f)
	os.write_string(f, line)
}

crash_open_log :: proc() -> win.HANDLE {
	h := win.CreateFileW(
		win.utf8_to_wstring(crash_log_path()),
		win.FILE_APPEND_DATA,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE,
		nil,
		win.OPEN_ALWAYS,
		win.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	return h == win.INVALID_HANDLE_VALUE ? nil : h
}

// Call first thing in the Saber process that draws (supervised or not).
crash_init :: proc(supervised: bool) {
	crash_log_handle = crash_open_log()
	if crash_log_handle != nil {
		// a GUI exe has no stderr: Odin's panic / bounds-check messages land in the log
		SetStdHandle(STD_ERROR_HANDLE, crash_log_handle)
	}
	win.SetUnhandledExceptionFilter(crash_filter)
	if supervised {
		// no "Saber has stopped working" box: nobody may be there to close it, and the
		// dead process would linger until someone did, so the supervisor couldn't restart it
		SetErrorMode(SetErrorMode(0) | SEM_NOGPFAULTERRORBOX)
	}
}

crash_filter :: proc "system" (info: ^win.EXCEPTION_POINTERS) -> win.LONG {
	if crash_log_handle == nil || info == nil || info.ExceptionRecord == nil do return win.EXCEPTION_CONTINUE_SEARCH
	rec := info.ExceptionRecord
	addr := uintptr(rec.ExceptionAddress)

	// faulting module + offset, without allocating
	mod: win.HMODULE
	name_w: [260]u16
	name_n: win.DWORD
	if GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, rawptr(addr), &mod) {
		name_n = win.GetModuleFileNameW(mod, raw_data(name_w[:]), len(name_w))
	}
	// file name only, narrowed (module names are ASCII in practice)
	start := 0
	for i in 0 ..< int(name_n) do if name_w[i] == '\\' || name_w[i] == '/' do start = i + 1
	name: [128]u8
	nl := 0
	for i in start ..< int(name_n) {
		if nl >= len(name) do break
		ch := name_w[i]
		name[nl] = ch < 128 ? u8(ch) : '?'
		nl += 1
	}

	buf: [1024]u8
	n := 0
	put :: proc "contextless" (buf: []u8, n: ^int, s: string) {
		for i in 0 ..< len(s) {
			if n^ >= len(buf) do return
			buf[n^] = s[i]
			n^ += 1
		}
	}
	put_hex :: proc "contextless" (buf: []u8, n: ^int, v: u64, digits: int) {
		HEX := "0123456789ABCDEF"
		for i := digits - 1; i >= 0; i -= 1 {
			if n^ >= len(buf) do return
			buf[n^] = HEX[(v >> (u64(i) * 4)) & 0xF]
			n^ += 1
		}
	}
	put(buf[:], &n, "\r\n*** CRASH  exception 0x")
	put_hex(buf[:], &n, u64(rec.ExceptionCode), 8)
	put(buf[:], &n, "  at ")
	if nl > 0 {
		put(buf[:], &n, string(name[:nl]))
		put(buf[:], &n, "+0x")
		put_hex(buf[:], &n, u64(addr - uintptr(mod)), 8)
	} else {
		put(buf[:], &n, "0x")
		put_hex(buf[:], &n, u64(addr), 16)
	}
	if rec.ExceptionCode == win.EXCEPTION_ACCESS_VIOLATION && rec.NumberParameters >= 2 {
		put(buf[:], &n, uintptr(rec.ExceptionInformation[0]) == 0 ? "  reading 0x" : "  writing 0x")
		put_hex(buf[:], &n, u64(uintptr(rec.ExceptionInformation[1])), 16)
	}
	// the crashing thread's stack (the filter runs on it): Saber.exe frames, symbolize with the matching Saber.pdb
	put(buf[:], &n, "\r\n    thread 0x")
	put_hex(buf[:], &n, u64(GetCurrentThreadId()), 5)
	put(buf[:], &n, "  stack:")
	frames: [48]rawptr
	got := int(RtlCaptureStackBackTrace(0, len(frames), raw_data(frames[:]), nil))
	exe_mod: win.HMODULE
	GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, nil, &exe_mod)
	shown := 0
	for i in 0 ..< got {
		fm: win.HMODULE
		if !GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, frames[i], &fm) || fm != exe_mod do continue
		put(buf[:], &n, " +0x")
		put_hex(buf[:], &n, u64(uintptr(frames[i]) - uintptr(fm)), 6)
		shown += 1
		if shown >= 24 do break
	}
	put(buf[:], &n, "\r\n    while: ")
	put(buf[:], &n, crash_step_len > 0 ? string(crash_step_buf[:crash_step_len]) : "(nothing noted)")
	put(buf[:], &n, "\r\n")
	written: win.DWORD
	win.WriteFile(crash_log_handle, raw_data(buf[:]), win.DWORD(n), &written, nil)
	win.FlushFileBuffers(crash_log_handle)
	return win.EXCEPTION_CONTINUE_SEARCH // let Windows end the process; the supervisor restarts it
}

// Windows is logging off / shutting down (a Saber that ends now didn't crash).
shutting_down :: proc() -> bool {
	return GetSystemMetrics != nil && GetSystemMetrics(SM_SHUTTINGDOWN) != 0
}

// ======== disc ========

// Raw optical drive access for disc.odin / install.odin, through the CD-ROM IOCTLs.

IOCTL_CDROM_READ_TOC :: 0x00024000
IOCTL_CDROM_RAW_READ :: 0x0002403E
IOCTL_CDROM_READ_TOC_EX :: 0x00024054
IOCTL_CDROM_GET_CONFIGURATION :: 0x00024058
CDROM_READ_TOC_EX_FORMAT_FULL_TOC :: 2

Disc_Handle :: win.HANDLE

RAW_READ_INFO :: struct #packed {
	disk_offset:  i64,
	sector_count: u32,
	track_mode:   u32,
}

Get_Configuration_Input :: struct {
	feature:      u32, // 0 = profile list
	request_type: u32, // 1 = current
	reserved:     [2]rawptr,
}

disc_open :: proc(letter: u8) -> (Disc_Handle, bool) {
	path := fmt.tprintf(`\\.\%c:`, letter)
	h := win.CreateFileW(win.utf8_to_wstring(path), win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE, nil, win.OPEN_EXISTING, 0, nil)
	return h, h != win.INVALID_HANDLE_VALUE
}

disc_close :: proc(h: Disc_Handle) {
	win.CloseHandle(h)
}

// The calling thread's last OS error code (after a failed disc_open, spawn_process...).
last_error :: proc() -> int {
	return int(win.GetLastError())
}

// The MMC READ TOC (format 0, MSF addresses) response: 4-byte header + 8 bytes per track.
disc_read_toc_raw :: proc(h: Disc_Handle, raw: []u8) -> bool {
	got: u32
	return bool(win.DeviceIoControl(h, IOCTL_CDROM_READ_TOC, nil, 0, &raw[0], u32(len(raw)), &got, nil))
}

// The MMC READ TOC full TOC (format 2, MSF) from session 1: 4-byte header + 11 bytes per descriptor.
disc_read_full_toc_raw :: proc(h: Disc_Handle, raw: []u8) -> (got: int, ok: bool) {
	input: [4]u8
	input[0] = CDROM_READ_TOC_EX_FORMAT_FULL_TOC | 0x80 // Format (low 4 bits), Msf (top bit)
	input[1] = 1 // first session
	n: u32
	if !win.DeviceIoControl(h, IOCTL_CDROM_READ_TOC_EX, &input[0], len(input), &raw[0], u32(len(raw)), &n, nil) do return
	return int(n), true
}

// len(buf) / ISO_SECTOR user-data sectors starting at lba.
disc_read_user :: proc(h: Disc_Handle, lba: int, buf: []u8) -> bool {
	got: u32
	return bool(win.SetFilePointerEx(h, win.LARGE_INTEGER(i64(lba) * ISO_SECTOR), nil, win.FILE_BEGIN)) &&
		bool(win.ReadFile(h, &buf[0], u32(len(buf)), &got, nil)) && got == u32(len(buf))
}

// n raw 2352-byte sectors starting at lba; `mode` is a TRACK_MODE_*.
disc_read_raw :: proc(h: Disc_Handle, lba, n: int, mode: u32, dst: []u8) -> bool {
	info := RAW_READ_INFO{disk_offset = i64(lba) * ISO_SECTOR, sector_count = u32(n), track_mode = mode}
	got: u32
	return bool(win.DeviceIoControl(h, IOCTL_CDROM_RAW_READ, &info, size_of(info), &dst[0], u32(n * RAW_SECTOR), &got, nil)) && got == u32(n * RAW_SECTOR)
}

// The drive's current MMC profile (0x08 CD-ROM, 0x09 CD-R, 0x10 DVD-ROM, 0x1A DVD+RW, ...); 0 = unknown.
disc_profile :: proc(h: Disc_Handle) -> u16 {
	input := Get_Configuration_Input{feature = 0, request_type = 1}
	out: [8]byte
	got: u32
	if !win.DeviceIoControl(h, IOCTL_CDROM_GET_CONFIGURATION, &input, size_of(input), &out[0], len(out), &got, nil) || got < 8 do return 0
	return u16(out[6]) << 8 | u16(out[7])
}

// ======== drives ========

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "stdcall")
foreign kernel32 {
	GetLogicalDrives :: proc() -> u32 ---
	GetLocalTime :: proc(st: ^win.SYSTEMTIME) ---
	CreateMutexW :: proc(lpMutexAttributes: rawptr, bInitialOwner: win.BOOL, lpName: win.LPCWSTR) -> win.HANDLE ---
	GetDriveTypeW :: proc(lpRootPathName: win.LPCWSTR) -> u32 ---
	GetVolumeInformationW :: proc(
		lpRootPathName: win.LPCWSTR,
		lpVolumeNameBuffer: win.LPWSTR,
		nVolumeNameSize: u32,
		lpVolumeSerialNumber: ^u32,
		lpMaximumComponentLength: ^u32,
		lpFileSystemFlags: ^u32,
		lpFileSystemNameBuffer: win.LPWSTR,
		nFileSystemNameSize: u32,
	) -> win.BOOL ---
}

current_drive_mask :: proc() -> u32 {
	return GetLogicalDrives()
}

is_system_drive :: proc(letter: rune) -> bool {
	sys := os.get_env("SystemDrive", context.temp_allocator)
	return sys == "" ? letter == 'C' : eq_fold(fmt.tprintf("%c:", letter), sys)
}

drive_type :: proc(letter: rune) -> u32 {
	root_w := [4]u16{u16(letter), ':', '\\', 0}
	return GetDriveTypeW(win.LPCWSTR(raw_data(root_w[:])))
}

// "F:\" (temp)
drive_root :: proc(letter: rune) -> string {
	return fmt.tprintf("%c:\\", letter)
}

// "F:\PSP_GAME\PARAM.SFO" (temp)
drive_path :: proc(letter: rune, parts: ..string) -> string {
	return fmt.tprintf("%c:\\%s", letter, strings.join(parts, "\\", context.temp_allocator))
}

// The volume's name, else "F:" (temp).
volume_label :: proc(letter: rune) -> string {
	root_w := [4]u16{u16(letter), ':', '\\', 0}
	name: [261]u16
	ok := GetVolumeInformationW(win.LPCWSTR(raw_data(root_w[:])), raw_data(name[:]), u32(len(name)), nil, nil, nil, nil, 0)
	if ok && name[0] != 0 do return wide_to_utf8(raw_data(name[:]), -1)
	return fmt.tprintf("%c:", letter)
}

volume_serial :: proc(letter: u8) -> (serial: u32, present: bool) {
	root := [4]u16{u16(letter), ':', '\\', 0}
	ok := GetVolumeInformationW(win.LPCWSTR(raw_data(root[:])), nil, 0, &serial, nil, nil, nil, 0)
	return serial, bool(ok)
}

// The volume's file system ("NTFS", "exFAT", "FAT32"...; "" = unknown; temp). Like volume_label,
// never on an optical drive from the main thread.
volume_fs_name :: proc(letter: u8) -> string {
	root := [4]u16{u16(letter), ':', '\\', 0}
	name: [64]u16
	if !GetVolumeInformationW(win.LPCWSTR(raw_data(root[:])), nil, 0, nil, nil, nil, raw_data(name[:]), u32(len(name))) do return ""
	return wide_to_utf8(raw_data(name[:]), -1)
}

// Bytes this user may still write on the volume holding `dir` (which must exist); false = unknown.
disk_free_bytes :: proc(dir: string) -> (i64, bool) {
	free: win.ULARGE_INTEGER
	if !win.GetDiskFreeSpaceExW(win.utf8_to_wstring(dir), &free, nil, nil) do return 0, false
	return i64(free), true
}

// ======== hw_gl ========

// WGL side of retro_hw.odin: the core's GL context, sharing objects with raylib's.

Hw_Gl :: struct {
	hdc:      win.HDC,   // raylib's window
	core_wnd: win.HWND,  // hidden 1x1 window the core's context is current on
	core_hdc: win.HDC,
	main_ctx: win.HGLRC, // raylib's
	core_ctx: win.HGLRC,
	opengl32: win.HMODULE,
}

hw_gl_proc_address :: proc "contextless" (g: ^Hw_Gl, sym: cstring) -> rawptr {
	p := win.wglGetProcAddress(sym)
	switch uintptr(p) {
	case 0, 1, 2, 3, ~uintptr(0): p = win.GetProcAddress(g.opengl32, sym)
	}
	return p
}

// Brings the Vulkan driver up once, before any GL context exists. Some AMD OpenGL drivers
// (seen with 27.20.14044 on a Radeon + GeForce laptop) break every live GL context the
// first time Vulkan initialises in the process, and PPSSPP probes Vulkan while starting,
// which crashed Saber in atio6axx.dll. Once warmed up here, later probes are harmless.
// Call before InitWindow.
hw_gl_prepare_driver :: proc() {
	Instance_Create_Info :: struct {
		s_type:                           i32, // VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO = 1
		next:                             rawptr,
		flags:                            u32,
		application_info:                 rawptr,
		enabled_layer_count:              u32,
		enabled_layer_names:              rawptr,
		enabled_extension_count:          u32,
		enabled_extension_names:          rawptr,
	}
	Get_Instance_Proc :: proc "system" (instance: rawptr, name: cstring) -> rawptr
	Create_Instance :: proc "system" (info: ^Instance_Create_Info, alloc: rawptr, instance: ^rawptr) -> i32
	Enumerate_Devices :: proc "system" (instance: rawptr, count: ^u32, devices: rawptr) -> i32
	Destroy_Instance :: proc "system" (instance: rawptr, alloc: rawptr)

	lib := win.LoadLibraryW(win.L("vulkan-1.dll"))
	if lib == nil do return // no Vulkan driver: nothing to warm up
	defer win.FreeLibrary(lib)
	get_proc := Get_Instance_Proc(win.GetProcAddress(lib, "vkGetInstanceProcAddr"))
	if get_proc == nil do return
	create := Create_Instance(get_proc(nil, "vkCreateInstance"))
	if create == nil do return
	info := Instance_Create_Info{s_type = 1}
	instance: rawptr
	if create(&info, nil, &instance) != 0 || instance == nil do return
	if enumerate := Enumerate_Devices(get_proc(instance, "vkEnumeratePhysicalDevices")); enumerate != nil {
		n: u32
		enumerate(instance, &n, nil)
	}
	if destroy := Destroy_Instance(get_proc(instance, "vkDestroyInstance")); destroy != nil do destroy(instance, nil)
}

// Remembers raylib's (current) context.
hw_gl_bind_main :: proc(g: ^Hw_Gl) -> bool {
	g.hdc = win.wglGetCurrentDC()
	g.main_ctx = win.wglGetCurrentContext()
	if g.hdc == nil || g.main_ctx == nil do return false
	g.opengl32 = win.LoadLibraryW(win.L("opengl32.dll"))
	if win.wglCreateContextAttribsARB == nil do win.wglCreateContextAttribsARB = auto_cast win.wglGetProcAddress("wglCreateContextAttribsARB")
	return win.wglCreateContextAttribsARB != nil
}

// The core's own drawable: a hidden window with a plain (single-sample) pixel format. raylib's
// window is 4x MSAA, and Dolphin refuses to start its video backend (then crashes on the first
// GPU command) when the default framebuffer of its context is multisampled. Cores draw into
// Saber's FBO, so this window's own buffer is never shown. nil = fall back to raylib's DC.
hw_gl_core_surface :: proc(g: ^Hw_Gl) -> win.HDC {
	if g.core_hdc != nil do return g.core_hdc
	wnd := CreateWindowExW(0, win.L("STATIC"), win.L("SaberCoreGL"), win.WS_POPUP, 0, 0, 1, 1, nil, nil, nil, nil)
	if wnd == nil do return nil
	hdc := GetDC(wnd)
	pfd := win.PIXELFORMATDESCRIPTOR {
		nSize        = size_of(win.PIXELFORMATDESCRIPTOR),
		nVersion     = 1,
		dwFlags      = win.PFD_DRAW_TO_WINDOW | win.PFD_SUPPORT_OPENGL | win.PFD_DOUBLEBUFFER,
		iPixelType   = win.PFD_TYPE_RGBA,
		cColorBits   = 32,
		cAlphaBits   = 8,
		cDepthBits   = 24,
		cStencilBits = 8,
		iLayerType   = win.PFD_MAIN_PLANE,
	}
	// ChoosePixelFormat never returns a multisampled format
	if format := win.ChoosePixelFormat(hdc, &pfd); hdc == nil || format == 0 || !win.SetPixelFormat(hdc, format, &pfd) {
		if hdc != nil do ReleaseDC(wnd, hdc)
		DestroyWindow(wnd)
		return nil
	}
	g.core_wnd, g.core_hdc = wnd, hdc
	return hdc
}

hw_gl_create :: proc(g: ^Hw_Gl, major, minor: i32, core: bool) -> bool {
	profile: i32 = core ? win.WGL_CONTEXT_CORE_PROFILE_BIT_ARB : win.WGL_CONTEXT_COMPATIBILITY_PROFILE_BIT_ARB
	attribs := [?]i32 {
		win.WGL_CONTEXT_MAJOR_VERSION_ARB, major,
		win.WGL_CONTEXT_MINOR_VERSION_ARB, minor,
		win.WGL_CONTEXT_PROFILE_MASK_ARB, profile,
		0,
	}
	if hdc := hw_gl_core_surface(g); hdc != nil {
		g.core_ctx = win.wglCreateContextAttribsARB(hdc, rawptr(g.main_ctx), &attribs[0])
		if g.core_ctx != nil do return true
	}
	g.core_ctx = win.wglCreateContextAttribsARB(g.hdc, rawptr(g.main_ctx), &attribs[0])
	if g.core_ctx == nil do return false // this GL version isn't available: the caller tries the next
	// the version is fine but the driver wouldn't share across pixel formats: stay on raylib's window
	if g.core_hdc != nil {
		ReleaseDC(g.core_wnd, g.core_hdc)
		DestroyWindow(g.core_wnd)
		g.core_wnd, g.core_hdc = nil, nil
	}
	return true
}

hw_gl_use_core :: proc(g: ^Hw_Gl) {
	win.wglMakeCurrent(g.core_hdc != nil ? g.core_hdc : g.hdc, g.core_ctx)
}

hw_gl_use_main :: proc(g: ^Hw_Gl) {
	win.wglMakeCurrent(g.hdc, g.main_ctx)
}

// Call with raylib's context current.
hw_gl_destroy :: proc(g: ^Hw_Gl) {
	if g.core_ctx != nil do win.wglDeleteContext(g.core_ctx)
	if g.core_hdc != nil do ReleaseDC(g.core_wnd, g.core_hdc)
	if g.core_wnd != nil do DestroyWindow(g.core_wnd)
	if g.opengl32 != nil do win.FreeLibrary(g.opengl32)
	g^ = {}
}

// ======== movies ========

// Windows side of movies.odin: Explorer thumbnails, hidden helper processes, players.

MOVIE_PLAYER_HINT :: "Install VLC (preferred) or Windows Media Player"

@(thread_local) movie_com_ready: bool // COM is initialised per thread

// {bcc18b79-ba16-442f-80c4-8a59c30c463b}
IID_IShellItemImageFactory := &win.GUID{0xbcc18b79, 0xba16, 0x442f, {0x80, 0xc4, 0x8a, 0x59, 0xc3, 0x0c, 0x46, 0x3b}}

SIIGBF_RESIZETOFIT    :: 0x00
SIIGBF_BIGGERSIZEOK   :: 0x01
SIIGBF_THUMBNAILONLY  :: 0x08
SIIGBF_WIDETHUMBNAILS :: 0x40
SIIGBF_SCALEUP        :: 0x100

IShellItemImageFactory :: struct #raw_union {
	#subtype IUnknown: win.IUnknown,
	using Vtbl:        ^IShellItemImageFactoryVtbl,
}
IShellItemImageFactoryVtbl :: struct {
	using IUnknownVtbl: win.IUnknownVtbl,
	GetImage: proc "system" (this: ^IShellItemImageFactory, size: win.SIZE, flags: win.DWORD, phbm: ^win.HBITMAP) -> win.HRESULT,
}

ensure_movie_com :: proc() {
	if movie_com_ready do return
	hr := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	movie_com_ready = win.SUCCEEDED(int(hr)) || i32(hr) == -2147417850 // already inited / RPC_E_CHANGED_MODE
}

extract_thumb_shell :: proc(video_path, dest_png: string) -> bool {
	img, ok := shell_image(video_path, 640, 360)
	if !ok do return false
	defer rl.UnloadImage(img)
	if img.width < 64 || img.height < 64 do return false
	return rl.ExportImage(img, strings.clone_to_cstring(dest_png, context.temp_allocator))
}

// Decodes anything Explorer can thumbnail (video frames, and JPG/WebP images that
// this raylib build can't load) into an RGBA image no larger than ~w x h.
// still = a picture file: keep its exact aspect (no wide thumbnail frame).
shell_image :: proc(path: string, w, h: i32, still := false) -> (rl.Image, bool) {
	ensure_movie_com()
	win_path, _ := strings.replace_all(path, "/", "\\", context.temp_allocator) // the shell needs backslashes
	item_ptr: rawptr
	hr := win.SHCreateItemFromParsingName(win.utf8_to_wstring(win_path), nil, win.IID_IShellItem, &item_ptr)
	if !win.SUCCEEDED(int(hr)) || item_ptr == nil do return {}, false
	item := (^win.IShellItem)(item_ptr)
	defer item.Release((^win.IUnknown)(item))

	fac_ptr: rawptr
	hr = item.QueryInterface((^win.IUnknown)(item), IID_IShellItemImageFactory, &fac_ptr)
	if !win.SUCCEEDED(int(hr)) || fac_ptr == nil do return {}, false
	fac := (^IShellItemImageFactory)(fac_ptr)
	defer fac.Release((^win.IUnknown)(fac))

	hbm: win.HBITMAP
	sz := win.SIZE{cx = w, cy = h}
	flags := still ? win.DWORD(SIIGBF_RESIZETOFIT) : win.DWORD(SIIGBF_BIGGERSIZEOK | SIIGBF_WIDETHUMBNAILS | SIIGBF_SCALEUP)
	hr = fac.GetImage(fac, sz, flags, &hbm)
	if !win.SUCCEEDED(int(hr)) || hbm == nil do hr = fac.GetImage(fac, sz, win.DWORD(SIIGBF_THUMBNAILONLY | SIIGBF_BIGGERSIZEOK), &hbm)
	if !win.SUCCEEDED(int(hr)) || hbm == nil do return {}, false
	defer win.DeleteObject(win.HGDIOBJ(hbm))
	return hbitmap_to_image(hbm)
}

hbitmap_to_image :: proc(hbm: win.HBITMAP) -> (rl.Image, bool) {
	bm: win.BITMAP
	if win.GetObjectW(win.HANDLE(hbm), i32(size_of(bm)), &bm) == 0 || bm.bmWidth <= 0 || bm.bmHeight <= 0 do return {}, false
	w := int(bm.bmWidth)
	h := int(bm.bmHeight)
	hdc := win.CreateCompatibleDC(nil)
	if hdc == nil do return {}, false
	defer win.DeleteDC(hdc)
	old := win.SelectObject(hdc, win.HGDIOBJ(hbm))
	defer win.SelectObject(hdc, old)

	info: win.BITMAPINFO
	info.bmiHeader.biSize = size_of(win.BITMAPINFOHEADER)
	info.bmiHeader.biWidth = win.LONG(w)
	info.bmiHeader.biHeight = -win.LONG(h)
	info.bmiHeader.biPlanes = 1
	info.bmiHeader.biBitCount = 32
	info.bmiHeader.biCompression = 0

	pixels := rl.MemAlloc(c.uint(w * h * 4))
	if pixels == nil do return {}, false
	got := win.GetDIBits(hdc, hbm, 0, u32(h), pixels, &info, 0)
	if got == 0 {
		rl.MemFree(pixels)
		return {}, false
	}
	bytes := ([^]u8)(pixels)
	n := w * h
	for i in 0 ..< n {
		o := i * 4
		b := bytes[o]
		bytes[o] = bytes[o + 2]
		bytes[o + 2] = b
		bytes[o + 3] = 255
	}
	img: rl.Image
	img.data = pixels
	img.width = i32(w)
	img.height = i32(h)
	img.mipmaps = 1
	img.format = .UNCOMPRESSED_R8G8B8A8
	return img, true
}

// The first of `paths` that exists.
first_existing :: proc(paths: ..string) -> (string, bool) {
	for p in paths do if os.exists(p) do return p, true
	return "", false
}

find_ffmpeg_exe :: proc() -> (string, bool) {
	if p, ok := first_existing(`C:\ffmpeg\bin\ffmpeg.exe`, `C:\Program Files\ffmpeg\bin\ffmpeg.exe`, `C:\Program Files (x86)\ffmpeg\bin\ffmpeg.exe`); ok do return p, true
	return "ffmpeg.exe", true // from PATH
}

run_hidden_process :: proc(exe, cmd: string, timeout_ms: u32) -> bool {
	cmd_w: [4096]u16
	_ = win.utf8_to_wstring(cmd_w[:], cmd)
	si: win.STARTUPINFOW
	si.cb = size_of(si)
	si.dwFlags = win.STARTF_USESHOWWINDOW
	si.wShowWindow = u16(win.SW_HIDE)
	pi: win.PROCESS_INFORMATION
	app_name: win.wstring
	if exe != "" && filepath.is_abs(exe) do app_name = win.utf8_to_wstring(exe)
	created := win.CreateProcessW(
		app_name,
		win.wstring(raw_data(cmd_w[:])),
		nil,
		nil,
		false,
		win.CREATE_UNICODE_ENVIRONMENT | win.CREATE_NO_WINDOW,
		nil,
		nil,
		&si,
		&pi,
	)
	if !created do return false
	wait := win.WaitForSingleObject(pi.hProcess, timeout_ms)
	if wait != win.WAIT_OBJECT_0 do win.TerminateProcess(pi.hProcess, 1)
	code: win.DWORD
	win.GetExitCodeProcess(pi.hProcess, &code)
	win.CloseHandle(pi.hProcess)
	win.CloseHandle(pi.hThread)
	return wait == win.WAIT_OBJECT_0 && code == 0
}

find_vlc_exe :: proc() -> (string, bool) {
	return first_existing(`C:\Program Files\VideoLAN\VLC\vlc.exe`, `C:\Program Files (x86)\VideoLAN\VLC\vlc.exe`)
}

find_wmp_exe :: proc() -> (string, bool) {
	return first_existing(`C:\Program Files\Windows Media Player\wmplayer.exe`, `C:\Program Files (x86)\Windows Media Player\wmplayer.exe`)
}

movie_player :: proc() -> (exe, args_prefix, name: string, ok: bool) {
	if v, found := find_vlc_exe(); found do return v, "--fullscreen --play-and-exit --no-video-title-show", "VLC", true
	if w, found := find_wmp_exe(); found do return w, "/fullscreen", "Windows Media Player", true
	return "", "", "", false
}

// Worker threads that call shell_image (fileexplorer.odin thumbnails) need their own COM apartment.
thumbs_com_init :: proc() {
	win.CoInitializeEx(nil, .APARTMENTTHREADED)
}

// ======== online ========

// wininet transport for net.odin (http_fetch / download_fetch).

HINTERNET :: distinct rawptr

InternetOpenW: proc "system" (agent: win.LPCWSTR, access: u32, proxy, bypass: win.LPCWSTR, flags: u32) -> HINTERNET
InternetOpenUrlW: proc "system" (h: HINTERNET, url, headers: win.LPCWSTR, headers_len: u32, flags: u32, ctx: uintptr) -> HINTERNET
InternetReadFile: proc "system" (h: HINTERNET, buf: rawptr, to_read: u32, read: ^u32) -> win.BOOL
InternetCloseHandle: proc "system" (h: HINTERNET) -> win.BOOL
HttpQueryInfoW: proc "system" (h: HINTERNET, level: u32, buf: rawptr, len: ^u32, index: ^u32) -> win.BOOL

HTTP_QUERY_STATUS_CODE :: 19
HTTP_QUERY_CONTENT_LENGTH :: 5
HTTP_QUERY_FLAG_NUMBER :: 0x20000000
INTERNET_FLAG_RELOAD :: 0x80000000
INTERNET_FLAG_NO_UI :: 0x00000200

wininet_lock: sync.Mutex

load_wininet :: proc() -> bool {
	sync.mutex_lock(&wininet_lock)
	defer sync.mutex_unlock(&wininet_lock)
	if InternetOpenW != nil do return true
	m := win.LoadLibraryW(win.L("wininet.dll"))
	if m == nil do return false
	InternetOpenW = auto_cast win.GetProcAddress(m, "InternetOpenW")
	InternetOpenUrlW = auto_cast win.GetProcAddress(m, "InternetOpenUrlW")
	InternetReadFile = auto_cast win.GetProcAddress(m, "InternetReadFile")
	InternetCloseHandle = auto_cast win.GetProcAddress(m, "InternetCloseHandle")
	HttpQueryInfoW = auto_cast win.GetProcAddress(m, "HttpQueryInfoW")
	return InternetOpenW != nil && InternetOpenUrlW != nil && InternetReadFile != nil && InternetCloseHandle != nil && HttpQueryInfoW != nil
}

// One HTTP(S) GET in progress: http_open, then http_status / http_length / http_read, http_close.
Http_Conn :: struct {
	session, request: HINTERNET,
}

// Opens `url` (headers: extra "Name: value" CRLF lines). err (temp) is set when it couldn't.
http_open :: proc(url, headers: string) -> (conn: Http_Conn, err: string) {
	if !load_wininet() do return {}, "wininet.dll unavailable"
	conn.session = InternetOpenW(win.L("Saber/1.0"), 0, nil, nil, 0)
	if conn.session == nil do return {}, "Couldn't start an internet session"
	wh: win.LPCWSTR = headers != "" ? win.utf8_to_wstring(headers) : nil
	conn.request = InternetOpenUrlW(conn.session, win.utf8_to_wstring(url), wh, wh != nil ? 0xFFFFFFFF : 0, INTERNET_FLAG_RELOAD | INTERNET_FLAG_NO_UI, 0)
	if conn.request == nil {
		err = fmt.tprintf("Couldn't connect (error %d)", win.GetLastError())
		InternetCloseHandle(conn.session)
		return {}, err
	}
	return conn, ""
}

http_close :: proc(conn: Http_Conn) {
	InternetCloseHandle(conn.request)
	InternetCloseHandle(conn.session)
}

// The response's status code (0 = unknown).
http_status :: proc(conn: Http_Conn) -> int {
	status: u32
	sz := u32(size_of(status))
	HttpQueryInfoW(conn.request, HTTP_QUERY_STATUS_CODE | HTTP_QUERY_FLAG_NUMBER, &status, &sz, nil)
	return int(status)
}

// Content-Length, 0 = not sent. Read as text: files can be over 4 GB.
http_length :: proc(conn: Http_Conn) -> i64 {
	length: i64
	lbuf: [32]u16
	lsz := u32(size_of(lbuf))
	if HttpQueryInfoW(conn.request, HTTP_QUERY_CONTENT_LENGTH, &lbuf[0], &lsz, nil) {
		for ch in lbuf[:lsz / 2] {
			if ch < '0' || ch > '9' do break
			length = length * 10 + i64(ch - '0')
		}
	}
	return length
}

// The next bytes of the body into buf; n = 0 at the end, ok = false when the connection dropped.
http_read :: proc(conn: Http_Conn, buf: []u8) -> (n: int, ok: bool) {
	got: u32
	if !InternetReadFile(conn.request, raw_data(buf), u32(len(buf)), &got) do return 0, false
	return int(got), true
}

// ======== websockets ========

// winhttp transport for net.odin's Ws_Exchange (wininet has no WebSockets; winhttp does, Windows 8+).
// Blocking calls, run on a worker thread: ws_open, then ws_send / ws_receive, ws_close.

WinHttpOpen: proc "system" (agent: win.LPCWSTR, access: u32, proxy, bypass: win.LPCWSTR, flags: u32) -> HINTERNET
WinHttpConnect: proc "system" (h: HINTERNET, server: win.LPCWSTR, port: u16, reserved: u32) -> HINTERNET
WinHttpOpenRequest: proc "system" (h: HINTERNET, verb, object, version, referrer: win.LPCWSTR, accept: rawptr, flags: u32) -> HINTERNET
WinHttpSetOption: proc "system" (h: HINTERNET, option: u32, buf: rawptr, len: u32) -> win.BOOL
WinHttpSetTimeouts: proc "system" (h: HINTERNET, resolve, connect, send, receive: c.int) -> win.BOOL
WinHttpSendRequest: proc "system" (h: HINTERNET, headers: win.LPCWSTR, headers_len: u32, optional: rawptr, optional_len, total_len: u32, ctx: uintptr) -> win.BOOL
WinHttpReceiveResponse: proc "system" (h: HINTERNET, reserved: rawptr) -> win.BOOL
WinHttpQueryHeaders: proc "system" (h: HINTERNET, level: u32, name: win.LPCWSTR, buf: rawptr, len: ^u32, index: ^u32) -> win.BOOL
WinHttpCloseHandle: proc "system" (h: HINTERNET) -> win.BOOL
WinHttpWebSocketCompleteUpgrade: proc "system" (h: HINTERNET, ctx: uintptr) -> HINTERNET
WinHttpWebSocketSend: proc "system" (h: HINTERNET, kind: u32, buf: rawptr, len: u32) -> u32
WinHttpWebSocketReceive: proc "system" (h: HINTERNET, buf: rawptr, len: u32, read: ^u32, kind: ^u32) -> u32
WinHttpWebSocketClose: proc "system" (h: HINTERNET, status: u16, reason: rawptr, reason_len: u32) -> u32

WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY :: 4
WINHTTP_FLAG_SECURE :: 0x00800000
WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET :: 114
WS_BINARY_MESSAGE :: 0
WS_BINARY_FRAGMENT :: 1
WS_UTF8_MESSAGE :: 2
WS_UTF8_FRAGMENT :: 3
WS_CLOSE :: 4

winhttp_lock: sync.Mutex

load_winhttp :: proc() -> bool {
	sync.mutex_lock(&winhttp_lock)
	defer sync.mutex_unlock(&winhttp_lock)
	if WinHttpOpen != nil do return true
	m := win.LoadLibraryW(win.L("winhttp.dll"))
	if m == nil do return false
	WinHttpOpen = auto_cast win.GetProcAddress(m, "WinHttpOpen")
	WinHttpConnect = auto_cast win.GetProcAddress(m, "WinHttpConnect")
	WinHttpOpenRequest = auto_cast win.GetProcAddress(m, "WinHttpOpenRequest")
	WinHttpSetOption = auto_cast win.GetProcAddress(m, "WinHttpSetOption")
	WinHttpSetTimeouts = auto_cast win.GetProcAddress(m, "WinHttpSetTimeouts")
	WinHttpSendRequest = auto_cast win.GetProcAddress(m, "WinHttpSendRequest")
	WinHttpReceiveResponse = auto_cast win.GetProcAddress(m, "WinHttpReceiveResponse")
	WinHttpQueryHeaders = auto_cast win.GetProcAddress(m, "WinHttpQueryHeaders")
	WinHttpCloseHandle = auto_cast win.GetProcAddress(m, "WinHttpCloseHandle")
	WinHttpWebSocketCompleteUpgrade = auto_cast win.GetProcAddress(m, "WinHttpWebSocketCompleteUpgrade")
	WinHttpWebSocketSend = auto_cast win.GetProcAddress(m, "WinHttpWebSocketSend")
	WinHttpWebSocketReceive = auto_cast win.GetProcAddress(m, "WinHttpWebSocketReceive")
	WinHttpWebSocketClose = auto_cast win.GetProcAddress(m, "WinHttpWebSocketClose")
	if WinHttpWebSocketCompleteUpgrade == nil || WinHttpWebSocketReceive == nil || WinHttpCloseHandle == nil {
		WinHttpOpen = nil // Windows 7: no WebSockets
		return false
	}
	return true
}

// One open WebSocket.
Ws_Conn :: struct {
	session, connect, socket: HINTERNET,
}

// Connects to a ws:// or wss:// URL. timeout_ms bounds connecting (receiving: see ws_abort).
// err (temp) is set when it couldn't.
ws_open :: proc(url: string, timeout_ms: u32) -> (conn: Ws_Conn, err: string) {
	if !load_winhttp() do return {}, "WebSockets need Windows 8 or newer (winhttp.dll)"
	secure: bool
	rest: string
	switch {
	case strings.has_prefix(url, "wss://"): secure, rest = true, url[6:]
	case strings.has_prefix(url, "ws://"):  secure, rest = false, url[5:]
	case: return {}, "not a ws:// or wss:// URL"
	}
	hostport, path := rest, "/"
	if i := strings.index_any(rest, "/?"); i >= 0 {
		hostport = rest[:i]
		path = rest[i:]
		if path[0] == '?' do path = fmt.tprintf("/%s", path)
	}
	host := hostport
	port: u16 = secure ? 443 : 80
	if i := strings.last_index_byte(hostport, ':'); i >= 0 && !strings.contains(hostport[i:], "]") {
		host = hostport[:i]
		if n, ok := strconv.parse_uint(hostport[i + 1:], 10); ok && n > 0 && n < 65536 do port = u16(n)
	}
	if host == "" do return {}, "the URL has no host"

	conn.session = WinHttpOpen(win.L("Saber/1.0"), WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, nil, nil, 0)
	if conn.session == nil do conn.session = WinHttpOpen(win.L("Saber/1.0"), 0, nil, nil, 0) // before Windows 8.1
	if conn.session == nil do return {}, "Couldn't start an internet session"
	t := c.int(timeout_ms)
	WinHttpSetTimeouts(conn.session, t, t, t, t)
	fail :: proc(conn: ^Ws_Conn, req: HINTERNET, what: string) -> string {
		e := fmt.tprintf("%s (error %d)", what, win.GetLastError())
		if req != nil do WinHttpCloseHandle(req)
		ws_close(conn^)
		conn^ = {}
		return e
	}
	conn.connect = WinHttpConnect(conn.session, win.utf8_to_wstring(host), port, 0)
	if conn.connect == nil do return {}, fail(&conn, nil, "Couldn't reach the server")
	req := WinHttpOpenRequest(conn.connect, win.L("GET"), win.utf8_to_wstring(path), nil, nil, nil, secure ? WINHTTP_FLAG_SECURE : 0)
	if req == nil do return {}, fail(&conn, nil, "Couldn't open the request")
	if !WinHttpSetOption(req, WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET, nil, 0) do return {}, fail(&conn, req, "WebSockets unavailable")
	if !WinHttpSendRequest(req, nil, 0, nil, 0, 0, 0) do return {}, fail(&conn, req, "Couldn't connect")
	if !WinHttpReceiveResponse(req, nil) do return {}, fail(&conn, req, "No answer")
	status: u32
	sz := u32(size_of(status))
	WinHttpQueryHeaders(req, HTTP_QUERY_STATUS_CODE | HTTP_QUERY_FLAG_NUMBER, nil, &status, &sz, nil)
	if status != 101 {
		WinHttpCloseHandle(req)
		ws_close(conn)
		return {}, fmt.tprintf("The server refused the WebSocket (HTTP %d)", status)
	}
	conn.socket = WinHttpWebSocketCompleteUpgrade(req, 0)
	if conn.socket == nil do return {}, fail(&conn, req, "WebSocket upgrade failed")
	WinHttpCloseHandle(req)
	return conn, ""
}

// Sends one text message.
ws_send :: proc(conn: Ws_Conn, text: string) -> bool {
	return WinHttpWebSocketSend(conn.socket, WS_UTF8_MESSAGE, raw_data(text), u32(len(text))) == 0
}

// Appends the next whole message to out. closed = the server closed the socket; err (temp) on failure
// (a timeout included).
ws_receive :: proc(conn: Ws_Conn, out: ^[dynamic]u8, max_bytes: int) -> (closed: bool, err: string) {
	buf: [16 * 1024]u8
	for {
		got, kind: u32
		if e := WinHttpWebSocketReceive(conn.socket, &buf[0], u32(len(buf)), &got, &kind); e != 0 {
			return false, e == 12002 ? "Timed out" : fmt.tprintf("Connection dropped (error %d)", e)
		}
		if kind == WS_CLOSE do return true, ""
		append(out, ..buf[:got])
		if len(out) > max_bytes do return false, "Message too large"
		if kind == WS_UTF8_MESSAGE || kind == WS_BINARY_MESSAGE do return false, ""
	}
}

// From another thread: closes the socket under a blocked ws_receive, which then fails (winhttp
// ignores receive timeouts on WebSockets, so this is how a quiet server is given up on). The
// worker's ws_close must then get the conn with socket = nil.
ws_abort :: proc(conn: Ws_Conn) {
	if conn.socket != nil do WinHttpCloseHandle(conn.socket)
}

ws_close :: proc(conn: Ws_Conn) {
	if conn.socket != nil {
		WinHttpWebSocketClose(conn.socket, 1000, nil, 0)
		WinHttpCloseHandle(conn.socket)
	}
	if conn.connect != nil do WinHttpCloseHandle(conn.connect)
	if conn.session != nil do WinHttpCloseHandle(conn.session)
}

// ======== session ========

// Process launch / tracking for library.odin's sessions, window search, XInput guide button.

Proc_Info :: win.PROCESS_INFORMATION
Proc_Handle :: win.HANDLE

// no_console: a console program gets no console window (its own windows show as usual).
spawn_process :: proc(exe, cmd, work_dir: string, no_console := false) -> (win.PROCESS_INFORMATION, bool) {
	cmd_w := win.utf8_to_wstring(cmd) // CreateProcessW may write to the command line buffer
	si := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW), dwFlags = win.STARTF_USESHOWWINDOW, wShowWindow = u16(win.SW_SHOWNORMAL)}
	pi: win.PROCESS_INFORMATION
	ok := win.CreateProcessW(
		exe != "" ? win.utf8_to_wstring(exe) : nil,
		cmd_w,
		nil,
		nil,
		false,
		win.CREATE_UNICODE_ENVIRONMENT | (no_console ? win.CREATE_NO_WINDOW : 0),
		nil,
		work_dir != "" ? win.utf8_to_wstring(work_dir) : nil,
		&si,
		&pi,
	)
	return pi, bool(ok)
}

proc_handle :: proc(pi: Proc_Info) -> Proc_Handle {
	return pi.hProcess
}

proc_pid :: proc(pi: Proc_Info) -> u32 {
	return pi.dwProcessId
}

proc_release :: proc(pi: Proc_Info) {
	win.CloseHandle(pi.hProcess)
	win.CloseHandle(pi.hThread)
}

proc_alive :: proc(h: Proc_Handle) -> bool {
	return win.WaitForSingleObject(h, 0) == win.WAIT_TIMEOUT
}

// A background program with no window (Lua `Run`, e.g. an unpacker); doesn't wait for it.
spawn_hidden :: proc(exe, cmd, work_dir: string) -> (Proc_Info, bool) {
	cmd_w := win.utf8_to_wstring(cmd) // CreateProcessW may write to the command line buffer
	si := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW)}
	pi: win.PROCESS_INFORMATION
	ok := win.CreateProcessW(
		win.utf8_to_wstring(exe),
		cmd_w,
		nil,
		nil,
		false,
		win.CREATE_UNICODE_ENVIRONMENT | win.CREATE_NO_WINDOW,
		nil,
		work_dir != "" ? win.utf8_to_wstring(work_dir) : nil,
		&si,
		&pi,
	)
	return pi, bool(ok)
}

// Blocks until the process ends; its exit code (0 when it can't be read).
proc_wait :: proc(h: Proc_Handle) -> u32 {
	win.WaitForSingleObject(h, win.INFINITE)
	exit: win.DWORD
	win.GetExitCodeProcess(h, &exit)
	return u32(exit)
}

// The exit code once the process has ended (done = false while it still runs).
proc_exit_code :: proc(h: Proc_Handle) -> (code: u32, done: bool) {
	if win.WaitForSingleObject(h, 0) == win.WAIT_TIMEOUT do return 0, false
	exit: win.DWORD
	if !win.GetExitCodeProcess(h, &exit) do return max(u32), true
	return u32(exit), true
}

// Every running process, from one Toolhelp snapshot. -1 when the snapshot fails.
snapshot_processes :: proc(rows: []Proc_Row, match_name: string) -> int {
	snap := win.CreateToolhelp32Snapshot(win.TH32CS_SNAPPROCESS, 0)
	if snap == nil || snap == win.INVALID_HANDLE_VALUE do return -1
	defer win.CloseHandle(snap)
	count := 0
	pe := win.PROCESSENTRY32W{dwSize = size_of(win.PROCESSENTRY32W)}
	if win.Process32FirstW(snap, &pe) {
		for count < len(rows) {
			named := false
			if match_name != "" {
				name, _ := win.wstring_to_utf8(win.wstring(&pe.szExeFile[0]), -1, context.temp_allocator)
				named = eq_fold(name, match_name)
			}
			rows[count] = {pe.th32ProcessID, pe.th32ParentProcessID, named}
			count += 1
			if !win.Process32NextW(snap, &pe) do break
		}
	}
	return count
}

Window_Search :: struct {
	pids: []u32,
	best: win.HWND,
	area: i32,
}

// Largest visible, non-minimized top-level window owned by one of `pids`; nil when none.
pids_main_window :: proc(pids: []u32) -> Window_Handle {
	search := Window_Search{pids = pids}
	EnumWindows(proc "system" (hwnd: win.HWND, lp: win.LPARAM) -> win.BOOL {
		ws := (^Window_Search)(rawptr(uintptr(lp)))
		if !IsWindowVisible(hwnd) || IsIconic(hwnd) do return true
		if u32(GetWindowLongPtrW(hwnd, win.GWL_EXSTYLE)) & win.WS_EX_TOOLWINDOW != 0 do return true
		pid: win.DWORD
		GetWindowThreadProcessId(hwnd, &pid)
		found := false
		for p in ws.pids {
			if p == pid {
				found = true
				break
			}
		}
		if !found do return true
		r: win.RECT
		GetWindowRect(hwnd, &r)
		area := (r.right - r.left) * (r.bottom - r.top)
		if area > 64 * 64 && area > ws.area {
			ws.area = area
			ws.best = hwnd
		}
		return true
	}, win.LPARAM(uintptr(&search)))
	return search.best
}

Title_Search :: struct {
	pids:   []u32,
	titles: [dynamic]string,
}

// The titles of every visible top-level window owned by one of `pids` (temp), e.g. the caption of
// an error box a program shows.
pids_window_titles :: proc(pids: []u32) -> []string {
	search := Title_Search{pids = pids, titles = make([dynamic]string, context.temp_allocator)}
	EnumWindows(proc "system" (hwnd: win.HWND, lp: win.LPARAM) -> win.BOOL {
		context = runtime.default_context()
		ts := (^Title_Search)(rawptr(uintptr(lp)))
		if !IsWindowVisible(hwnd) do return true
		pid: win.DWORD
		GetWindowThreadProcessId(hwnd, &pid)
		for p in ts.pids {
			if p != pid do continue
			buf: [256]u16
			n := GetWindowTextW(hwnd, &buf[0], i32(len(buf)))
			if n > 0 {
				if s, err := win.utf16_to_utf8(buf[:n], ts.titles.allocator); err == nil do append(&ts.titles, s)
			}
			break
		}
		return true
	}, win.LPARAM(uintptr(&search)))
	return search.titles[:]
}

// Asks nicely: posts WM_CLOSE to every visible window of every process in `pids`.
pids_close :: proc(pids: []u32) {
	pids := pids
	EnumWindows(proc "system" (hwnd: win.HWND, lp: win.LPARAM) -> win.BOOL {
		list := (^[]u32)(rawptr(uintptr(lp)))^
		pid: win.DWORD
		GetWindowThreadProcessId(hwnd, &pid)
		for p in list {
			if p == pid && IsWindowVisible(hwnd) {
				PostMessageW(hwnd, win.WM_CLOSE, 0, 0)
				break
			}
		}
		return true
	}, win.LPARAM(uintptr(&pids)))
}

// Ends every process in `pids`, and `root` (the launched process itself).
pids_kill :: proc(pids: []u32, root: Proc_Handle) {
	for p in pids {
		h := win.OpenProcess(win.PROCESS_TERMINATE, false, p)
		if h != nil {
			win.TerminateProcess(h, 1)
			win.CloseHandle(h)
		}
	}
	win.TerminateProcess(root, 1)
}

// Commits `mb` MiB and frees it at once. Windows grows a system-managed page file for an ordinary
// commit like this, but not for a pagefile-backed section (CreateFileMapping), which then fails with
// ERROR_NO_SYSTEM_RESOURCES; an emulator that maps its console's RAM as one (Eden: 4 GiB) can start
// right after this. Nothing is touched, so no RAM is used. false = Windows couldn't commit that much.
ensure_commit :: proc(mb: int) -> bool {
	if mb <= 0 do return true
	p := win.VirtualAlloc(nil, uint(mb) << 20, win.MEM_RESERVE | win.MEM_COMMIT, win.PAGE_READWRITE)
	if p == nil do return false
	win.VirtualFree(p, 0, win.MEM_RELEASE)
	return true
}

// Suspends (freeze) or resumes every process in `pids`: the overlay's freeze_in_overlay. ntdll's
// NtSuspendProcess / NtResumeProcess nest like SuspendThread, so calls must pair up.
pids_freeze :: proc(pids: []u32, freeze: bool) {
	@(static) suspend, resume: proc "system" (h: win.HANDLE) -> i32
	if suspend == nil {
		nt := win.GetModuleHandleW(win.L("ntdll.dll"))
		if nt == nil do return
		suspend = auto_cast win.GetProcAddress(nt, "NtSuspendProcess")
		resume = auto_cast win.GetProcAddress(nt, "NtResumeProcess")
		if suspend == nil || resume == nil do return
	}
	for p in pids {
		h := win.OpenProcess(PROCESS_SUSPEND_RESUME, false, p)
		if h == nil do continue
		if freeze do suspend(h)
		else do resume(h)
		win.CloseHandle(h)
	}
}

PROCESS_SUSPEND_RESUME :: 0x0800

// ---------------------------------------------------------------------------
// The Xbox button is only exposed by the undocumented XInputGetStateEx (ordinal 100).

XInput_State :: struct {
	packet:   u32,
	buttons:  u16,
	lt, rt:   u8,
	lx, ly:   i16,
	rx, ry:   i16,
	reserved: u32,
}

XINPUT_GUIDE :: 0x0400

xinput_get_state_ex: proc "system" (user: u32, state: ^XInput_State) -> u32
xinput_set_state: proc "system" (user: u32, vibration: ^[2]u16) -> u32 // heavy, light motor
xinput_loaded: bool
xinput_connected: [4]bool
xinput_probe_at: f64

xinput_init :: proc() {
	if xinput_loaded do return
	xinput_loaded = true
	for dll in ([]string{"xinput1_4.dll", "xinput1_3.dll"}) {
		mod := win.LoadLibraryW(win.utf8_to_wstring(dll))
		if mod == nil do continue
		if p := win.GetProcAddress(mod, transmute(cstring)uintptr(100)); p != nil {
			xinput_get_state_ex = auto_cast p
			xinput_set_state = auto_cast win.GetProcAddress(mod, "XInputSetState")
			xinput_connected = {true, true, true, true}
			return
		}
	}
}

xinput_guide_down :: proc() -> bool {
	xinput_init()
	if xinput_get_state_ex == nil do return false
	down := false
	// Querying empty slots is slow, so only re-probe them every couple of seconds.
	now := rl.GetTime()
	probe := now >= xinput_probe_at
	if probe do xinput_probe_at = now + 2
	for i in 0 ..< 4 {
		if !xinput_connected[i] && !probe do continue
		st: XInput_State
		xinput_connected[i] = xinput_get_state_ex(u32(i), &st) == 0
		if xinput_connected[i] && st.buttons & XINPUT_GUIDE != 0 do down = true
	}
	return down
}

// Every XInput pad merged into one (buttons or'ed, each stick / trigger the one furthest from rest),
// for the virtual cursor. Read straight from XInput, so it works while another program has the focus.
xinput_pad :: proc() -> (pad: Pad_State, ok: bool) {
	xinput_init()
	if xinput_get_state_ex == nil do return
	now := rl.GetTime()
	probe := now >= xinput_probe_at
	if probe do xinput_probe_at = now + 2
	far :: proc(cur: ^f32, v: f32) {if abs(v) > abs(cur^) do cur^ = v}
	stick :: proc(v: i16) -> f32 {return max(f32(v) / 32767, -1)}
	for i in 0 ..< 4 {
		if !xinput_connected[i] && !probe do continue
		st: XInput_State
		xinput_connected[i] = xinput_get_state_ex(u32(i), &st) == 0
		if !xinput_connected[i] do continue
		ok = true
		pad.buttons |= st.buttons
		far(&pad.lx, stick(st.lx))
		far(&pad.ly, -stick(st.ly)) // XInput's y is up, Pad_State's down
		far(&pad.rx, stick(st.rx))
		far(&pad.ry, -stick(st.ry))
		pad.lt = max(pad.lt, f32(st.lt) / 255)
		pad.rt = max(pad.rt, f32(st.rt) / 255)
	}
	return
}

// Sets the motors of the nth connected XInput pad (they keep going until set to 0).
pad_rumble :: proc(nth: int, heavy, light: u16) {
	xinput_init()
	if xinput_get_state_ex == nil || xinput_set_state == nil do return
	left := nth
	for i in 0 ..< 4 {
		st: XInput_State
		if !xinput_connected[i] || xinput_get_state_ex(u32(i), &st) != 0 do continue
		if left == 0 {
			v := [2]u16{heavy, light}
			xinput_set_state(u32(i), &v)
			return
		}
		left -= 1
	}
}

// ---------------------------------------------------------------------------
// Synthetic mouse (virtual cursor)

// Moves the pointer by (dx, dy) pixels, as real mouse input: an absolute SendInput move (no pointer
// acceleration) to where the pointer is now plus (dx, dy), kept on the desktop. SetCursorPos only
// teleported the system pointer: programs that follow the mouse through raw input or draw their own
// pointer never saw it move, so their idea of where the pointer was (and where a click lands) drifted.
mouse_move :: proc(dx, dy: int) {
	if GetCursorPos == nil || GetSystemMetrics == nil || SendInput == nil do return
	p: win.POINT
	if !GetCursorPos(&p) do return
	// the whole desktop, every monitor (same DPI space as GetCursorPos)
	vx, vy := GetSystemMetrics(76), GetSystemMetrics(77) // SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN
	vw, vh := GetSystemMetrics(78), GetSystemMetrics(79) // SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN
	if vw <= 1 || vh <= 1 do return
	x := clamp(p.x + i32(dx), vx, vx + vw - 1)
	y := clamp(p.y + i32(dy), vy, vy + vh - 1)
	in_: win.INPUT
	in_.type = .MOUSE
	// 0..65535 across the virtual desktop, rounded to the pixel's own spot
	in_.mi.dx = i32((i64(x - vx) * 65535 + i64(vw - 1) / 2) / i64(vw - 1))
	in_.mi.dy = i32((i64(y - vy) * 65535 + i64(vh - 1) / 2) / i64(vh - 1))
	in_.mi.dwFlags = win.MOUSEEVENTF_MOVE | win.MOUSEEVENTF_ABSOLUTE | win.MOUSEEVENTF_VIRTUALDESK | win.MOUSEEVENTF_MOVE_NOCOALESCE
	SendInput(1, &in_, size_of(win.INPUT))
}

// ---------------------------------------------------------------------------
// On-screen keyboard (virtual cursor's Y): Windows' own osk.exe. It never takes the focus, so its keys
// (clicked with the cursor) type into the program that has it.

OSK_CLASS :: "OSKMainClass"

screen_keyboard_visible :: proc() -> bool {
	return FindWindowW != nil && FindWindowW(win.L(OSK_CLASS), nil) != nil
}

// Opens it. ShellExecute, not CreateProcess: osk.exe's manifest asks for uiAccess, which
// CreateProcess refuses from a normal program (ERROR_ELEVATION_REQUIRED).
screen_keyboard_open :: proc() -> bool {
	if screen_keyboard_visible() do return true
	r := win.ShellExecuteW(nil, win.L("open"), win.L("osk.exe"), nil, nil, win.SW_SHOWNOACTIVATE)
	return uintptr(r) > 32
}

screen_keyboard_close :: proc() {
	if FindWindowW == nil || PostMessageW == nil do return
	if h := FindWindowW(win.L(OSK_CLASS), nil); h != nil do PostMessageW(h, win.WM_CLOSE, 0, 0)
}

// Presses (down) or releases a mouse button where the pointer is.
mouse_button :: proc(button: Mouse_Button, down: bool) {
	if SendInput == nil do return
	in_: win.INPUT
	in_.type = .MOUSE
	switch button {
	case .Left:   in_.mi.dwFlags = down ? win.MOUSEEVENTF_LEFTDOWN : win.MOUSEEVENTF_LEFTUP
	case .Right:  in_.mi.dwFlags = down ? win.MOUSEEVENTF_RIGHTDOWN : win.MOUSEEVENTF_RIGHTUP
	case .Middle: in_.mi.dwFlags = down ? win.MOUSEEVENTF_MIDDLEDOWN : win.MOUSEEVENTF_MIDDLEUP
	}
	SendInput(1, &in_, size_of(win.INPUT))
}

// Turns the wheel by `notches` (positive = up / right).
mouse_wheel :: proc(notches: int, horizontal := false) {
	if SendInput == nil || notches == 0 do return
	in_: win.INPUT
	in_.type = .MOUSE
	in_.mi.dwFlags = horizontal ? win.MOUSEEVENTF_HWHEEL : win.MOUSEEVENTF_WHEEL
	in_.mi.mouseData = transmute(win.DWORD)i32(notches * 120) // WHEEL_DELTA per notch
	SendInput(1, &in_, size_of(win.INPUT))
}

// ---------------------------------------------------------------------------

// Screen grab of the running game used as the overlay backdrop. Downscaled so the
// bilinear upscale reads as a soft blur.
capture_screen :: proc() -> (rl.Texture2D, bool) {
	m := monitor_rect(native_hwnd())
	w := m.right - m.left
	h := m.bottom - m.top
	if w <= 0 || h <= 0 do return {}, false
	sdc := GetDC(nil)
	if sdc == nil do return {}, false
	defer ReleaseDC(nil, sdc)
	mdc := win.CreateCompatibleDC(sdc)
	if mdc == nil do return {}, false
	bmp := win.CreateCompatibleBitmap(sdc, w, h)
	if bmp == nil {
		win.DeleteDC(mdc)
		return {}, false
	}
	defer win.DeleteObject(win.HGDIOBJ(bmp))
	old := win.SelectObject(mdc, win.HGDIOBJ(bmp))
	win.BitBlt(mdc, 0, 0, w, h, sdc, m.left, m.top, win.SRCCOPY)
	win.SelectObject(mdc, old)
	win.DeleteDC(mdc)

	img, ok := hbitmap_to_image(bmp)
	if !ok do return {}, false
	defer rl.UnloadImage(img)
	rl.ImageResize(&img, max(1, img.width / 6), max(1, img.height / 6))
	tex := rl.LoadTextureFromImage(img)
	rl.SetTextureFilter(tex, .BILINEAR)
	return tex, tex.id != 0
}

// ======== launch mode / power ========

// Launch mode (registry), power actions, the desktop, the local clock.

foreign import advapi32 "system:Advapi32.lib"

@(default_calling_convention = "system")
foreign advapi32 {
	RegDeleteValueW :: proc(hKey: win.HKEY, lpValueName: win.LPCWSTR) -> win.LSTATUS ---
	LookupPrivilegeValueW :: proc(lpSystemName: win.LPCWSTR, lpName: win.LPCWSTR, lpLuid: ^win.LUID) -> win.BOOL ---
	AdjustTokenPrivileges :: proc(
		TokenHandle: win.HANDLE,
		DisableAllPrivileges: win.BOOL,
		NewState: rawptr,
		BufferLength: win.DWORD,
		PreviousState: rawptr,
		ReturnLength: ^win.DWORD,
	) -> win.BOOL ---
}

LAUNCH_MODE_HELP := [Launch_Mode]string {
	.Standalone = "Start Saber yourself; Windows boots to the desktop as usual.",
	.Autorun    = "Saber opens fullscreen after sign-in, with the desktop behind it.",
	.Shell      = "Saber replaces the desktop for this account (no Explorer).",
}

WINLOGON_SUBKEY :: "Software\\Microsoft\\Windows NT\\CurrentVersion\\Winlogon"
POLICIES_SUBKEY :: "Software\\Microsoft\\Windows\\CurrentVersion\\Policies\\System"
RUN_SUBKEY :: "Software\\Microsoft\\Windows\\CurrentVersion\\Run"
RUN_VALUE :: "Saber"

exe_full_path :: proc() -> string {
	buf: [win.MAX_PATH]u16
	n := win.GetModuleFileNameW(nil, raw_data(buf[:]), u32(len(buf)))
	if n == 0 do return ""
	return wide_to_utf8(raw_data(buf[:]), int(n))
}

detect_launch_mode :: proc() -> Launch_Mode {
	mine := exe_full_path()
	if paths_equal(reg_read_sz(WINLOGON_SUBKEY, "Shell"), mine) || paths_equal(reg_read_sz(POLICIES_SUBKEY, "Shell"), mine) do return .Shell
	if paths_equal(reg_read_sz(RUN_SUBKEY, RUN_VALUE), mine) do return .Autorun
	return .Standalone
}

// Dev builds can pretend to be the shell: odin build src -define:SABER_FORCE_SHELL=true
SABER_FORCE_SHELL :: #config(SABER_FORCE_SHELL, false)

// True when Saber was started by Winlogon instead of Explorer.
is_acting_as_shell :: proc() -> bool {
	if SABER_FORCE_SHELL do return true
	return GetShellWindow != nil && GetShellWindow() == nil
}

// HKCU string value, "" when missing.
reg_read_sz :: proc(subkey, name: string) -> string {
	return reg_read_value(win.HKEY_CURRENT_USER, subkey, name, 0)
}

reg_write_sz :: proc(subkey, name, data: string) -> bool {
	key: win.HKEY
	disp: u32
	status := win.RegCreateKeyExW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(subkey), 0, nil, 0, win.KEY_SET_VALUE, nil, &key, &disp)
	if status != 0 do return false
	defer win.RegCloseKey(key)
	wdata := win.utf8_to_utf16(data, context.temp_allocator)
	cb := u32((len(wdata) + 1) * size_of(u16))
	status = win.RegSetValueExW(key, win.utf8_to_wstring(name), 0, win.REG_SZ, cast(^win.BYTE)raw_data(wdata), cb)
	return status == 0
}

reg_delete :: proc(subkey, name: string) -> bool {
	key: win.HKEY
	if win.RegOpenKeyExW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(subkey), 0, win.KEY_SET_VALUE, &key) != 0 do return true
	defer win.RegCloseKey(key)
	status := RegDeleteValueW(key, win.utf8_to_wstring(name))
	return status == 0 || status == win.LSTATUS(win.ERROR_FILE_NOT_FOUND)
}

// HKCU DWORD value; found = false when missing.
reg_read_dword :: proc(subkey, name: string) -> (v: u32, found: bool) {
	size := u32(size_of(u32))
	status := win.RegGetValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(subkey), win.utf8_to_wstring(name), win.RRF_RT_REG_DWORD, nil, &v, &size)
	return v, status == 0
}

reg_write_dword :: proc(subkey, name: string, v: u32) -> bool {
	key: win.HKEY
	disp: u32
	if win.RegCreateKeyExW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(subkey), 0, nil, 0, win.KEY_SET_VALUE, nil, &key, &disp) != 0 do return false
	defer win.RegCloseKey(key)
	v := v
	return win.RegSetValueExW(key, win.utf8_to_wstring(name), 0, win.REG_DWORD, cast(^win.BYTE)&v, size_of(u32)) == 0
}

// Windows' "Open Xbox Game Bar using this button on a controller" (Settings > Gaming), i.e. the
// Xbox button. While Saber runs it is turned off so the button only opens Saber's menu; the user's
// own value is kept in GAMEBAR_SAVED ("1" / "0" / "none" = was never set, which means on) until
// gamebar_guide_block(false) puts it back. The saved value outlives a crash: a later start keeps
// it and the next clean exit restores it.
GAMEBAR_SUBKEY :: "Software\\Microsoft\\GameBar"
GAMEBAR_VALUE :: "UseNexusForGameBarEnabled"
SABER_SUBKEY :: "Software\\Saber"
GAMEBAR_SAVED :: "GameBarGuideButton"

gamebar_guide_block :: proc(block: bool) {
	saved := reg_read_sz(SABER_SUBKEY, GAMEBAR_SAVED)
	if block {
		if saved == "" {
			v, found := reg_read_dword(GAMEBAR_SUBKEY, GAMEBAR_VALUE)
			if !reg_write_sz(SABER_SUBKEY, GAMEBAR_SAVED, !found ? "none" : v != 0 ? "1" : "0") do return // never block without a way back
		}
		reg_write_dword(GAMEBAR_SUBKEY, GAMEBAR_VALUE, 0)
	} else if saved != "" {
		if saved == "none" do reg_delete(GAMEBAR_SUBKEY, GAMEBAR_VALUE)
		else do reg_write_dword(GAMEBAR_SUBKEY, GAMEBAR_VALUE, saved == "1" ? 1 : 0)
		reg_delete(SABER_SUBKEY, GAMEBAR_SAVED)
	}
}

apply_launch_mode :: proc(mode: Launch_Mode) -> (ok: bool, err: string) {
	path := exe_full_path()
	if path == "" do return false, "Could not resolve Saber.exe path"
	want_shell := mode == .Shell
	want_run := mode == .Autorun

	if want_shell {
		ok1 := reg_write_sz(WINLOGON_SUBKEY, "Shell", path)
		ok2 := reg_write_sz(POLICIES_SUBKEY, "Shell", path)
		if !ok1 && !ok2 do return false, "Could not set Shell (Winlogon / Policies)"
	} else {
		ok1 := reg_delete(WINLOGON_SUBKEY, "Shell")
		ok2 := reg_delete(POLICIES_SUBKEY, "Shell")
		if !ok1 && !ok2 do return false, "Could not remove Shell values"
	}

	if want_run {
		if !reg_write_sz(RUN_SUBKEY, RUN_VALUE, fmt.tprintf("\"%s\"", path)) do return false, "Could not add Saber to startup (Run key)"
	} else if !reg_delete(RUN_SUBKEY, RUN_VALUE) {
		return false, "Could not remove Saber from startup"
	}
	return true, ""
}

EWX_LOGOFF :: 0x00000000
EWX_SHUTDOWN :: 0x00000001
EWX_REBOOT :: 0x00000002
EWX_POWEROFF :: 0x00000008
EWX_FORCEIFHUNG :: 0x00000010
SE_SHUTDOWN_NAME :: "SeShutdownPrivilege"
SE_PRIVILEGE_ENABLED :: 0x00000002

Shutdown_Token_Privileges :: struct {
	PrivilegeCount: u32,
	Luid:           win.LUID,
	Attributes:     u32,
}

enable_shutdown_privilege :: proc() -> bool {
	tok: win.HANDLE
	if !win.OpenProcessToken(win.GetCurrentProcess(), win.TOKEN_ADJUST_PRIVILEGES | win.TOKEN_QUERY, &tok) do return false
	defer win.CloseHandle(tok)
	luid: win.LUID
	if !LookupPrivilegeValueW(nil, win.utf8_to_wstring(SE_SHUTDOWN_NAME), &luid) do return false
	tp := Shutdown_Token_Privileges{PrivilegeCount = 1, Luid = luid, Attributes = SE_PRIVILEGE_ENABLED}
	return bool(AdjustTokenPrivileges(tok, false, &tp, 0, nil, nil))
}

system_logoff :: proc() -> bool {
	return ExitWindowsEx != nil && bool(ExitWindowsEx(EWX_LOGOFF | EWX_FORCEIFHUNG, 0))
}

system_restart :: proc() -> bool {
	_ = enable_shutdown_privilege()
	return ExitWindowsEx != nil && bool(ExitWindowsEx(EWX_REBOOT | EWX_FORCEIFHUNG, 0))
}

system_shutdown :: proc() -> bool {
	_ = enable_shutdown_privilege()
	return ExitWindowsEx != nil && bool(ExitWindowsEx(EWX_SHUTDOWN | EWX_POWEROFF | EWX_FORCEIFHUNG, 0))
}

// Today on the local clock; weekday 0 = Sunday.
local_date :: proc() -> (year, month, day, weekday: int) {
	st: win.SYSTEMTIME
	GetLocalTime(&st)
	return int(st.year), int(st.month), int(st.day), int(st.day_of_week)
}

open_desktop :: proc() {
	if pi, ok := spawn_process("", "explorer.exe", ""); ok {
		win.CloseHandle(pi.hProcess)
		win.CloseHandle(pi.hThread)
	}
}

// ======== shell_startup ========

// As the account shell Saber takes over a job of Explorer's: starting the programs that
// run at sign-in (Run keys + Startup folders: Steam, GPU / vendor tools, controller
// drivers, audio helpers...). Entries disabled in Task Manager's Startup tab are skipped.
// Once per sign-in: the flag lives in HKCU\Volatile Environment, which Windows clears at logoff.

STARTUP_APPROVED :: "Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved"
VOLATILE_ENV :: "Volatile Environment"
STARTUP_DONE_VALUE :: "SaberStartupDone"
ERROR_NO_MORE_ITEMS :: win.LSTATUS(259)

run_startup_programs :: proc(self_exe: string) {
	if !once_per_login(STARTUP_DONE_VALUE) do return
	win.CoInitializeEx(nil, .APARTMENTTHREADED) // ShellExecute on .lnk files

	started := 0
	started += startup_run_key(win.HKEY_CURRENT_USER, 0, "Run", self_exe)
	started += startup_run_key(win.HKEY_LOCAL_MACHINE, win.KEY_WOW64_64KEY, "Run", self_exe)
	started += startup_run_key(win.HKEY_LOCAL_MACHINE, win.KEY_WOW64_32KEY, "Run32", self_exe)
	user_folder := win.FOLDERID_Startup
	common_folder := win.FOLDERID_CommonStartup
	started += startup_folder(&user_folder, win.HKEY_CURRENT_USER, self_exe)
	started += startup_folder(&common_folder, win.HKEY_LOCAL_MACHINE, self_exe)
	crash_log_line("Shell: started %d startup program(s)", started)
}

// True the first time it's asked for `name` in this sign-in (also across Saber restarts / crashes),
// false after that: the flag is a value in HKCU\Volatile Environment, which Windows clears at logoff.
once_per_login :: proc(name: string) -> bool {
	if reg_read_sz(VOLATILE_ENV, name) != "" do return false
	_ = reg_write_sz(VOLATILE_ENV, name, "1")
	return true
}

// Task Manager's Startup tab: StartupApproved\<kind> holds a binary value per entry;
// an odd first byte means disabled. No value = enabled.
startup_disabled :: proc(root: win.HKEY, kind, name: string) -> bool {
	data: [16]u8
	size := u32(len(data))
	subkey := strings.concatenate({STARTUP_APPROVED, "\\", kind}, context.temp_allocator)
	if win.RegGetValueW(root, win.utf8_to_wstring(subkey), win.utf8_to_wstring(name), win.RRF_RT_REG_BINARY, nil, raw_data(data[:]), &size) != 0 {
		return false
	}
	return size > 0 && data[0] & 1 != 0
}

startup_is_self :: proc(cmd, self_exe: string) -> bool {
	return strings.contains(ascii_lower(cmd, context.temp_allocator), ascii_lower(filepath.base(self_exe), context.temp_allocator))
}

startup_run_key :: proc(root: win.HKEY, wow: u32, approved_kind: string, self_exe: string) -> int {
	key: win.HKEY
	if win.RegOpenKeyExW(root, win.utf8_to_wstring(RUN_SUBKEY), 0, win.KEY_READ | wow, &key) != 0 do return 0
	defer win.RegCloseKey(key)
	count := 0
	for i: u32 = 0; ; i += 1 {
		name_w: [512]u16
		name_n := u32(len(name_w))
		data_w: [2048]u16
		data_cb := u32(size_of(data_w) - 2)
		kind: u32
		status := win.RegEnumValueW(key, i, raw_data(name_w[:]), &name_n, nil, &kind, cast(^win.BYTE)raw_data(data_w[:]), &data_cb)
		if status == ERROR_NO_MORE_ITEMS do break
		if status != 0 || (kind != win.REG_SZ && kind != win.REG_EXPAND_SZ) do continue
		name := wide_to_utf8(raw_data(name_w[:]), int(name_n))
		n := int(data_cb / 2)
		for n > 0 && data_w[n - 1] == 0 do n -= 1
		data_w[n] = 0
		expanded: [4096]u16
		cmd: string
		if en := win.ExpandEnvironmentStringsW(win.wstring(raw_data(data_w[:])), raw_data(expanded[:]), len(expanded)); en > 1 && en <= len(expanded) {
			cmd = wide_to_utf8(raw_data(expanded[:]), int(en - 1))
		} else {
			cmd = wide_to_utf8(raw_data(data_w[:]), n)
		}
		cmd = strings.trim_space(cmd)
		if cmd == "" || startup_is_self(cmd, self_exe) || startup_disabled(root, approved_kind, name) do continue
		if pi, ok := spawn_process("", cmd, ""); ok {
			proc_release(pi)
			count += 1
		} else {
			crash_log_line("Shell: couldn't start startup entry %s (%s)", name, cmd)
		}
	}
	return count
}

startup_folder :: proc(folder: ^win.GUID, approved_root: win.HKEY, self_exe: string) -> int {
	path_w: win.LPWSTR
	if win.SHGetKnownFolderPath(folder, 0, nil, &path_w) != 0 || path_w == nil do return 0
	dir, _ := win.wstring_to_utf8(win.wstring(path_w), -1, context.temp_allocator)
	win.CoTaskMemFree(path_w)
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return 0
	count := 0
	for fi in fis {
		if fi.type == .Directory || eq_fold(fi.name, "desktop.ini") do continue
		if startup_is_self(fi.name, self_exe) || startup_disabled(approved_root, "StartupFolder", fi.name) do continue
		full := path_join({dir, fi.name})
		r := win.ShellExecuteW(nil, win.L("open"), win.utf8_to_wstring(full), nil, win.utf8_to_wstring(dir), win.SW_SHOWNORMAL)
		if uintptr(rawptr(r)) > 32 {
			count += 1
		} else {
			crash_log_line("Shell: couldn't start %s", full)
		}
	}
	return count
}

// ======== window ========

// All user32 calls go through this table. Static raylib exports CloseWindow, and
// pulling in core:sys/windows' User32.lib import makes the link fail on the clash.
AttachThreadInput: proc "system" (idAttach, idAttachTo: win.DWORD, fAttach: win.BOOL) -> win.BOOL
AllowSetForegroundWindow: proc "system" (dwProcessId: win.DWORD) -> win.BOOL
GetShellWindow: proc "system" () -> win.HWND
ExitWindowsEx: proc "system" (uFlags, dwReason: win.UINT) -> win.BOOL
MonitorFromWindow: proc "system" (hwnd: win.HWND, flags: win.DWORD) -> win.HMONITOR
GetMonitorInfoW: proc "system" (hMonitor: win.HMONITOR, lpmi: ^win.MONITORINFO) -> win.BOOL
GetSystemMetrics: proc "system" (nIndex: i32) -> i32
GetWindowRect: proc "system" (hWnd: win.HWND, lpRect: ^win.RECT) -> win.BOOL
IsIconic: proc "system" (hWnd: win.HWND) -> win.BOOL
IsWindowVisible: proc "system" (hWnd: win.HWND) -> win.BOOL
ShowWindow: proc "system" (hWnd: win.HWND, nCmdShow: i32) -> win.BOOL
GetForegroundWindow: proc "system" () -> win.HWND
SetForegroundWindow: proc "system" (hWnd: win.HWND) -> win.BOOL
BringWindowToTop: proc "system" (hWnd: win.HWND) -> win.BOOL
SetFocus: proc "system" (hWnd: win.HWND) -> win.HWND
GetWindowThreadProcessId: proc "system" (hWnd: win.HWND, lpdwProcessId: ^win.DWORD) -> win.DWORD
SetWindowPos: proc "system" (hWnd, hWndInsertAfter: win.HWND, X, Y, cx, cy: i32, uFlags: win.UINT) -> win.BOOL
PeekMessageW: proc "system" (lpMsg: ^win.MSG, hWnd: win.HWND, wMsgFilterMin, wMsgFilterMax, wRemoveMsg: win.UINT) -> win.BOOL
TranslateMessage: proc "system" (lpMsg: ^win.MSG) -> win.BOOL
DispatchMessageW: proc "system" (lpMsg: ^win.MSG) -> win.LRESULT
MsgWaitForMultipleObjects: proc "system" (nCount: win.DWORD, pHandles: [^]win.HANDLE, fWaitAll: win.BOOL, dwMilliseconds, dwWakeMask: win.DWORD) -> win.DWORD
EnumWindows: proc "system" (lpEnumFunc: win.Window_Enum_Proc, lParam: win.LPARAM) -> win.BOOL
GetWindowLongPtrW: proc "system" (hWnd: win.HWND, nIndex: i32) -> win.LONG_PTR
PostMessageW: proc "system" (hWnd: win.HWND, Msg: win.UINT, wParam: win.WPARAM, lParam: win.LPARAM) -> win.BOOL
GetDC: proc "system" (hWnd: win.HWND) -> win.HDC
ReleaseDC: proc "system" (hWnd: win.HWND, hDC: win.HDC) -> i32
CreateWindowExW: proc "system" (dwExStyle: win.DWORD, lpClassName, lpWindowName: win.LPCWSTR, dwStyle: win.DWORD, X, Y, nWidth, nHeight: i32, hWndParent: win.HWND, hMenu: win.HMENU, hInstance: win.HINSTANCE, lpParam: win.LPVOID) -> win.HWND
DestroyWindow: proc "system" (hWnd: win.HWND) -> win.BOOL
SendInput: proc "system" (cInputs: win.UINT, pInputs: [^]win.INPUT, cbSize: i32) -> win.UINT
MapVirtualKeyW: proc "system" (uCode, uMapType: win.UINT) -> win.UINT
VkKeyScanW: proc "system" (ch: u16) -> i16
GetCursorPos: proc "system" (lpPoint: ^win.POINT) -> win.BOOL
SetCursorPos: proc "system" (X, Y: i32) -> win.BOOL
FindWindowW: proc "system" (lpClassName, lpWindowName: win.LPCWSTR) -> win.HWND
GetWindowTextW: proc "system" (hWnd: win.HWND, lpString: win.LPWSTR, nMaxCount: i32) -> i32

@(init)
load_user32 :: proc "contextless" () {
	mod := win.LoadLibraryW(win.L("user32.dll"))
	if mod == nil do return
	AttachThreadInput = auto_cast win.GetProcAddress(mod, "AttachThreadInput")
	AllowSetForegroundWindow = auto_cast win.GetProcAddress(mod, "AllowSetForegroundWindow")
	GetShellWindow = auto_cast win.GetProcAddress(mod, "GetShellWindow")
	ExitWindowsEx = auto_cast win.GetProcAddress(mod, "ExitWindowsEx")
	MonitorFromWindow = auto_cast win.GetProcAddress(mod, "MonitorFromWindow")
	GetMonitorInfoW = auto_cast win.GetProcAddress(mod, "GetMonitorInfoW")
	GetSystemMetrics = auto_cast win.GetProcAddress(mod, "GetSystemMetrics")
	GetWindowRect = auto_cast win.GetProcAddress(mod, "GetWindowRect")
	IsIconic = auto_cast win.GetProcAddress(mod, "IsIconic")
	IsWindowVisible = auto_cast win.GetProcAddress(mod, "IsWindowVisible")
	ShowWindow = auto_cast win.GetProcAddress(mod, "ShowWindow")
	GetForegroundWindow = auto_cast win.GetProcAddress(mod, "GetForegroundWindow")
	SetForegroundWindow = auto_cast win.GetProcAddress(mod, "SetForegroundWindow")
	BringWindowToTop = auto_cast win.GetProcAddress(mod, "BringWindowToTop")
	SetFocus = auto_cast win.GetProcAddress(mod, "SetFocus")
	GetWindowThreadProcessId = auto_cast win.GetProcAddress(mod, "GetWindowThreadProcessId")
	SetWindowPos = auto_cast win.GetProcAddress(mod, "SetWindowPos")
	PeekMessageW = auto_cast win.GetProcAddress(mod, "PeekMessageW")
	TranslateMessage = auto_cast win.GetProcAddress(mod, "TranslateMessage")
	DispatchMessageW = auto_cast win.GetProcAddress(mod, "DispatchMessageW")
	MsgWaitForMultipleObjects = auto_cast win.GetProcAddress(mod, "MsgWaitForMultipleObjects")
	EnumWindows = auto_cast win.GetProcAddress(mod, "EnumWindows")
	GetWindowLongPtrW = auto_cast win.GetProcAddress(mod, "GetWindowLongPtrW")
	PostMessageW = auto_cast win.GetProcAddress(mod, "PostMessageW")
	GetDC = auto_cast win.GetProcAddress(mod, "GetDC")
	ReleaseDC = auto_cast win.GetProcAddress(mod, "ReleaseDC")
	CreateWindowExW = auto_cast win.GetProcAddress(mod, "CreateWindowExW")
	DestroyWindow = auto_cast win.GetProcAddress(mod, "DestroyWindow")
	SendInput = auto_cast win.GetProcAddress(mod, "SendInput")
	MapVirtualKeyW = auto_cast win.GetProcAddress(mod, "MapVirtualKeyW")
	VkKeyScanW = auto_cast win.GetProcAddress(mod, "VkKeyScanW")
	GetCursorPos = auto_cast win.GetProcAddress(mod, "GetCursorPos")
	SetCursorPos = auto_cast win.GetProcAddress(mod, "SetCursorPos")
	FindWindowW = auto_cast win.GetProcAddress(mod, "FindWindowW")
	GetWindowTextW = auto_cast win.GetProcAddress(mod, "GetWindowTextW")
}

MONITOR_DEFAULTTONEAREST :: 2

ASFW_ANY :: win.DWORD(0xFFFFFFFF)

Window_Handle :: win.HWND

// Saber's own window.
native_hwnd :: proc() -> Window_Handle {
	return win.HWND(rl.GetWindowHandle())
}

foreground_window :: proc() -> Window_Handle {
	return GetForegroundWindow()
}

window_pid :: proc(hwnd: Window_Handle) -> u32 {
	pid: win.DWORD
	GetWindowThreadProcessId(hwnd, &pid)
	return pid
}

// Lets a launched program take the foreground from us.
allow_foreground :: proc() {
	if AllowSetForegroundWindow != nil do AllowSetForegroundWindow(ASFW_ANY)
}

wide_to_utf8 :: proc(p: [^]u16, n: int) -> string {
	s, _ := win.wstring_to_utf8(win.wstring(p), n)
	return s
}

// Full rect of the monitor the window is on (tracks resolution changes made by games).
monitor_rect :: proc(hwnd: win.HWND) -> win.RECT {
	mi := win.MONITORINFO{cbSize = size_of(win.MONITORINFO)}
	mon := MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST)
	if mon != nil && GetMonitorInfoW(mon, &mi) do return mi.rcMonitor
	return {0, 0, GetSystemMetrics(win.SM_CXSCREEN), GetSystemMetrics(win.SM_CYSCREEN)}
}

window_rect :: proc(hwnd: win.HWND) -> win.RECT {
	r: win.RECT
	GetWindowRect(hwnd, &r)
	return r
}

// ---- directory links: NTFS junctions (no admin rights or Developer Mode, any local drive) ----

// Makes `link` (must not exist; its parent must) a link to the folder `target`.
dir_link :: proc(link, target: string) -> bool {
	full, err := filepath.abs(target, context.temp_allocator)
	if err != nil do return false
	full, _ = strings.replace_all(full, "/", "\\", context.temp_allocator)
	full = strings.trim_right(full, "\\")
	if len(full) < 2 || full[1] != ':' do return false // junctions need a drive path
	if len(full) == 2 do full = strings.concatenate({full, "\\"}, context.temp_allocator)
	subst := win.utf8_to_utf16(strings.concatenate({"\\??\\", full}, context.temp_allocator), context.temp_allocator)
	print := win.utf8_to_utf16(full, context.temp_allocator)
	sub_b, print_b := len(subst) * 2, len(print) * 2
	data_len := 8 + sub_b + 2 + print_b + 2
	if 8 + data_len > win.MAXIMUM_REPARSE_DATA_BUFFER_SIZE do return false
	buf := make([]u8, 8 + data_len, context.temp_allocator)
	put16 :: proc(b: []u8, at: int, v: int) { b[at], b[at + 1] = u8(v), u8(v >> 8) }
	tag := win.IO_REPARSE_TAG_MOUNT_POINT
	for i in 0 ..< 4 do buf[i] = u8(tag >> (8 * uint(i)))
	put16(buf, 4, data_len)
	put16(buf, 8, 0)                 // substitute name offset
	put16(buf, 10, sub_b)
	put16(buf, 12, sub_b + 2)        // print name offset
	put16(buf, 14, print_b)
	for ch, i in subst do put16(buf, 16 + i * 2, int(ch))
	for ch, i in print do put16(buf, 16 + sub_b + 2 + i * 2, int(ch))

	wlink := win.utf8_to_wstring(link)
	if !win.CreateDirectoryW(wlink, nil) do return false
	h := win.CreateFileW(wlink, win.GENERIC_WRITE, 0, nil, win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS | win.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if h == win.INVALID_HANDLE_VALUE {
		win.RemoveDirectoryW(wlink)
		return false
	}
	got: win.DWORD
	ok := win.DeviceIoControl(h, win.FSCTL_SET_REPARSE_POINT, raw_data(buf), win.DWORD(len(buf)), nil, 0, &got, nil)
	win.CloseHandle(h)
	if !ok do win.RemoveDirectoryW(wlink)
	return bool(ok)
}

// Where a junction / directory symlink points (temp); ok = false for anything else.
dir_link_target :: proc(path: string) -> (target: string, ok: bool) {
	wpath := win.utf8_to_wstring(path)
	attr := win.GetFileAttributesW(wpath)
	if attr == win.INVALID_FILE_ATTRIBUTES || attr & win.FILE_ATTRIBUTE_REPARSE_POINT == 0 do return
	FILE_READ_ATTRIBUTES :: 0x80
	h := win.CreateFileW(wpath, FILE_READ_ATTRIBUTES, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil, win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS | win.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if h == win.INVALID_HANDLE_VALUE do return
	defer win.CloseHandle(h)
	buf := make([]u8, win.MAXIMUM_REPARSE_DATA_BUFFER_SIZE, context.temp_allocator)
	got: win.DWORD
	if !win.DeviceIoControl(h, win.FSCTL_GET_REPARSE_POINT, nil, 0, raw_data(buf), win.DWORD(len(buf)), &got, nil) || got < 16 do return
	get16 :: proc(b: []u8, at: int) -> int { return int(b[at]) | int(b[at + 1]) << 8 }
	tag := win.DWORD(get16(buf, 0) | get16(buf, 2) << 16)
	base: int
	switch tag {
	case win.IO_REPARSE_TAG_MOUNT_POINT: base = 16
	case win.IO_REPARSE_TAG_SYMLINK:     base = 20 // + Flags
	case: return
	}
	off, n := get16(buf, 8), get16(buf, 10)
	if base + off + n > int(got) do return
	w := make([]u16, n / 2, context.temp_allocator)
	for i in 0 ..< len(w) do w[i] = u16(get16(buf, base + off + i * 2))
	s, cerr := win.utf16_to_utf8(w, context.temp_allocator)
	if cerr != nil do return
	if strings.has_prefix(s, "\\??\\UNC\\") {
		s = strings.concatenate({"\\\\", s[8:]}, context.temp_allocator)
	} else if strings.has_prefix(s, "\\??\\") {
		s = s[4:]
	}
	return s, true
}

// Removes a junction / directory symlink only (never a real folder; the target is untouched).
dir_unlink :: proc(path: string) -> bool {
	if _, ok := dir_link_target(path); !ok do return false
	return bool(win.RemoveDirectoryW(win.utf8_to_wstring(path)))
}

// A hard link: `link` becomes another name of the file `target` (same NTFS volume only; nothing is
// copied, and the file stays until both names are gone).
file_link :: proc(link, target: string) -> bool {
	return bool(win.CreateHardLinkW(win.utf8_to_wstring(link), win.utf8_to_wstring(target), nil))
}

// Presses a key combination in the foreground window, Qt / menu style: "F10", "Ctrl+P", "Ctrl+,",
// "Shift+Alt+F1", "Esc", "=", "Ctrl++" (the plus key). false = a key it doesn't know.
send_keys :: proc(seq: string) -> bool {
	seq := strings.trim_space(seq)
	if len(seq) >= 2 && seq[0] == '"' && seq[len(seq) - 1] == '"' do seq = seq[1:len(seq) - 1]
	if seq == "" do return false
	last := seq
	rest := ""
	if strings.has_suffix(seq, "++") {
		last, rest = "+", seq[:len(seq) - 2]
	} else if i := strings.last_index_byte(seq, '+'); i > 0 {
		last, rest = seq[i + 1:], seq[:i]
	}
	if SendInput == nil || MapVirtualKeyW == nil || VkKeyScanW == nil do return false
	vk, shift, ok := key_vk(last)
	if !ok do return false
	mods := make([dynamic]u16, context.temp_allocator)
	if shift do append(&mods, u16(win.VK_SHIFT))
	for m in strings.split(rest, "+", context.temp_allocator) {
		switch ascii_lower(strings.trim_space(m), context.temp_allocator) {
		case "": // no modifiers / "Ctrl++" leaves an empty piece
		case "ctrl", "control": append(&mods, u16(win.VK_CONTROL))
		case "shift":           append(&mods, u16(win.VK_SHIFT))
		case "alt":             append(&mods, u16(win.VK_MENU))
		case "meta", "win":     append(&mods, u16(win.VK_LWIN))
		case:                   return false
		}
	}
	inputs := make([dynamic]win.INPUT, context.temp_allocator)
	press :: proc(list: ^[dynamic]win.INPUT, vk: u16, up: bool) {
		in_: win.INPUT
		in_.type = .KEYBOARD
		in_.ki.wVk = vk
		in_.ki.wScan = u16(MapVirtualKeyW(u32(vk), 0)) // MAPVK_VK_TO_VSC: apps that read scan codes
		if up do in_.ki.dwFlags = 0x0002 // KEYEVENTF_KEYUP
		append(list, in_)
	}
	for m in mods do press(&inputs, m, false)
	press(&inputs, vk, false)
	press(&inputs, vk, true)
	#reverse for m in mods do press(&inputs, m, true)
	return SendInput(u32(len(inputs)), raw_data(inputs), size_of(win.INPUT)) == u32(len(inputs))
}

// Virtual key of one key name ("F10", "Esc", "P", ","); shift = the character needs Shift.
key_vk :: proc(name: string) -> (vk: u16, shift: bool, ok: bool) {
	n := ascii_lower(strings.trim_space(name), context.temp_allocator)
	if len(n) >= 2 && n[0] == 'f' {
		if num, num_ok := strconv.parse_int(n[1:]); num_ok && num >= 1 && num <= 24 do return u16(win.VK_F1 + num - 1), false, true
	}
	switch n {
	case "esc", "escape":         return u16(win.VK_ESCAPE), false, true
	case "tab":                   return u16(win.VK_TAB), false, true
	case "space":                 return u16(win.VK_SPACE), false, true
	case "enter", "return":       return u16(win.VK_RETURN), false, true
	case "backspace":             return u16(win.VK_BACK), false, true
	case "del", "delete":         return u16(win.VK_DELETE), false, true
	case "ins", "insert":         return u16(win.VK_INSERT), false, true
	case "home":                  return u16(win.VK_HOME), false, true
	case "end":                   return u16(win.VK_END), false, true
	case "pgup", "pageup":        return u16(win.VK_PRIOR), false, true
	case "pgdown", "pagedown":    return u16(win.VK_NEXT), false, true
	case "left":                  return u16(win.VK_LEFT), false, true
	case "right":                 return u16(win.VK_RIGHT), false, true
	case "up":                    return u16(win.VK_UP), false, true
	case "down":                  return u16(win.VK_DOWN), false, true
	case "print", "printscreen":  return u16(win.VK_SNAPSHOT), false, true
	case "pause":                 return u16(win.VK_PAUSE), false, true
	}
	if len(name) == 1 {
		r := VkKeyScanW(u16(name[0]))
		if r == -1 do return 0, false, false
		return u16(r) & 0xFF, (u16(r) >> 8) & 1 != 0, true
	}
	return 0, false, false
}

// SetForegroundWindow is refused unless we share input with the current foreground
// thread; without Explorer (account shell) this is the only reliable way to take focus.
force_foreground :: proc(hwnd: win.HWND) {
	if hwnd == nil do return
	if IsIconic(hwnd) do ShowWindow(hwnd, win.SW_RESTORE)
	me := win.GetCurrentThreadId()
	fg := GetForegroundWindow()
	fg_thread: win.DWORD
	if fg != nil && fg != hwnd do fg_thread = GetWindowThreadProcessId(fg, nil)
	attached := fg_thread != 0 && fg_thread != me && AttachThreadInput != nil && bool(AttachThreadInput(me, fg_thread, true))
	BringWindowToTop(hwnd)
	SetForegroundWindow(hwnd)
	SetFocus(hwnd)
	if attached do AttachThreadInput(me, fg_thread, false)
}

// Hide without resizing: shrinking the GL window to a stub (old behaviour) left
// raylib's framebuffer and borderless state out of sync when we came back.
hide_for_child :: proc() {
	hwnd := native_hwnd()
	if hwnd == nil || !IsWindowVisible(hwnd) do return
	SetWindowPos(hwnd, win.HWND_NOTOPMOST, 0, 0, 0, 0, win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOACTIVATE)
	ShowWindow(hwnd, win.SW_HIDE)
}

// One pixel taller than the monitor on purpose: a GL window that exactly covers the
// screen gets promoted by the driver to DWM-bypassing "fullscreen" presentation,
// which shows stale frames to anything composited on top, breaks screen capture,
// and makes handing the display to a launching game flicker or go black.
fullscreen_rect :: proc(hwnd: win.HWND) -> win.RECT {
	m := monitor_rect(hwnd)
	m.bottom += 1
	return m
}

fit_to_monitor :: proc(hwnd: win.HWND, insert_after: win.HWND, flags: win.UINT) {
	m := fullscreen_rect(hwnd)
	SetWindowPos(hwnd, insert_after, m.left, m.top, m.right - m.left, m.bottom - m.top, flags | win.SWP_FRAMECHANGED)
}

show_window_on_top :: proc(topmost: bool) {
	hwnd := native_hwnd()
	if hwnd == nil do return
	if !rl.IsWindowState({.BORDERLESS_WINDOWED_MODE}) do rl.ToggleBorderlessWindowed()
	fit_to_monitor(hwnd, topmost ? win.HWND_TOPMOST : win.HWND_TOP, win.SWP_SHOWWINDOW)
	if !topmost do SetWindowPos(hwnd, win.HWND_NOTOPMOST, 0, 0, 0, 0, win.SWP_NOMOVE | win.SWP_NOSIZE)
	ShowWindow(hwnd, win.SW_SHOW)
	force_foreground(hwnd)
}

restore_after_child :: proc() {
	show_window_on_top(false)
	fit_check_at = 0
}

// Games that switch display modes often restore the desktop resolution a moment
// after they exit; re-fit until the window matches the monitor again.
FIT_INTERVAL :: 0.5

@(private = "file")
fit_check_at: f64

keep_fullscreen :: proc() {
	now := rl.GetTime()
	if now < fit_check_at do return
	fit_check_at = now + FIT_INTERVAL
	hwnd := native_hwnd()
	if hwnd == nil || !rl.IsWindowState({.BORDERLESS_WINDOWED_MODE}) || !IsWindowVisible(hwnd) do return
	if window_rect(hwnd) != fullscreen_rect(hwnd) do fit_to_monitor(hwnd, nil, win.SWP_NOZORDER | win.SWP_NOACTIVATE)
}

pump_messages :: proc() {
	msg: win.MSG
	for PeekMessageW(&msg, nil, 0, 0, win.PM_REMOVE) {
		TranslateMessage(&msg)
		DispatchMessageW(&msg)
	}
}

// Sleep up to `ms`, waking early for window messages or when `handle` signals.
msg_wait :: proc(handle: Proc_Handle, ms: u32) {
	h := handle
	if h != nil {
		MsgWaitForMultipleObjects(1, &h, false, ms, win.QS_ALLINPUT)
	} else {
		MsgWaitForMultipleObjects(0, nil, false, ms, win.QS_ALLINPUT)
	}
	pump_messages()
}

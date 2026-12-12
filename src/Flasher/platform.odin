package flasher

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

// Every Windows-specific proc of the Flasher (dialogs, drives, file walking, attributes, DPAPI).
// Static raylib exports CloseWindow, so comdlg32/shell32/crypt32 are loaded at runtime.

foreign import kernel32 "system:Kernel32.lib"
@(default_calling_convention = "system")
foreign kernel32 {
	GetLogicalDrives :: proc() -> u32 ---
	GetDriveTypeW :: proc(lpRootPathName: win.LPCWSTR) -> u32 ---
	GetVolumeInformationW :: proc(root: win.LPCWSTR, name: win.LPWSTR, name_len: u32, serial, max_comp, flags: ^u32, fs: win.LPWSTR, fs_len: u32) -> win.BOOL ---
	GetDiskFreeSpaceExW :: proc(root: win.LPCWSTR, free_avail, total, total_free: ^u64) -> win.BOOL ---
	SetFileAttributesW :: proc(path: win.LPCWSTR, attrs: u32) -> win.BOOL ---
	GetFileAttributesW :: proc(path: win.LPCWSTR) -> u32 ---
}

DRIVE_REMOVABLE :: 2
DRIVE_FIXED :: 3

BROWSEINFOW :: struct {
	hwndOwner:      win.HWND,
	pidlRoot:       rawptr,
	pszDisplayName: win.LPWSTR,
	lpszTitle:      win.LPCWSTR,
	ulFlags:        u32,
	lpfn:           rawptr,
	lParam:         win.LPARAM,
	iImage:         i32,
}
BIF_RETURNONLYFSDIRS :: 0x1
BIF_NEWDIALOGSTYLE :: 0x40
OFN_ALLOWMULTISELECT :: 0x200
OFN_EXPLORER :: 0x80000
OFN_FILEMUSTEXIST :: 0x1000
OFN_NOCHANGEDIR :: 0x8

DATA_BLOB :: struct {
	cbData: u32,
	pbData: [^]u8,
}

GetOpenFileNameW: proc "system" (ofn: ^win.OPENFILENAMEW) -> win.BOOL
SHBrowseForFolderW: proc "system" (bi: ^BROWSEINFOW) -> rawptr
SHGetPathFromIDListW: proc "system" (pidl: rawptr, path: win.LPWSTR) -> win.BOOL
ShellExecuteW: proc "system" (hwnd: win.HWND, op, file, params, dir: win.LPCWSTR, show: i32) -> win.HINSTANCE
CryptProtectData: proc "system" (data_in: ^DATA_BLOB, desc: win.LPCWSTR, entropy: ^DATA_BLOB, reserved, prompt: rawptr, flags: u32, data_out: ^DATA_BLOB) -> win.BOOL
CryptUnprotectData: proc "system" (data_in: ^DATA_BLOB, desc: ^win.LPWSTR, entropy: ^DATA_BLOB, reserved, prompt: rawptr, flags: u32, data_out: ^DATA_BLOB) -> win.BOOL

@(init)
load_dialog_libs :: proc "contextless" () {
	if m := win.LoadLibraryW(win.L("comdlg32.dll")); m != nil {
		GetOpenFileNameW = auto_cast win.GetProcAddress(m, "GetOpenFileNameW")
	}
	if m := win.LoadLibraryW(win.L("shell32.dll")); m != nil {
		SHBrowseForFolderW = auto_cast win.GetProcAddress(m, "SHBrowseForFolderW")
		SHGetPathFromIDListW = auto_cast win.GetProcAddress(m, "SHGetPathFromIDListW")
		ShellExecuteW = auto_cast win.GetProcAddress(m, "ShellExecuteW")
	}
	if m := win.LoadLibraryW(win.L("crypt32.dll")); m != nil {
		CryptProtectData = auto_cast win.GetProcAddress(m, "CryptProtectData")
		CryptUnprotectData = auto_cast win.GetProcAddress(m, "CryptUnprotectData")
	}
}

wp :: proc(b: []u16) -> win.LPCWSTR {
	return win.LPCWSTR(raw_data(b))
}

// NUL-terminated UTF-16 buffer -> temp UTF-8 string
w2s :: proc(b: []u16) -> string {
	n := 0
	for n < len(b) && b[n] != 0 do n += 1
	s, _ := win.utf16_to_utf8(b[:n], context.temp_allocator)
	return s
}

// ======== dialogs ========

IMAGE_FILTER :: "Images|*.png;*.jpg;*.jpeg;*.bmp;*.tga;*.gif;*.webp|"
ICON_FILTER :: "Icons|*.png;*.ico|"
EXE_FILTER :: "Programs|*.exe;*.bat;*.cmd;*.lnk|All files|*.*|"
ROM_FILTER :: "ROMs and disc images|*.*|"
PATCH_FILTER :: "Patches|*.ips;*.bps;*.zip|All files|*.*|"

// filter uses '|' separators; Win32 wants NULs and a double NUL at the end
filter_w :: proc(filter: string) -> []u16 {
	fw := make([]u16, len(filter) + 2, context.temp_allocator)
	for ch, i in transmute([]u8)filter do fw[i] = ch == '|' ? 0 : u16(ch)
	return fw
}

pick_file :: proc(filter: string, start_dir := "") -> (string, bool) {
	files := pick_files(filter, false, start_dir)
	if len(files) == 0 do return "", false
	return files[0], true
}

// Temp strings. multi = several files at once.
pick_files :: proc(filter: string, multi := true, start_dir := "") -> []string {
	if GetOpenFileNameW == nil do return nil
	buf := make([]u16, 32 * 1024, context.temp_allocator)
	ofn := win.OPENFILENAMEW {
		lStructSize = size_of(win.OPENFILENAMEW),
		hwndOwner   = win.HWND(rl.GetWindowHandle()),
		lpstrFilter = wp(filter_w(filter)),
		lpstrFile   = cstring16(raw_data(buf)),
		nMaxFile    = u32(len(buf)),
		Flags       = OFN_FILEMUSTEXIST | OFN_NOCHANGEDIR | OFN_EXPLORER | (multi ? OFN_ALLOWMULTISELECT : 0),
	}
	if start_dir != "" do ofn.lpstrInitialDir = win.utf8_to_wstring(start_dir)
	if !GetOpenFileNameW(&ofn) do return nil
	// multi: "dir\0a\0b\0\0"; single: "full\0\0"
	parts: [dynamic]string
	parts.allocator = context.temp_allocator
	i := 0
	for i < len(buf) && buf[i] != 0 {
		j := i
		for j < len(buf) && buf[j] != 0 do j += 1
		append(&parts, w2s(buf[i:j + 1]))
		i = j + 1
	}
	if len(parts) <= 1 do return parts[:]
	out := make([]string, len(parts) - 1, context.temp_allocator)
	for p, k in parts[1:] do out[k] = fmt.tprintf("%s\\%s", parts[0], p)
	return out
}

pick_folder :: proc(title: string) -> (string, bool) {
	if SHBrowseForFolderW == nil do return "", false
	buf: [1024]u16
	bi := BROWSEINFOW {
		hwndOwner = win.HWND(rl.GetWindowHandle()),
		lpszTitle = win.utf8_to_wstring(title),
		ulFlags   = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE,
	}
	pidl := SHBrowseForFolderW(&bi)
	if pidl == nil do return "", false
	defer win.CoTaskMemFree(pidl)
	if !SHGetPathFromIDListW(pidl, win.LPWSTR(raw_data(buf[:]))) do return "", false
	return w2s(buf[:]), true
}

shell_open :: proc(target: string) {
	if ShellExecuteW == nil do return
	ShellExecuteW(nil, win.L("open"), win.utf8_to_wstring(target), nil, nil, 1)
}

// ======== files ========

Walk_Proc :: #type proc(path: string, is_dir: bool, user: rawptr) -> (descend: bool)

walk_dir :: proc(dir: string, fn: Walk_Proc, user: rawptr, recurse := true) {
	fd: win.WIN32_FIND_DATAW
	pattern := win.utf8_to_wstring(fmt.tprintf("%s\\*", strings.trim_right(dir, "\\/")))
	h := win.FindFirstFileW(pattern, &fd)
	if h == win.INVALID_HANDLE_VALUE do return
	defer win.FindClose(h)
	for {
		name := w2s(fd.cFileName[:])
		if name != "." && name != ".." {
			full := strings.concatenate({strings.trim_right(dir, "\\/"), "\\", name})
			is_dir := fd.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY != 0
			if fn(full, is_dir, user) && is_dir && recurse do walk_dir(full, fn, user, true)
			delete(full)
		}
		if !win.FindNextFileW(h, &fd) do break
	}
}

Dir_Entry :: struct {
	name:   string,
	is_dir: bool,
	size:   i64,
}

// Temp. One level, no "." / "..".
list_dir :: proc(dir: string) -> []Dir_Entry {
	out: [dynamic]Dir_Entry
	out.allocator = context.temp_allocator
	fd: win.WIN32_FIND_DATAW
	h := win.FindFirstFileW(win.utf8_to_wstring(fmt.tprintf("%s\\*", strings.trim_right(dir, "\\/"))), &fd)
	if h == win.INVALID_HANDLE_VALUE do return nil
	defer win.FindClose(h)
	for {
		name := w2s(fd.cFileName[:])
		if name != "." && name != ".." {
			append(&out, Dir_Entry{name, fd.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY != 0, i64(fd.nFileSizeHigh) << 32 | i64(fd.nFileSizeLow)})
		}
		if !win.FindNextFileW(h, &fd) do break
	}
	return out[:]
}

make_dirs :: proc(path: string) {
	p := strings.trim_right(path, "\\/")
	if p == "" || os.exists(p) do return
	if i := strings.last_index_any(p, "\\/"); i > 0 do make_dirs(p[:i])
	win.CreateDirectoryW(win.utf8_to_wstring(p), nil)
}

delete_tree :: proc(root: string) -> bool {
	if !os.exists(root) do return true
	if !os.is_dir(root) {
		SetFileAttributesW(win.utf8_to_wstring(root), win.FILE_ATTRIBUTE_NORMAL)
		return bool(win.DeleteFileW(win.utf8_to_wstring(root)))
	}
	walk_dir(root, proc(path: string, is_dir: bool, user: rawptr) -> bool {
		if is_dir {
			delete_tree(path)
		} else {
			SetFileAttributesW(win.utf8_to_wstring(path), win.FILE_ATTRIBUTE_NORMAL)
			win.DeleteFileW(win.utf8_to_wstring(path))
		}
		return false
	}, nil, recurse = false)
	SetFileAttributesW(win.utf8_to_wstring(root), win.FILE_ATTRIBUTE_NORMAL)
	return bool(win.RemoveDirectoryW(win.utf8_to_wstring(root)))
}

copy_file :: proc(src, dst: string) -> bool {
	return bool(win.CopyFileW(win.utf8_to_wstring(src), win.utf8_to_wstring(dst), false))
}

file_size :: proc(p: string) -> i64 {
	fi, err := os.stat(p, context.temp_allocator)
	if err != nil do return -1
	return fi.size
}

FILE_ATTRIBUTE_READONLY :: 0x1
FILE_ATTRIBUTE_HIDDEN :: 0x2
FILE_ATTRIBUTE_SYSTEM :: 0x4

add_attrs :: proc(path: string, attrs: u32) {
	w := win.utf8_to_wstring(path)
	cur := GetFileAttributesW(w)
	if cur == win.INVALID_FILE_ATTRIBUTES do return
	SetFileAttributesW(w, cur | attrs)
}

// Hidden/system files block overwrites; clear them first.
clear_attrs :: proc(path: string) {
	if os.exists(path) do SetFileAttributesW(win.utf8_to_wstring(path), win.FILE_ATTRIBUTE_NORMAL)
}

write_file :: proc(path: string, data: []u8) -> bool {
	clear_attrs(path)
	return os.write_entire_file(path, data) == nil
}

sanitize_name :: proc(s: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for r in s {
		switch r {
		case '<', '>', ':', '"', '/', '\\', '|', '?', '*':
			continue
		}
		if r < 32 do continue
		strings.write_rune(&sb, r)
	}
	return strings.trim(strings.to_string(sb), " .")
}

ext_lower :: proc(p: string) -> string {
	return strings.to_lower(filepath.ext(p), context.temp_allocator)
}

is_image :: proc(path: string) -> bool {
	switch ext_lower(path) {
	case ".png", ".jpg", ".jpeg", ".bmp", ".tga", ".gif", ".webp":
		return true
	}
	return false
}

// p resolved against base when relative ("" stays "").
abs_path :: proc(p, base: string) -> string {
	if p == "" || filepath.is_abs(p) || strings.has_prefix(p, "http") do return p
	return fmt.tprintf("%s\\%s", base, p)
}

temp_dir :: proc() -> string {
	tmp: [260]u16
	n := win.GetTempPathW(len(tmp), cstring16(raw_data(tmp[:])))
	return strings.trim_right(w2s(tmp[:n]), "\\")
}

// ======== drives ========

Drive :: struct {
	letter:    u8,
	label:     string,
	fs:        string,
	removable: bool,
	games:     int, // Saber games already on it
	other:     bool, // has non-Saber files at the root
	free:      u64,
	total:     u64,
}

drives: [dynamic]Drive

refresh_drives :: proc() {
	for d in drives {
		delete(d.label)
		delete(d.fs)
	}
	clear(&drives)
	sys := os.get_env("SystemDrive", context.temp_allocator)
	sys_drive := len(sys) > 0 ? sys[0] : 'C'
	mask := GetLogicalDrives()
	for i in 0 ..< 26 {
		if mask & (u32(1) << u32(i)) == 0 do continue
		letter := u8('A' + i)
		if letter == sys_drive do continue
		root := [4]u16{u16(letter), ':', '\\', 0}
		kind := GetDriveTypeW(wp(root[:]))
		if kind != DRIVE_REMOVABLE && kind != DRIVE_FIXED do continue
		name, fs: [64]u16
		serial: u32
		if !GetVolumeInformationW(wp(root[:]), win.LPWSTR(raw_data(name[:])), 64, &serial, nil, nil, win.LPWSTR(raw_data(fs[:])), 64) do continue
		d := Drive {
			letter    = letter,
			label     = strings.clone(w2s(name[:])),
			fs        = strings.clone(w2s(fs[:])),
			removable = kind == DRIVE_REMOVABLE,
		}
		for e in list_dir(fmt.tprintf("%c:\\", letter)) {
			if e.name == "System Volume Information" || e.name == "$RECYCLE.BIN" do continue
			if e.is_dir && os.exists(fmt.tprintf("%c:\\%s\\_Saber\\saber.ini", letter, e.name)) {
				d.games += 1
			} else if !is_drive_meta(e.name) {
				d.other = true
			}
		}
		avail: u64
		GetDiskFreeSpaceExW(wp(root[:]), &avail, &d.total, &d.free)
		append(&drives, d)
	}
}

// Files the Flasher itself puts at a drive root (icon / label).
is_drive_meta :: proc(name: string) -> bool {
	switch strings.to_lower(name, context.temp_allocator) {
	case "autorun.inf", ".volumeicon.icns", ".volumeicon.png", ".xdg-volume-info", "desktop.ini":
		return true
	}
	return false
}

fmt_size :: proc(b: u64) -> string {
	gb := f64(b) / (1024 * 1024 * 1024)
	if gb >= 1000 do return fmt.tprintf("%.1f TB", gb / 1024)
	if gb >= 1 do return fmt.tprintf("%.1f GB", gb)
	if b >= 1024 * 1024 do return fmt.tprintf("%.0f MB", f64(b) / (1024 * 1024))
	return fmt.tprintf("%.0f KB", f64(b) / 1024)
}

// ======== secrets (DPAPI, current user) ========

SECRET_PREFIX :: "dpapi:"

protect_secret :: proc(s: string) -> string {
	if s == "" || CryptProtectData == nil do return s
	in_blob := DATA_BLOB{u32(len(s)), raw_data(s)}
	out: DATA_BLOB
	if !CryptProtectData(&in_blob, nil, nil, nil, nil, 0, &out) do return s
	defer win.LocalFree(out.pbData)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, SECRET_PREFIX)
	for b in out.pbData[:out.cbData] do fmt.sbprintf(&sb, "%02x", b)
	return strings.to_string(sb)
}

unprotect_secret :: proc(s: string) -> string {
	if !strings.has_prefix(s, SECRET_PREFIX) || CryptUnprotectData == nil do return s
	hex := s[len(SECRET_PREFIX):]
	raw := make([]u8, len(hex) / 2, context.temp_allocator)
	for i in 0 ..< len(raw) {
		hi, lo := hex_val(hex[2 * i]), hex_val(hex[2 * i + 1])
		raw[i] = hi << 4 | lo
	}
	in_blob := DATA_BLOB{u32(len(raw)), raw_data(raw)}
	out: DATA_BLOB
	if !CryptUnprotectData(&in_blob, nil, nil, nil, nil, 0, &out) do return ""
	defer win.LocalFree(out.pbData)
	return strings.clone(string(out.pbData[:out.cbData]), context.temp_allocator)
}

hex_val :: proc(c: u8) -> u8 {
	switch c {
	case '0' ..= '9': return c - '0'
	case 'a' ..= 'f': return c - 'a' + 10
	case 'A' ..= 'F': return c - 'A' + 10
	}
	return 0
}

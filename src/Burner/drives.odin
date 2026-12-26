package burner

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import win "core:sys/windows"
import rl "vendor:raylib"

// The drives on this PC and the games on them. A watcher thread looks for drives coming and going
// every DRIVE_TICK, reads what's on them and hands over a fresh list; `drives` is only replaced
// between frames (poll_drives), and drives_gen says when. Windows' own drive is left out.
// Also here: safe removal (eject) and taking a burned game off a drive.

DRIVE_TICK :: 1500 * time.Millisecond

Drive_Game :: struct {
	dir:       string, // E:\Name
	title:     string,
	platform:  string, // PLATFORM_IDS; "pc" when saber.ini has none
	source:    string, // which source it was burned from; "" on older burns
	source_id: string,
	appid:     string, // Steam
	box:       string,
	tags:      string,
	exe:       string,
	pad:       Pad,
	problem:   string,
	loose:     bool,   // a ROM lying on the drive, not burned (Saber plays those too)
	steam:     bool,   // the drive's SteamLibrary holds this game's files
	when_:     i64,    // saber.ini written, unix seconds
	match:     string, // squashed title, to find the same game on this PC
}

Drive :: struct {
	letter:   u8,
	label:    string,
	fs:       string,
	model:    string, // "Samsung T7"; "" = unknown
	external: bool,   // USB, SD card...: can be unplugged
	flash:    bool,   // Windows calls it removable media (flash drives, cards)
	list:     [dynamic]^Drive_Game,
	games:    int,  // burned ones
	other:    bool, // has other files at the root
	free:     u64,
	total:    u64,
}

drives: [dynamic]Drive
drives_gen: int
drives_ready: bool // the first look is done

@(private = "file")
watch: struct {
	mu:      sync.Mutex,
	fresh:   Maybe([dynamic]Drive),
	free:    [26]u64, // kept current while the list stands
	rescan:  bool,
	started: bool,
}

drive_at :: proc(letter: u8) -> ^Drive {
	for &d in drives do if d.letter == letter do return &d
	return nil
}

drive_free_mem :: proc(ds: ^[dynamic]Drive) {
	for d in ds {
		delete(d.label); delete(d.fs); delete(d.model)
		for g in d.list {
			delete(g.dir); delete(g.title); delete(g.platform); delete(g.source); delete(g.source_id); delete(g.appid)
			delete(g.box); delete(g.tags); delete(g.exe); delete(g.problem); delete(g.match)
			free(g)
		}
		delete(d.list)
	}
	delete(ds^)
}

// Read the drives again now (something was burned or removed).
refresh_drives :: proc() {
	if !watch.started {
		watch.started = true
		thread.create_and_start(drive_watcher, self_cleanup = true)
	}
	sync.atomic_store(&watch.rescan, true)
}

// Main thread, every frame, before anything is drawn.
poll_drives :: proc() {
	@(static) focused_before := true
	now := rl.IsWindowFocused()
	if now && !focused_before do refresh_drives() // files may have changed in Explorer meanwhile
	focused_before = now

	fresh: Maybe([dynamic]Drive)
	{
		sync.guard(&watch.mu)
		fresh = watch.fresh
		watch.fresh = nil
	}
	if list, ok := fresh.?; ok {
		if drives_ready do announce_drives(list[:])
		old := drives
		drives = list
		drive_free_mem(&old)
		drives_ready = true
		drives_gen += 1
	}
	for &d in drives do if f := sync.atomic_load(&watch.free[d.letter - 'A']); f > 0 do d.free = f
}

announce_drives :: proc(now: []Drive) {
	for d in now {
		if drive_at(d.letter) != nil do continue
		set_status(fmt.tprintf("%s plugged in: %s", drive_name(d), d.games == 0 ? "no Saber games on it yet" : count_of(d.games, "Saber game")), COL_OK)
	}
	gone: for d in drives {
		for n in now do if n.letter == d.letter do continue gone
		set_status(fmt.tprintf("%s is gone", drive_name(d)))
	}
}

drive_name :: proc(d: Drive) -> string {
	return d.label == "" ? fmt.tprintf("%c:", d.letter) : fmt.tprintf("%c: %s", d.letter, d.label)
}

count_of :: proc(n: int, what: string) -> string {
	return n == 1 ? fmt.tprintf("1 %s", what) : fmt.tprintf("%d %ss", n, what)
}

// ======== watcher thread ========

SetThreadErrorMode_: proc "system" (mode: u32, old: ^u32) -> win.BOOL

@(private = "file")
drive_watcher :: proc() {
	context = runtime.default_context()
	if m := win.GetModuleHandleW(win.L("kernel32.dll")); m != nil {
		SetThreadErrorMode_ = auto_cast win.GetProcAddress(m, "SetThreadErrorMode")
		// an empty card reader is no reason for a "no disk in drive" message box
		if SetThreadErrorMode_ != nil do SetThreadErrorMode_(1, nil)
	}
	last: u64
	first := true
	for {
		free_all(context.temp_allocator)
		again := sync.atomic_exchange(&watch.rescan, false)
		vols := volumes()
		sig: u64 = 1
		for v in vols {
			sig = str_id(fmt.tprintf("%c|%d|%s|%d", v.letter, v.serial, v.label, v.total), sig)
			sync.atomic_store(&watch.free[v.letter - 'A'], v.free)
		}
		if first || again || sig != last {
			first, last = false, sig
			list: [dynamic]Drive
			for v in vols do append(&list, read_drive(v))
			sync.guard(&watch.mu)
			if old, had := watch.fresh.?; had do drive_free_mem(&old)
			watch.fresh = list
		}
		for _ in 0 ..< 15 {
			if sync.atomic_load(&watch.rescan) do break
			time.sleep(DRIVE_TICK / 15)
		}
	}
}

Volume :: struct {
	letter:      u8,
	label, fs:   string,
	serial:      u32,
	flash:       bool,
	free, total: u64,
}

// Temp. Every mounted flash / fixed volume except Windows' own.
volumes :: proc() -> []Volume {
	out: [dynamic]Volume
	out.allocator = context.temp_allocator
	sys := os.get_env("SystemDrive", context.temp_allocator)
	sys_drive := len(sys) > 0 ? sys[0] : 'C'
	mask := GetLogicalDrives()
	for i in 0 ..< 26 {
		letter := u8('A' + i)
		if mask & (u32(1) << u32(i)) == 0 || letter == sys_drive do continue
		root := [4]u16{u16(letter), ':', '\\', 0}
		kind := GetDriveTypeW(wp(root[:]))
		if kind != DRIVE_REMOVABLE && kind != DRIVE_FIXED do continue
		name, fs: [64]u16
		v := Volume {
			letter = letter,
			flash  = kind == DRIVE_REMOVABLE,
		}
		if !GetVolumeInformationW(wp(root[:]), win.LPWSTR(raw_data(name[:])), 64, &v.serial, nil, nil, win.LPWSTR(raw_data(fs[:])), 64) do continue
		v.label, v.fs = w2s(name[:]), w2s(fs[:])
		avail: u64
		GetDiskFreeSpaceExW(wp(root[:]), &avail, &v.total, &v.free)
		append(&out, v)
	}
	return out[:]
}

read_drive :: proc(v: Volume) -> Drive {
	d := Drive {
		letter = v.letter,
		label  = strings.clone(v.label),
		fs     = strings.clone(v.fs),
		flash  = v.flash,
		free   = v.free,
		total  = v.total,
	}
	bus, model := drive_hardware(v.letter)
	d.model = strings.clone(model)
	d.external = v.flash || bus == BUS_USB || bus == BUS_SD || bus == BUS_MMC || bus == BUS_1394
	read_drive_games(&d, fmt.tprintf("%c:", v.letter))
	return d
}

ROM_EXTS := [?][2]string {
	{".nes", "nes"}, {".fds", "nes"}, {".sfc", "snes"}, {".smc", "snes"}, {".n64", "n64"}, {".z64", "n64"}, {".v64", "n64"},
	{".gb", "gb"}, {".gbc", "gbc"}, {".gba", "gba"}, {".nds", "nds"}, {".3ds", "3ds"}, {".cia", "3ds"}, {".gcm", "gc"}, {".wbfs", "wii"},
	{".nsp", "switch"}, {".xci", "switch"}, {".md", "md"}, {".gen", "md"}, {".sms", "sms"}, {".gg", "gg"}, {".pce", "pce"}, {".a26", "a2600"},
}
LOOSE_MAX :: 200

// root: "E:" (or any folder laid out like a drive).
read_drive_games :: proc(d: ^Drive, root: string) {
	steam_lib := false
	for e in list_dir(root) {
		if e.name == "System Volume Information" || e.name == "$RECYCLE.BIN" do continue
		if !e.is_dir {
			if loose_rom(d, root, e.name) do continue
			if !is_drive_meta(e.name) do d.other = true
			continue
		}
		if strings.equal_fold(e.name, STEAM_LIBRARY) {
			steam_lib = true
			continue
		}
		dir := fmt.tprintf("%s\\%s", root, e.name)
		if g := read_burned(dir, root); g != nil {
			append(&d.list, g)
			d.games += 1
			continue
		}
		// like Saber: ROMs one folder down count too
		roms := 0
		if d.external do for f in list_dir(dir) do if !f.is_dir && loose_rom(d, dir, f.name) do roms += 1
		if roms == 0 do d.other = true
	}
	if steam_lib && d.games == 0 do d.other = true // a Steam library the Burner didn't make
}

loose_rom :: proc(d: ^Drive, dir, name: string) -> bool {
	if !d.external || len(d.list) - d.games >= LOOSE_MAX do return false
	ext := ext_lower(name)
	for x in ROM_EXTS {
		if ext != x[0] do continue
		g := new(Drive_Game)
		g.dir = strings.clone(fmt.tprintf("%s\\%s", dir, name))
		g.title = strings.clone(filepath.stem(name))
		g.platform = strings.clone(x[1])
		g.pad = platform_pad(x[1])
		g.match = strings.clone(squash(g.title))
		g.loose = true
		append(&d.list, g)
		return true
	}
	return false
}

// A folder with _Saber\saber.ini, or nil.
read_burned :: proc(dir, root: string) -> ^Drive_Game {
	ini := fmt.tprintf("%s\\_Saber\\saber.ini", dir)
	secs, ok := ini_load(ini)
	if !ok do return nil
	get :: proc(secs: []Ini_Section, key: string) -> string {
		for &s in secs do if v := strings.trim(ini_get(&s, key), "\""); v != "" do return v
		return ""
	}
	g := new(Drive_Game)
	g.dir = strings.clone(dir)
	title := get(secs, "title")
	g.title = strings.clone(title != "" ? title : filepath.base(dir))
	platform := strings.to_lower(get(secs, "platform"), context.temp_allocator)
	g.platform = strings.clone(platform == "" ? "pc" : platform)
	g.source, g.source_id = strings.clone(get(secs, "source")), strings.clone(get(secs, "source_id"))
	g.appid = strings.clone(get(secs, "steam_appid"))
	g.tags, g.exe = strings.clone(get(secs, "tags")), strings.clone(get(secs, "exe"))
	g.pad = pad_from_key(get(secs, "controller"))
	if g.pad == .Unknown do g.pad = platform_pad(g.platform)
	g.match = strings.clone(squash(g.title))
	box := get(secs, "box")
	if p := fmt.tprintf("%s\\_Saber\\%s", dir, box != "" ? box : "box.png"); os.exists(p) do g.box = strings.clone(p)
	if fi, err := os.stat(ini, context.temp_allocator); err == nil do g.when_ = time.time_to_unix(fi.modification_time)

	missing :: proc(dir, rel: string) -> bool {
		return !filepath.is_abs(rel) && !os.exists(fmt.tprintf("%s\\%s", dir, rel)) && !os.exists(fmt.tprintf("%s\\_Saber\\%s", dir, rel))
	}
	switch {
	case g.platform == "steam":
		_, _, g.steam = steam_copy_on(root, g.appid)
	case get(secs, "rom") != "":
		if missing(dir, get(secs, "rom")) do g.problem = strings.clone("Its ROM is missing. Burn it again.")
	case g.exe != "":
		if missing(dir, g.exe) do g.problem = strings.clone("Its program is missing. Burn it again.")
	}
	return g
}

// A Steam game's files in the drive's SteamLibrary: its folder and manifest.
steam_copy_on :: proc(root, appid: string) -> (folder, manifest: string, ok: bool) {
	if appid == "" do return
	for r in appid do if r < '0' || r > '9' do return
	manifest = fmt.tprintf("%s\\%s\\steamapps\\appmanifest_%s.acf", root, STEAM_LIBRARY, appid)
	data, err := os.read_entire_file(manifest, context.temp_allocator)
	if err != nil do return "", "", false
	name := vdf_value(string(data), "installdir")
	// it becomes a path that may be deleted: one plain folder name or nothing
	if name == "" || name != sanitize_name(name) || name == ".." do return "", "", false
	folder = fmt.tprintf("%s\\%s\\steamapps\\common\\%s", root, STEAM_LIBRARY, name)
	return folder, manifest, os.is_dir(folder)
}

// "key"  "value" on a line of a Steam text file.
vdf_value :: proc(text, key: string) -> string {
	for line in strings.split_lines(text, context.temp_allocator) {
		p := strings.split(strings.trim_space(line), "\"", context.temp_allocator)
		if len(p) >= 5 && strings.equal_fold(p[1], key) do return p[3]
	}
	return ""
}

// ======== hardware ========

BUS_1394 :: 4
BUS_USB :: 7
BUS_SD :: 12
BUS_MMC :: 13

IOCTL_STORAGE_QUERY_PROPERTY :: 0x2D1400
IOCTL_STORAGE_GET_DEVICE_NUMBER :: 0x2D1080

@(private = "file")
open_volume :: proc(path: string) -> win.HANDLE {
	// no access rights are needed for the queries, so no admin either
	return win.CreateFileW(win.utf8_to_wstring(path), 0, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE, nil, win.OPEN_EXISTING, 0, nil)
}

// How the drive is connected, and what it calls itself (temp).
drive_hardware :: proc(letter: u8) -> (bus: u32, model: string) {
	h := open_volume(fmt.tprintf("\\\\.\\%c:", letter))
	if h == win.INVALID_HANDLE_VALUE do return
	defer win.CloseHandle(h)
	query: [3]u32 // STORAGE_PROPERTY_QUERY: device property, standard query
	buf: [1024]u8
	got: u32
	if !win.DeviceIoControl(h, IOCTL_STORAGE_QUERY_PROPERTY, &query, size_of(query), &buf, size_of(buf), &got, nil) || got < 32 do return
	at :: proc(b: []u8, o: int) -> u32 {
		return u32(b[o]) | u32(b[o + 1]) << 8 | u32(b[o + 2]) << 16 | u32(b[o + 3]) << 24
	}
	// STORAGE_DEVICE_DESCRIPTOR: vendor, product (offsets of strings in buf), bus type
	bus = at(buf[:], 28)
	text :: proc(b: []u8, off: u32) -> string {
		if off == 0 || int(off) >= len(b) do return ""
		n := int(off)
		for n < len(b) && b[n] != 0 do n += 1
		return strings.trim_space(string(b[off:n]))
	}
	vendor, product := text(buf[:got], at(buf[:], 12)), text(buf[:got], at(buf[:], 16))
	return bus, strings.trim_space(fmt.tprintf("%s %s", vendor, product))
}

SP_DEVICE_INTERFACE_DATA :: struct {
	cbSize:             u32,
	InterfaceClassGuid: win.GUID,
	Flags:              u32,
	Reserved:           uintptr,
}
SP_DEVINFO_DATA :: struct {
	cbSize:    u32,
	ClassGuid: win.GUID,
	DevInst:   u32,
	Reserved:  uintptr,
}

GUID_DISK := win.GUID{0x53f56307, 0xb6bf, 0x11d0, {0x94, 0xf2, 0x00, 0xa0, 0xc9, 0x1e, 0xfb, 0x8b}}

// The disk's node in Windows' device tree.
device_node :: proc(letter: u8) -> (node: u32, ok: bool) {
	number :: proc(h: win.HANDLE) -> (n: [3]u32, ok: bool) { // STORAGE_DEVICE_NUMBER: type, number, partition
		got: u32
		ok = bool(win.DeviceIoControl(h, IOCTL_STORAGE_GET_DEVICE_NUMBER, nil, 0, &n, size_of(n), &got, nil))
		return
	}
	h := open_volume(fmt.tprintf("\\\\.\\%c:", letter))
	if h == win.INVALID_HANDLE_VALUE do return
	want, known := number(h)
	win.CloseHandle(h)
	if !known do return

	m := win.LoadLibraryW(win.L("setupapi.dll"))
	if m == nil do return
	GetClassDevs: proc "system" (guid: ^win.GUID, enumerator: win.LPCWSTR, hwnd: win.HWND, flags: u32) -> win.HANDLE = auto_cast win.GetProcAddress(m, "SetupDiGetClassDevsW")
	EnumInterfaces: proc "system" (set: win.HANDLE, dev: rawptr, guid: ^win.GUID, index: u32, out: ^SP_DEVICE_INTERFACE_DATA) -> win.BOOL = auto_cast win.GetProcAddress(m, "SetupDiEnumDeviceInterfaces")
	GetDetail: proc "system" (set: win.HANDLE, iface: ^SP_DEVICE_INTERFACE_DATA, detail: rawptr, size: u32, need: ^u32, dev: ^SP_DEVINFO_DATA) -> win.BOOL = auto_cast win.GetProcAddress(m, "SetupDiGetDeviceInterfaceDetailW")
	DestroyList: proc "system" (set: win.HANDLE) -> win.BOOL = auto_cast win.GetProcAddress(m, "SetupDiDestroyDeviceInfoList")
	if GetClassDevs == nil || EnumInterfaces == nil || GetDetail == nil || DestroyList == nil do return

	set := GetClassDevs(&GUID_DISK, nil, nil, 0x2 | 0x10) // present, device interfaces
	if set == win.INVALID_HANDLE_VALUE do return
	defer DestroyList(set)
	for i: u32 = 0; ; i += 1 {
		iface := SP_DEVICE_INTERFACE_DATA{cbSize = size_of(SP_DEVICE_INTERFACE_DATA)}
		if !EnumInterfaces(set, nil, &GUID_DISK, i, &iface) do return
		detail: [1024]u16 // SP_DEVICE_INTERFACE_DETAIL_DATA_W: u32 size (8 on x64), then the path
		(^u32)(&detail)^ = 8
		dev := SP_DEVINFO_DATA{cbSize = size_of(SP_DEVINFO_DATA)}
		if !GetDetail(set, &iface, &detail, size_of(detail), nil, &dev) do continue
		dh := open_volume(w2s(detail[2:]))
		if dh == win.INVALID_HANDLE_VALUE do continue
		n, got := number(dh)
		win.CloseHandle(dh)
		if got && n[0] == want[0] && n[1] == want[1] do return dev.DevInst, true
	}
}

// What "Safely Remove Hardware" does. "" = the drive can be unplugged.
eject :: proc(letter: u8) -> string {
	m := win.LoadLibraryW(win.L("cfgmgr32.dll"))
	if m == nil do return "Windows can't eject this drive."
	GetParent: proc "system" (parent: ^u32, node: u32, flags: u32) -> u32 = auto_cast win.GetProcAddress(m, "CM_Get_Parent")
	RequestEject: proc "system" (node: u32, veto: ^u32, name: win.LPWSTR, len: u32, flags: u32) -> u32 = auto_cast win.GetProcAddress(m, "CM_Request_Device_EjectW")
	node, ok := device_node(letter)
	if !ok || GetParent == nil || RequestEject == nil do return "Windows can't eject this drive."
	parent: u32
	if GetParent(&parent, node, 0) != 0 do return "Windows can't eject this drive."
	for try in 0 ..< 3 {
		veto: u32
		name: [260]u16
		if RequestEject(parent, &veto, win.LPWSTR(raw_data(name[:])), len(name), 0) == 0 && veto == 0 do return ""
		if try < 2 do time.sleep(400 * time.Millisecond)
	}
	return "Something still uses this drive. Close its windows and files, then try again."
}

// ======== jobs on a drive: eject, take a game off ========

Drive_Job :: struct {
	eject:       bool,
	letter:      u8,
	name:        string, // the drive's, or the game's
	dir:         string,
	steam_files: bool,   // the SteamLibrary copy goes too
	appid:       string,
	err:         string,
	done:        bool,
}
drive_job: ^Drive_Job

start_drive_job :: proc(j: Drive_Job) {
	if drive_job != nil do return
	drive_job = new(Drive_Job)
	drive_job^ = j
	drive_job.name, drive_job.dir, drive_job.appid = strings.clone(j.name), strings.clone(j.dir), strings.clone(j.appid)
	thread.create_and_start_with_data(drive_job, proc(data: rawptr) {
		context = runtime.default_context()
		j := (^Drive_Job)(data)
		j.err = strings.clone(j.eject ? eject(j.letter) : remove_burned(j.dir, j.steam_files ? j.appid : ""))
		free_all(context.temp_allocator)
		sync.atomic_store(&j.done, true)
	}, self_cleanup = true)
}

poll_drive_job :: proc() {
	j := drive_job
	if j == nil || !sync.atomic_load(&j.done) do return
	switch {
	case j.err != "": set_status(fmt.tprintf("%s: %s", j.name, j.err), COL_DANGER)
	case j.eject: set_status(fmt.tprintf("%s can be unplugged now", j.name), COL_OK)
	case: set_status(fmt.tprintf("Took %s off the drive", j.name), COL_OK)
	}
	delete(j.name); delete(j.dir); delete(j.appid); delete(j.err)
	free(j)
	drive_job = nil
	refresh_drives()
}

// Only ever a burned game: a folder right at a drive's root with a _Saber\saber.ini in it.
removable_game :: proc(dir: string) -> bool {
	if len(dir) < 4 || dir[1:3] != ":\\" do return false
	name := dir[3:]
	if strings.contains_any(name, "\\/:*?") || strings.trim(name, " .") != name || strings.equal_fold(name, STEAM_LIBRARY) do return false
	return os.exists(fmt.tprintf("%s\\_Saber\\saber.ini", dir))
}

// Deletes the game's folder, the drive's icon files if they show this game, and (appid given) its
// files in the drive's SteamLibrary.
remove_burned :: proc(dir, appid: string) -> string {
	if !removable_game(dir) do return "This isn't a game the Burner put there."
	root := dir[:2]
	name := dir[3:]
	if appid != "" {
		if folder, manifest, ok := steam_copy_on(root, appid); ok {
			// the manifest first: Steam must not see a half-deleted game as installed
			if !delete_tree(manifest) do return "Steam's record of the game couldn't be deleted. Close Steam and try again."
			if !delete_tree(folder) do return "Some of the game's Steam files couldn't be deleted."
		}
	}
	if drive_icon_is(root, name) {
		for f in DRIVE_META do delete_tree(fmt.tprintf("%s\\%s", root, f))
	}
	// _Saber goes last: if a file is in use, the game stays listed and can be retried
	for e in list_dir(dir) do if !strings.equal_fold(e.name, "_Saber") && !delete_tree(fmt.tprintf("%s\\%s", dir, e.name)) do return "Some files couldn't be deleted. Is the game running?"
	if !delete_tree(dir) do return "Some files couldn't be deleted. Is the game running?"
	return ""
}

// Does the drive's own icon come from this game's folder?
drive_icon_is :: proc(root, name: string) -> bool {
	secs, ok := ini_load(fmt.tprintf("%s\\autorun.inf", root))
	if !ok do return false
	for &s in secs do if strings.has_prefix(strings.to_lower(ini_get(&s, "icon"), context.temp_allocator), strings.to_lower(fmt.tprintf("%s\\_saber\\", name), context.temp_allocator)) do return true
	return false
}

// Files the Burner itself puts at a drive root (icon / label).
DRIVE_META := [?]string{"autorun.inf", ".VolumeIcon.icns", ".VolumeIcon.png", ".xdg-volume-info"}

is_drive_meta :: proc(name: string) -> bool {
	for f in DRIVE_META do if strings.equal_fold(f, name) do return true
	return strings.equal_fold(name, "desktop.ini")
}

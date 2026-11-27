package saber

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:io"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import rl "vendor:raylib"

// Physical disc access for libretro cores, without dumping first.
//
// A CD in drive F: is served to the core through the libretro VFS as
//   saber-disc://F/disc<gen>.cue   (generated from the drive's TOC)
//   saber-disc://F/disc<gen>.bin   (raw 2352-byte sectors, read live through disc_read_raw)
// Cores with "local-first" file access (swanstation) only hand URI paths to the
// frontend VFS, hence the scheme. `gen` bumps on every disc swap so stale handles fail cleanly.
// Every other path is passed through to the real filesystem.

// The drive itself is behind disc_<os>.odin: disc_open/close, disc_read_toc_raw,
// disc_read_full_toc_raw, disc_read_user (2048-byte), disc_read_raw (2352-byte), disc_profile.

TRACK_MODE_YELLOW_MODE2 :: 0 // full 2352-byte data sectors on most drives
TRACK_MODE_XA_FORM2 :: 1 // same, for drives that reject YellowMode2
TRACK_MODE_CDDA :: 2
RAW_SECTOR :: 2352
ISO_SECTOR :: 2048
VIRTUAL_SCHEME :: "saber-disc"

Cd_Track :: struct {
	number: int,
	audio:  bool,
	lba:    int,
}

Cd_Toc :: struct {
	tracks:  [99]Cd_Track,
	count:   int,
	leadout: int, // first LBA after the last track
}

CACHE_BLOCK :: 16 // sectors per IOCTL (drives cap raw reads around 64 KB)
CACHE_SLOTS :: 8

Cache_Slot :: struct {
	block: int, // first LBA / CACHE_BLOCK; -1 = empty
	used:  u64,
	data:  [CACHE_BLOCK * RAW_SECTOR]u8,
}

Cd_Reader :: struct {
	lock:   sync.Mutex, // cores may read from their own CD thread
	letter: u8,
	handle: Disc_Handle,
	opened: bool, // handle is open
	gen:    int,
	ok:     bool,
	cooked: bool, // a DVD/BD holding a PS1 file tree: only 2048-byte reads exist, raw sectors are synthesized
	iso:    bool, // served as a plain 2048-byte .iso (PSP, PS2 DVDs); toc.leadout = sector count
	toc:    Cd_Toc,
	cue:    string,
	cache:  [CACHE_SLOTS]Cache_Slot,
	tick:   u64,
}

cd: Cd_Reader

cd_read_toc :: proc(h: Disc_Handle) -> (toc: Cd_Toc, ok: bool) {
	raw: [4 + 100 * 8]u8
	if !disc_read_toc_raw(h, raw[:]) do return
	first, last := int(raw[2]), int(raw[3])
	n := last - first + 1
	if n <= 0 || n > 99 do return
	for i in 0 ..= n { // n tracks + lead-out (0xAA)
		e := raw[4 + i * 8:]
		lba := (int(e[5]) * 60 + int(e[6])) * 75 + int(e[7]) - 150
		if i == n {
			toc.leadout = lba
		} else {
			toc.tracks[i] = Cd_Track{number = int(e[2]), audio = (e[1] & 0x4) == 0, lba = lba}
		}
	}
	toc.count = n
	return toc, toc.leadout > 0
}

// Opens (or re-opens after a swap) the disc in `letter` as a raw .bin behind a .cue
// (PS1), or with `iso` as a plain .iso of its 2048-byte sectors (DVD-based systems).
// Returns the new virtual path.
cd_open :: proc(letter: u8, iso := false) -> (path: string, ok: bool) {
	sync.mutex_lock(&cd.lock)
	defer sync.mutex_unlock(&cd.lock)
	cd_close_locked()
	cd.letter = letter
	cd.gen += 1
	cd.handle, cd.opened = disc_open(letter)
	if !cd.opened do return "", false
	cd.toc = {}
	if iso {
		cd.toc.leadout, ok = iso_volume_sectors(cd.handle)
	} else {
		cd.toc, ok = cd_read_toc(cd.handle)
	}
	if !ok {
		disc_close(cd.handle)
		cd.opened = false
		return "", false
	}
	for &s in cd.cache do s.block = -1
	cd.iso = iso
	cd.cooked = !iso && disc_profile(cd.handle) >= 0x10
	if cd.cooked do retro_log_line("[disc] DVD/BD medium: synthesizing raw sectors from 2048-byte reads")
	if iso do retro_log_line("[disc] %c: as .iso, %d sectors", letter, cd.toc.leadout)
	else do cd.cue = cd_cue_text(&cd.toc, fmt.tprintf("disc%d.bin", cd.gen))
	cd.ok = true
	return fmt.aprintf("%s://%c/disc%d.%s", VIRTUAL_SCHEME, letter, cd.gen, iso ? "iso" : "cue"), true
}

// The .cue for a single-file raw image of `toc` (PlayStation discs: data in MODE2/2352). Caller deletes.
cd_cue_text :: proc(toc: ^Cd_Toc, bin_name: string) -> string {
	sb := strings.builder_make()
	fmt.sbprintf(&sb, "FILE \"%s\" BINARY\r\n", bin_name)
	for ti in 0 ..< toc.count {
		t := toc.tracks[ti]
		fmt.sbprintf(&sb, "  TRACK %02d %s\r\n", t.number, t.audio ? "AUDIO" : "MODE2/2352")
		fmt.sbprintf(&sb, "    INDEX 01 %02d:%02d:%02d\r\n", t.lba / (75 * 60), (t.lba / 75) % 60, t.lba % 75)
	}
	return strings.to_string(sb)
}

// The ISO9660 volume space size in 2048-byte sectors (primary volume descriptor, sector 16).
iso_volume_sectors :: proc(h: Disc_Handle) -> (sectors: int, ok: bool) {
	pvd: [ISO_SECTOR]u8
	if !disc_read_user(h, 16, pvd[:]) || string(pvd[1:6]) != "CD001" do return
	sectors = int(u32(pvd[80]) | u32(pvd[81]) << 8 | u32(pvd[82]) << 16 | u32(pvd[83]) << 24)
	return sectors, sectors > 16
}

cd_close :: proc() {
	sync.mutex_lock(&cd.lock)
	defer sync.mutex_unlock(&cd.lock)
	cd_close_locked()
}

cd_close_locked :: proc() {
	if cd.opened do disc_close(cd.handle)
	cd.opened = false
	cd.ok = false
	cd.iso = false
	delete(cd.cue)
	cd.cue = ""
}

cd_sector_size :: proc() -> int {
	return cd.iso ? ISO_SECTOR : RAW_SECTOR
}

cd_bin_size :: proc() -> i64 {
	return i64(cd.toc.leadout) * i64(cd_sector_size())
}

toc_track_mode :: proc(toc: ^Cd_Toc, lba: int) -> u32 {
	for ti := toc.count - 1; ti >= 0; ti -= 1 {
		if lba >= toc.tracks[ti].lba do return toc.tracks[ti].audio ? TRACK_MODE_CDDA : TRACK_MODE_YELLOW_MODE2
	}
	return TRACK_MODE_YELLOW_MODE2
}

// Fills a cache slot with CACHE_BLOCK sectors.
// Unreadable sectors (scratches) come back as zeros instead of failing the core.
cd_fill :: proc(slot: ^Cache_Slot, block: int) {
	slot.block = block
	first := block * CACHE_BLOCK
	end := min(first + CACHE_BLOCK, cd.toc.leadout)
	if cd.iso {
		n := end - first
		if !disc_read_user(cd.handle, first, slot.data[:n * ISO_SECTOR]) {
			retro_log_line("[disc] read of %d sectors at LBA %d failed (error %d)", n, first, disc_last_error())
			runtime.mem_zero(&slot.data[0], n * ISO_SECTOR)
		}
		return
	}
	cd_read_sectors(cd.handle, &cd.toc, cd.cooked, first, end - first, slot.data[:])
}

// n (<= CACHE_BLOCK) raw 2352-byte sectors at lba, split where the track mode changes; shared by
// the live reader and the installer (install.odin). Unreadable runs are zero-filled.
// Returns the first LBA that couldn't be read, or -1.
cd_read_sectors :: proc(h: Disc_Handle, toc: ^Cd_Toc, cooked: bool, first, n: int, dst: []u8) -> (bad: int) {
	bad = -1
	end := first + n
	for lba := first; lba < end; {
		mode := toc_track_mode(toc, lba)
		run := lba + 1
		for run < end && toc_track_mode(toc, run) == mode do run += 1
		count := run - lba
		out := dst[(lba - first) * RAW_SECTOR:]
		if cooked {
			if !cd_fill_cooked(h, lba, count, out) && bad < 0 do bad = lba
			lba = run
			continue
		}
		ok := false
		for attempt in 0 ..< 4 {
			// drives disagree on which mode returns raw data sectors; alternate between both
			try_mode := mode
			if mode != TRACK_MODE_CDDA do try_mode = attempt % 2 == 0 ? TRACK_MODE_YELLOW_MODE2 : TRACK_MODE_XA_FORM2
			if disc_read_raw(h, lba, count, try_mode, out) {
				ok = true
				break
			}
		}
		if !ok {
			retro_log_line("[disc] raw read of %d sectors at LBA %d failed (error %d)", count, lba, disc_last_error())
			runtime.mem_zero(&out[0], count * RAW_SECTOR)
			if bad < 0 do bad = lba
		}
		lba = run
	}
	return
}

// Reads n user-data sectors and wraps each in a Mode 2 Form 1 frame (sync, MSF header, XA subheader).
// EDC/ECC are left zero; the cores don't check them. false = the read failed (zeros instead).
cd_fill_cooked :: proc(h: Disc_Handle, lba, n: int, dst: []u8) -> bool {
	user: [CACHE_BLOCK * ISO_SECTOR]u8
	ok := disc_read_user(h, lba, user[:n * ISO_SECTOR])
	if !ok {
		retro_log_line("[disc] read of %d sectors at LBA %d failed (error %d)", n, lba, disc_last_error())
		runtime.mem_zero(&user[0], n * ISO_SECTOR)
	}
	bcd :: proc(v: int) -> u8 {return u8(v / 10 << 4 | v % 10)}
	for i in 0 ..< n {
		s := dst[i * RAW_SECTOR:][:RAW_SECTOR]
		runtime.mem_zero(&s[0], RAW_SECTOR)
		for j in 1 ..= 10 do s[j] = 0xFF
		a := lba + i + 150
		s[12], s[13], s[14], s[15] = bcd(a / (75 * 60)), bcd(a / 75 % 60), bcd(a % 75), 2
		s[18], s[22] = 0x08, 0x08 // subheader: data, form 1
		copy(s[24:], user[i * ISO_SECTOR:][:ISO_SECTOR])
	}
	return ok
}

cd_read_bin :: proc(gen: int, offset: i64, out: []u8) -> i64 {
	sync.mutex_lock(&cd.lock)
	defer sync.mutex_unlock(&cd.lock)
	if !cd.ok || gen != cd.gen do return -1
	size := cd_bin_size()
	if offset >= size do return 0
	want := min(i64(len(out)), size - offset)
	done: i64
	for done < want {
		pos := offset + done
		sector := i64(cd_sector_size())
		lba := int(pos / sector)
		block := lba / CACHE_BLOCK
		slot: ^Cache_Slot
		oldest := &cd.cache[0]
		for &s in cd.cache {
			if s.block == block {
				slot = &s
				break
			}
			if s.used < oldest.used do oldest = &s
		}
		if slot == nil {
			slot = oldest
			cd_fill(slot, block)
		}
		cd.tick += 1
		slot.used = cd.tick
		in_block := pos - i64(block) * CACHE_BLOCK * sector
		n := min(want - done, CACHE_BLOCK * sector - in_block)
		copy(out[done:done + n], slot.data[in_block:in_block + n])
		done += n
	}
	return done
}

// ---------------------------------------------------------------------------
// VFS

Vfs_Kind :: enum {
	Real,
	Cue,
	Bin,
}

Vfs_File :: struct {
	kind: Vfs_Kind,
	path: cstring,
	file: ^os.File,
	gen:  int,
	pos:  i64,
}

Vfs_Dir :: struct {
	entries: []os.File_Info,
	index:   int, // entry currently returned; -1 before the first readdir
	name:    cstring,
}

vfs_iface := Vfs_Interface {
	get_path        = vfs_get_path,
	open            = vfs_open,
	close           = vfs_close,
	size            = vfs_size,
	tell            = vfs_tell,
	seek            = vfs_seek,
	read            = vfs_read,
	write           = vfs_write,
	flush           = vfs_flush,
	remove          = vfs_remove,
	rename          = vfs_rename,
	truncate        = vfs_truncate,
	stat            = vfs_stat,
	mkdir           = vfs_mkdir,
	opendir         = vfs_opendir,
	readdir         = vfs_readdir,
	dirent_get_name = vfs_dirent_get_name,
	dirent_is_dir   = vfs_dirent_is_dir,
	closedir        = vfs_closedir,
}

// "saber-disc://F/disc3.bin" -> (.Bin, 3). Cores may join the .bin name with either slash.
vfs_classify :: proc(path: string) -> (kind: Vfs_Kind, gen: int) {
	p, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	p = ascii_lower(p, context.temp_allocator)
	prefix := fmt.tprintf("%s://%c/disc", VIRTUAL_SCHEME, cd.letter | 0x20)
	if !strings.has_prefix(p, prefix) do return .Real, 0
	rest := p[len(prefix):]
	dot := strings.index_byte(rest, '.')
	if dot <= 0 do return .Real, 0
	for ch in rest[:dot] {
		if ch < '0' || ch > '9' do return .Real, 0
		gen = gen * 10 + int(ch - '0')
	}
	switch rest[dot + 1:] {
	case "cue": return .Cue, gen
	case "bin", "iso": return .Bin, gen // .iso: the same image, 2048-byte sectors (cd.iso)
	}
	return .Real, 0
}

vfs_get_path :: proc "c" (stream: rawptr) -> cstring {
	return (^Vfs_File)(stream).path
}

vfs_open :: proc "c" (path: cstring, mode: c.uint, hints: c.uint) -> rawptr {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // only what this call allocates: the core may call in from the main thread mid-frame
	if path == nil do return nil
	p := string(path)
	kind, gen := vfs_classify(p)
	if kind != .Real do retro_log_line("[vfs] open %s", p)
	f := new(Vfs_File)
	f.kind, f.gen = kind, gen
	f.path = strings.clone_to_cstring(p)
	if kind != .Real {
		if mode & VFS_FILE_ACCESS_WRITE != 0 || !cd.ok || gen != cd.gen {
			vfs_free(f)
			return nil
		}
		return f
	}
	flags: os.File_Flags
	if mode & VFS_FILE_ACCESS_READ != 0 do flags += {.Read}
	if mode & VFS_FILE_ACCESS_WRITE != 0 {
		flags += {.Write}
		if mode & VFS_FILE_ACCESS_UPDATE_EXISTING == 0 do flags += {.Create, .Trunc}
	}
	file, err := os.open(p, flags)
	if err != nil {
		vfs_free(f)
		return nil
	}
	f.file = file
	return f
}

vfs_free :: proc(f: ^Vfs_File) {
	delete(f.path)
	free(f)
}

vfs_close :: proc "c" (stream: rawptr) -> c.int {
	context = runtime.default_context()
	f := (^Vfs_File)(stream)
	if f == nil do return -1
	if f.file != nil do os.close(f.file)
	vfs_free(f)
	return 0
}

vfs_size :: proc "c" (stream: rawptr) -> i64 {
	context = runtime.default_context()
	f := (^Vfs_File)(stream)
	switch f.kind {
	case .Cue: return i64(len(cd.cue))
	case .Bin: return cd_bin_size()
	case .Real:
		n, err := os.file_size(f.file)
		return err == nil ? n : -1
	}
	return -1
}

vfs_tell :: proc "c" (stream: rawptr) -> i64 {
	context = runtime.default_context()
	f := (^Vfs_File)(stream)
	if f.kind == .Real {
		n, err := os.seek(f.file, 0, .Current)
		return err == nil ? n : -1
	}
	return f.pos
}

// Returns 0 on success like RetroArch's VFS (fseek semantics); cores rely on that.
vfs_seek :: proc "c" (stream: rawptr, offset: i64, seek_position: c.int) -> i64 {
	context = runtime.default_context()
	f := (^Vfs_File)(stream)
	if f.kind == .Real {
		whence: io.Seek_From = seek_position == VFS_SEEK_POSITION_END ? .End : seek_position == VFS_SEEK_POSITION_CURRENT ? .Current : .Start
		_, err := os.seek(f.file, offset, whence)
		return err == nil ? 0 : -1
	}
	base: i64
	switch seek_position {
	case VFS_SEEK_POSITION_CURRENT: base = f.pos
	case VFS_SEEK_POSITION_END:     base = vfs_size(stream)
	}
	if base + offset < 0 do return -1
	f.pos = base + offset
	return 0
}

vfs_read :: proc "c" (stream: rawptr, s: rawptr, length: u64) -> i64 {
	context = runtime.default_context()
	f := (^Vfs_File)(stream)
	out := ([^]u8)(s)[:length]
	switch f.kind {
	case .Real:
		n, err := os.read(f.file, out)
		return err == nil || err == io.Error.EOF ? i64(n) : -1
	case .Cue:
		if f.pos >= i64(len(cd.cue)) do return 0
		n := copy(out, cd.cue[f.pos:])
		f.pos += i64(n)
		return i64(n)
	case .Bin:
		n := cd_read_bin(f.gen, f.pos, out)
		if n > 0 do f.pos += n
		return n
	}
	return -1
}

vfs_write :: proc "c" (stream: rawptr, s: rawptr, length: u64) -> i64 {
	context = runtime.default_context()
	f := (^Vfs_File)(stream)
	if f.kind != .Real do return -1
	n, err := os.write(f.file, ([^]u8)(s)[:length])
	return err == nil ? i64(n) : -1
}

vfs_flush :: proc "c" (stream: rawptr) -> c.int {
	context = runtime.default_context()
	f := (^Vfs_File)(stream)
	if f.kind != .Real do return 0
	return os.flush(f.file) == nil ? 0 : -1
}

vfs_truncate :: proc "c" (stream: rawptr, length: i64) -> i64 {
	context = runtime.default_context()
	f := (^Vfs_File)(stream)
	if f.kind != .Real do return -1
	return os.truncate(f.file, length) == nil ? 0 : -1
}

vfs_remove :: proc "c" (path: cstring) -> c.int {
	context = runtime.default_context()
	return os.remove(string(path)) == nil ? 0 : -1
}

vfs_rename :: proc "c" (old_path, new_path: cstring) -> c.int {
	context = runtime.default_context()
	return os.rename(string(old_path), string(new_path)) == nil ? 0 : -1
}

vfs_stat :: proc "c" (path: cstring, size: ^i32) -> c.int {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // only what this call allocates: the core may call in from the main thread mid-frame
	if path == nil do return 0
	p := string(path)
	kind, gen := vfs_classify(p)
	if kind != .Real {
		if !cd.ok || gen != cd.gen do return 0
		if size != nil do size^ = i32(kind == .Cue ? i64(len(cd.cue)) : cd_bin_size())
		return VFS_STAT_IS_VALID
	}
	fi, err := os.stat(p, context.temp_allocator)
	if err != nil do return 0
	if size != nil do size^ = i32(fi.size)
	return VFS_STAT_IS_VALID | (fi.type == .Directory ? VFS_STAT_IS_DIRECTORY : 0)
}

vfs_mkdir :: proc "c" (dir: cstring) -> c.int {
	context = runtime.default_context()
	p := string(dir)
	if os.is_dir(p) do return -2
	return os.make_directory(p) == nil ? 0 : -1
}

vfs_opendir :: proc "c" (dir: cstring, include_hidden: bool) -> rawptr {
	context = runtime.default_context()
	entries, err := os.read_all_directory_by_path(string(dir), context.allocator)
	if err != nil do return nil
	d := new(Vfs_Dir)
	d.entries = entries
	d.index = -1
	return d
}

vfs_readdir :: proc "c" (dirstream: rawptr) -> bool {
	context = runtime.default_context()
	d := (^Vfs_Dir)(dirstream)
	d.index += 1
	delete(d.name)
	d.name = nil
	if d.index >= len(d.entries) do return false
	d.name = strings.clone_to_cstring(d.entries[d.index].name)
	return true
}

vfs_dirent_get_name :: proc "c" (dirstream: rawptr) -> cstring {
	return (^Vfs_Dir)(dirstream).name
}

vfs_dirent_is_dir :: proc "c" (dirstream: rawptr) -> bool {
	d := (^Vfs_Dir)(dirstream)
	return d.index >= 0 && d.index < len(d.entries) && d.entries[d.index].type == .Directory
}

vfs_closedir :: proc "c" (dirstream: rawptr) -> c.int {
	context = runtime.default_context()
	d := (^Vfs_Dir)(dirstream)
	delete(d.name)
	os.file_info_slice_delete(d.entries, context.allocator)
	free(d)
	return 0
}

// ---------------------------------------------------------------------------
// ISO9660 fallback: some burned PS2 DVDs carry a bogus UDF bridge (an empty DVD-Video
// VIDEO_TS) that Windows mounts instead, hiding the game's files. Reads a root-directory
// file straight from the ISO9660 filesystem of the raw volume.

iso_read_root_file :: proc(letter: u8, name: string, max_size := 64 * 1024, allocator := context.allocator) -> (data: []byte, ok: bool) {
	h, opened := disc_open(letter)
	if !opened do return
	defer disc_close(h)
	read :: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool {
		return disc_read_user((^Disc_Handle)(ctx)^, int(lba), buf)
	}
	return iso_find_file(read, &h, name, max_size, allocator)
}

// A file of an ISO9660 filesystem by its path ("SYSTEM.CNF", "PS3_GAME/PARAM.SFO");
// `read` fetches whole 2048-byte user sectors starting at lba.
iso_find_file :: proc(read: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool, h: rawptr, path: string, max_size: int, allocator := context.allocator) -> (data: []byte, ok: bool) {
	le32 :: proc(b: []byte) -> u32 {return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24}

	pvd: [ISO_SECTOR]byte
	if !read(h, 16, pvd[:]) || string(pvd[1:6]) != "CD001" do return
	root := pvd[156:]
	dir_lba, dir_len := le32(root[2:]), le32(root[10:])
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		last := len(rest) == 0
		if dir_len == 0 || dir_len > 1024 * 1024 do return
		dir := make([]byte, (int(dir_len) + ISO_SECTOR - 1) / ISO_SECTOR * ISO_SECTOR, context.temp_allocator)
		if !read(h, dir_lba, dir) do return
		found := false
		for i := 0; i < int(dir_len); {
			n := int(dir[i])
			if n == 0 { // records never cross a sector boundary
				i = (i / ISO_SECTOR + 1) * ISO_SECTOR
				continue
			}
			if i + 33 > len(dir) do break
			id := string(dir[i + 33:][:min(int(dir[i + 32]), len(dir) - i - 33)])
			if semi := strings.index_byte(id, ';'); semi >= 0 do id = id[:semi]
			is_dir := dir[i + 25] & 2 != 0
			if eq_fold(id, part) && is_dir != last {
				dir_lba, dir_len = le32(dir[i + 2:]), le32(dir[i + 10:])
				found = true
				break
			}
			i += n
		}
		if !found do return
	}
	size := int(dir_len)
	if size > max_size do return
	buf := make([]byte, (size + ISO_SECTOR - 1) / ISO_SECTOR * ISO_SECTOR, context.temp_allocator)
	if size > 0 && !read(h, dir_lba, buf) do return
	return slice.clone(buf[:size], allocator), true
}

// ---------------------------------------------------------------------------
// Burned discs: the drive's current MMC profile (disc_profile) says what kind of medium is inserted.

// true for CD-R/RW, DVD±R/RW/RAM, BD-R/RE; false for pressed (ROM) discs or when unknown.
disc_is_recordable :: proc(letter: u8) -> bool {
	h, opened := disc_open(letter)
	if !opened do return false
	defer disc_close(h)
	profile := disc_profile(h)
	switch profile {
	case 0x0000, 0x0008, 0x0010, 0x0040: return false // none, CD-ROM, DVD-ROM, BD-ROM
	}
	return profile < 0x0100
}

// ======== retro_dreamcast ========

// Dreamcast discs. PC drives can't read GD-ROMs (pressed Dreamcast discs), but they read
// burned self-boot CD-Rs: an audio track in session 1, the game's data track in session 2,
// whose first sectors hold IP.BIN ("SEGA SEGAKATANA", product number, title).
//
// Flycast opens images with plain fopen (not the libretro VFS that serves PlayStation discs
// live), so the disc is copied once into APP/libretro/cache/dc/<volume serial>/ as a
// .cue + one .bin per track, then booted from there. Only the newest copy is kept.

DC_SESSION_GAP :: 11400 // session 1 lead-out (6750) + session 2 lead-in (4500) + pregap (150)
DC_RIP_CHUNK :: 32      // sectors per read while copying

// IP.BIN's user data, from a raw sector of the disc's last data track.
dc_read_ip :: proc(h: Disc_Handle, toc: ^Cd_Toc) -> (ip: [256]u8, ok: bool) {
	lba := -1
	for ti in 0 ..< toc.count do if !toc.tracks[ti].audio do lba = toc.tracks[ti].lba
	if lba < 0 do return
	raw: [RAW_SECTOR]u8
	if !dc_raw_read(h, lba, raw[:]) do return
	// mode 1: user data after the 16-byte header; mode 2 (XA): after the 8-byte subheader too
	off := raw[15] == 1 ? 16 : 24
	copy(ip[:], raw[off:])
	return ip, string(ip[:15]) == "SEGA SEGAKATANA"
}

dc_raw_read :: proc(h: Disc_Handle, lba: int, out: []u8) -> bool {
	for mode in ([]u32{TRACK_MODE_YELLOW_MODE2, TRACK_MODE_XA_FORM2}) {
		if disc_read_raw(h, lba, 1, mode, out) do return true
	}
	return false
}

// A burned Dreamcast CD-R in `letter` becomes a Main-screen game.
dc_disc_game :: proc(letter: rune, label: string) -> (Game, bool) {
	h, opened := disc_open(u8(letter))
	if !opened do return {}, false
	defer disc_close(h)
	toc, toc_ok := cd_read_toc(h)
	if !toc_ok do return {}, false
	ip, ok := dc_read_ip(h, &toc)
	if !ok {
		if !dc_is_gdrom(letter) do return {}, false
		// shown, so the player learns why it won't boot instead of the disc being ignored
		g := new_disc_game(letter, label, .DC, "", "Dreamcast GD-ROM")
		g.gdrom = true
		g.tags = strings.clone("Dreamcast  ·  GD-ROM: can't be read by PC drives")
		return g, true
	}
	serial := strings.trim_space(string(ip[0x40:0x4A]))
	title := strings.trim_space(string(ip[0x80:0x100]))
	if serial == "" do serial = "DREAMCAST"
	g := new_disc_game(letter, label, .DC, ascii_upper(serial, context.temp_allocator), title)
	plugins_apply(&g)
	return g, true
}

// A pressed GD-ROM: a PC drive only sees its low-density area, Sega's three text files
// (the game is in the high-density area, beyond what PC drives can read).
dc_is_gdrom :: proc(letter: rune) -> bool {
	for name in ([]string{"ABSTRACT.TXT", "BIBLIOGR.TXT"}) {
		if !os.exists(drive_path(letter, name)) do return false
	}
	data, err := os.read_entire_file(drive_path(letter, "COPYRIGH.TXT"), context.temp_allocator)
	return err == nil && strings.contains(string(data), "SEGA")
}

Dc_Track :: struct {
	number:  int,
	audio:   bool,
	mode:    int, // data tracks: 1 or 2
	lba:     int,
	length:  int,
	session: int,
}

// track number -> session number, from the drive's full TOC
dc_read_sessions :: proc(h: Disc_Handle) -> (of_track: [100]u8, ok: bool) {
	raw: [4 + 300 * 11]u8
	got, read_ok := disc_read_full_toc_raw(h, raw[:])
	if !read_ok || got < 4 do return
	n := ((int(raw[0]) << 8 | int(raw[1])) + 2 - 4) / 11 // length field excludes itself
	for i in 0 ..< n {
		if 4 + i * 11 + 11 > int(got) do break
		e := raw[4 + i * 11:]
		session, point := int(e[0]), int(e[3]) // descriptor: session, ctrl/adr, tno, point, ...
		if point >= 1 && point <= 99 && session < 256 do of_track[point] = u8(session)
	}
	return of_track, true
}

// Track lengths and sessions. A track ends where the next one starts; the last track of a
// session ends DC_SESSION_GAP sectors before the next session, which is exactly where Flycast's
// cue parser puts that session, so every sector keeps its real address. Caller deletes.
dc_layout :: proc(h: Disc_Handle, toc: ^Cd_Toc) -> []Dc_Track {
	sessions, has_sessions := dc_read_sessions(h)
	session_of :: proc(s: ^[100]u8, has: bool, track: int) -> int {
		return has && track < 100 ? max(int(s[track]), 1) : 1
	}
	tracks := make([]Dc_Track, toc.count)
	for ti in 0 ..< toc.count {
		t := toc.tracks[ti]
		session := session_of(&sessions, has_sessions, t.number)
		end := toc.leadout
		if ti + 1 < toc.count {
			next := toc.tracks[ti + 1]
			end = next.lba
			if session_of(&sessions, has_sessions, next.number) != session do end = next.lba - DC_SESSION_GAP
		}
		tracks[ti] = Dc_Track{number = t.number, audio = t.audio, mode = 2, lba = t.lba, length = max(end - t.lba, 1), session = session}
	}
	return tracks
}

dc_cache_root :: proc() -> string {
	return retro_dir("cache", "dc")
}

// Copies the disc in `letter` (unless already cached) and returns the .cue path to boot.
dc_prepare :: proc(g: ^Game) -> (cue_path: string, ok: bool, err: string) {
	if g.gdrom do return "", false, "Pressed Dreamcast GD-ROMs can't be read by PC drives; only burned self-boot CD-Rs play"
	letter := g.disc_letter
	vol, present := volume_serial(letter)
	if !present do return "", false, fmt.tprintf("No disc in %c:", letter)
	dir := path_join({dc_cache_root(), fmt.tprintf("%08X", vol)})
	cue := path_join({dir, "disc.cue"})
	if os.exists(tjoin({dir, "complete"})) && os.exists(cue) do return cue, true, ""

	// keep only one copy: Dreamcast CD-Rs are up to 700 MB each
	os.make_directory_all(dc_cache_root())
	if fis, e := os.read_all_directory_by_path(dc_cache_root(), context.allocator); e == nil {
		for fi in fis do if fi.type == .Directory do os.remove_all(fi.fullpath)
		os.file_info_slice_delete(fis, context.allocator)
	}
	os.make_directory_all(dir)

	h, opened := disc_open(letter)
	if !opened do return "", false, fmt.tprintf("Couldn't read the disc in %c:", letter)
	defer disc_close(h)
	Draw :: struct {
		g:    ^Game,
		last: f64,
	}
	draw := Draw{g = g, last = -1}
	progress :: proc(data: rawptr, done, total: int) -> bool {
		d := (^Draw)(data)
		now := rl.GetTime()
		if now - d.last <= 0.05 do return true
		d.last = now
		return copy_draw_progress(d.g, "Copying the disc so the Dreamcast emulator can read it (first play only)", f32(done) / f32(max(total, 1)))
	}
	ripped, rip_ok, rip_err := dc_rip(h, dir, progress, &draw, strict = false)
	if !rip_ok do return "", false, rip_err
	delete(ripped)
	_ = os.write_entire_file(tjoin({dir, "complete"}), "")
	retro_log_line("[dc] copied %c: to %s", letter, dir)
	return cue, true, ""
}

// false from a Rip_Progress cancels the copy.
Rip_Progress :: #type proc(data: rawptr, done, total: int) -> bool

// Copies a Dreamcast CD-R into `dir` as trackNN.bin files + disc.cue; returns the .cue path.
// strict: an unreadable sector fails the copy (installs) instead of being zero-filled (play cache).
dc_rip :: proc(h: Disc_Handle, dir: string, progress: Rip_Progress, data: rawptr, strict: bool) -> (cue_path: string, ok: bool, err: string) {
	toc, toc_ok := cd_read_toc(h)
	if !toc_ok do return "", false, "Couldn't read the disc's table of contents"
	tracks := dc_layout(h, &toc)
	defer delete(tracks)
	total := 0
	for t in tracks do total += t.length

	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	multi := tracks[len(tracks) - 1].session > 1
	session := 0
	done := 0
	buf := make([]u8, DC_RIP_CHUNK * RAW_SECTOR)
	defer delete(buf)
	for &t in tracks {
		name := fmt.tprintf("track%02d.bin", t.number)
		f, ferr := os.open(tjoin({dir, name}), {.Write, .Create, .Trunc})
		if ferr != nil do return "", false, "Couldn't write the disc copy (disk full?)"
		for s := 0; s < t.length; {
			n := min(DC_RIP_CHUNK, t.length - s)
			chunk := buf[:n * RAW_SECTOR]
			for k := 0; k < n; k += CACHE_BLOCK {
				m := min(CACHE_BLOCK, n - k)
				if bad := cd_read_sectors(h, &toc, false, t.lba + s + k, m, chunk[k * RAW_SECTOR:]); bad >= 0 && strict {
					os.close(f)
					return "", false, fmt.tprintf("Couldn't read sector %d (scratched disc, or it was removed)", bad)
				}
			}
			if s == 0 && !t.audio do t.mode = buf[15] == 1 ? 1 : 2
			if _, werr := os.write(f, chunk); werr != nil {
				os.close(f)
				return "", false, "Couldn't write the disc copy (disk full?)"
			}
			s += n
			done += n
			if !progress(data, done, total) {
				os.close(f)
				return "", false, "Cancelled"
			}
		}
		os.close(f)
		if multi && t.session != session {
			session = t.session
			fmt.sbprintf(&sb, "REM SESSION %02d\r\n", session)
		}
		fmt.sbprintf(&sb, "FILE \"%s\" BINARY\r\n", name)
		fmt.sbprintf(&sb, "  TRACK %02d %s\r\n", t.number, t.audio ? "AUDIO" : t.mode == 1 ? "MODE1/2352" : "MODE2/2352")
		fmt.sbprintf(&sb, "    INDEX 01 00:00:00\r\n")
	}
	cue_path = path_join({dir, "disc.cue"})
	if os.write_entire_file(cue_path, strings.to_string(sb)) != nil do return "", false, "Couldn't write the disc copy"
	return strings.clone(cue_path), true, ""
}

// One frame of the copy screen. false = the player cancelled.
copy_draw_progress :: proc(g: ^Game, msg: string, t: f32) -> bool {
	input_poll()
	if input.cancel || rl.IsKeyPressed(.ESCAPE) || (rl.WindowShouldClose() && !app.in_shell) do return false
	keep_fullscreen()
	w := f32(rl.GetScreenWidth())
	h := f32(rl.GetScreenHeight())
	rl.BeginDrawing()
	rl.ClearBackground(COL_BG)
	pw: f32 = 600
	r := rl.Rectangle{(w - pw) * 0.5, h * 0.5 - 100, pw, 200}
	draw_panel(r, false, COL_PANEL_SOLID)
	draw_t_fit(g.title, r.x + 28, r.y + 26, r.width - 56, 22, COL_ACCENT, false)
	draw_t_fit(msg, r.x + 28, r.y + 66, r.width - 56 - 64, 17, COL_TEXT, false)
	draw_t_right(fmt.tprintf("%d%%", int(t * 100)), r.x + r.width - 28, r.y + 66, 17, COL_TEXT)
	bar := rl.Rectangle{r.x + 28, r.y + 110, r.width - 56, 10}
	draw_progress_bar(bar, t)
	draw_hints(w, h, []Hint{{"B", "Cancel"}})
	rl.EndDrawing()
	return true
}

// ======== retro_ps3 ========

// PS3 decrypted .iso images. The RPCS3 core refuses .iso paths and only boots extracted games
// (a folder holding PS3_GAME/USRDIR/EBOOT.BIN), so the image's files are copied once into
// APP/libretro/system/rpcs3/games/<TITLE_ID>/ (RPCS3's own /games/ folder for disc games) and
// booted from there. Its PS3_ISO file records the image (path|size|mtime) the copy came from;
// another image of the same title replaces it. One copy per title is kept.

PS3_COPY_CHUNK :: 4 * 1024 * 1024
PS3_MARKER :: "PS3_ISO"

Ps3_Iso_Entry :: struct {
	rel:  string, // "PS3_GAME/USRDIR/EBOOT.BIN" (heap)
	dir:  bool,
	lba:  u32,
	size: u32,
	cont: bool, // continues the previous entry's file (ISO9660 multi-extent, files over 4 GB)
}

// Lists an ISO9660 directory tree. joliet: names are UCS-2 (big endian) from the Joliet
// descriptor, which keeps their case; games open files case-sensitively and the primary
// descriptor's names are upper case.
ps3_iso_list :: proc(f: ^os.File, lba, size: u32, dir: string, joliet: bool, out: ^[dynamic]Ps3_Iso_Entry, depth := 0) -> bool {
	le32 :: proc(b: []byte) -> u32 {return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24}
	if depth > 32 || size == 0 || size > 16 * 1024 * 1024 do return false
	buf := make([]byte, (int(size) + ISO_SECTOR - 1) / ISO_SECTOR * ISO_SECTOR)
	defer delete(buf)
	if n, e := os.read_at(f, buf, i64(lba) * ISO_SECTOR); e != nil || n != len(buf) do return false
	prev_multi := false
	for i := 0; i < int(size); {
		n := int(buf[i])
		if n == 0 { // records never cross a sector boundary
			i = (i / ISO_SECTOR + 1) * ISO_SECTOR
			continue
		}
		if n < 34 || i + n > len(buf) do return false
		rec := buf[i:][:n]
		i += n
		nl := int(rec[32])
		if 33 + nl > n do return false
		id := string(rec[33:][:nl])
		if nl == 1 && (id[0] == 0 || id[0] == 1) do continue // "." and ".."
		if joliet {
			sb := strings.builder_make(context.temp_allocator)
			for k := 0; k + 1 < nl; k += 2 do strings.write_rune(&sb, rune(u16(id[k]) << 8 | u16(id[k + 1])))
			id = strings.to_string(sb)
		}
		if semi := strings.index_byte(id, ';'); semi >= 0 do id = id[:semi]
		if id == "" || id == "." || id == ".." || strings.contains_any(id, `/\:`) do return false
		flags := rec[25]
		rel := dir == "" ? strings.clone(id) : strings.concatenate({dir, "/", id})
		if flags & 2 != 0 {
			append(out, Ps3_Iso_Entry{rel = rel, dir = true})
			if !ps3_iso_list(f, le32(rec[2:]), le32(rec[10:]), rel, joliet, out, depth + 1) do return false
			prev_multi = false
			continue
		}
		append(out, Ps3_Iso_Entry{rel = rel, lba = le32(rec[2:]), size = le32(rec[10:]), cont = prev_multi})
		prev_multi = flags & 0x80 != 0
	}
	return true
}

// Extracts the game's .iso (unless already done) and returns its EBOOT.BIN path (heap).
ps3_prepare :: proc(g: ^Game) -> (eboot: string, ok: bool, err: string) {
	fi, serr := os.stat(g.rom_path, context.temp_allocator)
	if serr != nil do return "", false, fmt.tprintf("Couldn't find %s", g.rom_path)
	name := strings.builder_make(context.temp_allocator)
	for ch in transmute([]byte)g.disc_serial {
		if (ch >= '0' && ch <= '9') || ((ch | 0x20) >= 'a' && (ch | 0x20) <= 'z') do strings.write_byte(&name, ch)
	}
	if strings.builder_len(name) == 0 do strings.write_string(&name, "game")
	dir := path_join({retro_dir("system", "rpcs3", "games"), strings.to_string(name)})
	defer delete(dir)
	eboot = path_join({dir, "PS3_GAME", "USRDIR", "EBOOT.BIN"})
	stamp := strings.clone(fmt.tprintf("2|%s|%d|%v", fi.fullpath, fi.size, fi.modification_time)) // 2: Joliet names
	defer delete(stamp)
	marker := path_join({dir, PS3_MARKER})
	defer delete(marker)
	if old, rerr := os.read_entire_file(marker, context.temp_allocator); rerr == nil && string(old) == stamp && os.exists(eboot) {
		return eboot, true, ""
	}

	f, oerr := os.open(g.rom_path)
	if oerr != nil {
		delete(eboot)
		return "", false, fmt.tprintf("Couldn't read %s", g.rom_path)
	}
	defer os.close(f)
	pvd: [ISO_SECTOR]byte
	if n, e := os.read_at(f, pvd[:], 16 * ISO_SECTOR); e != nil || n != ISO_SECTOR || string(pvd[1:6]) != "CD001" {
		delete(eboot)
		return "", false, "This PS3 image has no ISO9660 file system"
	}
	entries: [dynamic]Ps3_Iso_Entry
	defer {
		for e in entries do delete(e.rel)
		delete(entries)
	}
	// the Joliet descriptor (escape "%/@", "%/C" or "%/E") when there is one
	joliet := false
	for sector in 17 ..< 32 {
		vd: [ISO_SECTOR]byte
		if n, e := os.read_at(f, vd[:], i64(sector) * ISO_SECTOR); e != nil || n != ISO_SECTOR || string(vd[1:6]) != "CD001" || vd[0] == 255 do break
		if vd[0] == 2 && vd[88] == '%' && vd[89] == '/' && (vd[90] == '@' || vd[90] == 'C' || vd[90] == 'E') {
			pvd = vd
			joliet = true
			break
		}
	}
	root := pvd[156:]
	root_lba := u32(root[2]) | u32(root[3]) << 8 | u32(root[4]) << 16 | u32(root[5]) << 24
	root_len := u32(root[10]) | u32(root[11]) << 8 | u32(root[12]) << 16 | u32(root[13]) << 24
	if !ps3_iso_list(f, root_lba, root_len, "", joliet, &entries) {
		delete(eboot)
		return "", false, "Couldn't read this PS3 image's file list (damaged image?)"
	}
	total: i64
	for e in entries do total += i64(e.size)

	os.remove_all(dir)
	os.make_directory_all(dir)
	buf := make([]byte, PS3_COPY_CHUNK)
	defer delete(buf)
	done: i64
	last := -1.0
	out: ^os.File
	fail :: proc(dir: string, out: ^^os.File, eboot: string, why: string) -> (string, bool, string) {
		if out^ != nil do os.close(out^)
		out^ = nil
		os.remove_all(dir)
		delete(eboot)
		return "", false, why
	}
	for e in entries {
		if e.dir {
			os.make_directory_all(tjoin({dir, e.rel}))
			continue
		}
		if !e.cont {
			if out != nil do os.close(out)
			o, werr := os.open(tjoin({dir, e.rel}), {.Write, .Create, .Trunc})
			if werr != nil do return fail(dir, &out, eboot, "Couldn't write the extracted game (disk full?)")
			out = o
		}
		for off: i64 = 0; off < i64(e.size); {
			n := int(min(i64(len(buf)), i64(e.size) - off))
			if r, rerr := os.read_at(f, buf[:n], i64(e.lba) * ISO_SECTOR + off); rerr != nil || r != n {
				return fail(dir, &out, eboot, "Couldn't read the PS3 image (damaged, or the drive was removed)")
			}
			if _, werr := os.write(out, buf[:n]); werr != nil {
				return fail(dir, &out, eboot, "Couldn't write the extracted game (disk full?)")
			}
			off += i64(n)
			done += i64(n)
			if now := rl.GetTime(); now - last > 0.05 {
				last = now
				if !copy_draw_progress(g, "Extracting the PS3 image so RPCS3 can boot it (first play only)", f32(f64(done) / f64(max(total, 1)))) {
					return fail(dir, &out, eboot, "Cancelled")
				}
			}
		}
	}
	if out != nil do os.close(out)
	out = nil
	if !os.exists(eboot) do return fail(dir, &out, eboot, "This image has no PS3_GAME/USRDIR/EBOOT.BIN (not a PS3 game disc?)")
	if os.write_entire_file(marker, stamp) != nil do return fail(dir, &out, eboot, "Couldn't write the extracted game (disk full?)")
	retro_log_line("[ps3] extracted %s to %s", g.rom_path, dir)
	return eboot, true, ""
}

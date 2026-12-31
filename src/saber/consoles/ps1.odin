package consoles

import "core:os"
import "core:path/filepath"
import "core:strings"

// PlayStation discs: PS1 / PS2 / PSP images identified by SYSTEM.CNF / UMD_DATA.BIN (ps_iso_id),
// PS1 .cue + .bin and ECM images.

// A SYSTEM.CNF's console and serial (temp): BOOT2= is PS2, else BOOT= PS1; serial "" = neither.
system_cnf_id :: proc(text: string) -> (platform: Platform, serial: string) {
	it := text
	for line in strings.split_lines_iterator(&it) {
		k, _, v := strings.partition(line, "=")
		k = strings.trim_space(k)
		if k == "BOOT2" do platform, serial = .PS2, serial_from_boot(v)
		else if k == "BOOT" && platform == .None do platform, serial = .PS1, serial_from_boot(v)
	}
	return
}

// The serial of a SYSTEM.CNF's first BOOT= line (a PS1 disc; temp).
system_cnf_boot :: proc(text: string) -> (serial: string, ok: bool) {
	it := text
	for line in strings.split_lines_iterator(&it) {
		k, _, v := strings.partition(line, "=")
		if strings.trim_space(k) == "BOOT" do return serial_from_boot(v), true
	}
	return
}

// A PlayStation .iso (2048-byte sectors): SYSTEM.CNF BOOT2= is PS2, BOOT= PS1;
// UMD_DATA.BIN ("ULUS-10041|...") is PSP.
ps_iso_id :: proc(path: string) -> (platform: Platform, serial: string, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	if cnf, found := iso_file_find(f, "SYSTEM.CNF", 64 * 1024, context.temp_allocator); found {
		platform, serial = system_cnf_id(string(cnf))
		return platform, serial, serial != ""
	}
	if umd, found := iso_file_find(f, "UMD_DATA.BIN", 4096, context.temp_allocator); found {
		id, _, _ := strings.partition(string(umd), "|")
		id = strings.trim_space(id)
		if id != "" do return .PSP, id, true
	}
	return
}

// The title a PSP image gives itself (PSP_GAME/PARAM.SFO; temp, "" = unreadable): the proper name of a
// file named after its release ("Dissidia_012_..._USA_PSP-GROUP.iso").
psp_iso_title :: proc(path: string) -> string {
	f, err := os.open(path)
	if err != nil do return ""
	defer os.close(f)
	sfo, _ := iso_file_find(f, "PSP_GAME/PARAM.SFO", 256 * 1024, context.temp_allocator)
	return sfo_string(sfo, "TITLE")
}

Cue_Bin :: struct {
	f:      ^os.File,
	sector: i64, // bytes per sector in the .bin
	user:   i64, // offset of the 2048 user bytes inside a sector
}

// Reads SYSTEM.CNF out of the first track of a .cue's .bin; "" serial = not a PS1 disc.
cue_ps1_serial :: proc(cue_path: string) -> (serial: string, ok: bool) {
	data, err := os.read_entire_file(cue_path, context.temp_allocator)
	if err != nil || len(data) > 64 * 1024 do return
	files := cue_file_names(string(data))
	if len(files) == 0 do return
	bin_name := files[0]
	mode: string
	it := string(data)
	for line in strings.split_lines_iterator(&it) {
		up := ascii_upper(strings.trim_space(line), context.temp_allocator)
		if strings.has_prefix(up, "TRACK ") {
			fields := strings.fields(up, context.temp_allocator)
			if len(fields) >= 3 do mode = fields[2]
			break
		}
	}
	cb := Cue_Bin{sector = 2352, user = 24}
	switch mode {
	case "MODE2/2352": // PS1 discs (XA)
	case "MODE1/2352": cb.user = 16
	case "MODE1/2048", "MODE2/2048": cb.sector, cb.user = 2048, 0
	case: return
	}
	bin_path := filepath.is_abs(bin_name) ? bin_name : tjoin({filepath.dir(cue_path), bin_name})
	f, ferr := os.open(bin_path)
	if ferr != nil do return
	defer os.close(f)
	cb.f = f

	read :: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool {
		cb := (^Cue_Bin)(ctx)
		for i in 0 ..< len(buf) / ISO_SECTOR {
			off := (i64(lba) + i64(i)) * cb.sector + cb.user
			n, e := os.read_at(cb.f, buf[i * ISO_SECTOR:][:ISO_SECTOR], off)
			if e != nil || n != ISO_SECTOR do return false
		}
		return true
	}
	cnf, found := iso_find_file(read, &cb, "SYSTEM.CNF", 64 * 1024, context.temp_allocator)
	if !found do return
	return system_cnf_boot(string(cnf))
}

// ---------------------------------------------------------------------------
// ECM images ("Game.bin.ecm": a raw .bin with the sync / EDC / ECC bytes stripped).
// Swanstation boots them itself; Saber only reads SYSTEM.CNF from the stream for the serial.

ECM_SCAN_MAX_LBA :: 20_000 // SYSTEM.CNF sits near the start; never decode a whole disc

is_letters :: proc(s: string) -> bool {
	for ch in transmute([]u8)s do if !(ch >= 'A' && ch <= 'Z') do return false
	return true
}

// "Final Fantasy VII (E) (Disc 1) [SCES-00867]" -> "SCES-00867" (PlayStation-style tags only).
serial_from_name :: proc(name: string) -> (string, bool) {
	rest := name
	for {
		a := strings.index_byte(rest, '[')
		if a < 0 do return "", false
		b := strings.index_byte(rest[a:], ']')
		if b < 0 do return "", false
		tag := serial_from_boot(rest[a + 1:][:b - 1])
		if len(tag) == 10 && tag[4] == '-' && is_letters(tag[:4]) do return strings.clone(tag, context.temp_allocator), true
		rest = rest[a + b:]
	}
}

Ecm_Stream :: struct {
	f:     ^os.File,
	buf:   [64 * 1024]u8,
	n, at: int,
	eof:   bool,
}

ecm_byte :: proc(e: ^Ecm_Stream) -> (u8, bool) {
	if e.at >= e.n {
		if e.eof do return 0, false
		n, err := os.read(e.f, e.buf[:])
		if n <= 0 || err != nil {
			e.eof = true
			return 0, false
		}
		e.n, e.at = n, 0
	}
	e.at += 1
	return e.buf[e.at - 1], true
}

ecm_bytes :: proc(e: ^Ecm_Stream, dst: []u8) -> bool {
	for i in 0 ..< len(dst) {
		b, ok := ecm_byte(e)
		if !ok do return false
		dst[i] = b
	}
	return true
}

// Decodes the raw 2352-byte sectors of an ECM file from the start and copies the 2048 user
// bytes (Mode 2 Form 1, offset 24) of sectors lba ..< lba + len(dst)/2048 into dst.
// EDC / ECC are not rebuilt: only user data is ever read here.
ecm_read_user :: proc(path: string, lba: int, dst: []u8) -> bool {
	if lba + len(dst) / ISO_SECTOR > ECM_SCAN_MAX_LBA do return false
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	e := new(Ecm_Stream, context.temp_allocator)
	e.f = f
	magic: [4]u8
	if !ecm_bytes(e, magic[:]) || magic != {'E', 'C', 'M', 0} do return false

	want_lo := i64(lba) * 2352
	want_hi := want_lo + i64(len(dst) / ISO_SECTOR) * 2352
	out: i64 // raw .bin offset of the next decoded byte
	// copies the decoded bytes [at, at+len(chunk)) that fall on a wanted sector's user data
	emit :: proc(chunk: []u8, at, want_lo: i64, dst: []u8) {
		for i in 0 ..< len(chunk) {
			pos := at + i64(i) - want_lo
			if pos < 0 do continue
			sec, in_sec := pos / 2352, pos % 2352
			if in_sec < 24 || in_sec >= 24 + ISO_SECTOR do continue
			d := int(sec) * ISO_SECTOR + int(in_sec - 24)
			if d < len(dst) do dst[d] = chunk[i]
		}
	}
	sector: [2352]u8
	for out < want_hi {
		c, ok := ecm_byte(e)
		if !ok do return false
		kind := c & 3
		num := u32(c >> 2) & 0x1F
		bits: uint = 5
		for c & 0x80 != 0 {
			if c, ok = ecm_byte(e); !ok do return false
			num |= u32(c & 0x7F) << bits
			bits += 7
		}
		if num == 0xFFFFFFFF do return false
		count := i64(num) + 1
		for _ in 0 ..< count {
			if out >= want_hi do return true
			chunk: []u8
			switch kind {
			case 0: // literal byte
				b, bok := ecm_byte(e)
				if !bok do return false
				sector[0] = b
				chunk = sector[:1]
			case 1: // Mode 1 sector: address (3) + data (2048)
				sector = {}
				if !ecm_bytes(e, sector[12:15]) || !ecm_bytes(e, sector[16:16 + 2048]) do return false
				sector[15] = 1
				chunk = sector[:]
			case 2: // Mode 2 Form 1 (2336 bytes, no sync/header): subheader (4) + data (2048)
				sector = {}
				if !ecm_bytes(e, sector[0:4]) || !ecm_bytes(e, sector[8:8 + 2048]) do return false
				copy(sector[4:8], sector[0:4])
				chunk = sector[:2336]
			case 3: // Mode 2 Form 2: subheader (4) + data (2324)
				sector = {}
				if !ecm_bytes(e, sector[0:4]) || !ecm_bytes(e, sector[8:8 + 2324]) do return false
				copy(sector[4:8], sector[0:4])
				chunk = sector[:2336]
			}
			if out + i64(len(chunk)) > want_lo do emit(chunk, out, want_lo, dst)
			out += i64(len(chunk))
		}
	}
	return true
}

ecm_ps1_serial :: proc(path: string) -> (serial: string, ok: bool) {
	read :: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool {
		return ecm_read_user((^string)(ctx)^, int(lba), buf)
	}
	p := path
	cnf, found := iso_find_file(read, &p, "SYSTEM.CNF", 64 * 1024, context.temp_allocator)
	if !found do return
	return system_cnf_boot(string(cnf))
}

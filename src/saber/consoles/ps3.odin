package consoles

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

// PS3 decrypted disc images (.iso) and games kept as folders. The RPCS3 core plays both in place; for an
// older core that refuses .iso, Saber's disc.odin ps3_prepare extracts the image once.

// A decrypted PS3 disc image: PS3_DISC.SFB in the ISO9660 root, title + serial from
// PS3_GAME/PARAM.SFO (TITLE, TITLE_ID "BLUS31426" -> "BLUS-31426"; temp). ok = false: not one.
ps3_iso_info :: proc(path: string) -> (title, serial: string, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	if _, found := iso_file_find(f, "PS3_DISC.SFB", 64 * 1024, context.temp_allocator); !found do return
	sfo, _ := iso_file_find(f, "PS3_GAME/PARAM.SFO", 256 * 1024, context.temp_allocator)
	return ps3_title(sfo), ps3_serial(sfo_string(sfo, "TITLE_ID")), true
}

// "BLUS31426" -> "BLUS-31426" (temp)
@(private = "file")
ps3_serial :: proc(id: string) -> string {
	return len(id) == 9 ? fmt.tprintf("%s-%s", id[:4], id[4:]) : id
}

// A PS3 game kept as a folder, boot = its EBOOT.BIN (all temp):
//   <dir>/PS3_GAME/...                    a disc's files
//   <dir>/PARAM.SFO, <dir>/USRDIR/...     an installed (PSN) game, as in dev_hdd0/game/<TITLE_ID>
// Game data and updates (CATEGORY "GD") look like the second kind and aren't games.
ps3_dir_info :: proc(dir: string) -> (title, serial, boot: string, ok: bool) {
	for sub in ([]string{"PS3_GAME", ""}) {
		if sub == "" && strings.equal_fold(filepath.base(dir), "PS3_GAME") do continue // the disc folder around it is the game
		content := sub == "" ? dir : tjoin({dir, sub})
		boot = tjoin({content, "USRDIR", "EBOOT.BIN"})
		if !os.is_file(boot) do continue
		sfo, err := os.read_entire_file(tjoin({content, "PARAM.SFO"}), context.temp_allocator)
		if err != nil || len(sfo) > 256 * 1024 do continue
		id := sfo_string(sfo, "TITLE_ID")
		if id == "" || sfo_string(sfo, "CATEGORY") == "GD" do continue
		return ps3_title(sfo), ps3_serial(id), boot, true
	}
	return "", "", "", false
}

// PARAM.SFO's TITLE on one line (temp).
@(private = "file")
ps3_title :: proc(sfo: []byte) -> string {
	title, _ := strings.replace_all(sfo_string(sfo, "TITLE"), "\n", " ", context.temp_allocator)
	return strings.trim_space(title)
}

PS3_COPY_CHUNK :: 4 * 1024 * 1024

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

// Copies every file of the PS3 image at iso_path into dir (emptied first). progress(user, 0..1)
// is called every 50 ms or so; returning false cancels ("Cancelled"). Returns "" when done, else
// why not (dir is then removed).
ps3_extract :: proc(iso_path, dir: string, progress: proc(user: rawptr, t: f32) -> bool, user: rawptr) -> (err: string) {
	f, oerr := os.open(iso_path)
	if oerr != nil do return fmt.tprintf("Couldn't read %s", iso_path)
	defer os.close(f)
	pvd: [ISO_SECTOR]byte
	if n, e := os.read_at(f, pvd[:], 16 * ISO_SECTOR); e != nil || n != ISO_SECTOR || string(pvd[1:6]) != "CD001" {
		return "This PS3 image has no ISO9660 file system"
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
		return "Couldn't read this PS3 image's file list (damaged image?)"
	}
	total: i64
	for e in entries do total += i64(e.size)

	os.remove_all(dir)
	os.make_directory_all(dir)
	buf := make([]byte, PS3_COPY_CHUNK)
	defer delete(buf)
	done: i64
	last: time.Tick
	out: ^os.File
	fail :: proc(dir: string, out: ^^os.File, why: string) -> string {
		if out^ != nil do os.close(out^)
		out^ = nil
		os.remove_all(dir)
		return why
	}
	for e in entries {
		if e.dir {
			os.make_directory_all(tjoin({dir, e.rel}))
			continue
		}
		if !e.cont {
			if out != nil do os.close(out)
			o, werr := os.open(tjoin({dir, e.rel}), {.Write, .Create, .Trunc})
			if werr != nil do return fail(dir, &out, "Couldn't write the extracted game (disk full?)")
			out = o
		}
		for off: i64 = 0; off < i64(e.size); {
			n := int(min(i64(len(buf)), i64(e.size) - off))
			if r, rerr := os.read_at(f, buf[:n], i64(e.lba) * ISO_SECTOR + off); rerr != nil || r != n {
				return fail(dir, &out, "Couldn't read the PS3 image (damaged, or the drive was removed)")
			}
			if _, werr := os.write(out, buf[:n]); werr != nil {
				return fail(dir, &out, "Couldn't write the extracted game (disk full?)")
			}
			off += i64(n)
			done += i64(n)
			if last == {} || time.tick_since(last) > 50 * time.Millisecond {
				last = time.tick_now()
				if !progress(user, f32(f64(done) / f64(max(total, 1)))) do return fail(dir, &out, "Cancelled")
			}
		}
	}
	if out != nil do os.close(out)
	return ""
}

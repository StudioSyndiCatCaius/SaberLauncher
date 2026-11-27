// Game packs: a recomp built ahead of time (exe / dll + runtime files) that only needs the user's
// ROM. Layout: <packs dir>/<id>/pack.ini, files/ (copied into the game folder), patches/*.bps
// (applied to the ROM to rebuild ROM-derived files, so a pack never ships them).
//
// pack.ini:
//   [pack]  id, title, game (catalog entry it's listed under, default title), name (this recomp in that
//           game's list), platform, source, license, exts=.sfc .smc, exe, args,
//           rom_sha256 / rom_sha1 (accepted ROMs: one or more hashes each, space separated; a ROM
//           matching any of them is accepted), rom_size (one or more sizes, optional: speeds up find),
//           rom_id (disc packs: accepted GameCube / Wii game IDs, e.g. GZ2E01, read from the disc header of
//           .iso/.gcm or .rvz/.wia images, so a 1.4 GB disc is never read whole; the port checks the rest)
//   [install] rom=<file>: the user's ROM is written into the game folder under that name (for ports
//           that extract their assets from the ROM themselves, e.g. Ship of Harkinian); `{ext}` in it =
//           the ROM's own extension (disc images: .iso / .rvz ...). Disc packs copy the file as-is.
//           [pack] args may say `{rom}` = that file name (e.g. args=--dvd {rom}).
//           run=<command line>: run once in the game folder after the files are in place, so the game is
//           ready to play (e.g. `soh.exe --saber-install {status}` builds oot.o2r and turns fullscreen on).
//           `{status}` = a file the command may keep updated with progress=0..1 / message=... lines (shown
//           as the install's progress); a non-zero exit fails the install. run_msg=<text> while it starts.
// ROMs are hashed normalized: SNES copier header dropped, N64 .n64/.v64 byte orders turned into .z64.
//   [patch] <file in the game folder>=<patch in patches/>
//   [info] year, developer, genre, players, description, boxart (URL or file in the pack): channel only
package saber_recomp

import "base:runtime"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

Pack :: struct {
	dir:        string,
	id, title:  string,
	game, name: string, // catalog grouping: several recomps of one game; name = the recomp's label
	platform:   string,
	source:     string,
	exts:       []string,
	rom_sha256: []string,
	rom_sha1:   []string,
	rom_sizes:  []int,
	rom_ids:    []string, // disc game IDs (upper case)
	rom_file:   string, // [install] rom=
	run:        string, // [install] run=
	run_msg:    string, // [install] run_msg=
	exe, args:  string,
	patches:    [dynamic][2]string, // target, patch file
}

slice_of :: proc(items: ..string) -> []string {
	out := make([]string, len(items), context.temp_allocator)
	copy(out, items)
	return out
}

// public/recomp_sources.lua: the first public/ found going up from the exe (channel bin -> channel ->
// channels -> APP (APP/public) -> repo (dev)).
recomp_sources_file :: proc() -> string {
	d := exe_dir()
	for _ in 0 ..< 5 {
		p := pjoin(d, "public", "recomp_sources.lua")
		if os.exists(p) do return p
		d = pjoin(d, "..")
	}
	return ""
}

// The strings of `localsource = { "...", ... }` in recomp_sources.lua (a text read, the recompiler has no
// Lua; `--` comments skipped). Each one is a game folder (<platform>/<Game>).
recomp_local_sources :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	data, err := os.read_entire_file(recomp_sources_file(), context.temp_allocator)
	if err != nil do return out[:]
	text := string(data)
	i := strings.index(text, "localsource")
	if i < 0 do return out[:]
	text = text[i:]
	j := strings.index_byte(text, '{')
	if j < 0 do return out[:]
	for k := j + 1; k < len(text); k += 1 {
		switch {
		case text[k] == '}':
			return out[:]
		case text[k] == '-' && k + 1 < len(text) && text[k + 1] == '-':
			for k < len(text) && text[k] != '\n' do k += 1
		case text[k] == '"' || text[k] == '\'':
			q := text[k]
			e := strings.index_byte(text[k + 1:], q)
			if e < 0 do return out[:]
			s := strings.trim_space(text[k + 1:][:e])
			if s != "" do append(&out, s)
			k += e + 1
		}
	}
	return out[:]
}

// Recomp folders of a game folder: each subfolder with a bin/ (<Game>/<recomp>/bin), or the game folder
// itself when it has bin/.
game_recomp_dirs :: proc(game: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	if os.is_dir(pjoin(game, "bin")) do append(&out, game)
	subs, err := os.read_all_directory_by_path(game, context.temp_allocator)
	if err != nil do return out[:]
	for rc in subs do if rc.type == .Directory && os.is_dir(pjoin(rc.fullpath, "bin")) do append(&out, rc.fullpath)
	return out[:]
}

// Packs dirs, first wins: <recomp>/bin of every game in recomp_sources.lua `localsource`, then
// <exe dir>/packs and <exe dir>/../packs.
packs_dirs :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for game in recomp_local_sources() {
		for rc in game_recomp_dirs(game) do append(&out, pjoin(rc, "bin"))
	}
	append(&out, pjoin(exe_dir(), "packs"), pjoin(exe_dir(), "..", "packs"))
	return out[:]
}

load_packs :: proc(allocator := context.allocator) -> [dynamic]Pack {
	context.allocator = allocator
	out: [dynamic]Pack
	for root in packs_dirs() {
		fis, err := os.read_all_directory_by_path(root, context.temp_allocator)
		if err != nil do continue
		for fi in fis do if fi.type == .Directory {
			ini := pjoin(fi.fullpath, "pack.ini")
			data, e := os.read_entire_file(ini, context.temp_allocator)
			if e != nil do continue
			p := Pack{dir = strings.clone(fi.fullpath)}
			section := ""
			text := string(data)
			for line in strings.split_lines_iterator(&text) {
				l := strings.trim_space(line)
				if l == "" || l[0] == ';' || l[0] == '#' do continue
				if l[0] == '[' {section = strings.trim(l, "[]"); continue}
				eq := strings.index_byte(l, '=')
				if eq < 0 do continue
				k, v := strings.trim_space(l[:eq]), strings.clone(strings.trim_space(l[eq + 1:]))
				if section == "info" do continue // display only, read by the channel
				if section == "patch" {append(&p.patches, [2]string{strings.clone(k), v}); continue}
				if section == "install" {
					switch k {
					case "rom": p.rom_file = v
					case "run": p.run = v
					case "run_msg": p.run_msg = v
					}
					continue
				}
				switch k {
				case "id": p.id = v
				case "title": p.title = v
				case "game": p.game = v
				case "name": p.name = v
				case "platform": p.platform = v
				case "source": p.source = v
				case "exts": p.exts = strings.fields(v)
				case "rom_sha256": p.rom_sha256 = strings.fields(strings.to_lower(v))
				case "rom_sha1": p.rom_sha1 = strings.fields(strings.to_lower(v))
				case "rom_id": p.rom_ids = strings.fields(strings.to_upper(v))
				case "rom_size":
					sizes: [dynamic]int
					for f in strings.fields(v, context.temp_allocator) do if n, ok := strconv.parse_int(f); ok do append(&sizes, n)
					p.rom_sizes = sizes[:]
				case "exe": p.exe = v
				case "args": p.args = v
				}
			}
			dup := false
			for q in out do if q.id == p.id do dup = true // first packs dir wins
			if p.game == "" do p.game = p.title
			if p.name == "" do p.name = p.id
			if p.id != "" && (len(p.rom_sha256) > 0 || len(p.rom_sha1) > 0 || len(p.rom_ids) > 0) && !dup do append(&out, p)
		}
	}
	return out
}

// The ROM as packs hash it: a 512-byte copier header (SNES .smc) dropped when the size says there is
// one, and N64 ROMs in .n64 (little-endian words) / .v64 (byte-swapped) order turned into .z64 order
// (a new buffer in the temp allocator then).
rom_normalized :: proc(rom: []u8) -> []u8 {
	if len(rom) % 1024 == 512 do return rom[512:]
	if len(rom) >= 4 && len(rom) % 4 == 0 {
		switch {
		case rom[0] == 0x40 && rom[1] == 0x12 && rom[2] == 0x37 && rom[3] == 0x80: // .n64
			out := make([]u8, len(rom), context.temp_allocator)
			for i := 0; i < len(rom); i += 4 do out[i], out[i + 1], out[i + 2], out[i + 3] = rom[i + 3], rom[i + 2], rom[i + 1], rom[i]
			return out
		case rom[0] == 0x37 && rom[1] == 0x80 && rom[2] == 0x40 && rom[3] == 0x12: // .v64
			out := make([]u8, len(rom), context.temp_allocator)
			for i := 0; i < len(rom); i += 2 do out[i], out[i + 1] = rom[i + 1], rom[i]
			return out
		}
	}
	return rom
}

sha256_hex :: proc(data: []u8) -> string {
	digest := hash.hash_bytes(.SHA256, data, context.temp_allocator)
	return string(hex.encode(digest, context.temp_allocator))
}

sha1_hex :: proc(data: []u8) -> string {
	digest := hash.hash_bytes(.Insecure_SHA1, data, context.temp_allocator)
	return string(hex.encode(digest, context.temp_allocator))
}

// rom = already normalized
pack_accepts :: proc(p: Pack, rom: []u8) -> bool {
	if len(p.rom_sha256) > 0 {
		sum := sha256_hex(rom)
		for h in p.rom_sha256 do if h == sum do return true
	}
	if len(p.rom_sha1) > 0 {
		sum := sha1_hex(rom)
		for h in p.rom_sha1 do if h == sum do return true
	}
	return false
}

// a file of this size could be one of the pack's ROMs (no sizes listed = any)
pack_size_ok :: proc(p: Pack, size: int) -> bool {
	if len(p.rom_sizes) == 0 do return true
	for s in p.rom_sizes do if size == s || size == s + 512 do return true
	return false
}

pack_for_rom :: proc(packs: []Pack, rom: []u8) -> (Pack, bool) {
	norm := rom_normalized(rom)
	for p in packs do if pack_accepts(p, norm) do return p, true
	return {}, false
}

// GameCube / Wii game ID ("GZ2E01") of a disc image, from its disc header: plain .iso/.gcm (at 0),
// .rvz/.wia (copied into the file header at 0x58), .ciso (after the 0x8000 block map), .wbfs (0x200).
// "" when the file isn't a GC / Wii disc (.gcz / .nfs aren't read: no match by ID).
disc_id :: proc(path: string) -> string {
	f, err := os.open(path)
	if err != nil do return ""
	defer os.close(f)
	magic: [4]u8
	if n, _ := os.read(f, magic[:]); n < 4 do return ""
	at: i64 = 0
	switch string(magic[:]) {
	case "RVZ\x01", "WIA\x01": at = 0x58
	case "CISO": at = 0x8000
	case "WBFS": at = 0x200
	}
	head: [0x20]u8
	if n, _ := os.read_at(f, head[:], at); n < len(head) do return ""
	be32 :: proc(b: []u8) -> u32 {return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])}
	if be32(head[0x1C:]) != 0xC2339F3D && be32(head[0x18:]) != 0x5D1C9EA3 do return ""
	for c in head[:6] do if !(c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') do return ""
	return strings.clone(string(head[:6]), context.temp_allocator)
}

pack_ext_ok :: proc(p: Pack, path: string) -> bool {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	for e in p.exts do if e == ext do return true
	return false
}

// Does this ROM file fit the pack? Disc packs (rom_id) only read the disc header; others hash the
// whole (normalized) ROM.
pack_accepts_file :: proc(p: Pack, path: string) -> bool {
	if len(p.rom_ids) > 0 {
		if !pack_ext_ok(p, path) do return false
		id := disc_id(path)
		for want in p.rom_ids do if want == id do return true
	}
	if len(p.rom_sha256) == 0 && len(p.rom_sha1) == 0 do return false
	fi, serr := os.stat(path, context.temp_allocator)
	size := fi.size
	if serr != nil || size > 512 << 20 || !pack_size_ok(p, int(size)) do return false
	data, e := os.read_entire_file(path, context.allocator)
	if e != nil do return false
	defer delete(data)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // a byte-swapped N64 copy is ROM-sized
	return pack_accepts(p, rom_normalized(data))
}

pack_for_file :: proc(packs: []Pack, path: string) -> (Pack, bool) {
	for p in packs do if pack_accepts_file(p, path) do return p, true
	return {}, false
}

pack_handles_ext :: proc(packs: []Pack, path: string) -> bool {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	for p in packs do for e in p.exts do if e == ext do return true
	return false
}

Copy_Progress :: struct {
	j:            ^Job,
	files, total: int, // files copied / to copy
	bytes, size:  i64,
	lo, hi:       f32, // job progress range
	last:         time.Tick,
}

// counts the files and bytes under dir
tree_size :: proc(dir: string) -> (files: int, bytes: i64) {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	for fi in fis {
		if fi.type == .Directory {
			f, b := tree_size(fi.fullpath)
			files += f; bytes += b
		} else {
			files += 1; bytes += fi.size
		}
	}
	return
}

copy_tick :: proc(cp: ^Copy_Progress, force := false) {
	if cp == nil || cp.j == nil do return
	if !force && time.duration_milliseconds(time.tick_since(cp.last)) < 150 do return
	cp.last = time.tick_now()
	frac := cp.size > 0 ? f32(f64(cp.bytes) / f64(cp.size)) : 1
	report(cp.j, cp.lo + (cp.hi - cp.lo) * frac, fmt.tprintf("Copying the recompiled game: %d / %d files (%d / %d MB)", cp.files, cp.total, cp.bytes >> 20, cp.size >> 20), log = false)
}

copy_tree :: proc(src, dst: string, cp: ^Copy_Progress = nil) -> string {
	if e := os.make_directory_all(dst); e != nil do return fmt.tprintf("can't create %s (%v)", dst, e)
	fis, err := os.read_all_directory_by_path(src, context.temp_allocator)
	if err != nil do return fmt.tprintf("can't read %s (%v)", src, err)
	for fi in fis {
		to := pjoin(dst, fi.name)
		if fi.type == .Directory {
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // 20k-file packs: don't keep every listing
			if e := copy_tree(fi.fullpath, to, cp); e != "" do return strings.clone(e)
		} else if e := os.copy_file(to, fi.fullpath); e != nil {
			return fmt.tprintf("can't copy %s (%v): is the game running?", fi.name, e)
		} else if cp != nil {
			cp.files += 1; cp.bytes += fi.size
			copy_tick(cp)
		}
	}
	return ""
}

// Reads a key=value status file written by a pack's run= command.
read_run_status :: proc(path: string) -> (progress: f32, msg: string, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		eq := strings.index_byte(line, '=')
		if eq < 0 do continue
		switch strings.trim_space(line[:eq]) {
		case "progress": if f, fok := strconv.parse_f32(strings.trim_space(line[eq + 1:])); fok do progress, ok = clamp(f, 0, 1), true
		case "message": msg, ok = strings.trim_space(line[eq + 1:]), true
		}
	}
	return
}

// [install] run=: runs the pack's setup command in the game folder, relaying its status file.
run_pack_setup :: proc(j: ^Job, p: Pack, game_dir: string, lo, hi: f32) -> bool {
	status := pjoin(game_dir, "_Saber", "install_status.txt")
	log_path := pjoin(game_dir, "_Saber", "install.log")
	_ = os.make_directory_all(pjoin(game_dir, "_Saber"))
	_ = os.remove(status)
	_ = os.remove(log_path)
	cmd, _ := strings.replace_all(p.run, "{status}", fmt.tprintf("\"%s\"", status), context.temp_allocator)
	// the program is relative to the game folder
	exe_end := strings.index_byte(cmd, ' ')
	prog := exe_end < 0 ? cmd : cmd[:exe_end]
	rest := exe_end < 0 ? "" : cmd[exe_end:]
	cmdline := fmt.tprintf("\"%s\"%s", pjoin(game_dir, strings.trim(prog, "\"")), rest)
	report(j, lo, p.run_msg != "" ? p.run_msg : "Preparing the game...")
	proc_h, ok := start_hidden(cmdline, log_path, game_dir)
	if !ok do return fail(j, fmt.tprintf("can't start %s", prog))
	start := time.tick_now()
	last := ""
	for {
		done, code := process_wait(&proc_h, 200)
		secs := int(time.duration_seconds(time.tick_since(start)))
		if pr, msg, sok := read_run_status(status); sok {
			if done && code != 0 && msg != "" do return fail(j, fmt.tprintf("%s (exit %d, log: %s)", msg, code, log_path))
			if msg != last {
				last = strings.clone(msg)
			}
			report(j, lo + (hi - lo) * pr, fmt.tprintf("%s  (%ds)", msg, secs), log = false)
		} else if !done {
			report(j, lo, fmt.tprintf("%s  (%ds)", p.run_msg != "" ? p.run_msg : "Preparing the game...", secs), log = false)
		}
		if done {
			if code != 0 do return fail(j, fmt.tprintf("%s exited with code %d (log: %s)", prog, code, log_path))
			break
		}
	}
	report(j, hi, last != "" ? last : "Game prepared")
	_ = os.remove(status)
	return true
}

install_pack :: proc(j: ^Job, p: Pack, rom_path: string, start_title: string) -> bool {
	title := start_title != "" ? start_title : p.title
	folder := safe_name(title)
	out_root := j.out_root != "" ? j.out_root : pjoin(exe_dir(), "output")
	game_dir := strings.clone(pjoin(out_root, folder))
	j.game_dir = game_dir
	report(j, 0.20, fmt.tprintf("Game pack: %s (%s)", p.title, p.source))
	report(j, 0.25, len(p.rom_ids) > 0 ? "Disc verified (its game ID fits the pack)" : "ROM verified (its hash matches the pack)")

	// copy 0.30 -> 0.45 (or -> 0.85 when there's no setup step)
	has_run := p.run != ""
	cp := Copy_Progress{j = j, lo = 0.30, hi = has_run ? 0.45 : 0.85, last = time.tick_now()}
	cp.total, cp.size = tree_size(pjoin(p.dir, "files"))
	report(j, 0.30, fmt.tprintf("Copying the recompiled game: %d files, %d MB", cp.total, cp.size >> 20))
	if e := copy_tree(pjoin(p.dir, "files"), game_dir, &cp); e != "" do return fail(j, e)
	copy_tick(&cp, true)

	rom_name, _ := strings.replace_all(p.rom_file, "{ext}", strings.to_lower(filepath.ext(rom_path), context.temp_allocator), context.temp_allocator)
	if len(p.rom_ids) > 0 { // disc image: copied as-is, never loaded
		if rom_name != "" {
			report(j, cp.hi, fmt.tprintf("Copying your disc image as %s...", rom_name))
			if e := os.copy_file(pjoin(game_dir, rom_name), rom_path); e != nil do return fail(j, fmt.tprintf("can't copy the disc image (%v)", e))
		}
	} else if rom_name != "" || len(p.patches) > 0 {
		rom, rerr := os.read_entire_file(rom_path, context.allocator)
		if rerr != nil do return fail(j, fmt.tprintf("can't read the ROM (%v)", rerr))
		defer delete(rom)
		src := rom_normalized(rom)
		if rom_name != "" {
			report(j, cp.hi, fmt.tprintf("Copying your ROM as %s...", rom_name))
			if werr := os.write_entire_file(pjoin(game_dir, rom_name), src); werr != nil do return fail(j, fmt.tprintf("can't write %s (%v)", rom_name, werr))
		}
		if e := apply_pack_patches(j, p, src, game_dir, cp.hi); e != "" do return fail(j, e)
	}

	if has_run && !run_pack_setup(j, p, game_dir, 0.50, 0.88) do return false

	args, _ := strings.replace_all(p.args, "{rom}", rom_name, context.temp_allocator)
	j.exe = strings.clone(pjoin(game_dir, p.exe))
	report(j, 0.90, "Writing the Saber library entry...")
	ini := fmt.tprintf(
		"[game]\ntitle=%s\ntags=recomp, %s\nexe=%s\nargs=%s\nworkdir=.\nplatform_name=%s (Recomp)\nrecomp=pack:%s\nrecomp_rom=%s\n",
		title, p.platform, p.exe, args, strings.to_upper(p.platform, context.temp_allocator), p.id, filepath.base(j.rom_path),
	)
	_ = os.make_directory_all(pjoin(game_dir, "_Saber"))
	_ = os.write_entire_file(pjoin(game_dir, "_Saber", "saber.ini"), ini)
	install_recomp_art(p, game_dir)
	return true
}

apply_pack_patches :: proc(j: ^Job, p: Pack, src: []u8, game_dir: string, at: f32) -> string {
	for pt, i in p.patches {
		report(j, at + 0.04 * f32(i) / f32(max(len(p.patches), 1)), fmt.tprintf("Rebuilding %s from your ROM...", pt[0]))
		patch, err := os.read_entire_file(pjoin(p.dir, "patches", pt[1]), context.allocator)
		if err != nil do return fmt.tprintf("pack is missing patches/%s", pt[1])
		out, perr := bps_apply(src, patch)
		delete(patch)
		if perr != "" do return fmt.tprintf("%s: %s", pt[1], perr)
		werr := os.write_entire_file(pjoin(game_dir, pt[0]), out)
		delete(out)
		if werr != nil do return fmt.tprintf("can't write %s (%v)", pt[0], werr)
	}
	return ""
}

// The recomp's own art becomes the installed game's art: _SaberRecomp/cover.png -> _Saber/box.png,
// logo.png -> _Saber/logo.png. Looked up in the pack (<pack>/_SaberRecomp, copied by make_pack) and
// then in the SaberCustomRecomps recomp folder the pack was built in (<recomp>/bin/<id> -> <recomp>).
install_recomp_art :: proc(p: Pack, game_dir: string) {
	dirs := slice_of(pjoin(p.dir, "_SaberRecomp"), pjoin(p.dir, "..", "..", "_SaberRecomp"))
	for pair in ([2][2]string{{"cover.png", "box.png"}, {"logo.png", "logo.png"}}) {
		for d in dirs {
			data, err := os.read_entire_file(pjoin(d, pair[0]), context.temp_allocator)
			if err != nil do continue
			_ = os.write_entire_file(pjoin(game_dir, "_Saber", pair[1]), data)
			break
		}
	}
}

// Searches dirs (recursively, depth <= 4) for ROMs a recomp can use: for a pack the exact ROM
// (size checked before hashing), for a module any file with its extensions. Returns full paths.
find_roms :: proc(dirs: []string, pack: Maybe(Pack), exts: []string, max_hits := 200) -> [dynamic]string {
	hits: [dynamic]string
	walk :: proc(dir: string, depth: int, pack: Maybe(Pack), exts: []string, hits: ^[dynamic]string, max_hits: int) {
		if depth > 4 || len(hits) >= max_hits do return
		fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do return
		for fi in fis {
			if len(hits) >= max_hits do return
			if fi.type == .Directory {
				if !strings.has_prefix(fi.name, ".") && !strings.has_prefix(fi.name, "$") do walk(fi.fullpath, depth + 1, pack, exts, hits, max_hits)
				continue
			}
			ext := strings.to_lower(filepath.ext(fi.name), context.temp_allocator)
			ok := false
			for e in exts do if e == ext do ok = true
			if !ok do continue
			if p, is_pack := pack.?; is_pack {
				if len(p.rom_ids) == 0 && !pack_size_ok(p, int(fi.size)) do continue
				if !pack_accepts_file(p, fi.fullpath) do continue
			}
			append(hits, strings.clone(fi.fullpath))
		}
	}
	for d in dirs do walk(d, 0, pack, exts, &hits, max_hits)
	return hits
}

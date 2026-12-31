package consoles

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf16"

// Xbox 360, played by the Xenia core, else the Xenia app (EXT_EMU_DEFAULT). What it comes as:
//
//   .iso           a disc image: the XDVDFS game partition behind a video partition (XGD2 / XGD3), or on its
//                  own (extract-xiso); default.xex in it tells it from an original Xbox game (xbox_image)
//   <hash>         an Arcade game or a Games on Demand copy as the console stores it: an STFS package with no
//                  extension, a Games on Demand one with its data in <hash>.data\ beside it
//   <folder>       an extracted game: default.xex in its root
//   .zar           Xenia Canary's own compressed copy of a disc
//
// Serial = the title ID, 8 hex digits ("535107D4"). Only packages hold a readable title.

X360_XGD2_OFFSET :: i64(0xFD90000)
X360_XGD3_OFFSET :: i64(0x2080000)

X360_EXE :: "default.xex"

be32 :: proc(b: []byte) -> u32 { return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3]) }

// The title ID in a .xex header's execution info (temp; "" when it has none).
xex_title_id :: proc(xex: []byte) -> string {
	EXECUTION_INFO :: 0x00040006
	if len(xex) < 0x18 || string(xex[:3]) != "XEX" do return ""
	count := int(be32(xex[0x14:]))
	for i in 0 ..< min(count, 256) {
		at := 0x18 + i * 8
		if at + 8 > len(xex) do break
		if be32(xex[at:]) != EXECUTION_INFO do continue
		info := int(be32(xex[at + 4:]))
		if info < 0 || info + 16 > len(xex) do break
		if id := be32(xex[info + 12:]); id != 0 do return fmt.tprintf("%08X", id)
	}
	return ""
}

// A .xex file on disk.
x360_xex_id :: proc(path: string) -> string {
	f, err := os.open(path)
	if err != nil do return ""
	defer os.close(f)
	head := make([]byte, 64 * 1024, context.temp_allocator)
	n, _ := os.read_at(f, head, 0)
	return xex_title_id(head[:max(n, 0)])
}

// Files of a package that aren't a game: updates, DLC, saves, profiles, themes...
X360_GAME_CONTENT :: [?]u32 {
	0x00004000, // a disc installed to the hard drive
	0x00007000, // Games on Demand
	0x000D0000, // Arcade
}

// An STFS package holding a game (temp strings). Only its header is read.
x360_package_info :: proc(path: string) -> (title, serial: string, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	magic: [4]byte
	if n, _ := os.read_at(f, magic[:], 0); n != 4 do return
	switch string(magic[:]) {
	case "LIVE", "PIRS", "CON ":
	case: return
	}
	head := make([]byte, 0x1711, context.temp_allocator)
	if n, _ := os.read_at(f, head, 0); n != len(head) do return
	kind, game := be32(head[0x344:]), false
	for c in X360_GAME_CONTENT do if c == kind do game = true
	if !game do return
	if id := be32(head[0x360:]); id != 0 do serial = fmt.tprintf("%08X", id)
	text :: proc(b: []byte) -> string { // UTF-16 BE, zero-ended
		units: [64]u16
		n := 0
		for n < 64 && n * 2 + 1 < len(b) {
			u := u16(b[n * 2]) << 8 | u16(b[n * 2 + 1])
			if u == 0 do break
			units[n] = u
			n += 1
		}
		buf := make([]byte, n * 3 + 4, context.temp_allocator)
		return strings.trim_space(string(buf[:utf16.decode_to_utf8(buf, units[:n])]))
	}
	title = text(head[0x411:][:0x80]) // display name, English
	if title == "" do title = text(head[0x1691:][:0x80]) // the title's own name
	return title, serial, true
}

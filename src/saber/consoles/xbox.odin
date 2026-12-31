package consoles

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf16"

// Original Xbox: XISO images (the XDVDFS game partition on its own, what extract-xiso makes) and
// full redump images (a DVD-video partition first, the game at XBOX_REDUMP_OFFSET). The xemu core boots
// both; the xemu app only XISOs, so without the core playing a redump image explains it (ext_emu_play).
// Title + serial come from default.xbe's certificate ("Halo", title ID 0x4D530004 -> "MS-004").

XISO_MAGIC :: "MICROSOFT*XBOX*MEDIA"

XISO_HEADER_LBA :: 32                // volume descriptor, relative to the partition

XBOX_REDUMP_OFFSET :: i64(0x18300000) // XGD1 game partition in a full redump image

// Offset of the XDVDFS partition in an image: 0 for an XISO, XBOX_REDUMP_OFFSET for a full image, or where
// an Xbox 360 disc has it (xbox360.odin).
xbox_iso_partition :: proc(f: ^os.File) -> (offset: i64, ok: bool) {
	magic: [len(XISO_MAGIC)]byte
	for off in ([]i64{0, XBOX_REDUMP_OFFSET, X360_XGD2_OFFSET, X360_XGD3_OFFSET}) {
		if n, _ := os.read_at(f, magic[:], off + XISO_HEADER_LBA * ISO_SECTOR); n == len(magic) && string(magic[:]) == XISO_MAGIC {
			return off, true
		}
	}
	return 0, false
}

// A file in an XDVDFS directory (binary tree of entries: u16 left / right child in dwords, u32
// sector, u32 size, u8 attributes, u8 name length, name). Every node is visited, so name order
// doesn't matter. Root only: Saber only needs default.xbe / default.xex.
xiso_find :: proc(f: ^os.File, part: i64, name: string) -> (sector, size: u32, ok: bool) {
	hdr: [28]byte
	if n, _ := os.read_at(f, hdr[:], part + XISO_HEADER_LBA * ISO_SECTOR); n != len(hdr) do return
	le32 :: proc(b: []byte) -> u32 { return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24 }
	root_lba, root_size := le32(hdr[20:]), le32(hdr[24:])
	if root_size == 0 || root_size > 1024 * 1024 do return
	dir := make([]byte, root_size, context.temp_allocator)
	if n, _ := os.read_at(f, dir, part + i64(root_lba) * ISO_SECTOR); n != len(dir) do return
	stack := make([dynamic]int, context.temp_allocator)
	seen := make(map[int]bool, 64, context.temp_allocator)
	append(&stack, 0)
	for len(stack) > 0 {
		at := pop(&stack)
		if at < 0 || at + 14 > len(dir) || seen[at] do continue
		seen[at] = true
		left, right := int(dir[at]) | int(dir[at + 1]) << 8, int(dir[at + 2]) | int(dir[at + 3]) << 8
		if left == 0xFFFF do continue // padding
		name_len := int(dir[at + 13])
		if at + 14 + name_len <= len(dir) && eq_fold(string(dir[at + 14:][:name_len]), name) {
			return le32(dir[at + 4:]), le32(dir[at + 8:]), true
		}
		if left != 0 do append(&stack, left * 4)
		if right != 0 do append(&stack, right * 4)
	}
	return
}

// Title name and title ID ("MS-004") from an XBE's certificate (temp; "" when unreadable).
xbe_info :: proc(xbe: []byte) -> (title, serial: string) {
	if len(xbe) < 0x178 || string(xbe[:4]) != "XBEH" do return
	le32 :: proc(b: []byte) -> u32 { return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24 }
	base, cert_va := le32(xbe[0x104:]), le32(xbe[0x118:])
	if cert_va < base do return
	cert := int(cert_va - base)
	if cert + 0x0C + 80 > len(xbe) do return
	id := le32(xbe[cert + 0x08:])
	pub0, pub1 := u8(id >> 24), u8(id >> 16)
	printable :: proc(c: u8) -> bool { return c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' }
	if id != 0 && printable(pub0) && printable(pub1) do serial = fmt.tprintf("%c%c-%03d", pub0, pub1, id & 0xFFFF)
	units: [40]u16
	count := 0
	for i in 0 ..< 40 {
		u := u16(xbe[cert + 0x0C + i * 2]) | u16(xbe[cert + 0x0C + i * 2 + 1]) << 8
		if u == 0 do break
		units[i] = u
		count += 1
	}
	buf := make([]byte, count * 3 + 4, context.temp_allocator)
	w := utf16.decode_to_utf8(buf, units[:count])
	title = strings.trim_space(string(buf[:w]))
	return
}

// A full redump image rather than an XISO (the xemu app can't boot those; checked when played).
xbox_iso_is_redump :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	part, ok := xbox_iso_partition(f)
	return ok && part != 0
}

// An Xbox (.XBOX: title + serial from default.xbe's certificate) or Xbox 360 image (.X360: the title ID
// from default.xex; the disc has no readable title). Temp strings, "" when unreadable. ok = false: neither.
xbox_image :: proc(path: string) -> (platform: Platform, title, serial: string, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	part, is_xbox := xbox_iso_partition(f)
	if !is_xbox do return
	if sector, size, found := xiso_find(f, part, X360_EXE); found {
		head := make([]byte, min(size, 64 * 1024), context.temp_allocator)
		n, _ := os.read_at(f, head, part + i64(sector) * ISO_SECTOR)
		return .X360, "", xex_title_id(head[:max(n, 0)]), true
	}
	if part == X360_XGD2_OFFSET || part == X360_XGD3_OFFSET do return .X360, "", "", true
	if sector, size, found := xiso_find(f, part, "default.xbe"); found && size > 0 {
		head := make([]byte, min(size, 64 * 1024), context.temp_allocator)
		if n, _ := os.read_at(f, head, part + i64(sector) * ISO_SECTOR); n == len(head) do title, serial = xbe_info(head)
	}
	return .XBOX, title, serial, true
}

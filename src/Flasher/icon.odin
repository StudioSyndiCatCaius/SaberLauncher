package flasher

import "core:c"
import "core:encoding/endian"
import rl "vendor:raylib"

// Drive / folder icons: .ico (Windows autorun.inf + desktop.ini), .icns (macOS .VolumeIcon.icns),
// .png (Linux .xdg-volume-info). ICO and ICNS both hold PNG-compressed entries.

// PNG bytes of img (heap; caller deletes).
image_png :: proc(img: rl.Image) -> []u8 {
	n: c.int
	p := rl.ExportImageToMemory(img, ".png", &n)
	if p == nil || n <= 0 do return nil
	defer rl.MemFree(p)
	out := make([]u8, int(n))
	copy(out, ([^]u8)(p)[:n])
	return out
}

// Square copy of img (transparent padding), resized to px.
square_icon :: proc(img: rl.Image, px: i32) -> rl.Image {
	sq := rl.ImageCopy(img)
	rl.ImageFormat(&sq, .UNCOMPRESSED_R8G8B8A8)
	side := max(sq.width, sq.height)
	if sq.width != sq.height do rl.ImageResizeCanvas(&sq, side, side, (side - sq.width) / 2, (side - sq.height) / 2, {0, 0, 0, 0})
	rl.ImageResize(&sq, px, px)
	return sq
}

ICO_SIZES :: [?]i32{256, 64, 48, 32, 16}

// Windows .ico: 256 px as PNG, smaller sizes as 32-bit BMP (what every Windows API reads).
make_ico :: proc(img: rl.Image) -> []u8 {
	pngs: [len(ICO_SIZES)][]u8
	defer for p in pngs do delete(p)
	for sz, i in ICO_SIZES {
		sq := square_icon(img, sz)
		pngs[i] = sz >= 256 ? image_png(sq) : ico_dib(sq)
		rl.UnloadImage(sq)
	}
	out: [dynamic]u8
	put16 :: proc(out: ^[dynamic]u8, v: int) {append(out, u8(v), u8(v >> 8))}
	put32 :: proc(out: ^[dynamic]u8, v: int) {append(out, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))}
	put16(&out, 0)
	put16(&out, 1)
	put16(&out, len(ICO_SIZES))
	offset := 6 + 16 * len(ICO_SIZES)
	for sz, i in ICO_SIZES {
		d := sz >= 256 ? 0 : int(sz)
		append(&out, u8(d), u8(d), 0, 0)
		put16(&out, 1)
		put16(&out, 32)
		put32(&out, len(pngs[i]))
		put32(&out, offset)
		offset += len(pngs[i])
	}
	for p in pngs do append(&out, ..p)
	return out[:]
}

// ICO bitmap entry: BITMAPINFOHEADER (height doubled), bottom-up BGRA, empty AND mask.
ico_dib :: proc(img: rl.Image) -> []u8 {
	w, h := int(img.width), int(img.height)
	mask_row := ((w + 31) / 32) * 4
	out := make([]u8, 40 + w * h * 4 + mask_row * h)
	put32 :: proc(b: []u8, at, v: int) {b[at], b[at + 1], b[at + 2], b[at + 3] = u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)}
	put32(out, 0, 40)
	put32(out, 4, w)
	put32(out, 8, h * 2)
	out[12] = 1 // planes
	out[14] = 32 // bpp
	put32(out, 20, w * h * 4 + mask_row * h)
	px := ([^]u8)(img.data)
	for y in 0 ..< h {
		dst := out[40 + (h - 1 - y) * w * 4:]
		for x in 0 ..< w {
			o := (y * w + x) * 4
			dst[x * 4 + 0] = px[o + 2]
			dst[x * 4 + 1] = px[o + 1]
			dst[x * 4 + 2] = px[o + 0]
			dst[x * 4 + 3] = px[o + 3]
		}
	}
	return out
}

// macOS .icns with PNG entries: ic07 128, ic08 256, ic09 512.
make_icns :: proc(img: rl.Image) -> []u8 {
	Entry :: struct {
		tag: string,
		px:  i32,
	}
	entries := [?]Entry{{"ic07", 128}, {"ic08", 256}, {"ic09", 512}}
	body: [dynamic]u8
	defer delete(body)
	put32be :: proc(out: ^[dynamic]u8, v: int) {append(out, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))}
	for e in entries {
		sq := square_icon(img, e.px)
		png := image_png(sq)
		rl.UnloadImage(sq)
		append(&body, ..transmute([]u8)e.tag)
		put32be(&body, len(png) + 8)
		append(&body, ..png)
		delete(png)
	}
	out: [dynamic]u8
	append(&out, 'i', 'c', 'n', 's')
	put32be(&out, len(body) + 8)
	append(&out, ..body[:])
	return out[:]
}

// Largest entry of an .ico (PNG or 32-bit BMP entries).
ico_decode :: proc(data: []u8) -> (rl.Image, bool) {
	if len(data) < 6 do return {}, false
	count, _ := endian.get_u16(data[4:], .Little)
	best, best_px := -1, 0
	for i in 0 ..< int(count) {
		e := 6 + i * 16
		if e + 16 > len(data) do break
		px := int(data[e]) == 0 ? 256 : int(data[e])
		if px > best_px do best, best_px = i, px
	}
	if best < 0 do return {}, false
	e := 6 + best * 16
	size, _ := endian.get_u32(data[e + 8:], .Little)
	off, _ := endian.get_u32(data[e + 12:], .Little)
	if int(off) + int(size) > len(data) do return {}, false
	blob := data[off:][:size]
	if len(blob) > 8 && blob[0] == 0x89 && blob[1] == 'P' {
		img := rl.LoadImageFromMemory(".png", raw_data(blob), c.int(len(blob)))
		return img, img.data != nil
	}
	// BITMAPINFOHEADER + bottom-up BGRA (height counts the AND mask too)
	if len(blob) < 40 do return {}, false
	w, _ := endian.get_i32(blob[4:], .Little)
	h2, _ := endian.get_i32(blob[8:], .Little)
	bpp, _ := endian.get_u16(blob[14:], .Little)
	h := h2 / 2
	if bpp != 32 || w <= 0 || h <= 0 || 40 + int(w * h * 4) > len(blob) do return {}, false
	img := rl.GenImageColor(w, h, {0, 0, 0, 0})
	px := ([^]u8)(img.data)
	for y in 0 ..< int(h) {
		src := blob[40 + (int(h) - 1 - y) * int(w) * 4:]
		for x in 0 ..< int(w) {
			o := (y * int(w) + x) * 4
			px[o + 0] = src[x * 4 + 2]
			px[o + 1] = src[x * 4 + 1]
			px[o + 2] = src[x * 4 + 0]
			px[o + 3] = src[x * 4 + 3]
		}
	}
	return img, true
}

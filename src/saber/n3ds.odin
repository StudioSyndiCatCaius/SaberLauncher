package saber

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:unicode/utf16"
import rl "vendor:raylib"
import "vendor:raylib/rlgl"

// ======== n3ds ========

// Nintendo 3DS ROMs (.3ds / .cci, .cxi, .cia), listed like the other cartridge ROMs.
//
// Scan: the SMDH ("icon" in the ExeFS) gives the title, the publisher and the 48x48 icon, which
// becomes the card art (5:3 tile, like the console's top screen). Product code = serial.
// Focus: the home-menu banner ("banner" in the ExeFS, a CBMD) is read when a 3DS card stays
// focused: an LZ11-compressed CGFX model (common + the USA/EUR English one, usually the logo),
// drawn live in the card / detail panel (n3ds_banner_draw), and a BCWAV jingle played once over
// the ducked menu music. Only decrypted ROMs (NCCH "NoCrypto") can be read; encrypted ones keep
// their file name and no art. Formats: 3dbrew.org (NCSD/NCCH/ExeFS/SMDH/CBMD/BCWAV) and
// SPICA by gdkchan (CGFX field layout).
//
// Rendering (all CPU-side parsing, one generic shader):
//   - meshes are skinned on the CPU every frame (rigid / smooth, bone palettes per submesh) and
//     streamed into dynamic raylib meshes; the PICA200 texture formats are decoded to RGBA8;
//   - the fragment shader emulates the 6-stage TEV combiner (sources, operands, combine modes,
//     scale, combiner buffer) and fragment lighting with the material's own LUTs (D0, D1,
//     reflection) and the banner's own lights;
//   - skeletal (euler curves and baked quaternion), material (texture coordinate SRT, colours)
//     and mesh-node visibility animations loop at BNR_FPS;
//   - the camera is fitted to the model's bounds over its whole animation (banners carry none),
//     rendered into a render texture outside drawing (n3ds_update), premultiplied alpha.

BNR_FPS :: 30

is_n3ds_ext :: proc(ext: string) -> bool {
	switch ext {
	case ".3ds", ".cci", ".cxi", ".cia": return true
	}
	return false
}

@(private = "file")
r16 :: proc(d: []byte, o: int) -> u16 {
	if o < 0 || o + 2 > len(d) do return 0
	return u16(d[o]) | u16(d[o + 1]) << 8
}

@(private = "file")
r32 :: proc(d: []byte, o: int) -> u32 {
	if o < 0 || o + 4 > len(d) do return 0
	return u32(d[o]) | u32(d[o + 1]) << 8 | u32(d[o + 2]) << 16 | u32(d[o + 3]) << 24
}

@(private = "file")
rf32 :: proc(d: []byte, o: int) -> f32 {
	return transmute(f32)r32(d, o)
}

@(private = "file")
rvec3 :: proc(d: []byte, o: int) -> [3]f32 {
	return {rf32(d, o), rf32(d, o + 4), rf32(d, o + 8)}
}

// A self-relative pointer at o (CGFX); 0 = null or out of range.
@(private = "file")
rptr :: proc(d: []byte, o: int) -> int {
	v := r32(d, o)
	if v == 0 do return 0
	p := o + int(i32(v))
	return p > 0 && p < len(d) ? p : 0
}

@(private = "file")
rstr :: proc(d: []byte, o: int) -> string {
	if o <= 0 || o >= len(d) do return ""
	e := o
	for e < len(d) && d[e] != 0 do e += 1
	return string(d[o:e])
}

// ---------------------------------------------------------------------------
// ROM container: NCSD (.3ds / .cci), NCCH (.cxi), CIA (first content)

N3ds_Rom :: struct {
	encrypted: bool,
	product:   string, // "CTR-P-AQEE" (temp)
	icon:      [2]i64, // file offset, size; size 0 = none
	banner:    [2]i64,
}

n3ds_open :: proc(f: ^os.File) -> (r: N3ds_Rom, ok: bool) {
	head: [0x200]byte
	if n, _ := os.read_at(f, head[:], 0); n != len(head) do return
	ncch: i64
	switch {
	case string(head[0x100:0x104]) == "NCSD":
		ncch = i64(r32(head[:], 0x120)) * 0x200
	case string(head[0x100:0x104]) == "NCCH":
		ncch = 0
	case r32(head[:], 0) == 0x2020: // CIA: header, certificates, ticket, TMD, each 64-aligned, then the contents
		a :: proc(v: u32) -> i64 { return (i64(v) + 63) &~ 63 }
		ncch = a(0x2020) + a(r32(head[:], 8)) + a(r32(head[:], 0xC)) + a(r32(head[:], 0x10))
	case:
		return
	}
	h: [0x200]byte
	if n, _ := os.read_at(f, h[:], ncch); n != len(h) || string(h[0x100:0x104]) != "NCCH" {
		r.encrypted = true // e.g. a CIA whose content is title-key encrypted
		return r, true
	}
	prod := h[0x150:0x160]
	end := 0
	for end < len(prod) && prod[end] != 0 do end += 1
	r.product = strings.clone(string(prod[:end]), context.temp_allocator)
	r.encrypted = h[0x18F] & 0x4 == 0 // NoCrypto flag
	exefs := i64(r32(h[:], 0x1A0)) * 0x200
	if r.encrypted || exefs == 0 do return r, true
	eh: [0xA0]byte
	base := ncch + exefs
	if n, _ := os.read_at(f, eh[:], base); n != len(eh) do return r, true
	for i in 0 ..< 10 {
		e := eh[i * 16:]
		name_end := 0
		for name_end < 8 && e[name_end] != 0 do name_end += 1
		at := base + 0x200 + i64(r32(e, 8))
		size := i64(r32(e, 12))
		switch string(e[:name_end]) {
		case "icon":   r.icon = {at, size}
		case "banner": r.banner = {at, size}
		}
	}
	return r, true
}

// SMDH text: field 0 = short title, 1 = long title, 2 = publisher. Languages: 0 JP, 1 EN, 2 FR...
n3ds_smdh_text :: proc(smdh: []byte, lang, field: int, allocator := context.allocator) -> string {
	FIELD_AT := [3]int{0, 0x80, 0x180}
	at := 8 + lang * 0x200 + FIELD_AT[field]
	n := field == 1 ? 0x80 : 0x40
	if at + n * 2 > len(smdh) do return ""
	units := make([]u16, n, context.temp_allocator)
	count := 0
	for i in 0 ..< n {
		u := r16(smdh, at + i * 2)
		if u == 0 do break
		units[i] = u == '\n' ? ' ' : u
		count += 1
	}
	buf := make([]byte, count * 3 + 4, context.temp_allocator)
	w := utf16.decode_to_utf8(buf, units[:count])
	return strings.clone(strings.trim_space(string(buf[:w])), allocator)
}

// x, y of pixel i inside an 8x8 PICA tile (Morton / Z order)
@(private = "file")
morton :: #force_inline proc(i: int) -> (x, y: int) {
	x = i & 1 | (i >> 1) & 2 | (i >> 2) & 4
	y = (i >> 1) & 1 | (i >> 2) & 2 | (i >> 3) & 4
	return
}

PICA_BPP := [14]int{32, 24, 16, 16, 16, 16, 16, 8, 8, 8, 4, 4, 4, 8}

// A PICA200 texture (tiled, formats 0..13) to RGBA8, rows in memory order. Allocated with
// raylib's allocator (rl.Image data).
pica_decode :: proc(src: []byte, w, h: int, format: u32) -> rawptr {
	if format > 13 || w <= 0 || h <= 0 || w % 8 != 0 || h % 8 != 0 || w > 2048 || h > 2048 do return nil
	if len(src) < w * h * PICA_BPP[format] / 8 do return nil
	mem := rl.MemAlloc(u32(w * h * 4))
	out := ([^]u8)(mem)
	put :: #force_inline proc(out: [^]u8, w, x, y: int, c: [4]u8) {
		o := (y * w + x) * 4
		out[o], out[o + 1], out[o + 2], out[o + 3] = c[0], c[1], c[2], c[3]
	}
	if format == 12 || format == 13 {
		alpha := format == 13
		blk := 0
		for ty := 0; ty < h; ty += 8 do for tx := 0; tx < w; tx += 8 do for sub in 0 ..< 4 {
			bx := tx + (sub & 1) * 4
			by := ty + (sub >> 1) * 4
			a64: u64 = max(u64)
			if alpha {
				a64 = u64(r32(src, blk)) | u64(r32(src, blk + 4)) << 32
				blk += 8
			}
			c64 := u64(r32(src, blk)) | u64(r32(src, blk + 4)) << 32
			blk += 8
			pix := etc1_block(c64)
			for x in 0 ..< 4 do for y in 0 ..< 4 {
				c := pix[y * 4 + x]
				c[3] = alpha ? u8((a64 >> uint((x * 4 + y) * 4)) & 15) * 17 : 255
				put(out, w, bx + x, by + y, c)
			}
		}
		return mem
	}
	e5 :: #force_inline proc(v: u16) -> u8 { v := v & 31; return u8(v << 3 | v >> 2) }
	e6 :: #force_inline proc(v: u16) -> u8 { v := v & 63; return u8(v << 2 | v >> 4) }
	idx := 0
	for ty := 0; ty < h; ty += 8 do for tx := 0; tx < w; tx += 8 do for i in 0 ..< 64 {
		x, y := morton(i)
		c := [4]u8{0, 0, 0, 255}
		switch format {
		case 0: o := idx * 4; c = {src[o + 3], src[o + 2], src[o + 1], src[o]}
		case 1: o := idx * 3; c = {src[o + 2], src[o + 1], src[o], 255}
		case 2: v := r16(src, idx * 2); c = {e5(v >> 11), e5(v >> 6), e5(v >> 1), v & 1 != 0 ? 255 : 0}
		case 3: v := r16(src, idx * 2); c = {e5(v >> 11), e6(v >> 5), e5(v), 255}
		case 4: v := r16(src, idx * 2); c = {u8(v >> 12 & 15) * 17, u8(v >> 8 & 15) * 17, u8(v >> 4 & 15) * 17, u8(v & 15) * 17}
		case 5: o := idx * 2; c = {src[o + 1], src[o + 1], src[o + 1], src[o]}
		case 6: o := idx * 2; c = {src[o + 1], src[o], 0, 255}
		case 7: l := src[idx]; c = {l, l, l, 255}
		case 8: c = {0, 0, 0, src[idx]}
		case 9: v := src[idx]; l := (v >> 4) * 17; c = {l, l, l, (v & 15) * 17}
		case 10, 11:
			v := src[idx / 2]
			n := (idx & 1 == 0 ? v & 15 : v >> 4) * 17
			c = format == 10 ? {n, n, n, 255} : {0, 0, 0, n}
		}
		put(out, w, tx + x, ty + y, c)
		idx += 1
	}
	return mem
}

// One ETC1 block (the 3DS stores it little-endian); pixels [y*4 + x].
@(private = "file")
etc1_block :: proc(b: u64) -> (px: [16][4]u8) {
	TABLE :: [8][2]int{{2, 8}, {5, 17}, {9, 29}, {13, 42}, {18, 60}, {24, 80}, {33, 106}, {47, 183}}
	table := TABLE
	diff := b >> 33 & 1 != 0
	flip := b >> 32 & 1 != 0
	t1, t2 := int(b >> 37 & 7), int(b >> 34 & 7)
	c1, c2: [3]int
	if diff {
		x5 :: proc(v: int) -> int { v := v & 31; return v << 3 | v >> 2 }
		s3 :: proc(v: u64) -> int { v := int(v & 7); return v >= 4 ? v - 8 : v }
		r, g, bl := int(b >> 59 & 31), int(b >> 51 & 31), int(b >> 43 & 31)
		c1 = {x5(r), x5(g), x5(bl)}
		c2 = {x5(r + s3(b >> 56)), x5(g + s3(b >> 48)), x5(bl + s3(b >> 40))}
	} else {
		c1 = {int(b >> 60 & 15) * 17, int(b >> 52 & 15) * 17, int(b >> 44 & 15) * 17}
		c2 = {int(b >> 56 & 15) * 17, int(b >> 48 & 15) * 17, int(b >> 40 & 15) * 17}
	}
	for x in 0 ..< 4 do for y in 0 ..< 4 {
		i := uint(x * 4 + y)
		second := flip ? y >= 2 : x >= 2
		base := second ? c2 : c1
		mag := table[second ? t2 : t1][b >> i & 1]
		if b >> (i + 16) & 1 != 0 do mag = -mag
		px[y * 4 + x] = {u8(clamp(base[0] + mag, 0, 255)), u8(clamp(base[1] + mag, 0, 255)), u8(clamp(base[2] + mag, 0, 255)), 255}
	}
	return
}

// The card art for a 3DS game: its 48x48 icon, enlarged on a 5:3 tile tinted with its colours.
n3ds_card_image :: proc(smdh: []byte) -> (rl.Image, bool) {
	if len(smdh) < 0x24C0 + 0x1200 do return {}, false
	data := pica_decode(smdh[0x24C0:0x24C0 + 0x1200], 48, 48, 3)
	if data == nil do return {}, false
	icon := rl.Image{data = data, width = 48, height = 48, mipmaps = 1, format = .UNCOMPRESSED_R8G8B8A8}
	defer rl.UnloadImage(icon)
	px := ([^]u8)(data)
	sum: [3]int
	for i in 0 ..< 48 * 48 do for k in 0 ..< 3 do sum[k] += int(px[i * 4 + k])
	avg := [3]f32{f32(sum[0]), f32(sum[1]), f32(sum[2])} / (48 * 48 * 255)
	top := rl.Color{u8(avg.r * 120 + 14), u8(avg.g * 120 + 16), u8(avg.b * 120 + 24), 255}
	bot := rl.Color{u8(avg.r * 40 + 8), u8(avg.g * 40 + 9), u8(avg.b * 40 + 14), 255}
	img := rl.GenImageGradientLinear(400, 240, 0, top, bot)
	big := rl.ImageCopy(icon)
	rl.ImageResize(&big, 144, 144)
	rl.ImageDraw(&img, big, {0, 0, 144, 144}, {128, 48, 144, 144}, rl.WHITE)
	rl.UnloadImage(big)
	return img, true
}

// A 3DS ROM's Game: SMDH title / publisher / icon when the ROM is decrypted, else the file name.
n3ds_game :: proc(fi: os.File_Info, label: string) -> Game {
	serial, title, publisher: string
	art: rl.Image
	if f, err := os.open(fi.fullpath); err == nil {
		defer os.close(f)
		if r, ok := n3ds_open(f); ok {
			serial = r.product
			if r.icon[1] >= 0x36C0 {
				smdh := make([]byte, 0x36C0, context.temp_allocator)
				if n, _ := os.read_at(f, smdh, r.icon[0]); n == len(smdh) && string(smdh[:4]) == "SMDH" {
					title = n3ds_smdh_text(smdh, 1, 0, context.temp_allocator)
					if title == "" do title = n3ds_smdh_text(smdh, 0, 0, context.temp_allocator)
					publisher = n3ds_smdh_text(smdh, 1, 2, context.temp_allocator)
					art, _ = n3ds_card_image(smdh)
				}
			}
		}
	}
	g := rom_game(fi, label, .N3DS, serial, hash = false)
	if title != "" && g.title == rom_display_title(g.rom_name) {
		delete(g.title)
		g.title = strings.clone(title)
	}
	if publisher != "" do append(&g.info, Meta_Line{strings.clone("Publisher"), strings.clone(publisher)})
	if art.data != nil {
		if g.has_box || g.box_img.data != nil {
			rl.UnloadImage(art) // a cover beside the ROM / from a plugin wins
		} else if scan_deferred {
			g.box_img = art
		} else {
			g.box, g.has_box = texture_from_image(art)
			rl.UnloadImage(art)
		}
	}
	return g
}

// ---------------------------------------------------------------------------
// LZ11 (also LZ10), BCWAV

lz11_decompress :: proc(src: []byte, allocator := context.allocator) -> ([]byte, bool) {
	if len(src) < 4 || (src[0] != 0x11 && src[0] != 0x10) do return nil, false
	lz10 := src[0] == 0x10
	size := int(r32(src, 0) >> 8)
	p := 4
	if size == 0 {
		size = int(r32(src, 4))
		p = 8
	}
	if size <= 0 || size > 64 * 1024 * 1024 do return nil, false
	out := make([]byte, size, allocator)
	o := 0
	for o < size {
		if p >= len(src) do return nil, false
		flags := src[p]
		p += 1
		for bit in 0 ..< 8 {
			if o >= size do break
			if flags & (0x80 >> uint(bit)) == 0 {
				if p >= len(src) do return nil, false
				out[o] = src[p]
				o += 1
				p += 1
				continue
			}
			if p + 1 >= len(src) do return nil, false
			n, disp: int
			b0 := int(src[p])
			switch {
			case lz10:
				n = (b0 >> 4) + 3
				disp = ((b0 & 15) << 8 | int(src[p + 1])) + 1
				p += 2
			case b0 >> 4 == 0:
				if p + 2 >= len(src) do return nil, false
				n = ((b0 & 15) << 4 | int(src[p + 1]) >> 4) + 0x11
				disp = ((int(src[p + 1]) & 15) << 8 | int(src[p + 2])) + 1
				p += 3
			case b0 >> 4 == 1:
				if p + 3 >= len(src) do return nil, false
				n = ((b0 & 15) << 12 | int(src[p + 1]) << 4 | int(src[p + 2]) >> 4) + 0x111
				disp = ((int(src[p + 2]) & 15) << 8 | int(src[p + 3])) + 1
				p += 4
			case:
				n = (b0 >> 4) + 1
				disp = ((b0 & 15) << 8 | int(src[p + 1])) + 1
				p += 2
			}
			if disp > o do return nil, false
			for _ in 0 ..< n {
				if o >= size do break
				out[o] = out[o - disp]
				o += 1
			}
		}
	}
	return out, true
}

// BCWAV (PCM8 / PCM16 / DSP-ADPCM) to a 16-bit rl.Wave (raylib-allocated).
bcwav_decode :: proc(d: []byte) -> (rl.Wave, bool) {
	if len(d) < 0x40 || string(d[:4]) != "CWAV" do return {}, false
	info, data := -1, -1
	for i in 0 ..< min(int(r16(d, 0x10)), 4) {
		r := 0x14 + i * 12
		switch r16(d, r) {
		case 0x7000: info = int(r32(d, r + 4))
		case 0x7001: data = int(r32(d, r + 4))
		}
	}
	if info < 0 || data < 0 || string(d[info:info + 4]) != "INFO" do return {}, false
	enc := d[info + 8]
	rate := r32(d, info + 0xC)
	count := int(r32(d, info + 0x14))
	table := info + 0x1C
	chans := min(int(r32(d, table)), 2)
	if chans <= 0 || count <= 0 || count > 48000 * 60 || rate == 0 do return {}, false
	samples := ([^]i16)(rl.MemAlloc(u32(count * chans * 2)))
	for c in 0 ..< chans {
		ci := table + int(r32(d, table + 4 + c * 8 + 4))
		at := data + 8 + int(r32(d, ci + 4))
		switch enc {
		case 0:
			for i in 0 ..< count do samples[i * chans + c] = at + i < len(d) ? i16(i8(d[at + i])) << 8 : 0
		case 1:
			for i in 0 ..< count do samples[i * chans + c] = i16(r16(d, at + i * 2))
		case 2:
			adp := ci + int(r32(d, ci + 0xC))
			coef: [16]i32
			for k in 0 ..< 16 do coef[k] = i32(i16(r16(d, adp + k * 2)))
			h1, h2 := i32(i16(r16(d, adp + 0x22))), i32(i16(r16(d, adp + 0x24)))
			i := 0
			for frame := at; i < count && frame + 8 <= len(d); frame += 8 {
				ps := d[frame]
				scale := i32(1) << (ps & 15)
				c1, c2 := coef[(ps >> 4 & 7) * 2], coef[(ps >> 4 & 7) * 2 + 1]
				for j in 0 ..< 14 {
					if i >= count do break
					b := d[frame + 1 + j / 2]
					n := i32(j & 1 == 0 ? b >> 4 : b & 15)
					if n >= 8 do n -= 16
					s := ((n * scale) << 11 + 1024 + c1 * h1 + c2 * h2) >> 11
					s = clamp(s, -32768, 32767)
					h2, h1 = h1, s
					samples[i * chans + c] = i16(s)
					i += 1
				}
			}
		case:
			rl.MemFree(samples)
			return {}, false
		}
	}
	return rl.Wave{frameCount = u32(count), sampleRate = rate, sampleSize = 16, channels = u32(chans), data = samples}, true
}

// ---------------------------------------------------------------------------
// CGFX model

Bnr_Key :: struct {
	frame, value, in_slope, out_slope: f32,
}

Bnr_Curve :: struct {
	keys: []Bnr_Key, // none = not animated; one = constant
	mode: u8,        // 0 hermite, 1 linear, 2 step
}

Bnr_Bone_Anim :: struct {
	bone:  int,
	kind:  u32,           // 5 = euler curves, 8 = baked quaternions
	c:     [10]Bnr_Curve, // kind 5: scale xyz, rotation xyz, -, translation xyz
	start: [3]f32,        // kind 8: first frame of rotations, translations, scales
	rots:  []quaternion128,
	trans: [][3]f32,
	scals: [][3]f32,
}

Bnr_Mat_Anim :: struct {
	mat:   int,
	what:  u8, // 0 tex coord scale, 1 rotation, 2 translation, 3 colour
	index: int,
	c:     [4]Bnr_Curve,
}

Bnr_Vis_Anim :: struct {
	node, mesh: int, // a mesh node visibility, else a mesh (-1 = unused)
	start:      f32,
	bits:       []bool,
}

Bnr_Tex_Coord :: struct {
	src, mapping, xform: i32,
	scale:               [2]f32,
	rot:                 f32,
	trans:               [2]f32,
}

Bnr_Tev :: struct {
	k:                               u32, // constant colour: 0..5 Constant0..5, 6 Emission, 7 Ambient, 8 Diffuse, 9/10 Specular0/1
	src, op, comb, color, scale:     u32,
}

Bnr_Lut :: struct {
	on:    bool,
	input: i32,
	scale: f32,
	abs:   bool,
	table: [256]f32,
}

Bnr_Material :: struct {
	flags, frag_flags, tex_cfg, kind: u32,
	colors:     [11][4]f32, // Emission, Ambient, Diffuse, Specular0, Specular1, Constant0..5
	cull:       u32,
	depth:      u32, // bit 0 test, bit 1 write
	blend:      u32, // GPUREG_BLEND_FUNC
	alpha_test: u32,
	tc:         [3]Bnr_Tex_Coord,
	tex:        [3]int, // texture index, -1 = none
	tex_param:  [3]u32,
	luts:       [6]Bnr_Lut, // ReflecR, ReflecG, ReflecB, Dist0, Dist1, Fresnel
	lut_tex:    rl.Texture2D,
	tev:        [6]Bnr_Tev,
	buf_color:  u32,
	buf_mask:   u32,
}

// Vertex data lives in the banner's arena; the GPU side is plain rlgl buffers (rl.Mesh's layout
// isn't relied on): attribute order = BNR_ATTRS.
Bnr_Shape :: struct {
	n:        int,
	pos:      [][3]f32,
	nrm:      [][3]f32,
	bones:    [][4]i16, // -1 = none
	weights:  [][4]f32,
	smooth:   []bool,
	out_pos:  [][3]f32, // skinned
	out_nrm:  [][3]f32,
	uv:       [3][][2]f32,
	col:      [][4]u8,
	idx:      []u16,
	vao:      u32,
	vbo:      [6]u32, // position, normal, uv0, uv1, uv2, colour
	ebo:      u32,
}

BNR_ATTRS := [6]cstring{"vertexPosition", "vertexNormal", "vertexTexCoord", "vertexTexCoord2", "vertexTangent", "vertexColor"}

Bnr_Mesh :: struct {
	shape, mat, node: int,
	visible:          bool,
	prio:             u8,
}

Bnr_Bone :: struct {
	name:    string,
	parent:  int,
	s, r, t: [3]f32,
	q:       quaternion128,
	use_q:   bool,
	world:   matrix[4, 4]f32,
	inv:     matrix[4, 4]f32,
}

Bnr_Model :: struct {
	mats:       [dynamic]Bnr_Material,
	shapes:     [dynamic]Bnr_Shape,
	meshes:     [dynamic]Bnr_Mesh,
	node_vis:   [dynamic]bool,
	bones:      [dynamic]Bnr_Bone,
	bone_anims: [dynamic]Bnr_Bone_Anim,
	mat_anims:  [dynamic]Bnr_Mat_Anim,
	vis_anims:  [dynamic]Bnr_Vis_Anim,
	frames:     f32,
}

Bnr_Light :: struct {
	point:              bool,
	v:                  [3]f32, // direction (directional) / position (point)
	amb, dif, sp0, sp1: [3]f32,
}

Bnr_Texture :: struct {
	name: string,
	tex:  rl.Texture2D,
}

Banner :: struct {
	path:        string,
	arena:       virtual.Arena,
	textures:    [dynamic]Bnr_Texture,
	models:      [dynamic]Bnr_Model,
	lights:      [dynamic]Bnr_Light,
	frames:      f32,
	frame:       f32,
	lo, hi:      [3]f32,
	rt:          rl.RenderTexture2D,
	rt_w, rt_h:  i32,
	rendered:    bool,
	jingle:      rl.Sound,
	has_jingle:  bool,
	jingle_wait: f32,
	fade:        f32,
}

// PICA command lists: (param, header [, params...]) pairs, 8-byte aligned.
Pica_Write :: struct {
	reg, val: u32,
}

@(private = "file")
pica_writes :: proc(d: []byte, o, nwords: int) -> []Pica_Write {
	out := make([dynamic]Pica_Write, context.temp_allocator)
	i := 0
	for i + 1 < nwords {
		p0, h := r32(d, o + i * 4), r32(d, o + i * 4 + 4)
		i += 2
		if h == 0 do continue
		reg := h & 0xFFFF
		consec := h >> 31 != 0
		append(&out, Pica_Write{reg, p0})
		for k in 0 ..< int(h >> 20 & 0xFF) {
			if i >= nwords do break
			append(&out, Pica_Write{consec ? reg + u32(k) + 1 : reg, r32(d, o + i * 4)})
			i += 1
		}
		if i & 1 != 0 do i += 1
	}
	return out[:]
}

Gfx_Entry :: struct {
	name: string,
	at:   int,
}

// The DICT referenced by the (count, pointer) pair at o.
@(private = "file")
gfx_dict :: proc(d: []byte, o: int) -> []Gfx_Entry {
	n := int(r32(d, o))
	p := rptr(d, o + 4)
	if p == 0 || n <= 0 || n > 4096 || p + 4 > len(d) || string(d[p:p + 4]) != "DICT" do return nil
	out := make([]Gfx_Entry, n, context.temp_allocator)
	for i in 0 ..< n {
		e := p + 0x1C + i * 0x10
		out[i] = {rstr(d, rptr(d, e + 8)), rptr(d, e + 12)}
	}
	return out
}

// The pointer list referenced by the (count, pointer) pair at o.
@(private = "file")
gfx_list :: proc(d: []byte, o: int) -> []int {
	n := int(r32(d, o))
	p := rptr(d, o + 4)
	if p == 0 || n <= 0 || n > 65536 do return nil
	out := make([]int, n, context.temp_allocator)
	for i in 0 ..< n do out[i] = rptr(d, p + i * 4)
	return out
}

// A key frame group (GfxFloatKeyFrameGroup) at p.
@(private = "file")
read_curve :: proc(d: []byte, p: int) -> (c: Bnr_Curve) {
	if p == 0 do return
	if r32(d, p + 12) & 2 != 0 {
		c.keys = make([]Bnr_Key, 1)
		c.keys[0].value = rf32(d, p + 16)
		return
	}
	seg := rptr(d, p + 20)
	if seg == 0 do return
	ff := r32(d, seg + 8)
	count := int(r32(d, seg + 12))
	if count <= 0 || count > 100000 do return
	q := ff >> 5
	o := seg + 20
	vs, vo, fs: f32 = 1, 0, 1
	if q != 0 && q != 3 && q != 6 {
		vs, vo, fs = rf32(d, o), rf32(d, o + 4), rf32(d, o + 8)
		o += 12
	}
	c.mode = q >= 6 ? (ff & 4 != 0 ? 1 : 2) : 0
	c.keys = make([]Bnr_Key, count)
	s12 :: proc(v: u32) -> f32 { return f32(i32(v << 20) >> 20) }
	for &k in c.keys {
		switch q {
		case 0: k = {rf32(d, o), rf32(d, o + 4), rf32(d, o + 8), rf32(d, o + 12)}; o += 16
		case 1:
			fv := r32(d, o)
			k = {f32(fv & 0xFFF), f32(fv >> 12), f32(i16(r16(d, o + 4))) / 256, f32(i16(r16(d, o + 6))) / 256}
			o += 8
		case 2:
			sl := u32(d[o + 3]) | u32(d[o + 4]) << 8 | u32(d[o + 5]) << 16
			k = {f32(d[o]), f32(r16(d, o + 1)), s12(sl) / 32, s12(sl >> 12) / 32}
			o += 6
		case 3:
			sl := rf32(d, o + 8)
			k = {rf32(d, o), rf32(d, o + 4), sl, sl}
			o += 12
		case 4:
			sl := f32(i16(r16(d, o + 4))) / 256
			k = {f32(r16(d, o)) / 32, f32(r16(d, o + 2)), sl, sl}
			o += 6
		case 5:
			vsl := u32(d[o + 1]) | u32(d[o + 2]) << 8 | u32(d[o + 3]) << 16
			sl := s12(vsl >> 12) / 32
			k = {f32(d[o]), f32(vsl & 0xFFF), sl, sl}
			o += 4
		case 6: k = {rf32(d, o), rf32(d, o + 4), 0, 0}; o += 8
		case 7:
			fv := r32(d, o)
			k = {f32(fv & 0xFFF), f32(fv >> 12), 0, 0}
			o += 4
		case:
			c.keys = nil
			return
		}
		k.frame *= fs
		k.value = k.value * vs + vo
	}
	return
}

@(private = "file")
curve_const :: proc(v: f32) -> Bnr_Curve {
	keys := make([]Bnr_Key, 1)
	keys[0].value = v
	return {keys = keys}
}

curve_eval :: proc(c: Bnr_Curve, f, fallback: f32) -> f32 {
	keys := c.keys
	switch {
	case len(keys) == 0: return fallback
	case len(keys) == 1 || f <= keys[0].frame: return keys[0].value
	case f >= keys[len(keys) - 1].frame: return keys[len(keys) - 1].value
	}
	lo, hi := 0, len(keys) - 1
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if keys[mid].frame <= f do lo = mid
		else do hi = mid
	}
	l, r := keys[lo], keys[hi]
	span := r.frame - l.frame
	if span <= 0 do return l.value
	diff := f - l.frame
	w := diff / span
	switch c.mode {
	case 2: return l.value
	case 1: return l.value + (r.value - l.value) * w
	}
	res := l.value + (l.value - r.value) * (2 * w - 3) * w * w
	res += (diff * (w - 1)) * (l.out_slope * (w - 1) + r.in_slope * w)
	return res
}

// n animated components at ep+co: constant bits from cbit, missing bits from xbit (flags at ep).
@(private = "file")
anim_components :: proc(d: []byte, ep, co, n, cbit, xbit: int, out: []Bnr_Curve) {
	flags := r32(d, ep)
	for k in 0 ..< n {
		at := ep + co + k * 4
		switch {
		case flags & (1 << uint(xbit + k)) != 0:
		case flags & (1 << uint(cbit + k)) != 0: out[k] = curve_const(rf32(d, at))
		case: out[k] = read_curve(d, rptr(d, at))
		}
	}
}

@(private = "file")
quat :: proc(x, y, z, w: f32) -> quaternion128 {
	return transmute(quaternion128)[4]f32{x, y, z, w}
}

@(private = "file")
euler_quat :: proc(r: [3]f32) -> quaternion128 {
	qx := linalg.quaternion_angle_axis_f32(r.x, {1, 0, 0})
	qy := linalg.quaternion_angle_axis_f32(r.y, {0, 1, 0})
	qz := linalg.quaternion_angle_axis_f32(r.z, {0, 0, 1})
	return qz * qy * qx
}

@(private = "file")
parse_textures :: proc(b: ^Banner, d: []byte) {
	for e in gfx_dict(d, 0x24) {
		tp := e.at
		if tp == 0 || r32(d, tp) != 0x20000011 do continue // image textures only (no cube maps)
		w, h := int(r32(d, tp + 0x1C)), int(r32(d, tp + 0x18))
		format := r32(d, tp + 0x34)
		img := rptr(d, tp + 0x38)
		if img == 0 do continue
		raw := rptr(d, img + 0xC)
		size := int(r32(d, img + 8))
		if raw == 0 || raw + size > len(d) do continue
		data := pica_decode(d[raw:raw + size], w, h, format)
		if data == nil do continue
		image := rl.Image{data = data, width = i32(w), height = i32(h), mipmaps = 1, format = .UNCOMPRESSED_R8G8B8A8}
		rl.ImageFlipVertical(&image) // PICA rows run bottom-up; GL's v = 0 is the first row
		tex := rl.LoadTextureFromImage(image)
		rl.UnloadImage(image)
		if tex.id == 0 do continue
		rl.SetTextureFilter(tex, .BILINEAR)
		name := strings.clone(e.name)
		replaced := false
		for &t in b.textures {
			if t.name == name {
				rl.UnloadTexture(t.tex)
				t.tex = tex
				replaced = true
			}
		}
		if !replaced do append(&b.textures, Bnr_Texture{name, tex})
	}
}

@(private = "file")
texture_index :: proc(b: ^Banner, name: string) -> int {
	for t, i in b.textures do if t.name == name do return i
	return -1
}

@(private = "file")
parse_material :: proc(b: ^Banner, d: []byte, mp: int) -> (m: Bnr_Material) {
	m.flags = r32(d, mp + 0x18)
	m.tex_cfg = r32(d, mp + 0x1C)
	m.kind = r32(d, mp + 0x20)
	for k in 0 ..< 11 do for c in 0 ..< 4 do m.colors[k][c] = rf32(d, mp + 0x24 + k * 16 + c * 4)
	m.colors[1][3] = 1 // AmbientF.w holds a scale
	m.cull = r32(d, mp + 0x108)
	m.depth = r32(d, mp + 0x118)
	m.blend = 0x01010000 // One, Zero
	for w in pica_writes(d, mp + 0x140, 6) {
		switch w.reg {
		case 0x101: m.blend = w.val
		}
	}
	for k in 0 ..< 3 {
		tc := mp + 0x16C + k * 0x58
		m.tc[k] = {
			src     = i32(r32(d, tc)),
			mapping = i32(r32(d, tc + 4)),
			xform   = i32(r32(d, tc + 12)),
			scale   = {rf32(d, tc + 16), rf32(d, tc + 20)},
			rot     = rf32(d, tc + 24),
			trans   = {rf32(d, tc + 28), rf32(d, tc + 32)},
		}
		m.tex[k] = -1
		mapper := rptr(d, mp + 0x274 + k * 4)
		if mapper == 0 do continue
		ref := rptr(d, mapper + 8)
		if ref != 0 do m.tex[k] = texture_index(b, rstr(d, rptr(d, ref + 0x18)))
		m.tex_param[k] = 0x2206
		for w in pica_writes(d, mapper + 0x10, 14) {
			if w.reg == 0x83 || w.reg == 0x93 || w.reg == 0x9B do m.tex_param[k] = w.val
		}
	}
	fs := rptr(d, mp + 0x288)
	if fs == 0 do return
	m.frag_flags = r32(d, fs + 0x10)
	for s in 0 ..< 6 {
		te := fs + 0x2C + s * 28
		t := &m.tev[s]
		t.k = r32(d, te)
		t.src = 0x000F000F // unset stage: replace with Previous (pass through)
		for w in pica_writes(d, te + 4, 6) {
			switch w.reg & 7 {
			case 0: t.src = w.val
			case 1: t.op = w.val
			case 2: t.comb = w.val
			case 3: t.color = w.val
			case 4: t.scale = w.val
			}
		}
	}
	m.buf_color = 0xFF000000
	for w in pica_writes(d, fs + 0xD4, 2) do if w.reg == 0x104 do m.alpha_test = w.val
	for w in pica_writes(d, fs + 0xDC, 6) {
		switch w.reg {
		case 0xFD: m.buf_color = w.val
		case 0xE0: m.buf_mask = w.val >> 8 & 0xFF
		}
	}
	// fragment lighting LUTs: tables from the file's LUT sets
	if luts := rptr(d, fs + 0x28); luts != 0 {
		for k in 0 ..< 6 {
			p := rptr(d, luts + k * 4)
			if p == 0 do continue
			ref := rptr(d, p + 8)
			if ref == 0 do continue
			table_name, sampler_name := rstr(d, rptr(d, ref + 4)), rstr(d, rptr(d, ref + 8))
			l := &m.luts[k]
			l.input = i32(r32(d, p))
			LUT_SCALE := [8]f32{1, 2, 4, 8, 1, 1, 0.25, 0.5}
			l.scale = LUT_SCALE[r32(d, p + 4) & 7]
			for set in gfx_dict(d, 0x2C) {
				if set.name != table_name do continue
				for s in gfx_dict(d, set.at + 0x18) {
					if s.name != sampler_name do continue
					l.abs = r32(d, s.at + 8) != 0
					cmd := rptr(d, s.at + 0x10)
					index := 0
					for w in pica_writes(d, cmd, int(r32(d, s.at + 0xC)) / 4) {
						switch {
						case w.reg == 0x1C5: index = int(w.val & 0xFF)
						case w.reg >= 0x1C8 && w.reg <= 0x1CF:
							if index < 256 do l.table[index] = f32(w.val & 0xFFF) / 0xFFF
							index += 1
						}
					}
					l.on = true
				}
			}
		}
	}
	return
}

@(private = "file")
parse_shape :: proc(d: []byte, sp: int) -> (s: Bnr_Shape, ok: bool) {
	pos_off := rvec3(d, sp + 0x20)
	// attributes: name -> (data, stride, offset, format, elements, scale) or a fixed value
	Attr :: struct {
		set:        bool,
		raw:        []byte,
		stride:     int,
		offset:     int,
		format:     u32,
		elems:      int,
		scale:      f32,
		fixed:      [4]f32,
		fixed_only: bool,
	}
	attrs: [9]Attr
	n := -1
	for vb in gfx_list(d, sp + 0x38) {
		if vb == 0 do continue
		switch r32(d, vb) {
		case 0x40000002: // interleaved
			raw := rptr(d, vb + 0x18)
			size := int(r32(d, vb + 0x14))
			stride := int(r32(d, vb + 0x24))
			if raw == 0 || stride <= 0 || raw + size > len(d) do continue
			n = size / stride
			for a in gfx_list(d, vb + 0x28) {
				name := int(r32(d, a + 4))
				if a == 0 || name > 8 do continue
				attrs[name] = {true, d[raw:raw + size], stride, int(r32(d, a + 0x30)), r32(d, a + 0x24), int(r32(d, a + 0x28)), rf32(d, a + 0x2C), {}, false}
			}
		case 0x40000001: // separate stream
			name := int(r32(d, vb + 4))
			raw := rptr(d, vb + 0x18)
			size := int(r32(d, vb + 0x14))
			if raw == 0 || name > 8 || raw + size > len(d) do continue
			format, elems := r32(d, vb + 0x24), int(r32(d, vb + 0x28))
			comp := format == 0x1406 ? 4 : format == 0x1402 || format == 0x1403 ? 2 : 1
			attrs[name] = {true, d[raw:raw + size], comp * max(elems, 1), 0, format, elems, rf32(d, vb + 0x2C), {}, false}
		case 0x80000000: // fixed value
			name := int(r32(d, vb + 4))
			if name > 8 do continue
			a := Attr{set = true, fixed_only = true}
			vec := rptr(d, vb + 0x1C)
			for k in 0 ..< min(int(r32(d, vb + 0x18)), 4) do a.fixed[k] = rf32(d, vec + k * 4)
			attrs[name] = a
		}
	}
	if n <= 0 || !attrs[0].set || attrs[0].fixed_only do return
	get :: proc(a: ^Attr, v, k: int) -> f32 {
		if a.fixed_only do return a.fixed[k]
		if k >= a.elems do return k == 3 ? 1 : 0
		o := v * a.stride + a.offset
		val: f32
		switch a.format {
		case 0x1400: val = f32(i8(a.raw[o + k]))
		case 0x1401: val = f32(a.raw[o + k])
		case 0x1402: val = f32(i16(r16(a.raw, o + k * 2)))
		case 0x1403: val = f32(r16(a.raw, o + k * 2))
		case 0x1406: return rf32(a.raw, o + k * 4)
		}
		return val * a.scale
	}
	s.n = n
	s.pos = make([][3]f32, n)
	s.nrm = make([][3]f32, n)
	s.bones = make([][4]i16, n)
	s.weights = make([][4]f32, n)
	s.smooth = make([]bool, n)
	s.out_pos = make([][3]f32, n)
	s.out_nrm = make([][3]f32, n)
	s.col = make([][4]u8, n)
	for k in 0 ..< 3 do s.uv[k] = make([][2]f32, n)
	for v in 0 ..< n {
		s.pos[v] = {get(&attrs[0], v, 0), get(&attrs[0], v, 1), get(&attrs[0], v, 2)} + pos_off
		if attrs[1].set do s.nrm[v] = {get(&attrs[1], v, 0), get(&attrs[1], v, 1), get(&attrs[1], v, 2)}
		else do s.nrm[v] = {0, 0, 1}
		for k in 0 ..< 4 {
			c: f32 = 1
			if attrs[3].set do c = get(&attrs[3], v, k)
			s.col[v][k] = u8(clamp(c, 0, 1) * 255)
		}
		for t in 0 ..< 3 {
			if attrs[4 + t].set do s.uv[t][v] = {get(&attrs[4 + t], v, 0), get(&attrs[4 + t], v, 1)}
		}
		s.bones[v] = {-1, -1, -1, -1}
	}
	s.out_pos, s.out_nrm = slice_clone3(s.pos), slice_clone3(s.nrm)
	// faces: indices into the shape's vertices, one bone palette per submesh
	tris := make([dynamic]u16, context.temp_allocator)
	for sm in gfx_list(d, sp + 0x2C) {
		if sm == 0 do continue
		palette: [dynamic]i16
		palette.allocator = context.temp_allocator
		if pl := rptr(d, sm + 4); pl != 0 {
			for k in 0 ..< min(int(r32(d, sm)), 64) do append(&palette, i16(r32(d, pl + k * 4)))
		}
		smooth := r32(d, sm + 8) == 2
		for face in gfx_list(d, sm + 0xC) {
			if face == 0 do continue
			for fd in gfx_list(d, face) {
				if fd == 0 do continue
				wide := r32(d, fd) == 0x1403
				mode := d[fd + 4]
				raw := rptr(d, fd + 0xC)
				size := int(r32(d, fd + 8))
				if raw == 0 || raw + size > len(d) do continue
				count := wide ? size / 2 : size
				idx := make([]u16, count, context.temp_allocator)
				for i in 0 ..< count do idx[i] = wide ? r16(d, raw + i * 2) : u16(d[raw + i])
				for i in idx {
					if int(i) >= n do continue
					v := int(i)
					s.smooth[v] = smooth
					if len(palette) == 0 do continue
					if !attrs[7].set {
						s.bones[v] = {palette[0], -1, -1, -1}
						s.weights[v] = {1, 0, 0, 0}
						continue
					}
					for k in 0 ..< 4 {
						s.bones[v][k] = -1
						if k >= attrs[7].elems && !attrs[7].fixed_only do continue
						pi := int(get(&attrs[7], v, k))
						if pi < 0 || pi >= len(palette) do continue
						w: f32 = k == 0 ? 1 : 0
						if attrs[8].set do w = get(&attrs[8], v, k)
						if !smooth && k > 0 do w = 0
						s.bones[v][k] = palette[pi]
						s.weights[v][k] = w
					}
				}
				switch mode {
				case 1: // strip
					for i in 2 ..< count {
						a, b2, c := idx[i - 2], idx[i - 1], idx[i]
						if i & 1 == 1 do a, b2 = b2, a
						if a != b2 && b2 != c && a != c do append(&tris, a, b2, c)
					}
				case 2: // fan
					for i in 2 ..< count do append(&tris, idx[0], idx[i - 1], idx[i])
				case:
					for i in 0 ..< count / 3 * 3 do append(&tris, idx[i])
				}
			}
		}
	}
	if len(tris) == 0 do return {}, false
	s.idx = make([]u16, len(tris))
	copy(s.idx, tris[:])
	return s, true
}

@(private = "file")
slice_clone3 :: proc(a: [][3]f32) -> [][3]f32 {
	out := make([][3]f32, len(a))
	copy(out, a)
	return out
}

@(private = "file")
shape_upload :: proc(s: ^Bnr_Shape) {
	s.vao = rlgl.LoadVertexArray()
	if s.vao == 0 do return
	rlgl.EnableVertexArray(s.vao)
	n := i32(s.n)
	bufs := [6]struct {
		data:      rawptr,
		size:      i32,
		comps:     i32,
		type:      i32,
		dyn, norm: bool,
	}{
		{raw_data(s.out_pos), n * 12, 3, rlgl.FLOAT, true, false},
		{raw_data(s.out_nrm), n * 12, 3, rlgl.FLOAT, true, false},
		{raw_data(s.uv[0]), n * 8, 2, rlgl.FLOAT, false, false},
		{raw_data(s.uv[1]), n * 8, 2, rlgl.FLOAT, false, false},
		{raw_data(s.uv[2]), n * 8, 2, rlgl.FLOAT, false, false},
		{raw_data(s.col), n * 4, 4, rlgl.UNSIGNED_BYTE, false, true},
	}
	for b, i in bufs {
		loc := n3ds.attr[i]
		s.vbo[i] = rlgl.LoadVertexBuffer(b.data, b.size, b.dyn)
		if loc < 0 do continue
		rlgl.SetVertexAttribute(u32(loc), b.comps, b.type, b.norm, 0, 0)
		rlgl.EnableVertexAttribute(u32(loc))
	}
	s.ebo = rlgl.LoadVertexBufferElement(raw_data(s.idx), i32(len(s.idx) * 2), false)
	rlgl.DisableVertexArray()
}

@(private = "file")
shape_unload :: proc(s: ^Bnr_Shape) {
	for id in s.vbo do if id != 0 do rlgl.UnloadVertexBuffer(id)
	if s.ebo != 0 do rlgl.UnloadVertexBuffer(s.ebo)
	if s.vao != 0 do rlgl.UnloadVertexArray(s.vao)
	s.vao, s.ebo, s.vbo = 0, 0, {}
}

@(private = "file")
parse_anims :: proc(d: []byte, rev: u32, mdl: ^Bnr_Model, model_name: string, mat_names: []string, node_names: []string) {
	co := rev <= 0x05000000 ? 0x14 : 0x0C // older files repeat the name + a dummy word
	for kind in 9 ..= 11 {
		for e in gfx_dict(d, 0x1C + kind * 8) {
			ap := e.at
			if ap == 0 || string(d[ap:ap + 4]) != "CANM" do continue
			if e.name != model_name && len(gfx_dict(d, 0x1C + kind * 8)) > 1 do continue
			mdl.frames = max(mdl.frames, rf32(d, ap + 0x14))
			for el in gfx_dict(d, ap + 0x18) {
				ep := el.at
				if ep == 0 do continue
				ptype := r32(d, ep + co - 4)
				name := el.name
				switch kind {
				case 9: // skeletal
					bone := -1
					for bn, i in mdl.bones do if bn.name == name do bone = i
					if bone < 0 do continue
					ba := Bnr_Bone_Anim{bone = bone, kind = ptype}
					switch ptype {
					case 5: anim_components(d, ep, co, 10, 6, 16, ba.c[:])
					case 8:
						flags := r32(d, ep)
						for k in 0 ..< 3 { // rotation, translation, scale
							MISSING := [3]u32{16, 8, 32}
							if flags & MISSING[k] != 0 do continue // rotation / translation / scale missing
							p := rptr(d, ep + co + k * 4)
							if p == 0 do continue
							start, end := rf32(d, p), rf32(d, p + 4)
							count := r32(d, p + 12) != 0 ? 1 : int(end - start)
							if count <= 0 || count > 100000 do continue
							ba.start[k] = start
							o := p + 16
							switch k {
							case 0:
								ba.rots = make([]quaternion128, count)
								for i in 0 ..< count do ba.rots[i] = quat(rf32(d, o + i * 20), rf32(d, o + i * 20 + 4), rf32(d, o + i * 20 + 8), rf32(d, o + i * 20 + 12))
							case 1:
								ba.trans = make([][3]f32, count)
								for i in 0 ..< count do ba.trans[i] = rvec3(d, o + i * 16)
							case 2:
								ba.scals = make([][3]f32, count)
								for i in 0 ..< count do ba.scals[i] = rvec3(d, o + i * 16)
							}
						}
					case:
						continue
					}
					append(&mdl.bone_anims, ba)
				case 10: // material
					if !strings.has_prefix(name, "Materials[\"") do continue
					rest := name[len("Materials[\""):]
					q := strings.index(rest, "\"]")
					if q < 0 do continue
					mat := -1
					for mn, i in mat_names do if mn == rest[:q] do mat = i
					if mat < 0 do continue
					prop := rest[q + 2:]
					ma := Bnr_Mat_Anim{mat = mat}
					switch {
					case strings.has_prefix(prop, ".TextureCoordinators["):
						ma.index = int(prop[len(".TextureCoordinators[")] - '0')
						if ma.index < 0 || ma.index > 2 do continue
						switch {
						case strings.has_suffix(prop, ".Scale") && ptype == 3:     ma.what = 0; anim_components(d, ep, co, 2, 0, 2, ma.c[:])
						case strings.has_suffix(prop, ".Rotate") && ptype == 0:    ma.what = 1; anim_components(d, ep, co, 1, 0, 1, ma.c[:])
						case strings.has_suffix(prop, ".Translate") && ptype == 3: ma.what = 2; anim_components(d, ep, co, 2, 0, 2, ma.c[:])
						case: continue
						}
					case strings.has_prefix(prop, ".MaterialColor.") && ptype == 6:
						NAMES :: [11]string{"Emission", "Ambient", "Diffuse", "Specular0", "Specular1", "Constant0", "Constant1", "Constant2", "Constant3", "Constant4", "Constant5"}
						ma.what, ma.index = 3, -1
						for cn, i in NAMES do if prop[len(".MaterialColor."):] == cn do ma.index = i
						if ma.index < 0 do continue
						anim_components(d, ep, co, 4, 0, 4, ma.c[:])
					case:
						continue
					}
					append(&mdl.mat_anims, ma)
				case 11: // visibility
					if ptype != 2 do continue
					va := Bnr_Vis_Anim{node = -1, mesh = -1}
					switch {
					case strings.has_prefix(name, "MeshNodeVisibilities[\""):
						rest := name[len("MeshNodeVisibilities[\""):]
						q := strings.index(rest, "\"]")
						if q < 0 do continue
						for nn, i in node_names do if nn == rest[:q] do va.node = i
					case strings.has_prefix(name, "Meshes["):
						rest := name[len("Meshes["):]
						q := strings.index(rest, "]")
						if q < 0 do continue
						idx := 0
						for ch in rest[:q] do idx = idx * 10 + int(ch - '0')
						va.mesh = idx
					}
					if va.node < 0 && va.mesh < 0 do continue
					p := rptr(d, ep + co)
					if p == 0 do continue
					va.start = rf32(d, p)
					count := int(rf32(d, p + 4) - va.start)
					bits := rptr(d, p + 12)
					if count <= 0 || count > 100000 || bits == 0 do continue
					va.bits = make([]bool, count)
					for i in 0 ..< count do va.bits[i] = r32(d, bits + i / 32 * 4) >> uint(i % 32) & 1 != 0
					append(&mdl.vis_anims, va)
				}
			}
		}
	}
}

@(private = "file")
parse_cgfx :: proc(b: ^Banner, d: []byte) -> bool {
	if len(d) < 0x94 || string(d[:4]) != "CGFX" || string(d[0x14:0x18]) != "DATA" do return false
	rev := r32(d, 8)
	parse_textures(b, d)
	// lights (fragment lights only)
	for e in gfx_dict(d, 0x1C + 6 * 8) {
		lp := e.at
		if lp == 0 || r32(d, lp) != 0x400000A2 || r32(d, lp + 0xB4) == 0 do continue
		col :: proc(d: []byte, o: int) -> [3]f32 { return {f32(d[o]), f32(d[o + 1]), f32(d[o + 2])} / 255 }
		l := Bnr_Light{point = r32(d, lp + 0xB8) != 0}
		l.v = l.point ? rvec3(d, lp + 0x48) : rvec3(d, lp + 0x10C)
		l.amb, l.dif, l.sp0, l.sp1 = col(d, lp + 0xFC), col(d, lp + 0x100), col(d, lp + 0x104), col(d, lp + 0x108)
		if len(b.lights) < 4 do append(&b.lights, l)
	}
	for e in gfx_dict(d, 0x1C) {
		mp := e.at
		if mp == 0 || (r32(d, mp) != 0x40000012 && r32(d, mp) != 0x40000092) do continue
		mdl: Bnr_Model
		// skeleton
		if r32(d, mp) == 0x40000092 {
			if sk := rptr(d, mp + 0xE0); sk != 0 {
				entries := gfx_dict(d, sk + 0x18)
				resize(&mdl.bones, len(entries))
				for be in entries {
					bp := be.at
					i := int(r32(d, bp + 8))
					if bp == 0 || i < 0 || i >= len(mdl.bones) do continue
					mdl.bones[i] = {
						name   = be.name,
						parent = int(i32(r32(d, bp + 0xC))),
						s      = rvec3(d, bp + 0x20),
						r      = rvec3(d, bp + 0x2C),
						t      = rvec3(d, bp + 0x38),
					}
				}
			}
		}
		mat_names := make([dynamic]string, context.temp_allocator)
		for me in gfx_dict(d, mp + 0xBC) {
			append(&mdl.mats, parse_material(b, d, me.at))
			append(&mat_names, me.name)
		}
		shape_map := make([dynamic]int, context.temp_allocator) // file shape index -> mdl.shapes index
		for sp in gfx_list(d, mp + 0xC4) {
			s, ok := parse_shape(d, sp)
			append(&shape_map, ok ? len(mdl.shapes) : -1)
			if ok do append(&mdl.shapes, s)
		}
		node_names := make([dynamic]string, context.temp_allocator)
		for ne in gfx_dict(d, mp + 0xCC) {
			append(&mdl.node_vis, ne.at != 0 && r32(d, ne.at + 4) != 0)
			append(&node_names, ne.name)
		}
		for me in gfx_list(d, mp + 0xB4) {
			if me == 0 do continue
			si, mi := int(r32(d, me + 0x18)), int(r32(d, me + 0x1C))
			if si < 0 || si >= len(shape_map) || shape_map[si] < 0 || mi < 0 || mi >= len(mdl.mats) do continue
			append(&mdl.meshes, Bnr_Mesh{shape_map[si], mi, int(i16(r16(d, me + 0x26))), d[me + 0x24] != 0, d[me + 0x25]})
		}
		parse_anims(d, rev, &mdl, e.name, mat_names[:], node_names[:])
		b.frames = max(b.frames, mdl.frames)
		append(&b.models, mdl)
	}
	return len(b.models) > 0
}

// ---------------------------------------------------------------------------
// Animation + skinning

@(private = "file")
pose_model :: proc(mdl: ^Bnr_Model, frame: f32) {
	for &bn in mdl.bones do bn.use_q = false
	s := make([][3]f32, len(mdl.bones), context.temp_allocator)
	r := make([][3]f32, len(mdl.bones), context.temp_allocator)
	t := make([][3]f32, len(mdl.bones), context.temp_allocator)
	for bn, i in mdl.bones do s[i], r[i], t[i] = bn.s, bn.r, bn.t
	f := mdl.frames > 0 ? math.mod(frame, mdl.frames) : 0
	for &ba in mdl.bone_anims {
		i := ba.bone
		switch ba.kind {
		case 5:
			for k in 0 ..< 3 {
				s[i][k] = curve_eval(ba.c[k], f, s[i][k])
				r[i][k] = curve_eval(ba.c[3 + k], f, r[i][k])
				t[i][k] = curve_eval(ba.c[7 + k], f, t[i][k])
			}
		case 8:
			at :: proc(n: int, f, start: f32) -> (int, int, f32) {
				x := clamp(f - start, 0, f32(n - 1))
				i0 := int(x)
				return i0, min(i0 + 1, n - 1), x - f32(i0)
			}
			if len(ba.rots) > 0 {
				a, c, w := at(len(ba.rots), f, ba.start[0])
				qa, qb := transmute([4]f32)ba.rots[a], transmute([4]f32)ba.rots[c]
				if linalg.dot(qa, qb) < 0 do qb = -qb
				mdl.bones[i].q = transmute(quaternion128)linalg.normalize0(qa * (1 - w) + qb * w)
				mdl.bones[i].use_q = true
			}
			if len(ba.trans) > 0 {
				a, c, w := at(len(ba.trans), f, ba.start[1])
				t[i] = linalg.lerp(ba.trans[a], ba.trans[c], w)
			}
			if len(ba.scals) > 0 {
				a, c, w := at(len(ba.scals), f, ba.start[2])
				s[i] = linalg.lerp(ba.scals[a], ba.scals[c], w)
			}
		}
	}
	// parents come first in a CGFX skeleton; resolve in index order, deeper ones on later passes
	done := make([]bool, len(mdl.bones), context.temp_allocator)
	for _ in 0 ..< 8 {
		for &bn, i in mdl.bones {
			if done[i] do continue
			p := bn.parent
			if p >= 0 && p < len(mdl.bones) && !done[p] do continue
			q := bn.use_q ? bn.q : euler_quat(r[i])
			local := linalg.matrix4_translate_f32(t[i]) * linalg.matrix4_from_quaternion_f32(q) * linalg.matrix4_scale_f32(s[i])
			bn.world = p >= 0 && p < len(mdl.bones) ? mdl.bones[p].world * local : local
			done[i] = true
		}
	}
}

@(private = "file")
model_materials :: proc(mdl: ^Bnr_Model, frame: f32) {
	f := mdl.frames > 0 ? math.mod(frame, mdl.frames) : 0
	for ma in mdl.mat_anims {
		m := &mdl.mats[ma.mat]
		switch ma.what {
		case 0: for k in 0 ..< 2 do m.tc[ma.index].scale[k] = curve_eval(ma.c[k], f, m.tc[ma.index].scale[k])
		case 1: m.tc[ma.index].rot = curve_eval(ma.c[0], f, m.tc[ma.index].rot)
		case 2: for k in 0 ..< 2 do m.tc[ma.index].trans[k] = curve_eval(ma.c[k], f, m.tc[ma.index].trans[k])
		case 3: for k in 0 ..< 4 do m.colors[ma.index][k] = curve_eval(ma.c[k], f, m.colors[ma.index][k])
		}
	}
	for va in mdl.vis_anims {
		i := clamp(int(f - va.start), 0, len(va.bits) - 1)
		if va.node >= 0 && va.node < len(mdl.node_vis) do mdl.node_vis[va.node] = va.bits[i]
		if va.mesh >= 0 && va.mesh < len(mdl.meshes) do mdl.meshes[va.mesh].visible = va.bits[i]
	}
}

// Skins every shape into its mesh arrays; bounds grow by what's visible when `grow`.
@(private = "file")
skin_model :: proc(b: ^Banner, mdl: ^Bnr_Model, upload, grow: bool) {
	mats := make([]matrix[4, 4]f32, len(mdl.bones), context.temp_allocator)
	for bn, i in mdl.bones do mats[i] = bn.world
	smats := make([]matrix[4, 4]f32, len(mdl.bones), context.temp_allocator)
	for bn, i in mdl.bones do smats[i] = bn.world * bn.inv
	visible := make([]bool, len(mdl.shapes), context.temp_allocator)
	for m in mdl.meshes do if mesh_visible(mdl, m) do visible[m.shape] = true
	for &s, si in mdl.shapes {
		for v in 0 ..< s.n {
			p := [4]f32{s.pos[v].x, s.pos[v].y, s.pos[v].z, 1}
			n := [4]f32{s.nrm[v].x, s.nrm[v].y, s.nrm[v].z, 0}
			op, on: [4]f32
			total: f32
			for k in 0 ..< 4 {
				bi := int(s.bones[v][k])
				w := s.weights[v][k]
				if bi < 0 || bi >= len(mats) || w == 0 do continue
				m := s.smooth[v] ? smats[bi] : mats[bi]
				op += (m * p) * w
				on += (m * n) * w
				total += w
			}
			if total == 0 {
				op, on = p, n
			} else if total != 1 {
				op /= total
			}
			s.out_pos[v] = op.xyz
			s.out_nrm[v] = linalg.normalize0(on.xyz)
			if grow && visible[si] {
				b.lo = linalg.min(b.lo, op.xyz)
				b.hi = linalg.max(b.hi, op.xyz)
			}
		}
		if upload && s.vao != 0 {
			rlgl.UpdateVertexBuffer(s.vbo[0], raw_data(s.out_pos), i32(s.n * 12), 0)
			rlgl.UpdateVertexBuffer(s.vbo[1], raw_data(s.out_nrm), i32(s.n * 12), 0)
		}
	}
}

@(private = "file")
mesh_visible :: proc(mdl: ^Bnr_Model, m: Bnr_Mesh) -> bool {
	if !m.visible do return false
	if m.node >= 0 && m.node < len(mdl.node_vis) do return mdl.node_vis[m.node]
	return true
}

// ---------------------------------------------------------------------------
// Shader: TEV combiner + fragment lighting

BNR_VS :: `#version 330
in vec3 vertexPosition;
in vec2 vertexTexCoord;
in vec2 vertexTexCoord2;
in vec3 vertexNormal;
in vec4 vertexColor;
in vec4 vertexTangent;
uniform vec4 uMvp[4]; // columns
out vec3 vPos;
out vec3 vNrm;
out vec4 vCol;
out vec2 vUv0;
out vec2 vUv1;
out vec2 vUv2;
void main() {
	vPos = vertexPosition;
	vNrm = vertexNormal;
	vCol = vertexColor;
	vUv0 = vertexTexCoord;
	vUv1 = vertexTexCoord2;
	vUv2 = vertexTangent.xy;
	gl_Position = mat4(uMvp[0], uMvp[1], uMvp[2], uMvp[3]) * vec4(vertexPosition, 1.0);
}`

BNR_FS :: `#version 330
in vec3 vPos;
in vec3 vNrm;
in vec4 vCol;
in vec2 vUv0;
in vec2 vUv1;
in vec2 vUv2;
out vec4 finalColor;
uniform sampler2D texture0;
uniform sampler2D texture1;
uniform sampler2D texture2;
uniform sampler2D lutTex;  // 256x2: row 0 = D0, D1, Fresnel; row 1 = ReflecR, G, B
uniform vec4 uView[3]; // rotation columns
uniform vec3 uEye;
uniform ivec4 uCoord;      // texture coordinate (0..2) used by units 0..2
uniform ivec4 uTcSrc;      // per coordinate: uv attribute
uniform ivec4 uTcMap;      // per coordinate: 0 uv, 1/2 environment (sphere), 3 projection (uv)
uniform vec4 uTcA[3];      // u' = dot(A.xyz, vec3(u, v, 1))
uniform vec4 uTcB[3];      // v' = dot(B.xyz, vec3(u, v, 1))
uniform ivec4 uTev[6];     // source, operand, combiner, scale registers
uniform vec4 uConst[6];
uniform int uBufMask;
uniform vec4 uBufInit;
uniform int uLit;
uniform vec4 uEmi;
uniform vec4 uAmb;
uniform vec4 uDif;
uniform vec4 uSp0;
uniform vec4 uSp1;
uniform int uLights;
uniform vec4 uLPos[4];     // w = 1: point light position, else direction
uniform vec4 uLAmb[4];
uniform vec4 uLDif[4];
uniform vec4 uLSp0[4];
uniform vec4 uLSp1[4];
uniform ivec4 uLutOn;      // D0, D1, reflection, fresnel
uniform ivec4 uLutIn;      // their inputs
uniform ivec4 uLutAbs;
uniform vec4 uLutScale;
uniform int uClampHi;
uniform int uAlphaTest;    // GPUREG_FRAGOP_ALPHA_TEST
uniform int uOpaque;

float lut(int row, int ch, float x, bool absx) {
	float idx = absx ? clamp(floor(abs(x) * 256.0), 0.0, 255.0) : clamp(floor(x * 128.0), -128.0, 127.0);
	if (idx < 0.0) idx += 256.0;
	vec4 t = texture(lutTex, vec2((idx + 0.5) / 256.0, row == 0 ? 0.25 : 0.75));
	return ch == 0 ? t.r : ch == 1 ? t.g : t.b;
}

float lutInput(int which, vec3 N, vec3 L, vec3 V, vec3 H) {
	if (which == 0) return dot(N, H);
	if (which == 1) return dot(V, H);
	if (which == 2) return dot(N, V);
	if (which == 3) return dot(L, N);
	return 1.0;
}

vec2 texCoord(int c) {
	vec2 uv;
	int m = uTcMap[c];
	if (m == 1 || m == 2) {
		vec3 n = normalize(mat3(uView[0].xyz, uView[1].xyz, uView[2].xyz) * normalize(vNrm));
		uv = n.xy * 0.5 + 0.5;
	} else {
		int s = uTcSrc[c];
		uv = s == 1 ? vUv1 : s == 2 ? vUv2 : vUv0;
	}
	vec3 h = vec3(uv, 1.0);
	return vec2(dot(uTcA[c].xyz, h), dot(uTcB[c].xyz, h));
}

vec4 source(int s, vec4 prim, vec4 sec, vec4 t0, vec4 t1, vec4 t2, vec4 buf, vec4 k, vec4 prev) {
	if (s == 0) return vCol;
	if (s == 1) return prim;
	if (s == 2) return sec;
	if (s == 3) return t0;
	if (s == 4) return t1;
	if (s == 5) return t2;
	if (s == 13) return buf;
	if (s == 14) return k;
	if (s == 15) return prev;
	return vec4(0.0);
}

vec3 opColor(int op, vec4 v) {
	if (op == 1) return 1.0 - v.rgb;
	if (op == 2) return v.aaa;
	if (op == 3) return 1.0 - v.aaa;
	if (op == 4) return v.rrr;
	if (op == 5) return 1.0 - v.rrr;
	if (op == 8) return v.ggg;
	if (op == 9) return 1.0 - v.ggg;
	if (op == 12) return v.bbb;
	if (op == 13) return 1.0 - v.bbb;
	return v.rgb;
}

float opAlpha(int op, vec4 v) {
	if (op == 1) return 1.0 - v.a;
	if (op == 2) return v.r;
	if (op == 3) return 1.0 - v.r;
	if (op == 4) return v.g;
	if (op == 5) return 1.0 - v.g;
	if (op == 6) return v.b;
	if (op == 7) return 1.0 - v.b;
	return v.a;
}

vec3 combine3(int m, vec3 a, vec3 b, vec3 c) {
	if (m == 1) return a * b;
	if (m == 2) return a + b;
	if (m == 3) return a + b - 0.5;
	if (m == 4) return a * c + b * (1.0 - c);
	if (m == 5) return a - b;
	if (m == 6 || m == 7) return vec3(4.0 * dot(a - 0.5, b - 0.5));
	if (m == 8) return a * b + c;
	if (m == 9) return (a + b) * c;
	return a;
}

float combine1(int m, float a, float b, float c) {
	if (m == 1) return a * b;
	if (m == 2) return a + b;
	if (m == 3) return a + b - 0.5;
	if (m == 4) return a * c + b * (1.0 - c);
	if (m == 5) return a - b;
	if (m == 8) return a * b + c;
	if (m == 9) return (a + b) * c;
	return a;
}

void main() {
	vec3 N = normalize(vNrm);
	if (!gl_FrontFacing) N = -N;
	vec3 V = normalize(uEye - vPos);
	vec4 prim = vec4(0.0), sec = vec4(0.0);
	if (uLit != 0) {
		vec3 p = uEmi.rgb, s = vec3(0.0);
		for (int i = 0; i < uLights; i++) {
			vec3 L = uLPos[i].w > 0.5 ? normalize(uLPos[i].xyz - vPos) : normalize(-uLPos[i].xyz);
			vec3 H = normalize(L + V);
			float NL = dot(N, L);
			float d0 = uLutOn.x != 0 ? lut(0, 0, lutInput(uLutIn.x, N, L, V, H), uLutAbs.x != 0) * uLutScale.x : 1.0;
			float d1 = uLutOn.y != 0 ? lut(0, 1, lutInput(uLutIn.y, N, L, V, H), uLutAbs.y != 0) * uLutScale.y : 1.0;
			vec3 refl = vec3(1.0);
			vec3 s1 = uLSp1[i].rgb * uSp1.rgb;
			if (uLutOn.z != 0) {
				float x = lutInput(uLutIn.z, N, L, V, H);
				refl = vec3(lut(1, 0, x, uLutAbs.z != 0), lut(1, 1, x, uLutAbs.z != 0), lut(1, 2, x, uLutAbs.z != 0)) * uLutScale.z;
				s1 = uLSp1[i].rgb;
			}
			float hi = (uClampHi != 0 && NL <= 0.0) ? 0.0 : 1.0;
			p += uLAmb[i].rgb * uAmb.rgb + uLDif[i].rgb * uDif.rgb * max(NL, 0.0);
			s += hi * (uLSp0[i].rgb * uSp0.rgb * d0 + s1 * d1 * refl);
		}
		prim = vec4(clamp(p, 0.0, 1.0), 1.0);
		sec = vec4(clamp(s, 0.0, 1.0), 1.0);
	}
	vec4 t0 = texture(texture0, texCoord(uCoord.x));
	vec4 t1 = texture(texture1, texCoord(uCoord.y));
	vec4 t2 = texture(texture2, texCoord(uCoord.z));
	vec4 prev = vec4(0.0), buf = uBufInit, next = uBufInit;
	for (int i = 0; i < 6; i++) {
		ivec4 t = uTev[i];
		vec4 k = uConst[i];
		vec4 c0 = source(t.x & 15, prim, sec, t0, t1, t2, buf, k, prev);
		vec4 c1 = source((t.x >> 4) & 15, prim, sec, t0, t1, t2, buf, k, prev);
		vec4 c2 = source((t.x >> 8) & 15, prim, sec, t0, t1, t2, buf, k, prev);
		vec4 a0 = source((t.x >> 16) & 15, prim, sec, t0, t1, t2, buf, k, prev);
		vec4 a1 = source((t.x >> 20) & 15, prim, sec, t0, t1, t2, buf, k, prev);
		vec4 a2 = source((t.x >> 24) & 15, prim, sec, t0, t1, t2, buf, k, prev);
		int cm = t.z & 15, am = (t.z >> 16) & 15;
		vec3 rgb = combine3(cm, opColor(t.y & 15, c0), opColor((t.y >> 4) & 15, c1), opColor((t.y >> 8) & 15, c2));
		float a = combine1(am, opAlpha((t.y >> 12) & 7, a0), opAlpha((t.y >> 16) & 7, a1), opAlpha((t.y >> 20) & 7, a2));
		rgb = clamp(rgb * float(1 << (t.w & 3)), 0.0, 1.0);
		a = clamp(a * float(1 << ((t.w >> 16) & 3)), 0.0, 1.0);
		if (cm == 7) a = rgb.r;
		prev = vec4(rgb, a);
		buf = next;
		if (i < 4 && ((uBufMask >> i) & 1) != 0) next.rgb = prev.rgb;
		if (i < 4 && ((uBufMask >> (i + 4)) & 1) != 0) next.a = prev.a;
	}
	if ((uAlphaTest & 1) != 0) {
		int f = (uAlphaTest >> 4) & 7;
		float ref = float((uAlphaTest >> 8) & 255) / 255.0;
		float a = prev.a;
		bool pass = f == 1 || (f == 2 && a == ref) || (f == 3 && a != ref) || (f == 4 && a < ref) ||
			(f == 5 && a <= ref) || (f == 6 && a > ref) || (f == 7 && a >= ref);
		if (!pass) discard;
	}
	if (uOpaque != 0) prev.a = 1.0;
	finalColor = prev;
}`

Bnr_Locs :: struct {
	eye, coord, tc_src, tc_map, tc_a, tc_b, tev, konst, buf_mask, buf_init:  i32,
	lit, emi, amb, dif, sp0, sp1, lights, lpos, lamb, ldif, lsp0, lsp1:      i32,
	lut_on, lut_in, lut_abs, lut_scale, clamp_hi, alpha_test, opaque, lut:  i32,
	mvp, view:                                                              i32,
	tex:                                                                    [3]i32,
}

// A banner some card drew (or asked for) recently; loaded once asked for BNR_LOAD_DELAY.
Bnr_Slot :: struct {
	path:   string, // owned
	b:      ^Banner,
	asked:  f32,    // seconds it has been asked for without a gap
	since:  f32,    // seconds since the last ask
	w, h:   i32,    // size the last draw wanted
	hot:    f32,    // 0..1 eased: focused / hovered (scale up + shine)
	shine:  f32,    // seconds into the shine cycle
}

// Shine sweep over a banner: a soft diagonal light band, only where the model is (premultiplied).
BNR_SHINE_FS :: `#version 330
in vec2 fragTexCoord;
in vec4 fragColor;
uniform sampler2D texture0;
uniform float uPos;    // band centre along the sweep, 0..1 (outside = none)
uniform float uAspect;
uniform float uGain;
out vec4 finalColor;
void main() {
	vec4 c = texture(texture0, fragTexCoord) * fragColor;
	float x = (fragTexCoord.x * uAspect + (1.0 - fragTexCoord.y) * 0.55) / (uAspect + 0.55);
	float band = smoothstep(0.09, 0.0, abs(x - uPos));
	finalColor = c + vec4(vec3(band * uGain * c.a), 0.0);
}`

BNR_LOAD_DELAY :: 0.25
BNR_KEEP :: 1.0 // seconds a banner nobody draws stays loaded

n3ds: struct {
	slots:     [dynamic]Bnr_Slot,
	focus:     string, // ROM of the focused card (owned): its jingle plays
	failed:    map[string]bool, // ROMs whose banner couldn't be read (not retried; keys owned)
	shader:    rl.Shader,
	shader_ok: bool,
	tried:     bool,
	locs:      Bnr_Locs,
	attr:      [6]i32, // BNR_ATTRS locations
	white:     rl.Texture2D,
}

@(private = "file")
shader_init :: proc() -> bool {
	if n3ds.tried do return n3ds.shader_ok
	n3ds.tried = true
	sh := rl.LoadShaderFromMemory(BNR_VS, BNR_FS)
	if !rl.IsShaderValid(sh) || sh.id == rlgl.GetShaderIdDefault() do return false
	n3ds.shader = sh
	loc :: proc(name: cstring) -> i32 { return rl.GetShaderLocation(n3ds.shader, name) }
	l := &n3ds.locs
	l.eye, l.coord, l.tc_src, l.tc_map, l.tc_a, l.tc_b = loc("uEye"), loc("uCoord"), loc("uTcSrc"), loc("uTcMap"), loc("uTcA"), loc("uTcB")
	l.tev, l.konst, l.buf_mask, l.buf_init = loc("uTev"), loc("uConst"), loc("uBufMask"), loc("uBufInit")
	l.lit, l.emi, l.amb, l.dif, l.sp0, l.sp1 = loc("uLit"), loc("uEmi"), loc("uAmb"), loc("uDif"), loc("uSp0"), loc("uSp1")
	l.lights, l.lpos, l.lamb, l.ldif, l.lsp0, l.lsp1 = loc("uLights"), loc("uLPos"), loc("uLAmb"), loc("uLDif"), loc("uLSp0"), loc("uLSp1")
	l.lut_on, l.lut_in, l.lut_abs, l.lut_scale = loc("uLutOn"), loc("uLutIn"), loc("uLutAbs"), loc("uLutScale")
	l.clamp_hi, l.alpha_test, l.opaque, l.lut = loc("uClampHi"), loc("uAlphaTest"), loc("uOpaque"), loc("lutTex")
	l.tex = {loc("texture0"), loc("texture1"), loc("texture2")}
	l.mvp, l.view = loc("uMvp"), loc("uView")
	for name, i in BNR_ATTRS do n3ds.attr[i] = rlgl.GetLocationAttrib(sh.id, name)
	n3ds.white = {id = rlgl.GetTextureIdDefault(), width = 1, height = 1, mipmaps = 1, format = .UNCOMPRESSED_R8G8B8A8}
	n3ds.shader_ok = true
	return true
}

// ---------------------------------------------------------------------------
// Load / render / draw

@(private = "file")
banner_load :: proc(path: string) -> ^Banner {
	f, err := os.open(path)
	if err != nil do return nil
	defer os.close(f)
	r, ok := n3ds_open(f)
	if !ok || r.banner[1] < 0x88 || r.banner[1] > 16 * 1024 * 1024 do return nil
	raw := make([]byte, r.banner[1], context.temp_allocator)
	if n, _ := os.read_at(f, raw, r.banner[0]); n != len(raw) || string(raw[:4]) != "CBMD" do return nil

	b := new(Banner)
	if virtual.arena_init_growing(&b.arena) != nil {
		free(b)
		return nil
	}
	b.path = strings.clone(path)
	b.lo, b.hi = max(f32), min(f32)
	{
		context.allocator = virtual.arena_allocator(&b.arena)
		// common model, then the English regional one (USA, else EUR): usually the game's logo
		ok := false
		if off := int(r32(raw, 0x08)); off > 0 && off < len(raw) {
			if cg, dok := lz11_decompress(raw[off:]); dok do ok = parse_cgfx(b, cg)
		}
		for region in ([2]int{9, 0}) {
			off := int(r32(raw, 0x0C + region * 4))
			if off <= 0 || off >= len(raw) do continue
			if cg, dok := lz11_decompress(raw[off:]); dok && parse_cgfx(b, cg) {
				ok = true
				break
			}
		}
		if !ok {
			banner_free(b)
			return nil
		}
		// bind pose inverses (smooth skinning), then bounds over the whole loop
		for &mdl in b.models {
			pose_model(&mdl, 0)
			for &bn in mdl.bones do bn.inv = linalg.inverse(bn.world)
		}
		steps := b.frames > 0 ? 24 : 1
		for i in 0 ..< steps {
			f := b.frames * f32(i) / f32(steps)
			for &mdl in b.models {
				pose_model(&mdl, f)
				model_materials(&mdl, f)
				skin_model(b, &mdl, false, true)
			}
		}
		if b.lo.x > b.hi.x do b.lo, b.hi = {-1, -1, -1}, {1, 1, 1}
	}
	// GPU side (raylib allocations, freed by UnloadMesh / UnloadTexture)
	for &mdl in b.models {
		for &s in mdl.shapes do shape_upload(&s)
		for &m in mdl.mats {
			px := make([]u8, 256 * 2 * 4, context.temp_allocator)
			for i in 0 ..< 256 {
				vals := [6]f32{m.luts[3].table[i], m.luts[4].table[i], m.luts[5].table[i], m.luts[0].table[i], m.luts[1].table[i], m.luts[2].table[i]}
				for k in 0 ..< 3 {
					px[i * 4 + k] = u8(clamp(vals[k], 0, 1) * 255)
					px[(256 + i) * 4 + k] = u8(clamp(vals[3 + k], 0, 1) * 255)
				}
				px[i * 4 + 3], px[(256 + i) * 4 + 3] = 255, 255
			}
			img := rl.Image{data = raw_data(px), width = 256, height = 2, mipmaps = 1, format = .UNCOMPRESSED_R8G8B8A8}
			m.lut_tex = rl.LoadTextureFromImage(img)
		}
	}
	if off := int(r32(raw, 0x84)); off > 0 && off < len(raw) {
		if wave, wok := bcwav_decode(raw[off:]); wok {
			b.jingle = rl.LoadSoundFromWave(wave)
			b.has_jingle = b.jingle.frameCount > 0
			rl.UnloadWave(wave)
		}
	}
	b.jingle_wait = 0.35
	return b
}

@(private = "file")
banner_free :: proc(b: ^Banner) {
	if b == nil do return
	if b.has_jingle {
		rl.StopSound(b.jingle)
		rl.UnloadSound(b.jingle)
	}
	for t in b.textures do rl.UnloadTexture(t.tex)
	for &mdl in b.models {
		for &s in mdl.shapes do shape_unload(&s)
		for m in mdl.mats do if m.lut_tex.id != 0 do rl.UnloadTexture(m.lut_tex)
	}
	if b.rt.id != 0 do rl.UnloadRenderTexture(b.rt)
	delete(b.path)
	virtual.arena_destroy(&b.arena)
	free(b)
}

@(private = "file")
rgba :: proc(v: u32) -> [4]f32 {
	return {f32(v & 0xFF), f32(v >> 8 & 0xFF), f32(v >> 16 & 0xFF), f32(v >> 24)} / 255
}

// GL blend factor for a PICA one
@(private = "file")
gl_factor :: proc(f: u32) -> i32 {
	FACTORS :: [15]i32{0, 1, 0x0300, 0x0301, 0x0306, 0x0307, 0x0302, 0x0303, 0x0304, 0x0305, 0x8001, 0x8002, 0x8003, 0x8004, 0x0308}
	t := FACTORS
	return f < 15 ? t[f] : 1
}

@(private = "file")
gl_equation :: proc(e: u32) -> i32 {
	EQ :: [5]i32{0x8006, 0x800A, 0x800B, 0x8007, 0x8008}
	t := EQ
	return e < 5 ? t[e] : 0x8006
}

@(private = "file")
draw_mesh_bnr :: proc(b: ^Banner, mdl: ^Bnr_Model, mesh: Bnr_Mesh, eye: [3]f32, mvp, view: ^[4][4]f32) {
	s := &mdl.shapes[mesh.shape]
	m := &mdl.mats[mesh.mat]
	if s.vao == 0 do return
	sh := n3ds.shader
	l := &n3ds.locs
	set_i :: proc(loc: i32, v: i32) { v := v; rl.SetShaderValue(n3ds.shader, loc, &v, .INT) }
	set_v4 :: proc(loc: i32, v: [4]f32) { v := v; rl.SetShaderValue(n3ds.shader, loc, &v, .VEC4) }
	set_iv4 :: proc(loc: i32, v: [4]i32) { v := v; rl.SetShaderValue(n3ds.shader, loc, &v, .IVEC4) }

	// textures: units 0..2, LUTs on 3 (wrap set first: rlgl.TextureParameters rebinds the active unit)
	texs := [3]rl.Texture2D{n3ds.white, n3ds.white, n3ds.white}
	for k in 0 ..< 3 {
		if m.tex[k] >= 0 && m.tex[k] < len(b.textures) {
			tex := b.textures[m.tex[k]].tex
			texs[k] = tex
			p := m.tex_param[k]
			wrap :: proc(w: u32) -> rl.TextureWrap {
				switch w {
				case 0, 1: return .CLAMP
				case 3: return .MIRROR_REPEAT
				}
				return .REPEAT
			}
			wu, wv := wrap(p >> 12 & 3), wrap(p >> 8 & 3)
			rlgl.TextureParameters(tex.id, rlgl.TEXTURE_WRAP_S, wu == .CLAMP ? rlgl.TEXTURE_WRAP_CLAMP : wu == .MIRROR_REPEAT ? rlgl.TEXTURE_WRAP_MIRROR_REPEAT : rlgl.TEXTURE_WRAP_REPEAT)
			rlgl.TextureParameters(tex.id, rlgl.TEXTURE_WRAP_T, wv == .CLAMP ? rlgl.TEXTURE_WRAP_CLAMP : wv == .MIRROR_REPEAT ? rlgl.TEXTURE_WRAP_MIRROR_REPEAT : rlgl.TEXTURE_WRAP_REPEAT)
		}
	}
	for t, k in texs {
		rlgl.ActiveTextureSlot(i32(k))
		rlgl.EnableTexture(t.id)
	}
	rlgl.ActiveTextureSlot(3)
	rlgl.EnableTexture(m.lut_tex.id != 0 ? m.lut_tex.id : n3ds.white.id)
	rlgl.ActiveTextureSlot(0)
	rlgl.EnableShader(sh.id)
	rl.SetShaderValueV(sh, l.mvp, mvp, .VEC4, 4)
	rl.SetShaderValueV(sh, l.view, view, .VEC4, 3)
	for k in 0 ..< 3 do set_i(l.tex[k], i32(k))
	set_i(l.lut, 3)

	// texture coordinates: unit 2 takes coordinate 1 in configs 0110 / 0111 / 0112
	set_iv4(l.coord, {0, 1, m.tex_cfg >= 1 && m.tex_cfg <= 3 ? 1 : 2, 0})
	set_iv4(l.tc_src, {m.tc[0].src, m.tc[1].src, m.tc[2].src, 0})
	set_iv4(l.tc_map, {m.tc[0].mapping, m.tc[1].mapping, m.tc[2].mapping, 0})
	ta, tb: [3][4]f32
	for k in 0 ..< 3 {
		tc := m.tc[k]
		sx, sy := tc.scale[0], tc.scale[1]
		tx, ty := tc.trans[0], tc.trans[1]
		ca, sa := math.cos(tc.rot), math.sin(tc.rot)
		m41, m42: f32
		switch tc.xform {
		case 1: // SoftImage
			m41, m42 = sx * (-ca * tx - sa * ty), sy * (sa * tx - ca * ty)
		case 2: // 3ds Max
			m41 = sx * ca * (-tx - 0.5) - sx * sa * (ty - 0.5) + 0.5
			m42 = sy * sa * (-tx - 0.5) + sy * ca * (ty - 0.5) + 0.5
		case: // Maya
			m41 = sx * ((0.5 * sa - 0.5 * ca) + 0.5 - tx)
			m42 = sy * ((0.5 * -sa - 0.5 * ca) + 0.5 - ty)
		}
		ta[k] = {sx * ca, sx * -sa, m41, 0}
		tb[k] = {sy * sa, sy * ca, m42, 0}
	}
	rl.SetShaderValueV(sh, l.tc_a, &ta, .VEC4, 3)
	rl.SetShaderValueV(sh, l.tc_b, &tb, .VEC4, 3)

	// combiner
	tev: [6][4]i32
	konst: [6][4]f32
	for t, i in m.tev {
		tev[i] = {i32(t.src), i32(t.op), i32(t.comb), i32(t.scale)}
		konst[i] = t.k <= 10 ? (t.k <= 5 ? m.colors[5 + t.k] : m.colors[t.k - 6]) : rgba(t.color)
	}
	rl.SetShaderValueV(sh, l.tev, &tev, .IVEC4, 6)
	rl.SetShaderValueV(sh, l.konst, &konst, .VEC4, 6)
	set_i(l.buf_mask, i32(m.buf_mask))
	set_v4(l.buf_init, rgba(m.buf_color))

	// lighting
	lit := m.flags & 1 != 0 && len(b.lights) > 0
	set_i(l.lit, lit ? 1 : 0)
	set_v4(l.emi, m.colors[0])
	set_v4(l.amb, m.colors[1])
	set_v4(l.dif, m.colors[2])
	set_v4(l.sp0, m.colors[3])
	set_v4(l.sp1, m.colors[4])
	lpos, lamb, ldif, lsp0, lsp1: [4][4]f32
	for lt, i in b.lights {
		lpos[i] = {lt.v.x, lt.v.y, lt.v.z, lt.point ? 1 : 0}
		lamb[i] = {lt.amb.r, lt.amb.g, lt.amb.b, 1}
		ldif[i] = {lt.dif.r, lt.dif.g, lt.dif.b, 1}
		lsp0[i] = {lt.sp0.r, lt.sp0.g, lt.sp0.b, 1}
		lsp1[i] = {lt.sp1.r, lt.sp1.g, lt.sp1.b, 1}
	}
	set_i(l.lights, i32(len(b.lights)))
	rl.SetShaderValueV(sh, l.lpos, &lpos, .VEC4, 4)
	rl.SetShaderValueV(sh, l.lamb, &lamb, .VEC4, 4)
	rl.SetShaderValueV(sh, l.ldif, &ldif, .VEC4, 4)
	rl.SetShaderValueV(sh, l.lsp0, &lsp0, .VEC4, 4)
	rl.SetShaderValueV(sh, l.lsp1, &lsp1, .VEC4, 4)
	ff := m.frag_flags
	set_iv4(l.lut_on, {i32(m.luts[3].on && ff & 2 != 0), i32(m.luts[4].on && ff & 4 != 0), i32(m.luts[0].on && ff & 16 != 0), 0})
	set_iv4(l.lut_in, {m.luts[3].input, m.luts[4].input, m.luts[0].input, 0})
	set_iv4(l.lut_abs, {i32(m.luts[3].abs), i32(m.luts[4].abs), i32(m.luts[0].abs), 0})
	set_v4(l.lut_scale, {m.luts[3].scale, m.luts[4].scale, m.luts[0].scale, 1})
	set_i(l.clamp_hi, i32(ff & 1))
	set_i(l.alpha_test, i32(m.alpha_test))
	set_i(l.opaque, m.kind == 0 ? 1 : 0)
	e := eye
	rl.SetShaderValue(sh, l.eye, &e, .VEC3)

	// fragment operations: blending (alpha kept as coverage for the premultiplied render texture)
	bf := m.blend
	if m.kind == 0 {
		rlgl.SetBlendFactorsSeparate(1, 0, 1, 0x0303, 0x8006, 0x8006)
	} else {
		rlgl.SetBlendFactorsSeparate(gl_factor(bf >> 16 & 15), gl_factor(bf >> 20 & 15), 1, 0x0303, gl_equation(bf & 7), 0x8006)
	}
	rlgl.SetBlendMode(i32(rl.BlendMode.CUSTOM_SEPARATE))
	if m.depth & 1 != 0 do rlgl.EnableDepthTest()
	else do rlgl.DisableDepthTest()
	if m.depth & 2 != 0 do rlgl.EnableDepthMask()
	else do rlgl.DisableDepthMask()
	switch m.cull {
	case 0:
		rlgl.EnableBackfaceCulling()
		rlgl.SetCullFace(.FRONT)
	case 1:
		rlgl.EnableBackfaceCulling()
		rlgl.SetCullFace(.BACK)
	case:
		rlgl.DisableBackfaceCulling()
	}
	rlgl.EnableShader(sh.id)
	if rlgl.EnableVertexArray(s.vao) {
		rlgl.DrawVertexArrayElements(0, i32(len(s.idx)), nil)
		rlgl.DisableVertexArray()
	}
	rlgl.DisableShader()
}

@(private = "file")
banner_render :: proc(b: ^Banner, w, h: i32) {
	if b.rt.id == 0 || b.rt_w != w || b.rt_h != h {
		if b.rt.id != 0 do rl.UnloadRenderTexture(b.rt)
		b.rt = rl.LoadRenderTexture(w, h)
		b.rt_w, b.rt_h = w, h
		rl.SetTextureFilter(b.rt.texture, .BILINEAR)
	}
	for &mdl in b.models {
		pose_model(&mdl, b.frame)
		model_materials(&mdl, b.frame)
		skin_model(b, &mdl, true, false)
	}
	// camera: fitted to the bounds over the whole animation, looking down -Z
	center := (b.lo + b.hi) * 0.5
	ext := (b.hi - b.lo) * 0.5
	fovy: f32 = 30
	tanh := math.tan(math.to_radians(fovy) * 0.5)
	aspect := f32(w) / f32(h)
	dist := max(ext.y / tanh, ext.x / (tanh * aspect)) * 1.06 + ext.z
	dist = max(dist, 0.1)
	eye := center + {0, 0, dist}
	radius := linalg.length(ext)
	near := max(dist - radius * 1.2, dist * 0.02)
	proj := linalg.matrix4_perspective_f32(math.to_radians(fovy), aspect, near, dist + radius * 1.2 + 1)
	view := linalg.matrix4_look_at_f32(eye, center, {0, 1, 0})
	columns :: proc(m: matrix[4, 4]f32) -> (c: [4][4]f32) {
		for col in 0 ..< 4 do for row in 0 ..< 4 do c[col][row] = m[row, col]
		return
	}
	mvp, view_cols := columns(proj * view), columns(view)
	rl.BeginTextureMode(b.rt)
	rl.ClearBackground({0, 0, 0, 0})
	rlgl.DrawRenderBatchActive()
	// opaque first, then translucent / subtractive / additive, each by render priority
	for kind in u32(0) ..< 4 {
		for &mdl in b.models {
			for prio := 0; prio < 256; prio += 1 {
				any_left := false
				for m in mdl.meshes {
					if int(m.prio) > prio do any_left = true
					if int(m.prio) != prio || !mesh_visible(&mdl, m) do continue
					mk := min(mdl.mats[m.mat].kind, 3)
					if mk != kind do continue
					draw_mesh_bnr(b, &mdl, m, eye, &mvp, &view_cols)
				}
				if !any_left do break
			}
		}
	}
	rlgl.SetBlendMode(i32(rl.BlendMode.ALPHA))
	rlgl.EnableDepthMask()
	rlgl.DisableDepthTest()
	rlgl.EnableBackfaceCulling()
	rlgl.SetCullFace(.BACK)
	for k in 0 ..< 4 {
		rlgl.ActiveTextureSlot(i32(k))
		rlgl.DisableTexture()
	}
	rlgl.ActiveTextureSlot(0)
	rl.EndTextureMode()
	b.rendered = true
}

n3ds_unload :: proc() {
	for &sl in n3ds.slots {
		banner_free(sl.b)
		delete(sl.path)
	}
	clear(&n3ds.slots)
}

n3ds_jingle_playing :: proc() -> bool {
	for sl in n3ds.slots do if sl.b != nil && sl.b.has_jingle && rl.IsSoundPlaying(sl.b.jingle) do return true
	return false
}

// The focused 3DS ROM (temp), "" = none.
@(private = "file")
n3ds_focused :: proc() -> string {
	g: ^Game
	#partial switch app.screen {
	case .Main:
		if len(app.drive_games) > 0 do g = &app.drive_games[clamp(app.selected_drive, 0, len(app.drive_games) - 1)]
	case .Library:
		if len(app.library_games) > 0 do g = &app.library_games[clamp(app.selected_lib, 0, len(app.library_games) - 1)]
	}
	if g == nil || g.platform != .N3DS || g.rom_path == "" do return ""
	return g.rom_path
}

@(private = "file")
slot_of :: proc(path: string) -> ^Bnr_Slot {
	for &sl in n3ds.slots do if sl.path == path do return &sl
	return nil
}

// Menu scene, before drawing: loads the banners cards asked for (one per frame, the focused one
// first), drops the ones nobody drew for a while, renders the rest, plays the focused one's
// jingle. Drawing happens later through n3ds_banner_draw (render textures can't nest in a frame).
n3ds_update :: proc() {
	dt := rl.GetFrameTime()
	focus := n3ds_focused()
	if focus != n3ds.focus {
		delete(n3ds.focus)
		n3ds.focus = strings.clone(focus)
		for sl in n3ds.slots do if sl.b != nil && sl.b.has_jingle {
			rl.StopSound(sl.b.jingle)
			sl.b.jingle_wait = 0.35 // plays again when it gets the focus back
		}
	}
	for i := len(n3ds.slots) - 1; i >= 0; i -= 1 {
		sl := &n3ds.slots[i]
		sl.since += dt
		if sl.since > BNR_KEEP {
			banner_free(sl.b)
			delete(sl.path)
			ordered_remove(&n3ds.slots, i)
		}
	}
	// load: the focused card first, then whichever has waited longest
	pick: ^Bnr_Slot
	for &sl in n3ds.slots {
		if sl.b != nil || sl.asked < BNR_LOAD_DELAY || sl.since > 0.5 do continue
		if sl.path == focus { pick = &sl; break }
		if pick == nil || sl.asked > pick.asked do pick = &sl
	}
	if pick != nil && shader_init() {
		pick.b = banner_load(pick.path)
		if pick.b == nil do n3ds.failed[strings.clone(pick.path)] = true
	}
	for &sl in n3ds.slots {
		b := sl.b
		if b == nil do continue
		if sl.since > 0.5 { // not on screen (a modal, another tab): stay quiet
			if b.has_jingle && rl.IsSoundPlaying(b.jingle) do rl.StopSound(b.jingle)
			continue
		}
		if sl.path == focus && b.has_jingle && b.jingle_wait > 0 {
			b.jingle_wait -= dt
			if b.jingle_wait <= 0 {
				rl.SetSoundVolume(b.jingle, clamp(app.settings.volume * 1.4, 0.2, 1))
				rl.PlaySound(b.jingle)
			}
		}
		if b.frames > 0 do b.frame = math.mod(b.frame + dt * BNR_FPS, b.frames)
		banner_render(b, clamp(sl.w, 64, 1600), clamp(sl.h, 64, 1000))
	}
}

// 0..1: how far a game's live banner has faded in (0 = not ready).
n3ds_banner_fade :: proc(path: string) -> f32 {
	sl := slot_of(path)
	if sl == nil || sl.b == nil || !sl.b.rendered do return 0
	return sl.b.fade
}

@(private = "file")
vignette_tex: rl.Texture2D

@(private = "file")
shine: struct {
	sh:            rl.Shader,
	tried, ok:     bool,
	pos, asp, gain: i32,
}

// Draws a 3DS game's live banner into r (its card / the detail panel); false when it
// isn't ready (the caller's art stays). vignette < 0: a solid rounded backdrop; else a soft radial
// shade of that strength (0 = none), the banner floating free over the wallpaper.
n3ds_banner_draw :: proc(path: string, r: rl.Rectangle, alpha: f32 = 1, vignette: f32 = -1, hot := false) -> bool {
	if path == "" || n3ds.failed[path] do return false
	sl := slot_of(path)
	if sl == nil {
		append(&n3ds.slots, Bnr_Slot{path = strings.clone(path)})
		sl = &n3ds.slots[len(n3ds.slots) - 1]
	}
	if sl.since > 0.5 do sl.asked = 0 // came back on screen: wait again before loading
	sl.asked += rl.GetFrameTime()
	sl.since = 0
	sl.w, sl.h = i32(r.width), i32(r.height)
	dt := rl.GetFrameTime()
	sl.hot = hot ? min(1, sl.hot + dt * 6) : max(0, sl.hot - dt * 5)
	sl.shine = hot ? sl.shine + dt : 0
	b := sl.b
	if b == nil || !b.rendered do return false
	// hot: grows a little around its centre (eased)
	e := sl.hot * sl.hot * (3 - 2 * sl.hot)
	grow := 1 + 0.06 * e
	r := rl.Rectangle{r.x - r.width * (grow - 1) * 0.5, r.y - r.height * (grow - 1) * 0.5, r.width * grow, r.height * grow}
	b.fade = min(1, b.fade + rl.GetFrameTime() * 4)
	a := alpha * b.fade
	if vignette < 0 {
		rl.DrawRectangleRounded(r, roundness(r, RADIUS - 4), 6, fade_color(rl.Color{10, 12, 18, 255}, a))
	} else if vignette > 0 {
		if vignette_tex.id == 0 {
			img := rl.GenImageGradientRadial(256, 256, 0, {0, 0, 0, 255}, {0, 0, 0, 0})
			vignette_tex = rl.LoadTextureFromImage(img)
			rl.UnloadImage(img)
			rl.SetTextureFilter(vignette_tex, .BILINEAR)
		}
		vr := rl.Rectangle{r.x - r.width * 0.12, r.y - r.height * 0.15, r.width * 1.24, r.height * 1.3}
		rl.DrawTexturePro(vignette_tex, {0, 0, 256, 256}, vr, {}, 0, fade_color(rl.WHITE, a * vignette * 0.92))
	}
	tex := b.rt.texture
	if !shine.tried {
		shine.tried = true
		shine.sh = rl.LoadShaderFromMemory(nil, BNR_SHINE_FS)
		shine.ok = rl.IsShaderValid(shine.sh) && shine.sh.id != rlgl.GetShaderIdDefault()
		if shine.ok do shine.pos, shine.asp, shine.gain = rl.GetShaderLocation(shine.sh, "uPos"), rl.GetShaderLocation(shine.sh, "uAspect"), rl.GetShaderLocation(shine.sh, "uGain")
	}
	// one sweep of 0.9 s, then a pause; the first starts right as it gets hot
	CYCLE :: 3.2
	t := math.mod(sl.shine, CYCLE) / 0.9
	use_shine := shine.ok && e > 0.01 && t < 1
	rl.BeginBlendMode(.ALPHA_PREMULTIPLY)
	if use_shine {
		pos := -0.15 + t * 1.3
		asp := r.width / max(r.height, 1)
		gain := 0.55 * e
		rl.SetShaderValue(shine.sh, shine.pos, &pos, .FLOAT)
		rl.SetShaderValue(shine.sh, shine.asp, &asp, .FLOAT)
		rl.SetShaderValue(shine.sh, shine.gain, &gain, .FLOAT)
		rl.BeginShaderMode(shine.sh)
	}
	c := u8(255 * clamp(a, 0, 1))
	rl.DrawTexturePro(tex, {0, 0, f32(tex.width), -f32(tex.height)}, r, {}, 0, {c, c, c, c})
	if use_shine do rl.EndShaderMode()
	rl.EndBlendMode()
	return true
}

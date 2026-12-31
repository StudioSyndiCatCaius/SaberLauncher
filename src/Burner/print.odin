package burner

import "core:c"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strconv"
import "core:strings"
import rl "vendor:raylib"

// Printables. Stickers are rendered at 300 DPI and written to a one-page PDF at true size,
// placed on the label sheet's grid (print at 100% / "Actual size").
//   SSD sticker   = box / cover art on a 2.5" square    (Spartan Industrial S003, 12 per Letter sheet)
//   Flash sticker = game logo on a 1" x 0.5" label     (Spartan Industrial R001, 160 per Letter sheet)
// The sheet geometry lives in APP\burner\stickers.ini (written on first run): the vendors don't
// publish margins, so the defaults are measured guesses; check them with "Test sheet".
//
// 3D-printed cases (SSD / flash drive) and their printable cover + label are stubs for now.

STICKER_DPI :: 300

Sheet_Template :: struct {
	name:            string,
	product:         string,
	label_w, label_h: f32, // inches
	cols, rows:      int,
	left, top:       f32, // first label's top-left corner from the page's
	pitch_x, pitch_y: f32, // label to label
	bleed:           f32, // art drawn this far past each edge (hides small printer offsets)
	page_w, page_h:  f32,
}

sheet_templates := [Sticker_Kind]Sheet_Template {
	.SSD = {
		name = "SSD (box art)",
		product = "Spartan Industrial S003, 2.5\" x 2.5\" square, 12 per sheet",
		label_w = 2.5, label_h = 2.5, cols = 3, rows = 4,
		left = 0.3125, top = 0.3125, pitch_x = 2.6875, pitch_y = 2.625,
		bleed = 0.04, page_w = 8.5, page_h = 11,
	},
	.Flash = {
		name = "Flash drive (logo)",
		product = "Spartan Industrial R001, 1\" x 0.5\", 160 per sheet",
		label_w = 1, label_h = 0.5, cols = 8, rows = 20,
		left = 0.25, top = 0.5, pitch_x = 1, pitch_y = 0.5,
		bleed = 0, page_w = 8.5, page_h = 11,
	},
}

STICKER_KEYS :: [Sticker_Kind]string{.SSD = "ssd", .Flash = "flash"}

load_sticker_templates :: proc() {
	path := data_path("stickers.ini")
	secs, ok := ini_load(path)
	if !ok {
		save_sticker_templates()
		return
	}
	keys := STICKER_KEYS
	for kind in Sticker_Kind {
		sec := ini_find(secs, keys[kind])
		if sec == nil do continue
		t := &sheet_templates[kind]
		num :: proc(sec: ^Ini_Section, k: string, v: ^f32) {
			if s := ini_get(sec, k); s != "" {
				if f, ok := strconv.parse_f32(s); ok do v^ = f
			}
		}
		inum :: proc(sec: ^Ini_Section, k: string, v: ^int) {
			if s := ini_get(sec, k); s != "" {
				if n, ok := strconv.parse_int(s); ok && n > 0 do v^ = n
			}
		}
		if p := ini_get(sec, "product"); p != "" do t.product = strings.clone(p)
		num(sec, "label_w", &t.label_w)
		num(sec, "label_h", &t.label_h)
		inum(sec, "cols", &t.cols)
		inum(sec, "rows", &t.rows)
		num(sec, "left", &t.left)
		num(sec, "top", &t.top)
		num(sec, "pitch_x", &t.pitch_x)
		num(sec, "pitch_y", &t.pitch_y)
		num(sec, "bleed", &t.bleed)
		num(sec, "page_w", &t.page_w)
		num(sec, "page_h", &t.page_h)
	}
}

save_sticker_templates :: proc() {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "; Label sheet geometry in inches. Print \"Test sheet\" on plain paper and hold it\n")
	strings.write_string(&sb, "; against a label sheet to check; left/top = first label's corner, pitch = label to label.\n\n")
	keys := STICKER_KEYS
	for kind in Sticker_Kind {
		t := sheet_templates[kind]
		fmt.sbprintf(&sb, "[%s]\nproduct=%s\nlabel_w=%v\nlabel_h=%v\ncols=%d\nrows=%d\nleft=%v\ntop=%v\npitch_x=%v\npitch_y=%v\nbleed=%v\npage_w=%v\npage_h=%v\n\n",
			keys[kind], t.product, t.label_w, t.label_h, t.cols, t.rows, t.left, t.top, t.pitch_x, t.pitch_y, t.bleed, t.page_w, t.page_h)
	}
	make_dirs(data_dir)
	write_file(data_path("stickers.ini"), transmute([]u8)strings.to_string(sb))
}

// ======== rendering ========

// What a sticker is made from; also the preview's cache key.
sticker_signature :: proc(m: ^My_Game, c: ^Burn_Config) -> string {
	return fmt.tprintf("%v|%v|%v|%v|%s|%s|%s", c.sticker, c.sticker_fill, c.sticker_dark, c.sticker_title, cfg_path(m, &c.cover), cfg_path(m, &c.logo), my_title(m))
}

// The sticker at dpi, bleed included (heap image; caller unloads).
render_sticker :: proc(m: ^My_Game, c: ^Burn_Config, dpi: f32 = STICKER_DPI) -> rl.Image {
	t := sheet_templates[c.sticker]
	w := i32((t.label_w + 2 * t.bleed) * dpi + 0.5)
	h := i32((t.label_h + 2 * t.bleed) * dpi + 0.5)
	bg := c.sticker_dark ? rl.Color{12, 12, 14, 255} : rl.WHITE
	fg := c.sticker_dark ? rl.WHITE : rl.Color{20, 20, 24, 255}
	img := rl.GenImageColor(w, h, bg)
	inner := rl.Rectangle{t.bleed * dpi, t.bleed * dpi, t.label_w * dpi, t.label_h * dpi}

	art_path := ""
	pad: f32 = 0
	fill := c.sticker_fill
	switch c.sticker {
	case .SSD:
		art_path = cfg_path(m, &c.cover)
		if art_path == "" || !os.exists(art_path) {
			art_path = cfg_path(m, &c.logo)
			fill = false
			pad = 0.12
		}
	case .Flash:
		art_path = cfg_path(m, &c.logo)
		fill = false
		pad = 0.06
		if art_path == "" || !os.exists(art_path) do art_path = ""
	}
	drew := false
	if art_path != "" {
		if art, ok := load_image(art_path, 0); ok {
			defer rl.UnloadImage(art)
			aw, ah := f32(art.width), f32(art.height)
			// fill covers the bleed too; fit stays inside the label minus padding
			box := fill ? rl.Rectangle{0, 0, f32(w), f32(h)} : inset(inner, pad * dpi)
			if fill {
				s := max(box.width / aw, box.height / ah)
				sw, sh := box.width / s, box.height / s
				image_draw_part(&img, art, {(aw - sw) / 2, (ah - sh) / 2, sw, sh}, box)
			} else {
				s := min(box.width / aw, box.height / ah)
				dw, dh := aw * s, ah * s
				image_draw_part(&img, art, {0, 0, aw, ah}, {box.x + (box.width - dw) / 2, box.y + (box.height - dh) / 2, dw, dh})
			}
			drew = true
		}
	}
	if !drew && c.sticker_title {
		title := my_title(m)
		size := inner.height * 0.42
		f := get_font(size, true)
		tw := rl.MeasureTextEx(f, cs(title), size, 0).x
		maxw := inner.width * 0.9
		if tw > maxw {
			size *= maxw / tw
			f = get_font(size, true)
			tw = rl.MeasureTextEx(f, cs(title), size, 0).x
		}
		rl.ImageDrawTextEx(&img, f, cs(title), {inner.x + (inner.width - tw) / 2, inner.y + (inner.height - size) / 2}, size, 0, fg)
	}
	return img
}

// ======== PDF ========

Pdf_Slot :: struct {
	col, row: int,
}

// One Letter page: the image on each slot (or label outlines when img.data == nil).
write_sheet_pdf :: proc(path: string, img: rl.Image, t: Sheet_Template, slots: []Pdf_Slot) -> bool {
	PT :: 72
	content := strings.builder_make(context.temp_allocator)
	for s in slots {
		x := (t.left + f32(s.col) * t.pitch_x - t.bleed) * PT
		y_top := (t.top + f32(s.row) * t.pitch_y - t.bleed) * PT
		w := (t.label_w + 2 * t.bleed) * PT
		h := (t.label_h + 2 * t.bleed) * PT
		y := t.page_h * PT - y_top - h
		if img.data != nil {
			fmt.sbprintf(&content, "q %.3f 0 0 %.3f %.3f %.3f cm /Im0 Do Q\n", w, h, x, y)
		} else {
			fmt.sbprintf(&content, "0.5 w %.3f %.3f %.3f %.3f re S\n", x, y, w, h)
		}
	}

	// image as RGB, Flate-compressed (raylib's deflate + a zlib wrapper)
	pixels: []u8
	defer delete(pixels)
	if img.data != nil {
		cp := rl.ImageCopy(img)
		rl.ImageFormat(&cp, .UNCOMPRESSED_R8G8B8)
		raw := ([^]u8)(cp.data)[:cp.width * cp.height * 3]
		pixels = zlib_compress(raw)
		rl.UnloadImage(cp)
	}

	out: [dynamic]u8
	defer delete(out)
	offsets: [dynamic]int
	defer delete(offsets)
	w :: proc(out: ^[dynamic]u8, s: string) {append(out, ..transmute([]u8)s)}
	obj :: proc(out: ^[dynamic]u8, offsets: ^[dynamic]int) {append(offsets, len(out))}

	w(&out, "%PDF-1.4\n%\xE2\xE3\xCF\xD3\n")
	obj(&out, &offsets)
	w(&out, "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n")
	obj(&out, &offsets)
	w(&out, "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n")
	obj(&out, &offsets)
	res := img.data != nil ? "/Resources << /XObject << /Im0 5 0 R >> >>" : "/Resources << >>"
	w(&out, fmt.tprintf("3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 %.2f %.2f] %s /Contents 4 0 R >> endobj\n", t.page_w * PT, t.page_h * PT, res))
	obj(&out, &offsets)
	cstr := strings.to_string(content)
	w(&out, fmt.tprintf("4 0 obj << /Length %d >> stream\n", len(cstr)))
	w(&out, cstr)
	w(&out, "\nendstream endobj\n")
	if img.data != nil {
		obj(&out, &offsets)
		w(&out, fmt.tprintf("5 0 obj << /Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /Length %d >> stream\n", img.width, img.height, len(pixels)))
		append(&out, ..pixels)
		w(&out, "\nendstream endobj\n")
	}
	xref := len(out)
	w(&out, fmt.tprintf("xref\n0 %d\n0000000000 65535 f \n", len(offsets) + 1))
	for o in offsets do w(&out, fmt.tprintf("%010d 00000 n \n", o))
	w(&out, fmt.tprintf("trailer << /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", len(offsets) + 1, xref))
	make_dirs(data_path("print"))
	return write_file(path, out[:])
}

// zlib stream (RFC 1950) around raylib's raw DEFLATE.
zlib_compress :: proc(data: []u8) -> []u8 {
	n: c.int
	comp := rl.CompressData(raw_data(data), c.int(len(data)), &n)
	if comp == nil do return nil
	defer rl.MemFree(comp)
	out := make([]u8, int(n) + 6)
	out[0], out[1] = 0x78, 0x9C
	copy(out[2:], comp[:n])
	a := hash.adler32(data)
	out[len(out) - 4] = u8(a >> 24)
	out[len(out) - 3] = u8(a >> 16)
	out[len(out) - 2] = u8(a >> 8)
	out[len(out) - 1] = u8(a)
	return out
}

// Slots start..start+copies-1 in reading order (start is 0-based; skips used labels on a sheet).
sheet_slots :: proc(t: Sheet_Template, start, copies: int) -> []Pdf_Slot {
	out: [dynamic]Pdf_Slot
	out.allocator = context.temp_allocator
	total := t.cols * t.rows
	for i in start ..< min(start + copies, total) do append(&out, Pdf_Slot{i % t.cols, i / t.cols})
	return out[:]
}

print_file_name :: proc(m: ^My_Game, c: ^Burn_Config, what: string) -> string {
	return data_path("print", fmt.tprintf("%s - %s - %s.pdf", sanitize_name(my_title(m)), sanitize_name(field_str(&c.name)), what))
}

// Writes the sticker sheet and opens it. "" = OK.
print_stickers :: proc(m: ^My_Game, c: ^Burn_Config, start, copies: int) -> string {
	t := sheet_templates[c.sticker]
	img := render_sticker(m, c)
	defer rl.UnloadImage(img)
	path := print_file_name(m, c, c.sticker == .SSD ? "SSD sticker" : "Flash sticker")
	if !write_sheet_pdf(path, img, t, sheet_slots(t, start, copies)) do return fmt.tprintf("Could not write %s", path)
	shell_open(path)
	return ""
}

// Outlines of every label: print on plain paper to check the template against a sheet.
print_test_sheet :: proc(kind: Sticker_Kind) -> string {
	t := sheet_templates[kind]
	t.bleed = 0
	path := data_path("print", fmt.tprintf("Test sheet - %s.pdf", kind == .SSD ? "SSD" : "Flash"))
	if !write_sheet_pdf(path, {}, t, sheet_slots(t, 0, t.cols * t.rows)) do return fmt.tprintf("Could not write %s", path)
	shell_open(path)
	return ""
}

save_sticker_png :: proc(m: ^My_Game, c: ^Burn_Config) -> string {
	img := render_sticker(m, c)
	defer rl.UnloadImage(img)
	make_dirs(data_path("print"))
	path := data_path("print", fmt.tprintf("%s - %s - sticker.png", sanitize_name(my_title(m)), sanitize_name(field_str(&c.name))))
	if !rl.ExportImage(img, cs(path)) do return "Could not save the PNG"
	shell_open(path)
	return ""
}

// ======== 3D-printed cases (stubs) ========

CASE_NAMES := [Case_Kind]string{.SSD = "SSD case", .Flash = "Flash drive case"}

// TODO: STL of the case body sized for the drive (reference model: res/3d/FlasherDriveReference.glb).
export_case_stl :: proc(m: ^My_Game, c: ^Burn_Config) -> string {
	return "3D case export isn't implemented yet"
}

// TODO: printable insert / cover art for the case.
print_case_cover :: proc(m: ^My_Game, c: ^Burn_Config) -> string {
	return "Case cover printing isn't implemented yet"
}

// TODO: printable spine / top label for the case.
print_case_label :: proc(m: ^My_Game, c: ^Burn_Config) -> string {
	return "Case label printing isn't implemented yet"
}

// Draws a part of src into dst. raylib 6.2 (newer Odin) renamed ImageDraw to ImageDrawImagePro.
image_draw_part :: proc(dst: ^rl.Image, src: rl.Image, from, to: rl.Rectangle) {
	when rl.VERSION_MAJOR > 6 || rl.VERSION_MINOR >= 2 {
		rl.ImageDrawImagePro(dst, src, from, to, {}, 0, rl.WHITE)
	} else {
		rl.ImageDraw(dst, src, from, to, rl.WHITE)
	}
}

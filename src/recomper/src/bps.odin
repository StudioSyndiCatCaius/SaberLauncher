// BPS patch apply (source = the user's ROM). Used by game packs to rebuild ROM-derived files.
package saber_recomp

import "core:hash"

bps_apply :: proc(src, patch: []u8, allocator := context.allocator) -> (out: []u8, err: string) {
	if len(patch) < 4 + 12 || string(patch[:4]) != "BPS1" do return nil, "not a BPS patch"
	end := len(patch) - 12
	p := 4
	num :: proc(patch: []u8, p: ^int, end: int) -> (int, bool) {
		data, shift := 0, 1
		for {
			if p^ >= end do return 0, false
			x := int(patch[p^]); p^ += 1
			data += (x & 0x7F) * shift
			if x & 0x80 != 0 do return data, true
			shift <<= 7
			data += shift
		}
	}
	le32 :: proc(b: []u8) -> u32 {return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24}

	src_size, ok1 := num(patch, &p, end)
	tgt_size, ok2 := num(patch, &p, end)
	meta, ok3 := num(patch, &p, end)
	if !ok1 || !ok2 || !ok3 do return nil, "truncated BPS header"
	if src_size != len(src) do return nil, "the patch is for a different ROM size"
	if hash.crc32(src) != le32(patch[end:]) do return nil, "the ROM doesn't match the patch (source CRC)"
	if hash.crc32(patch[:len(patch) - 4]) != le32(patch[len(patch) - 4:]) do return nil, "the patch file is damaged"
	p += meta

	out = make([]u8, tgt_size, allocator)
	o, src_rel, tgt_rel := 0, 0, 0
	for p < end {
		v, ok := num(patch, &p, end)
		if !ok do return nil, "truncated BPS action"
		n := (v >> 2) + 1
		if o + n > tgt_size do return nil, "BPS action past the end of the target"
		switch v & 3 {
		case 0: // SourceRead
			if o + n > len(src) do return nil, "BPS SourceRead past the ROM"
			copy(out[o:o + n], src[o:o + n])
		case 1: // TargetRead
			if p + n > end do return nil, "truncated BPS literal"
			copy(out[o:o + n], patch[p:p + n])
			p += n
		case 2, 3: // SourceCopy / TargetCopy
			d, ok4 := num(patch, &p, end)
			if !ok4 do return nil, "truncated BPS offset"
			off := (d & 1 != 0 ? -1 : 1) * (d >> 1)
			if v & 3 == 2 {
				src_rel += off
				if src_rel < 0 || src_rel + n > len(src) do return nil, "BPS SourceCopy out of range"
				copy(out[o:o + n], src[src_rel:src_rel + n])
				src_rel += n
			} else {
				tgt_rel += off
				if tgt_rel < 0 || tgt_rel >= o do return nil, "BPS TargetCopy out of range"
				for i in 0 ..< n do out[o + i] = out[tgt_rel + i] // may overlap: byte by byte
				tgt_rel += n
			}
		}
		o += n
	}
	if o != tgt_size do return nil, "BPS output size mismatch"
	if hash.crc32(out) != le32(patch[end + 4:]) do return nil, "patched file failed its CRC check"
	return out, ""
}

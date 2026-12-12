package flasher

import "core:hash"

// ROM patches applied at flash time: IPS and BPS (beat). Pure functions, tested in patch_test.odin.

// Returns the patched ROM (heap) or an error.
apply_patch :: proc(rom, patch: []u8) -> (out: []u8, err: string) {
	if len(patch) >= 5 && string(patch[:5]) == "PATCH" do return apply_ips(rom, patch)
	if len(patch) >= 4 && string(patch[:4]) == "BPS1" do return apply_bps(rom, patch)
	return nil, "unknown patch format (IPS and BPS are supported)"
}

apply_ips :: proc(rom, patch: []u8) -> (out: []u8, err: string) {
	buf: [dynamic]u8
	append(&buf, ..rom)
	i := 5
	for {
		if i + 3 > len(patch) {
			delete(buf)
			return nil, "IPS patch is truncated"
		}
		if string(patch[i:i + 3]) == "EOF" {
			i += 3
			// optional truncation size
			if i + 3 <= len(patch) {
				size := int(patch[i]) << 16 | int(patch[i + 1]) << 8 | int(patch[i + 2])
				if size < len(buf) do resize(&buf, size)
			}
			return buf[:], ""
		}
		if i + 5 > len(patch) {
			delete(buf)
			return nil, "IPS patch is truncated"
		}
		off := int(patch[i]) << 16 | int(patch[i + 1]) << 8 | int(patch[i + 2])
		size := int(patch[i + 3]) << 8 | int(patch[i + 4])
		i += 5
		if size == 0 {
			// RLE record
			if i + 3 > len(patch) {
				delete(buf)
				return nil, "IPS patch is truncated"
			}
			n := int(patch[i]) << 8 | int(patch[i + 1])
			v := patch[i + 2]
			i += 3
			if off + n > len(buf) do resize(&buf, off + n)
			for k in 0 ..< n do buf[off + k] = v
		} else {
			if i + size > len(patch) {
				delete(buf)
				return nil, "IPS patch is truncated"
			}
			if off + size > len(buf) do resize(&buf, off + size)
			copy(buf[off:], patch[i:i + size])
			i += size
		}
	}
}

apply_bps :: proc(rom, patch: []u8) -> (out: []u8, err: string) {
	if len(patch) < 4 + 12 do return nil, "BPS patch is truncated"
	le32 :: proc(b: []u8) -> u32 {return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24}
	end := len(patch) - 12
	src_crc := le32(patch[end:])
	dst_crc := le32(patch[end + 4:])
	patch_crc := le32(patch[end + 8:])
	if hash.crc32(patch[:end + 8]) != patch_crc do return nil, "BPS patch is corrupt (checksum)"
	if hash.crc32(rom) != src_crc do return nil, "this BPS patch is for a different ROM (source checksum mismatch)"

	i := 4
	bad := false
	decode :: proc(patch: []u8, i: ^int, end: int, bad: ^bool) -> u64 {
		data: u64 = 0
		shift: u64 = 1
		for {
			if i^ >= end {
				bad^ = true
				return 0
			}
			x := patch[i^]
			i^ += 1
			data += u64(x & 0x7f) * shift
			if x & 0x80 != 0 do break
			shift <<= 7
			data += shift
		}
		return data
	}
	src_size := decode(patch, &i, end, &bad)
	dst_size := decode(patch, &i, end, &bad)
	meta_size := decode(patch, &i, end, &bad)
	if bad || int(src_size) != len(rom) do return nil, "BPS patch doesn't match this ROM's size"
	i += int(meta_size)
	if dst_size > 1 << 31 do return nil, "BPS target is too large"

	dst := make([]u8, int(dst_size))
	o := 0
	src_rel, dst_rel := 0, 0
	for i < end {
		data := decode(patch, &i, end, &bad)
		if bad do break
		cmd := data & 3
		n := int(data >> 2) + 1
		if o + n > len(dst) {
			bad = true
			break
		}
		switch cmd {
		case 0: // SourceRead
			if o + n > len(rom) {
				bad = true
				break
			}
			copy(dst[o:o + n], rom[o:o + n])
			o += n
		case 1: // TargetRead
			if i + n > end {
				bad = true
				break
			}
			copy(dst[o:o + n], patch[i:i + n])
			i += n
			o += n
		case 2: // SourceCopy
			d := decode(patch, &i, end, &bad)
			src_rel += (d & 1 != 0 ? -1 : 1) * int(d >> 1)
			if src_rel < 0 || src_rel + n > len(rom) {
				bad = true
				break
			}
			copy(dst[o:o + n], rom[src_rel:src_rel + n])
			src_rel += n
			o += n
		case 3: // TargetCopy (may overlap: byte by byte)
			d := decode(patch, &i, end, &bad)
			dst_rel += (d & 1 != 0 ? -1 : 1) * int(d >> 1)
			if dst_rel < 0 || dst_rel >= o {
				bad = true
				break
			}
			for _ in 0 ..< n {
				dst[o] = dst[dst_rel]
				o += 1
				dst_rel += 1
			}
		}
		if bad do break
	}
	if bad || o != len(dst) {
		delete(dst)
		return nil, "BPS patch is malformed"
	}
	if hash.crc32(dst) != dst_crc {
		delete(dst)
		return nil, "BPS result failed its checksum"
	}
	return dst, ""
}

package burner

import "core:hash"
import "core:testing"

@(test)
test_ips :: proc(t: ^testing.T) {
	rom := []u8{0, 1, 2, 3, 4, 5}
	// write {9, 9} at 2; RLE 3 x 7 at 6 (grows); EOF
	patch := []u8{'P', 'A', 'T', 'C', 'H', 0, 0, 2, 0, 2, 9, 9, 0, 0, 6, 0, 0, 0, 3, 7, 'E', 'O', 'F'}
	out, err := apply_patch(rom, patch)
	defer delete(out)
	testing.expect_value(t, err, "")
	testing.expect(t, len(out) == 9)
	want := []u8{0, 1, 9, 9, 4, 5, 7, 7, 7}
	for b, i in want do testing.expect_value(t, out[i], b)
}

@(test)
test_bps :: proc(t: ^testing.T) {
	rom := []u8{'A', 'B', 'C', 'D'}
	// target "ABXYAB": SourceRead 2, TargetRead "XY", SourceCopy 2 from 0
	body: [dynamic]u8
	defer delete(body)
	append(&body, 'B', 'P', 'S', '1')
	enc :: proc(b: ^[dynamic]u8, v: u64) {
		v := v
		for {
			x := u8(v & 0x7f)
			v >>= 7
			if v == 0 {
				append(b, 0x80 | x)
				break
			}
			append(b, x)
			v -= 1
		}
	}
	enc(&body, 4) // source size
	enc(&body, 6) // target size
	enc(&body, 0) // metadata
	enc(&body, (2 - 1) << 2 | 0)
	enc(&body, (2 - 1) << 2 | 1)
	append(&body, 'X', 'Y')
	enc(&body, (2 - 1) << 2 | 2)
	enc(&body, 0 << 1) // relative offset +0
	put32 :: proc(b: ^[dynamic]u8, v: u32) {append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))}
	put32(&body, hash.crc32(rom))
	put32(&body, hash.crc32([]u8{'A', 'B', 'X', 'Y', 'A', 'B'}))
	put32(&body, hash.crc32(body[:]))
	out, err := apply_patch(rom, body[:])
	defer delete(out)
	testing.expect_value(t, err, "")
	testing.expect_value(t, string(out), "ABXYAB")
}

@(test)
test_ups :: proc(t: ^testing.T) {
	put32 :: proc(b: ^[dynamic]u8, v: u32) {append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))}
	rom, want := []u8{'A', 'B', 'C', 'D'}, []u8{'A', 'X', 'C', 'D', 'E'}
	body: [dynamic]u8
	defer delete(body)
	append(&body, 'U', 'P', 'S', '1', 0x80 | 4, 0x80 | 5)
	append(&body, 0x80 | 1, 'B' ~ 'X', 0) // skip 1, change one byte, end of the run
	append(&body, 0x80 | 1, 'E', 0) // from 3: skip 1, a byte the ROM didn't have
	put32(&body, hash.crc32(rom))
	put32(&body, hash.crc32(want))
	put32(&body, hash.crc32(body[:]))
	out, err := apply_patch(rom, body[:])
	defer delete(out)
	testing.expect_value(t, err, "")
	testing.expect_value(t, string(out), string(want))
	_, again := apply_patch(want, body[:])
	testing.expect_value(t, again, "this ROM already has the patch")
}

@(test)
test_patch_garbage :: proc(t: ^testing.T) {
	for p in ([]string{"", "UPS1", "BPS1", "PATCH", "UPS1aaaaaaaaaaaaaaaaaaaaaaaa", "BPS1aaaaaaaaaaaaaaaaaaaaaa", "hello"}) {
		out, err := apply_patch({1, 2, 3}, transmute([]u8)p)
		testing.expectf(t, err != "" && out == nil, "%q was accepted", p)
	}
}

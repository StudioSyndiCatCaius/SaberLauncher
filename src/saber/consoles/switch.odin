package consoles

import "core:strconv"

// Nintendo Switch dumps (.nsp / .xci / .nro), played by an external emulator (Eden).

// "[0100ABCD12340000]" in a Switch dump's file name (the usual scene naming): its title ID, the
// game's serial for plugins (temp; "" when absent).
switch_title_id :: proc(name: string) -> string {
	for i := 0; i + 18 <= len(name); i += 1 {
		if name[i] != '[' || name[i + 17] != ']' do continue
		id := name[i + 1:i + 17]
		hex := true
		for c in transmute([]u8)id do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) do hex = false
		if hex do return ascii_upper(id, context.temp_allocator)
	}
	return ""
}

// A Switch title ID that is not a game: updates are the game's ID + 0x800, DLC the game's ID +
// 0x1000 + n, so a game's ID has its low 13 bits clear.
switch_addon_id :: proc(id: string) -> bool {
	if len(id) != 16 do return false
	v, ok := strconv.parse_u64_of_base(id, 16)
	return ok && v & 0x1FFF != 0
}

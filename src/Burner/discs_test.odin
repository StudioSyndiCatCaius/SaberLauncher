package burner

import "core:testing"

@(test)
disc_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for c in ([]struct {
			name: string,
			disc: int,
		} {
			{"Baten Kaitos (USA) (Disc 2).rvz", 2},
			{"Trails_in_The_Sky_SC_Disc1_Undub.iso", 1},
			{"Game (Disk 3 of 4).chd", 3},
			{"Game (CD2).bin", 2},
			{"Game [cd 1].bin", 1},
			{"Resident Evil 2 - Dual Shock Ver. (USA) (DISC 2)", 2},
			{"Compact Disc 3D.iso", 0},
			{"Discworld 2.iso", 0},
			{"Discovery 3 (USA).iso", 0},
			{"Sonic CD 2.iso", 0},
			{"ABCD2.iso", 0},
			{"Game Disc.iso", 0},
			{"", 0},
		}) {
		testing.expectf(t, name_disc(c.name) == c.disc, "%s: %d", c.name, name_disc(c.name))
	}
	testing.expect_value(t, roms_discs({"a (Disc 1).iso", "a (Disc 2).iso"}), Discs{0, 2})
	testing.expect_value(t, roms_discs({"a (Disc 2).iso"}), Discs{2, 0})
	testing.expect_value(t, roms_discs({"a (Track 1).bin", "a (Track 2).bin"}), Discs{})
	testing.expect_value(t, without_disc("Baten Kaitos (Disc 2)"), "Baten Kaitos")
	testing.expect_value(t, without_disc("Baten Kaitos"), "Baten Kaitos")
}

@(test)
disc_titles :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	g := Game{title = "Baten Kaitos", platform = "gc"}
	defer delete(g.roms)
	append(&g.roms, "D:\\x\\Baten Kaitos (USA) (Disc 2).rvz")
	testing.expect_value(t, game_title(&g), "Baten Kaitos (Disc 2)")
	g.title = "Baten Kaitos Disc 2"
	testing.expect_value(t, game_title(&g), "Baten Kaitos Disc 2")
}

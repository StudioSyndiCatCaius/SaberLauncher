-- Where the Saber Recomper finds recomps. Read by the SaberRecomper channel and SaberRecomper.exe.
-- localsource: one local game folder (<platform>/<Game>) each. Its recomps are its subfolders that have a
--   bin/ (<Game>/<recomp>/bin/<pack id>/, built by each fork's make_pack.py), or the game folder itself
--   when it has a bin/.
-- (later: online decomp git repos, one per game)
return {
    localsource = {
        "D:/PROJECTS/VS/odin/SaberCustomRecomps/snes/Super Mario World",
        "D:/PROJECTS/VS/odin/SaberCustomRecomps/n64/Zelda - Ocarina of Time",
        "D:/PROJECTS/VS/odin/SaberCustomRecomps/n64/Zelda - Majoras Mask",
        "D:/PROJECTS/VS/odin/SaberCustomRecomps/gc/Zelda - Twilight Princess",
    },
}

# Burner sources (`sources/*.lua`)

A source feeds the **Installed** tab (its games that are on this PC) and the **Browse** tab (all of them), or
(`mods = true`) the **Ports & Mods** tab. Built-in sources are `src/Burner/sources/*.lua` (embedded in the exe);
a file with the same name in `APP\burner\sources\` overrides it, and any other `.lua` there adds a source.
Files whose name starts with `_` are parked: not loaded (e.g. `_preconfigs.lua`).
Every hook runs on a worker thread, so a slow login or library fetch never blocks the UI. `list`, `search` and
actions get a fresh Lua 5.4 state per call; `details` runs on the details workers, which keep one state per
source (script globals survive between `details` calls, upvalues too).

Built-in: `steam` and `gog` (stores: local installs, the owned library, installing), `retroarch` (playlists),
`roms` (ROM folders), `saber` (Saber's own library) and `modhack` (ports, ROM hacks and PC mods). Parked: `_igdb`, `_libretro`, `_thegamesdb` (search only),
`_preconfigs`.

```lua
return {
    name = "My Store",
    description = "Shown in Settings.",
    color = "#C48CFF",                                                    -- of its label on the cards (optional)

    -- The property editor in Settings. Values are saved in APP\burner\sources.ini.
    properties = {
        { key = "account",  label = "Account", type = "info" },          -- read-only, set with Prop_Set
        { key = "user",     label = "User name" },                        -- string (default)
        { key = "password", label = "Password", type = "secret" },        -- masked, saved encrypted
        { key = "dir",      label = "Games folder", type = "folder", default = "C:\\Games" },
        { key = "fast",     label = "Fast mode", type = "bool", default = true },
        { key = "region",   label = "Region", type = "choice", options = { "US", "EU" } },
        { key = "token",    type = "hidden" },                            -- not shown, saved encrypted
    },

    -- Buttons under the properties.
    actions = {
        { label = "Log in", run = function(self) Open_Url("https://...") end },
    },

    -- A store gets its own entry in Browse; other sources' games are listed under their console.
    store = true,
    -- While this property is empty, Browse shows the text and a button to the source's settings.
    connect = { prop = "account", label = "Log in", text = "Log in to see everything you own." },

    -- Its games are ports, ROM hacks and mods: they go on the Ports & Mods tab instead of Browse. Listed
    -- after the other sources, and again when the games on this PC change (see Library()).
    mods = true,

    -- Optional hooks (any subset):
    list    = function(self, why) return { game, ... } end,     -- your library; why = "refresh" when asked for by hand
    search  = function(self, text) return { game, ... } end,    -- Browse search box + Enter
    details = function(self, game) return game_fields end,      -- on demand (see below) + when burned
    install = function(self, game) ... end,                     -- Browse > Install (see below)
    remove  = function(self, game) ... end,                     -- mods: deletes what install made
}
```

Property types: `string` (default), `secret`, `hidden`, `folder`, `file`, `bool`, `number`, `choice`, `info`.
`hint = "..."` shows a line under the editor. `self.props` holds every value as a string (`"1"`/`"0"` for bools).

## Game tables

| Field | Meaning |
|---|---|
| `id` | Unique within the source (defaults to `title`). Ties a game to its saved setup. |
| `title` | Required. |
| `label` | The ROM's full name when `title` was shortened (`"Lunar (USA) (Disc 2)"`): disc numbers and covers are looked up with it. |
| `platform` | `pc`, `steam` (Steam has to start it), `nes`, `snes`, `n64`, `gb`, `gbc`, `gba`, `nds`, `3ds`, `gc`, `wii`, `switch`, `md`, `sms`, `gg`, `pce`, `a2600`, `ps1`, `ps2`, `psp`, `ps3`, `psvita`, `dc`, `xbox` (Saber's `platform=`). |
| `cover`, `logo`, `icon` | URL or local path. Downloaded into the game's folder when it's burned or customized. |
| `path` | Local game folder (or a single ROM file). A game with `path` or `roms` counts as installed. |
| `roms` | List of ROM / disc files. |
| `patches` | List of patch files / folders. |
| `exe`, `args` | Program inside `path` (relative or absolute). |
| `tags` | `"RPG, Classic"` or `{ "RPG", "Classic" }`. |
| `drm` | `free`, `optional`, `steam` or `protected` (from `Game_Scan`). |
| `note` | One line for the detail panel: why it burns the way it does, or what's in the way. |
| `manifest` | Steam: the installed game's `appmanifest_<id>.acf`. |
| `bytes` | Size on disk. |
| `year`, `description` | Shown in the detail panel. |
| `controller` | `full`, `partial` or `none`. Leave it out when not known; console games get theirs from the platform. |
| `kind` | Mods: `port`, `hack` (a patched ROM) or `mod` (a copy of a PC game with a mod in it). |
| `author`, `version`, `homepage` | Mods: shown in the detail panel. |
| `needs` | Mods: the games it uses, `;` between them, each with a mark in front: `+` on this PC, `-` missing, `?` optional. |
| `update` | Mods: true when a newer one than the installed can be had. |
| `download` | Size of the download in bytes. |

`details` returns only the fields it adds; non-empty art / tags / year / description replace the listed game's,
while what `list` said about the local install (`path`, `exe`, `roms`...) is kept.

### Details on demand

When a game card scrolls into view (or is selected) and its source has `details`, the game is queued for two
background workers, newest first (at most 64 waiting; older ones are dropped and requeued when seen again). The
result is merged into the library list and search results, marked `detailed` and saved in
`APP\burner\cache\<source>.games.ini`, so each game is fetched once. A failed call isn't retried until the next
start. `list` can therefore stay cheap (ids, titles, a small cover) and leave the rest to `details`; a game
already detailed isn't fetched again when it's burned.

### Installing

`install(self, game)` runs beside the source's other tasks, one install at a time. Either hand over to the store's
own app and `return "external"` (the source is listed again when the user comes back), or download and run an
installer with the functions below, which only touch `APP\burner\downloads\<source>\`. An error ends the install and
shows its message; Cancel makes the running call fail.

| Function | Returns |
|---|---|
| `Http_Download(url, name, size, text)` | Full path, or `nil, error`. Resumes a partial file; `text` is the progress line. |
| `File_Md5(name, text)` | Lower-case hex, or `nil, error`. |
| `Run_Installer(name, args, text)` | Exit code (waits), or `nil, error`. |
| `File_Delete(name)` | bool |

### Files, for `mods` sources

Everything written or deleted has to be below the Burner's own folder (Saber's `APP`); a call that fails returns
`nil, error`. `lib/modkit.lua` builds what ModHack's `install.lua` scripts are given on top of these.

| Function | Returns |
|---|---|
| `Library()` | The games the other sources found on this PC (game tables, with `source`). |
| `Ask(text, { "Name\tdescription", ... })` | Number of the picked one, or nil. Only while installing. |
| `Phase(text)` | Sets the progress line. Raises when the user cancelled. |
| `Exists(path)`, `List_Dir(path)`, `List_Dirs(path)` | bool / names of everything in it / of its folders |
| `Make_Dir(path)`, `Copy_Path(from, to)` | true. A folder is copied with everything in it. |
| `Remove_Dir(path)` | true. Only a game's folder in `games` / `games_roms`, or something of the Burner's. |
| `Fetch_File(url, path)` | true |
| `Unpack(archive, dir)` | true. zip, 7z and rar, with Windows' `tar.exe` or 7-Zip. |
| `Run_Hidden(exe, args, dir)` | Exit code (waits, can't be cancelled). |
| `Patch_File(rom, patch, out)` | true. IPS, BPS and UPS. |
| `Crc32_File(path)` | Lower-case hex (without a 512-byte copier header), whether it had one. |
| `Disk_Free()` | Free bytes on the drive the games go to. |

## Libraries (`require`)

`src/Burner/sources/lib/*.lua` are embedded and can be `require("name")`d from any source;
`APP\burner\sources\lib\*.lua` overrides or adds libraries. Built-in: `retro` (libretro system names per
platform id, ROM extension / folder-name platform guesses, No-Intro title cleanup, disc grouping, libretro
thumbnail URLs on `raw.githubusercontent.com/libretro-thumbnails`), `gamesdb` (covers, logos and details of Steam
and GOG games; also returns the game's Steam id), `covers` (box art for ROMs, see its first lines), `modkit`
(ModHack's install scripts), `pads` (controller support from Steam's store, by Steam id) and
`vdf` (Steam's text files).

## Globals

`APP_DIR` (folder of the exe) and `SOURCE_ID` (the script's file name without `.lua`).

## API

All calls block and run on the worker thread.

| Function | Returns |
|---|---|
| `Http_Get(url, [headers])` | `body, status` or `nil, status, error`. `headers` = `{ Name = "value" }`. |
| `Http_Post(url, body, [headers])` | Same. Content-Type defaults to form-urlencoded. |
| `Json_Decode(text)` / `Json_Encode(value)` | table / string |
| `Url_Encode(text)` | string |
| `Open_Url(url)` | Opens the browser, or Steam (`http`, `https` and `steam` links only). |
| `Prop(key)` | Current value of a property (string) or nil. |
| `Prop_Set(key, value)` | Saves a property (tokens, `info` text) when the call ends, even if it errors. |
| `Status(text)` | Short line under the source's name. |
| `Log(...)` / `print(...)` | The source's log in Settings. |
| `Game_Scan(dir, title)` | `{ drm=, reason=, exe=, bytes= }`: what the game folder's programs say about DRM, and its main exe. |
| `Dir_List(path)` | `{ {name=, dir=, size=}, ... }` |
| `File_Read(path)` | string or nil |
| `File_Exists(path)` / `Dir_Exists(path)` | bool |
| `Ini_Read(path)` | `{ [section] = { key = value } }` (keys before any section under `""`), or nil |
| `Path_Join(a, b, ...)` | string |
| `Env(name)` | string |
| `Reg_Read("HKLM\\...\\Key", "value")` | string or nil (64-bit view, then 32-bit) |
| `Reg_Keys("HKLM\\...\\Key")` | list of subkey names (both views) |
| `Cache_Read(name)` / `Cache_Write(name, text)` | Per-source scratch file in `APP\burner\cache\src\<source>\` (big lists, API results): string or nil / bool. A name starting with `~` is shared by all sources. |

Errors (`error("...")` or a failed call) end the hook; the message shows in the source's log and the status bar.
Service-specific logic (logins, store APIs) belongs in these scripts; the Odin side only offers generic primitives.

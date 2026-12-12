# Flasher sources (`sources/*.lua`)

A source feeds the **Games** tab. Built-in sources are `src/Flasher/sources/*.lua` (embedded in the exe);
a file with the same name in `APP\flasher\sources\` overrides it, and any other `.lua` there adds a source.
Files whose name starts with `_` are parked: not loaded (e.g. `_preconfigs.lua`).
Every hook runs on a worker thread, so a slow login or library fetch never blocks the UI. `list`, `search` and
actions get a fresh Lua 5.4 state per call; `details` runs on the details workers, which keep one state per
source (script globals survive between `details` calls, upvalues too).

Built-in: `gog` (library + local installs), `retroarch` (playlists), `roms` (ROM folders), `igdb`, `libretro`
(libretro-thumbnails search) and `thegamesdb` (search-only, need keys / none for libretro).

```lua
return {
    name = "My Store",
    description = "Shown in the Sources tab.",

    -- The Sources tab property editor. Values are saved in APP\flasher\sources.ini.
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

    -- Optional hooks (any subset):
    list    = function(self) return { game, ... } end,          -- your library (Refresh / start-up)
    search  = function(self, text) return { game, ... } end,    -- Games tab search box + Enter
    details = function(self, game) return game_fields end,      -- on demand (see below) + when added
}
```

Property types: `string` (default), `secret`, `hidden`, `folder`, `file`, `bool`, `number`, `choice`, `info`.
`hint = "..."` shows a line under the editor. `self.props` holds every value as a string (`"1"`/`"0"` for bools).

## Game tables

| Field | Meaning |
|---|---|
| `id` | Unique within the source (defaults to `title`). Used to know what's already in My Configs. |
| `title` | Required. |
| `platform` | `pc`, `nes`, `snes`, `n64`, `gb`, `gbc`, `gba`, `nds`, `3ds`, `gc`, `wii`, `switch`, `md`, `sms`, `gg`, `pce`, `a2600`, `ps1`, `ps2`, `psp`, `ps3`, `psvita`, `dc`, `xbox` (Saber's `platform=`). |
| `cover`, `logo`, `icon` | URL or local path. Downloaded into the game's folder when it's added. |
| `path` | Local game folder (or a single ROM file). |
| `roms` | List of ROM / disc files. |
| `patches` | List of patch files / folders. |
| `exe`, `args` | Program inside `path` (relative or absolute). |
| `tags` | `"RPG, Classic"` or `{ "RPG", "Classic" }`. |
| `year`, `description` | Shown in the detail panel. |

`details` returns only the fields it adds; non-empty art / tags / year / description replace the listed game's,
while what `list` said about the local install (`path`, `exe`, `roms`...) is kept.

### Details on demand

When a game card scrolls into view (or is selected) and its source has `details`, the game is queued for two
background workers, newest first (at most 64 waiting; older ones are dropped and requeued when seen again). The
result is merged into the library list and search results, marked `detailed` and saved in
`APP\flasher\cache\<source>.games.ini`, so each game is fetched once. A failed call isn't retried until the next
start. `list` can therefore stay cheap (ids, titles, a small cover) and leave the rest to `details`; a game
already detailed isn't fetched again when it's added to My Configs.

## Libraries (`require`)

`src/Flasher/sources/lib/*.lua` are embedded and can be `require("name")`d from any source;
`APP\flasher\sources\lib\*.lua` overrides or adds libraries. Built-in: `retro` (libretro system names per
platform id, ROM extension / folder-name platform guesses, No-Intro title cleanup, disc grouping, libretro
thumbnail URLs on `raw.githubusercontent.com/libretro-thumbnails`).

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
| `Open_Url(url)` | Opens the browser (http/https only). |
| `Prop(key)` | Current value of a property (string) or nil. |
| `Prop_Set(key, value)` | Saves a property (tokens, `info` text) when the call ends, even if it errors. |
| `Status(text)` | Short line under the source's name. |
| `Log(...)` / `print(...)` | Source log in the Sources tab. |
| `Dir_List(path)` | `{ {name=, dir=, size=}, ... }` |
| `File_Read(path)` | string or nil |
| `File_Exists(path)` / `Dir_Exists(path)` | bool |
| `Ini_Read(path)` | `{ [section] = { key = value } }` (keys before any section under `""`), or nil |
| `Path_Join(a, b, ...)` | string |
| `Env(name)` | string |
| `Reg_Read("HKLM\\...\\Key", "value")` | string or nil (64-bit view, then 32-bit) |
| `Reg_Keys("HKLM\\...\\Key")` | list of subkey names (both views) |
| `Cache_Read(name)` / `Cache_Write(name, text)` | Per-source scratch file in `APP\flasher\cache\src\<source>\` (big lists, API results): string or nil / bool |

Errors (`error("...")` or a failed call) end the hook; the message shows in the source's log and the status bar.
Service-specific logic (logins, store APIs) belongs in these scripts; the Odin side only offers generic primitives.

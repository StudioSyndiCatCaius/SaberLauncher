-- Preconfigs: a folder of premade Saber game folders (e.g. a clone of SaberLauncherPreconfigs).
-- Every subfolder (at the root or in games\) with _Saber\saber.ini is a game; its art and
-- settings fill the config, and flashing copies the folder (game files included, if any).

local function scan(dir, out)
	if not Dir_Exists(dir) then return end
	for _, e in ipairs(Dir_List(dir)) do
		if e.dir then
			local folder = Path_Join(dir, e.name)
			local saber = Path_Join(folder, "_Saber")
			local ini = Ini_Read(Path_Join(saber, "saber.ini"))
			if ini then
				local g = ini.game or ini[""] or {}
				local function art(name)
					if not name or name == "" then return nil end
					local p = Path_Join(saber, name)
					return File_Exists(p) and p or nil
				end
				local roms = nil
				if g.rom and g.rom ~= "" then roms = { Path_Join(folder, g.rom) } end
				out[#out + 1] = {
					id = e.name,
					title = (g.title and g.title ~= "") and g.title or e.name,
					tags = g.tags,
					platform = (g.platform and g.platform ~= "") and g.platform or "pc",
					cover = art(g.box),
					logo = art(g.logo),
					icon = art(g.icon),
					path = roms and nil or folder,
					roms = roms,
					exe = g.exe,
					args = g.args,
				}
			end
		end
	end
end

return {
	name = "Preconfigs",
	description = "Premade Saber game folders from a local folder. Each subfolder with _Saber\\saber.ini is listed with its art.",

	properties = {
		{ key = "folder", label = "Preconfig folder", type = "folder", hint = "Scanned at its root and in games\\." },
	},

	list = function(self)
		local root = Prop("folder") or ""
		if root == "" then
			Status("Pick a preconfig folder")
			return {}
		end
		if not Dir_Exists(root) then error("Folder not found: " .. root) end
		local out = {}
		scan(root, out)
		scan(Path_Join(root, "games"), out)
		return out
	end,
}

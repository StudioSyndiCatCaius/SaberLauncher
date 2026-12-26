-- Valve's text KeyValues format (libraryfolders.vdf, appmanifest_*.acf, loginusers.vdf).
local M = {}

local ESC = { n = "\n", t = "\t", ["\\"] = "\\", ['"'] = '"' }

-- text -> nested tables, keys lower-cased; nil when it isn't KeyValues
function M.parse(text)
	if not text then return nil end
	local pos = 1
	local function token()
		while true do
			pos = text:find("%S", pos)
			if not pos then return nil end
			if text:sub(pos, pos + 1) ~= "//" then break end
			pos = text:find("\n", pos, true) or #text + 1
		end
		local c = text:sub(pos, pos)
		if c == "{" or c == "}" then
			pos = pos + 1
			return c
		end
		if c == '"' then
			local out, i = {}, pos + 1
			while true do
				local j = text:find('[\\"]', i)
				if not j then return nil end
				out[#out + 1] = text:sub(i, j - 1)
				if text:sub(j, j) == '"' then
					pos = j + 1
					return "s", table.concat(out)
				end
				local e = text:sub(j + 1, j + 1)
				out[#out + 1] = ESC[e] or ("\\" .. e)
				i = j + 2
			end
		end
		local word = text:match("^[^%s{}\"]+", pos)
		pos = pos + #word
		return "s", word
	end
	local function object(top)
		local t = {}
		while true do
			local kind, key = token()
			if not kind then return top and t or nil end
			if kind == "}" then return t end
			if kind ~= "s" then return nil end
			local vk, v = token()
			if vk == "{" then
				v = object(false)
				if not v then return nil end
			elseif vk ~= "s" then
				return nil
			end
			t[key:lower()] = v
		end
	end
	return object(true)
end

function M.read(path)
	return M.parse(File_Read(path))
end

return M

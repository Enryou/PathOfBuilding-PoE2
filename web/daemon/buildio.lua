-- Build import/export (PoB build codes and raw XML) and starting a new build.
local ctx = ...

local MAX_INPUT = 2 * 1024 * 1024

local function describe()
	local spec = build.spec
	local asc = spec.curAscendClassName
	return string.format("%s%s level %d", spec.curClassName or "?",
		(asc and asc ~= "None") and (" " .. asc) or "", build.characterLevel or 0)
end

-- Same encoding as ImportTab (src/Classes/ImportTab.lua:136): zlib, then URL-safe base64.
local function encodeCode(xml)
	local deflated = assert(Deflate(xml))
	return (common.base64.encode(deflated):gsub("+", "-"):gsub("/", "_"))
end

local function decodeInput(code)
	if type(code) ~= "string" then error("code must be a string (a PoB build code or build XML)", 0) end
	if #code > MAX_INPUT then error("input is too large (max 2 MB)", 0) end
	code = code:match("^%s*(.-)%s*$")
	if code == "" then error("paste a PoB build code or build XML", 0) end
	local xml
	if code:sub(1, 1) == "<" then
		xml = code
	else
		if code:match("^%a+://") then error("links aren't supported; paste the build code itself", 0) end
		code = code:gsub("%s", "")
		if not code:match("^[%w%-_+/=]+$") then error("not a valid PoB code (unexpected characters)", 0) end
		local err
		xml, err = Inflate(common.base64.decode((code:gsub("-", "+"):gsub("_", "/"))))
		if not xml or xml == "" then error("not a valid PoB code (" .. tostring(err or "empty") .. ")", 0) end
	end
	if not xml:find("<PathOfBuilding2", 1, true) then
		if xml:find("<PathOfBuilding", 1, true) then
			error("this looks like a Path of Exile 1 build; only PoE2 (PathOfBuilding2) builds can be loaded", 0)
		end
		error("not a valid PoB code: no <PathOfBuilding2> build data inside", 0)
	end
	return xml
end

ctx.register("importCode", function(args)
	local xml = decodeInput(args.code)
	local name = type(args.name) == "string" and args.name:match("^%s*(.-)%s*$") or ""
	if name == "" then name = "Imported build" end
	if #name > 100 then error("name is too long (max 100 characters)", 0) end
	local prevName = build.buildName
	local ok, err = pcall(ctx.loadXML, xml, name)
	if not ok then
		-- Build:Init sets buildName before parsing (src/Modules/Build.lua:36), and the framework's
		-- rollback reloads with the current name, so put the old name back first.
		build.buildName = prevName
		-- PoB's error prompt ends with its version and "Press Enter/Escape..." lines (src/Launch.lua:384).
		local msg = tostring(err)
		msg = (msg:match("^(.-)\n+v%d+%.%d+[^\n]*\nPress") or msg):gsub("^Error:%s*", "")
		error("could not load the build: " .. msg, 0)
	end
	ctx.recalc()
	return { buildName = name }, string.format("Imported build '%s' (%s)", name, describe())
end, { mutates = true })

ctx.register("exportCode", function()
	local xml = ctx.saveXML()
	return { code = encodeCode(xml), xmlBytes = #xml }
end)

ctx.register("exportXML", function()
	return { xml = ctx.saveXML() }
end)

ctx.register("newBuild", function()
	newBuild()
	return { buildName = build.buildName }, "Started a new build"
end, { mutates = true })

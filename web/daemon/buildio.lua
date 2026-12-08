-- Build import/export (PoB build codes and raw XML) and starting a new build.
local ctx = ...

local MAX_INPUT = 2 * 1024 * 1024
local MAX_XML = 8 * 1024 * 1024
local MAX_TAG = 64 * 1024
-- Upper bound on the work xml.lua may spend on text between tags (cost model in checkXML). Measured at
-- 4-33 ns per unit, so at most about 1 s of parsing; a 26 KB real build uses ~47k units.
local XML_WORK_BUDGET = 3e7 -- verify this: calibrated on one machine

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

local function badXML(what) error("not a valid PoB build: " .. what, 0) end

-- '&' must start a short entity (&amp; &#39; ...): xml.lua's gsub("&(.-);") scans to the next ';' from every '&'.
local function checkEntities(text)
	local a = text:find("&", 1, true)
	while a do
		if not text:sub(a, a + 9):find("^&#?%w+;") then badXML("'&' that does not start an entity like &amp;") end
		a = text:find("&", a + 1, true)
	end
end

-- Upstream runtime/lua/xml.lua parses with backtracking Lua patterns, so a small build code can inflate to XML
-- that takes it minutes to hours (CWE-400/1333): unterminated comments (xml.lua:36), word runs inside tags
-- (parseAttribs, :27) or a '<' with no '>' (:52), and whitespace runs in text (the "^%s*([^<]-)%s*<" prefix of
-- :42/:52, cubic in the whitespace before a tag because the CDATA attempt fails on every normal tag).
-- This pass is linear: it strips comments, accepts only the tag shapes PoB writes
-- (<name attr="value" ...> with no '<' or '>' inside values), and charges the text between tags against a
-- work budget. Returns the XML to load (comments and anything after the last tag removed).
local function checkXML(s, budget)
	budget = budget or XML_WORK_BUDGET
	if #s > MAX_XML then badXML("the build XML is larger than 8 MB") end
	-- Strip comments the way xml.lua does (each <!-- up to the first --> after it), without rescanning.
	if s:find("<!--", 1, true) then
		local parts, p = {}, 1
		while true do
			local a = s:find("<!--", p, true)
			if not a then break end
			local b = s:find("-->", a + 4, true)
			if not b then badXML("unterminated <!-- comment") end
			parts[#parts + 1] = s:sub(p, a - 1)
			p = b + 3
		end
		parts[#parts + 1] = s:sub(p)
		s = table.concat(parts)
	end
	local work, p, last = 0, 1, 0
	while true do
		local lt = s:find("<", p, true)
		if not lt then break end
		-- Text before the tag. Cost model of the two anchored matches xml.lua tries here:
		-- (leading whitespace + 1) * (leading^2 / 2 + text length + inner whitespace runs^2 / 2).
		local text = s:sub(p, lt - 1)
		if text ~= "" then
			checkEntities(text)
			local lead = #(text:match("^%s*"))
			local inner, q = #text, lead + 1
			while true do
				local a, b = text:find("%s+", q)
				if not a then break end
				inner = inner + (b - a + 1) * (b - a + 1) / 2
				q = b + 1
			end
			work = work + (lead + 1) * (lead * lead / 2 + inner)
			if work > budget then badXML("too much whitespace between tags") end
		end
		-- The tag: <name, <?name or </name, then attr="value" pairs, then optional ? or / and '>'.
		local _, e = s:find("^<[%?/]?[%w:]+", lt)
		if not e then badXML("unsupported markup at byte " .. lt) end -- also CDATA, DOCTYPE, leftover <!--
		p = e + 1
		while true do
			local _, ae, quote = s:find("^%s+%w+=([\"'])", p)
			if not ae then break end
			local ve = s:find(quote, ae + 1, true)
			if not ve then badXML("unterminated attribute value at byte " .. ae) end
			local value = s:sub(ae + 1, ve - 1)
			if value:find("[<>]") then badXML("'<' or '>' inside an attribute value at byte " .. ae) end
			checkEntities(value)
			p = ve + 1
		end
		local _, te = s:find("^%s*[%?/]?>", p)
		if not te then badXML("malformed tag at byte " .. lt) end
		if te - lt > MAX_TAG then badXML("a tag is longer than 64 KB") end
		p, last = te + 1, te
	end
	return s:sub(1, last), work
end

local function decodeInput(code)
	if type(code) ~= "string" then error("code must be a string (a PoB build code or build XML)", 0) end
	if #code > MAX_INPUT then error("input is too large (max 2 MB)", 0) end
	code = ctx.trim(code)
	if code == "" then error("paste a PoB build code or build XML", 0) end
	local xml
	if code:sub(1, 1) == "<" then
		xml = code
	else
		if code:match("^%a+://") then
			error("links are fetched by the web server (pobb.in and poe.ninja only); here, paste the build code itself", 0)
		end
		code = code:gsub("%s", "")
		if not code:match("^[%w%-_+/=]+$") then error("not a valid PoB code (unexpected characters)", 0) end
		local err
		xml, err = Inflate(common.base64.decode((code:gsub("-", "+"):gsub("_", "/"))), MAX_XML)
		if not xml or xml == "" then error("not a valid PoB code (" .. tostring(err or "empty") .. ")", 0) end
	end
	if not xml:find("<PathOfBuilding2", 1, true) then
		if xml:find("<PathOfBuilding", 1, true) then
			error("this looks like a Path of Exile 1 build; only PoE2 (PathOfBuilding2) builds can be loaded", 0)
		end
		error("not a valid PoB code: no <PathOfBuilding2> build data inside", 0)
	end
	ctx.checkLines(xml, "build data")
	return (checkXML(xml))
end

ctx.register("importCode", function(args)
	local xml = decodeInput(args.code)
	if type(args.name) == "string" and #args.name > 1000 then error("name is too long (max 100 characters)", 0) end
	local name = type(args.name) == "string" and ctx.trim(args.name) or ""
	if name == "" then name = "Imported build" end
	if #name > 100 then error("name is too long (max 100 characters)", 0) end
	-- Set by the server for pobb.in / poe.ninja links. PoB drops links of 100+ chars (ImportTab:Save).
	local importLink = type(args.importLink) == "string" and #args.importLink < 100 and args.importLink or nil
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
	-- Same effect as passing it to Build:Init: ImportTab:Save writes build.importLink into the XML,
	-- and every later load (undo, restart) restores it from there (src/Modules/Build.lua:2716).
	if importLink then build.importLink = importLink end
	ctx.recalc()
	return { buildName = name, importLink = build.importLink },
		string.format("Imported build '%s' (%s)%s", name, describe(), importLink and (" from " .. importLink) or "")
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

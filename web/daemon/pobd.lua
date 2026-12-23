-- PoBrowser2 daemon: owns one headless PoB build and answers JSON commands.
-- Protocol: one JSON object per line on stdin {id, cmd, args, actor};
-- replies on stdout as lines prefixed with "\1RPC " + JSON. Everything else
-- PoB prints is sent to stderr so it can't corrupt the protocol.
-- Run with cwd = src/ (PoB loads its files relative to it).

local RPC_PREFIX = "\1RPC "
local stdout = io.stdout
local daemonDir = (arg and arg[0] or ""):match("^(.*)[/\\]") or "."
local stateDir = os.getenv("POB_WEB_STATE")

-- Route all prints to stderr.
function print(...)
	local parts = {}
	for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
	io.stderr:write(table.concat(parts, "\t"), "\n")
end

local dkjson = require("dkjson")

local function emit(msg)
	stdout:write(RPC_PREFIX, dkjson.encode(msg), "\n")
	stdout:flush()
end

-- Some upstream files start with a "#@" marker line; recent LuaJIT only skips "#!" lines.
local function readFile(path)
	local h, err = io.open(path, "rb")
	if not h then return nil, err end
	local s = h:read("*a")
	h:close()
	return s
end
function dofile(path)
	local src = assert(readFile(path))
	return assert(loadstring((src:gsub("^#[^\n]*", "")), "@" .. path))()
end

---------------------------------------------------------------- boot (mirrors src/HeadlessWrapper.lua)
local bootStart = os.clock()
dofile("_SimpleGraphic.def.lua")

function GetVirtualScreenSize() return 1920, 1080 end

-- Real zlib for build codes (the headless stubs return "").
local ffi = require("ffi")
ffi.cdef [[
unsigned long compressBound(unsigned long sourceLen);
int compress2(uint8_t *dest, unsigned long *destLen, const uint8_t *source, unsigned long sourceLen, int level);
int uncompress(uint8_t *dest, unsigned long *destLen, const uint8_t *source, unsigned long sourceLen);
]]
-- "z" means the unversioned libz.so, which Debian/Ubuntu only ship in zlib1g-dev; fall back to the runtime soname.
local zlib
if ffi.os == "Windows" then
	zlib = ffi.load("zlib1")
else
	local ok, lib = pcall(ffi.load, "z")
	zlib = ok and lib or ffi.load("libz.so.1")
end
function Deflate(data)
	local len = ffi.new("unsigned long[1]", zlib.compressBound(#data))
	local buf = ffi.new("uint8_t[?]", len[0])
	local rc = zlib.compress2(buf, len, data, #data, 9)
	if rc ~= 0 then return nil, "zlib compress error " .. rc end
	return ffi.string(buf, len[0])
end
function Inflate(data, maxLen) -- maxLen: untrusted codes could be decompression bombs
	maxLen = maxLen or 64 * 1024 * 1024
	if #data > 4 * 1024 * 1024 then return nil, "compressed data too large" end
	local cap = math.min(math.max(#data * 8, 4096), maxLen)
	while true do
		local len = ffi.new("unsigned long[1]", cap)
		local buf = ffi.new("uint8_t[?]", cap)
		local rc = zlib.uncompress(buf, len, data, #data)
		if rc == 0 then return ffi.string(buf, len[0]) end
		if rc ~= -5 then return nil, "zlib uncompress error " .. rc end -- -5 = Z_BUF_ERROR, grow
		if cap >= maxLen then return nil, string.format("inflated data larger than %d MB", maxLen / 1048576) end
		cap = math.min(cap * 4, maxLen)
	end
end

__callbackTable__ = {}
function runCallback(name, ...)
	if __callbackTable__[name] then
		return __callbackTable__[name](...)
	elseif __mainObject__ and __mainObject__[name] then
		return __mainObject__[name](__mainObject__, ...)
	end
end

local l_require = require
function require(name)
	if name == "lcurl.safe" then return end
	return l_require(name)
end

dofile("Launch.lua")
runCallback("OnInit")
runCallback("OnFrame")
if __mainObject__.promptMsg then
	emit({ type = "fatal", error = tostring(__mainObject__.promptMsg) })
	io.stderr:write(tostring(__mainObject__.promptMsg), "\n")
	os.exit(1)
end

local launch = __mainObject__
local main = launch.main
build = main.modes["BUILD"]
-- Running from a git checkout puts PoB in dev mode, which autosaves "~~temp~~.xml" on every build switch.
main.disableDevAutoSave = true

-- PoB turns Lua errors inside frames into launch.promptMsg instead of raising. Surface them as errors.
local function takePrompt()
	local msg = launch.promptMsg
	launch.promptMsg = nil
	main.popups = {}
	if msg then return StripEscapes(tostring(msg)) end
end
local function frame()
	runCallback("OnFrame")
	local err = takePrompt()
	if err then error(err, 0) end
end

local function loadBuild(xmlText, name)
	if GlobalCache and GlobalCache.cachedData then wipeGlobalCache() end
	takePrompt()
	main:SetMode("BUILD", false, name or "Theorycraft", xmlText)
	runCallback("OnFrame")
	build = main.modes["BUILD"]
	local err = takePrompt()
	if err or main.mode ~= "BUILD" or not build.savers then
		error(err or ("build failed to load (mode " .. tostring(main.mode) .. ")"), 0)
	end
	-- Old builds stay reachable from JIT traces until flushed (~5 MB per load otherwise).
	jit.flush()
end
function newBuild() loadBuild(nil, "Theorycraft") end
function loadBuildFromXML(xmlText, name) loadBuild(xmlText, name) end

---------------------------------------------------------------- command framework
local ctx = {
	commands = {},
	stateProviders = {}, -- ordered list of { name, fn }; merged into the "state" command result
	rev = 0,
	undo = {}, -- stack of { xml, summary }
	maxUndo = 100,
	stateDir = stateDir,
	frame = frame,
}

-- rev restarts at 0 in every daemon process, so clients also need to know which process they talk to.
local function makeBootId()
	local h = io.open("/dev/urandom", "rb")
	local bytes = h and h:read(8)
	if h then h:close() end
	if bytes and #bytes == 8 then
		return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
	end
	math.randomseed(os.time() + math.floor(os.clock() * 1e6))
	return string.format("%x-%x", os.time(), math.random(0, 0x7fffffff))
end
ctx.bootId = makeBootId()

-- Trim surrounding whitespace in linear time. s:match("^%s*(.-)%s*$") backtracks over every inner
-- whitespace run (quadratic: minutes for a 1 MB string of spaces between two letters).
function ctx.trim(s)
	local i = s:find("%S")
	if not i then return "" end
	local j = #s
	while true do
		local b = s:byte(j)
		if b ~= 32 and (b < 9 or b > 13) then break end -- %s: space, \t \n \v \f \r
		j = j - 1
	end
	return s:sub(i, j)
end

-- Upstream modLib.parseMod is quadratic in line length (a 10k-char line takes ~2 s), so untrusted text that
-- PoB will parse as mods (item text in builds, custom modifiers) gets a per-line cap and a total budget.
-- Real builds: lines are ~50 chars, and a 26 KB build uses ~0.5% of the budget.
local MAX_LINE = 4096
local LINE_WORK_BUDGET = 2.5e8 -- sum of squared line lengths; ~5 s of parseMod at worst. verify this: one machine
function ctx.checkLines(text, what)
	local work, pos, n = 0, 1, #text
	while pos <= n do
		local nl = text:find("\n", pos, true) or (n + 1)
		local len = nl - pos
		if len > MAX_LINE then error(what .. " has a line longer than " .. MAX_LINE .. " characters", 0) end
		work = work + len * len
		if work > LINE_WORK_BUDGET then error(what .. " has too much long-line text", 0) end
		pos = nl + 1
	end
end

-- Register a command. opts.mutates = true wraps it in snapshot/recalc/delta/undo handling.
-- A mutating handler returns (result, summaryString). Returning (nil, false) means "nothing changed".
function ctx.register(name, fn, opts)
	ctx.commands[name] = { fn = fn, mutates = opts and opts.mutates or false }
end

-- Add a section to the "state" command: state[name] = fn().
function ctx.provideState(name, fn)
	table.insert(ctx.stateProviders, { name = name, fn = fn })
end

-- Recalculate until PoB settles. The auto character level is estimated after the calc pass,
-- so a tree change can need a second pass before outputs are current.
function ctx.recalc()
	for _ = 1, 4 do
		local level = build.characterLevel
		local n = 0
		build.buildFlag = true
		repeat
			frame()
			n = n + 1
		until not build.buildFlag or n >= 5
		if build.characterLevel == level then return end
	end
end

function ctx.saveXML()
	return build:SaveDB("web")
end

function ctx.loadXML(xml, name)
	loadBuild(xml, name or (build and build.buildName) or "Theorycraft")
end

function ctx.autosave()
	if not stateDir then return end
	local xml = ctx.saveXML()
	if not xml then return end
	for file, content in pairs({ ["current.xml"] = xml, ["current.name"] = build.buildName or "" }) do
		local tmp = stateDir .. "/" .. file .. ".tmp"
		local h = io.open(tmp, "wb")
		if h then
			h:write(content)
			h:close()
			local dest = stateDir .. "/" .. file
			-- Windows' rename() refuses to replace an existing file: remove it first (not atomic there).
			local ok, err = os.rename(tmp, dest)
			if not ok then
				os.remove(dest)
				ok, err = os.rename(tmp, dest)
			end
			if not ok then io.stderr:write("autosave failed: ", tostring(err), "\n") end
		end
	end
end

-- Tracked outputs for change deltas (raw mainOutput keys). stats.lua may replace this list.
ctx.trackedOutputs = {
	{ key = "FullDPS", label = "Full DPS" },
	{ key = "CombinedDPS", label = "Combined DPS" },
	{ key = "TotalDPS", label = "Hit DPS" },
	{ key = "TotalDotDPS", label = "DoT DPS" },
	{ key = "AverageDamage", label = "Average Damage" },
	{ key = "Speed", label = "Attack/Cast Rate" },
	{ key = "CritChance", label = "Crit Chance" },
	{ key = "HitChance", label = "Hit Chance" },
	{ key = "TotalEHP", label = "Effective Hit Pool" },
	{ key = "Life", label = "Life" },
	{ key = "EnergyShield", label = "Energy Shield" },
	{ key = "Mana", label = "Mana" },
	{ key = "Spirit", label = "Spirit" },
	{ key = "SpiritUnreserved", label = "Unreserved Spirit" },
	{ key = "Armour", label = "Armour" },
	{ key = "Evasion", label = "Evasion" },
	{ key = "FireResist", label = "Fire Res" },
	{ key = "ColdResist", label = "Cold Res" },
	{ key = "LightningResist", label = "Lightning Res" },
	{ key = "ChaosResist", label = "Chaos Res" },
	{ key = "PhysicalMaximumHitTaken", label = "Phys Max Hit" },
	{ key = "Str", label = "Strength" },
	{ key = "Dex", label = "Dexterity" },
	{ key = "Int", label = "Intelligence" },
	{ key = "ManaCost", label = "Mana Cost", lowerIsBetter = true },
	{ key = "EffectiveMovementSpeedMod", label = "Movement Speed" },
}
function ctx.snapshotOutputs()
	local out = build.calcsTab and build.calcsTab.mainOutput or {}
	local snap = {}
	for _, t in ipairs(ctx.trackedOutputs) do
		local v = out[t.key]
		if type(v) == "number" and v == v then snap[t.key] = v end
	end
	return snap
end
function ctx.deltas(before, after)
	local list = {}
	for _, t in ipairs(ctx.trackedOutputs) do
		local a, b = before[t.key] or 0, after[t.key] or 0
		if math.abs(b - a) > 1e-6 * math.max(1, math.abs(a)) then
			list[#list + 1] = { key = t.key, label = t.label, before = a, after = b, lowerIsBetter = t.lowerIsBetter or nil }
		end
	end
	return list
end

local function runMutation(cmd, args, actor)
	local beforeXML = ctx.saveXML()
	local beforeName = build.buildName -- not stored in the XML
	local before = ctx.snapshotOutputs()
	local ok, result, summary = pcall(function()
		local r, s = cmd.fn(args, actor)
		if not (r == nil and s == false) then ctx.recalc() end
		return r, s
	end)
	if not ok then
		-- Leave the build exactly as it was before the failed command.
		if beforeXML then pcall(ctx.loadXML, beforeXML, beforeName) end
		error(result, 0)
	end
	if result == nil and summary == false then
		return nil, nil -- handler decided nothing changed
	end
	local after = ctx.snapshotOutputs()
	if beforeXML then
		table.insert(ctx.undo, { xml = beforeXML, name = beforeName, summary = summary or "change" })
		if #ctx.undo > ctx.maxUndo then table.remove(ctx.undo, 1) end
	end
	ctx.rev = ctx.rev + 1
	ctx.autosave()
	return result, { rev = ctx.rev, summary = summary or "change", deltas = ctx.deltas(before, after) }
end

---------------------------------------------------------------- built-in commands
ctx.register("ping", function() return { rev = ctx.rev } end)

ctx.register("undo", function()
	local entry = table.remove(ctx.undo)
	if not entry then error("nothing to undo", 0) end
	-- runMutation pushes the current state onto the undo stack; drop that so undo walks backwards.
	ctx.loadXML(entry.xml, entry.name)
	ctx._dropNextUndo = true
	return { undone = entry.summary }, "Undo: " .. entry.summary
end, { mutates = true })

ctx.register("state", function()
	local st = { rev = ctx.rev, bootId = ctx.bootId, canUndo = #ctx.undo > 0 }
	for _, p in ipairs(ctx.stateProviders) do
		local ok, v = pcall(p.fn)
		if ok then st[p.name] = v else st[p.name .. "Error"] = tostring(v) end
	end
	return st
end)

ctx.register("history", function()
	local list = {}
	for i = #ctx.undo, 1, -1 do list[#list + 1] = ctx.undo[i].summary end
	return { rev = ctx.rev, undo = list }
end)

-- Arbitrary Lua for theorycrafting what-ifs. Admin token only (enforced by the server).
-- If args.mutates is true it is recorded as a change with undo; otherwise any build changes are rolled back.
local function sanitize(v, depth, seen)
	depth = depth or 0
	seen = seen or {}
	local t = type(v)
	if t == "number" or t == "boolean" or t == "string" or t == "nil" then return v end
	if t ~= "table" then return "<" .. t .. ">" end
	if seen[v] then return "<cycle>" end
	if depth >= 4 then return "<table>" end
	seen[v] = true
	local out, n = {}, 0
	local isArray = #v > 0
	for k, val in pairs(v) do
		n = n + 1
		if n > 500 then out[isArray and (#out + 1) or "..."] = "<truncated>" break end
		if isArray and type(k) == "number" then
			out[k] = sanitize(val, depth + 1, seen)
		else
			out[tostring(k)] = sanitize(val, depth + 1, seen)
		end
	end
	seen[v] = nil
	return out
end
ctx.sanitize = sanitize

local function evalCode(args)
	local code = assert(type(args.code) == "string" and args.code, "args.code must be a string")
	local fn, err = loadstring(code, "=eval")
	if not fn then error(err, 0) end
	return sanitize(fn())
end
ctx.register("eval", function(args)
	local beforeXML = ctx.saveXML()
	local beforeName = build.buildName
	local ok, res = pcall(evalCode, args)
	-- Roll back only if the code changed the build (a reload costs ~0.3 s).
	local okSave, afterXML = pcall(ctx.saveXML)
	if not okSave or afterXML ~= beforeXML then ctx.loadXML(beforeXML, beforeName) end
	if not ok then error(res, 0) end
	return res
end)
ctx.register("evalMut", function(args)
	return evalCode(args), args.label or "eval"
end, { mutates = true })

---------------------------------------------------------------- subsystem modules
for _, mod in ipairs({ "stats", "tree", "skills", "items", "config", "buildio", "search", "account" }) do
	local path = daemonDir .. "/" .. mod .. ".lua"
	if readFile(path) then
		local chunk = assert(loadfile(path))
		chunk(ctx)
	end
end

---------------------------------------------------------------- start
local restored = false
if stateDir then
	local xml = readFile(stateDir .. "/current.xml")
	local nameFile = stateDir .. "/current.name"
	if not (xml and #xml > 0) then
		-- Windows autosave removes current.xml before renaming the new one over it; a crash in between leaves only the .tmp.
		xml = readFile(stateDir .. "/current.xml.tmp")
		if readFile(nameFile .. ".tmp") then nameFile = nameFile .. ".tmp" end
	end
	if xml and #xml > 0 then
		local ok, err = pcall(ctx.loadXML, xml, (readFile(nameFile) or ""):match("%S") and readFile(nameFile) or "Theorycraft")
		if ok then restored = true else io.stderr:write("restore failed: ", tostring(err), "\n") newBuild() end
	end
end
if not restored then newBuild() end

emit({ type = "ready", bootMs = math.floor((os.clock() - bootStart) * 1000), rev = ctx.rev, bootId = ctx.bootId, restored = restored })

for line in io.stdin:lines() do
	local okDecode, msg = pcall(dkjson.decode, line)
	if okDecode and type(msg) == "table" and msg.id then
		local reply = { id = msg.id }
		local cmd = ctx.commands[msg.cmd]
		if msg.cmd == "eval" and type(msg.args) == "table" and msg.args.mutates then cmd = ctx.commands.evalMut end
		if not cmd then
			reply.ok = false
			reply.error = "unknown command: " .. tostring(msg.cmd)
		else
			local args = type(msg.args) == "table" and msg.args or {}
			local ok, result, change
			if cmd.mutates then
				ok, result, change = pcall(runMutation, cmd, args, msg.actor)
				if ok and ctx._dropNextUndo then
					table.remove(ctx.undo) -- the snapshot pushed by the undo command itself
				end
				ctx._dropNextUndo = nil
			else
				ok, result = pcall(cmd.fn, args, msg.actor)
			end
			reply.ok = ok
			if ok then
				reply.result = result
				reply.change = change
			else
				reply.error = tostring(result)
			end
		end
		local okEnc, encoded = pcall(dkjson.encode, reply)
		if not okEnc then
			encoded = dkjson.encode({ id = msg.id, ok = false, error = "could not encode result: " .. tostring(encoded) })
		end
		stdout:write(RPC_PREFIX, encoded, "\n")
		stdout:flush()
	elseif okDecode and type(msg) == "table" then
		emit({ type = "error", error = "message without id" })
	end
end

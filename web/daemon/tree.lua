-- Passive tree: static geometry, allocation state, allocate/refund/class commands, hover previews, search.
-- Click semantics mirror PassiveTreeView:Draw (Classes/PassiveTreeView.lua:393-551) without the popups.
local ctx = ...

local m_abs, m_sqrt, m_atan2 = math.abs, math.sqrt, math.atan2
local t_insert, t_sort, t_concat = table.insert, table.sort, table.concat

local function emptyObject() return setmetatable({}, { __jsontype = "object" }) end
local function round1(v) return math.floor(v * 10 + 0.5) / 10 end

local ATTR_NAMES = { "Strength", "Dexterity", "Intelligence" } -- tree.nodes[id].options[1..3]
local ATTR_ALIASES = { str = 1, strength = 1, dex = 2, dexterity = 2, int = 3, intelligence = 3 }

---------------------------------------------------------------- argument helpers
local function parseAttr(v)
	if v == nil then return nil end
	local n = tonumber(v) or ATTR_ALIASES[tostring(v):lower()]
	if n ~= 1 and n ~= 2 and n ~= 3 then error("attr must be 1/'str', 2/'dex' or 3/'int'", 0) end
	return n
end

local function parseWeaponSet(v)
	local n = tonumber(v or 0)
	if n ~= 0 and n ~= 1 and n ~= 2 then error("weaponSet must be 0 (main tree), 1 or 2", 0) end
	return n
end

local function isStartNode(node)
	return node.type == "ClassStart" or node.type == "AscendClassStart"
end

-- Resolve a node by id (number or numeric string) or by exact case-insensitive name.
-- prefer(node) narrows ambiguous name matches (e.g. to allocated nodes for a refund).
local function resolveNode(ref, prefer)
	local spec = build.spec
	if ref == nil then error("missing node id", 0) end
	local id = tonumber(ref)
	if id then
		local node = spec.nodes[id]
		if not node or node.type == "OnlyImage" then error("no such node: " .. tostring(ref), 0) end
		return node
	end
	local q = tostring(ref):lower()
	local matches = {}
	for _, node in pairs(spec.nodes) do
		if node.dn and node.dn:lower() == q and node.type ~= "OnlyImage" and not isStartNode(node) then t_insert(matches, node) end
	end
	if #matches > 1 and prefer then
		local narrowed = {}
		for _, node in ipairs(matches) do if prefer(node) then t_insert(narrowed, node) end end
		if #narrowed > 0 then matches = narrowed end
	end
	if #matches == 1 then return matches[1] end
	if #matches == 0 then error("no node named '" .. tostring(ref) .. "' (try findNodes)", 0) end
	t_sort(matches, function(a, b) return (a.pathDist or 1000) < (b.pathDist or 1000) end)
	local list = {}
	for i = 1, math.min(#matches, 10) do
		local n = matches[i]
		list[i] = n.id .. (n.alloc and " (allocated)" or n.pathDist and n.pathDist < 1000 and (" (" .. n.pathDist .. " away)") or "")
	end
	error(#matches .. " nodes are named '" .. tostring(ref) .. "'; pass an id: " .. t_concat(list, ", ") .. (#matches > 10 and ", ..." or ""), 0)
end

local function resolveClass(ref)
	local tree = build.spec.tree
	if ref == nil then error("missing class id or name", 0) end
	local id = tonumber(ref)
	if id and tree.classes[id] then return id, tree.classes[id] end
	local q = tostring(ref):lower()
	local names = {}
	for cid, c in pairs(tree.classes) do
		if c.name:lower() == q then return cid, c end
		t_insert(names, c.name .. " (" .. cid .. ")")
	end
	t_sort(names)
	error("unknown class '" .. tostring(ref) .. "'; valid: " .. t_concat(names, ", "), 0)
end

-- Ascendancy name nodes are tagged with (node.ascendancyName == ascendClass.id).
-- Abyssal Lich has no nodes of its own and uses the Lich nodes (ascendClass.replace).
local function effectiveAscendancy(spec)
	if spec.curAscendClassId == 0 then return nil end
	return spec.curAscendClass.replace or spec.curAscendClassBaseName
end

local function findAscendancy(key)
	local q = tostring(key):lower()
	for cid, c in pairs(build.spec.tree.classes) do
		for idx, a in pairs(c.classes) do
			if idx ~= 0 and (a.id:lower() == q or a.name:lower() == q) then return cid, idx, a end
		end
	end
end

local function allocSet()
	local set = {}
	for id in pairs(build.spec.allocNodes) do set[id] = true end
	return set
end

-- Ids allocated in `after` but not in `before` (and vice versa), ignoring start nodes.
local function allocDiff(before, after)
	local added, removed = {}, {}
	local nodes = build.spec.nodes
	for id in pairs(after) do if not before[id] and not isStartNode(nodes[id]) then t_insert(added, id) end end
	for id in pairs(before) do if not after[id] and nodes[id] and not isStartNode(nodes[id]) then t_insert(removed, id) end end
	t_sort(added)
	t_sort(removed)
	return added, removed
end

local function plural(n, word) return n .. " " .. word .. (n == 1 and "" or "s") end

local function nodeLabel(node)
	if node.isAttribute then return "Attribute (" .. node.dn .. ")" end
	return node.dn
end

-- Switch class the way the class dropdown does (Modules/Build.lua:246-271): free when the tree is empty or
-- connected to the new class's start; otherwise only with force (orphans are pruned) or connect (ConnectToClass).
local function switchClass(classId, opts)
	local spec = build.spec
	local class = spec.tree.classes[classId]
	if spec:CountAllocNodes() == 0 or spec:IsClassConnected(classId) then
		spec:SelectClass(classId)
	elseif opts.connect then
		local before = allocSet()
		if not spec:ConnectToClass(classId) then error("could not connect the tree to the " .. class.name .. " start", 0) end
		spec:SelectClass(classId)
		-- Observed: with weapon-set nodes allocated, ConnectToClass (PassiveSpec.lua:810) returned true without allocating
		-- a connecting path, and SelectClass then pruned the whole tree. Cause not confirmed. -- verify this
		-- Don't let connect silently reset the tree. Ascendancy nodes are always refunded by SelectClass, so ignore them.
		local _, removed = allocDiff(before, allocSet())
		local lost = 0
		for _, id in ipairs(removed) do
			if not spec.nodes[id].ascendancyName then lost = lost + 1 end
		end
		if lost > 0 then
			error("connect:true could not keep the tree connected to the " .. class.name .. " start (" .. plural(lost, "node") ..
				" would be refunded). Retry with force:true to reset it.", 0)
		end
	elseif opts.force then
		spec:SelectClass(classId)
	else
		error("Changing class to " .. class.name .. " will reset your passive tree (it is not connected to the " .. class.name ..
			" start). Retry with force:true to reset it, or connect:true to path to the " .. class.name .. " start.", 0)
	end
end

-- Weapon-set allocation rule for Keystones/Sockets (PassiveTreeView.lua:393-423); AllocNode itself does not enforce it.
local function isGlobalNode(node)
	return node.type == "Keystone" or node.type == "Socket" or node.containJewelSocket
end

local function lockedBy(node)
	if not node.unlockConstraint then return nil end
	local missing = {}
	for _, id in ipairs(node.unlockConstraint.nodes) do
		local other = build.spec.nodes[id]
		if other and not other.alloc then t_insert(missing, other.dn .. " (" .. id .. ")") end
	end
	if #missing > 0 then return t_concat(missing, ", ") end
end

-- Re-pick the attribute of an allocated attribute node.
local function switchAttribute(node, attr)
	local spec = build.spec
	if node.dn == ATTR_NAMES[attr] then return nil, false end
	local old = node.dn
	spec.attributeIndex = attr
	spec:SwitchAttributeNode(node.id, attr)
	spec:BuildAllDependsAndPaths()
	return { id = node.id, dn = spec.nodes[node.id].dn }, "Changed attribute " .. node.id .. " from " .. old .. " to " .. ATTR_NAMES[attr]
end

---------------------------------------------------------------- treeData (static geometry)
local treeDataCache = { version = nil, json = nil }

-- Art references for the client (sprite names resolved by web/.cache/art/<version>/manifest.json, built by
-- web/bin/build-art). Mirrors PassiveTreeView:Draw (Classes/PassiveTreeView.lua:597-1180). Sizes are PoB's
-- targetSize values, which are half-extents: DrawAsset draws x - width .. x + width.
local function overlayNames(o)
	return o and { alloc = o.alloc, path = o.path, unalloc = o.unalloc } or nil
end

local function addNodeArt(e, tn, tree)
	e.icon = tn.icon
	local ts = tn.targetSize or {}
	-- PoB gives Normal nodes no targetSize.effect; for the few with an activeEffectImage it draws the shared asset at
	-- whatever size another node last set on it, which is 380 * scaleImage for every type that sets one. -- verify this
	local fxw = ts.effect and ts.effect.width or (tn.activeEffectImage and math.floor(380 * tree.scaleImage)) or 0
	e.ts = { ts.width or 0, ts.overlay and ts.overlay.width or 0, fxw }
	if tn.type == "AscendClassStart" then
		local name = "AscendancyMiddle"
		if tn.ascendancyName and tree.secondaryAscendNameMap and tree.secondaryAscendNameMap[tn.ascendancyName] then
			name = "Azmeri" .. name
		end
		e.ov = { alloc = name, path = name, unalloc = name }
	elseif tn.nodeOverlay then
		-- Per-node frames (ascendancy nodes); everything else uses art.overlays[type] (tree.nodeOverlay).
		e.ov = overlayNames(tn.nodeOverlay)
	end
	if tn.activeEffectImage then e.fx = tn.activeEffectImage end
	if tn.containJewelSocket then e.jsock = true end
end

local function bgInfo(b, scale)
	if not b then return nil end
	return { image = b.image, x = round1(b.x * scale), y = round1(b.y * scale), w = b.width, h = b.height }
end

local function buildTreeData()
	local spec, tree = build.spec, build.spec.tree
	local out = { version = spec.treeVersion, nodes = {}, edges = {}, classes = {} }
	local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
	local included = {}
	for id, n in pairs(spec.nodes) do
		local tn = tree.nodes[id]
		if n.type ~= "OnlyImage" and n.group then
			included[id] = true
			local e = { id = id, x = round1(n.x), y = round1(n.y), type = n.type, dn = tn.dn, sd = tn.sd, asc = n.ascendancyName, hit = n.size }
			if n.isAttribute then e.isAttribute = true end
			if n.isAttribute or n.isSwitchable then
				e.options = {}
				for k, o in pairs(tn.options) do e.options[tostring(k)] = { dn = o.dn, sd = o.sd } end
			end
			if n.unlockConstraint then e.unlockConstraint = n.unlockConstraint.nodes end
			if n.classesStart then e.classStart = n.classesStart end
			if n.isAscendancyStart or n.type == "AscendClassStart" then e.ascStart = true end
			addNodeArt(e, tn, tree)
			t_insert(out.nodes, e)
			minX, minY = math.min(minX, n.x), math.min(minY, n.y)
			maxX, maxY = math.max(maxX, n.x), math.max(maxY, n.y)
		end
	end
	t_sort(out.nodes, function(a, b) return a.id < b.id end)
	out.bounds = { minX = round1(minX), minY = round1(minY), maxX = round1(maxX), maxY = round1(maxY) }

	-- Edges: same filters and arc/line classification as PassiveTree:BuildConnector (Classes/PassiveTree.lua:304-366, 630-705).
	-- Connector vertices can't be used headless: ImageSize() is 1x1, so arcs are recomputed from the orbit.
	local seen = {}
	local ids = {}
	for id in pairs(tree.nodes) do t_insert(ids, id) end
	t_sort(ids)
	for _, id in ipairs(ids) do
		local n = tree.nodes[id]
		for _, c in ipairs(n.connections or {}) do
			local o = tree.nodes[c.id]
			local key = math.min(id, c.id) .. "-" .. math.max(id, c.id)
			if o and included[id] and included[c.id] and id ~= c.id and n.ascendancyName == o.ascendancyName
				and not n.classesStart and not o.classesStart and not seen[key] then
				seen[key] = true
				local e = { a = id, b = c.id, kind = "line", asc = n.ascendancyName }
				local orbit = c.orbit
				-- orbit 2147483647 is a sentinel drawn as a straight line (orbitRadii lookup fails).
				if orbit ~= 0 and tree.orbitRadii[m_abs(orbit) + 1] then
					local r = tree.orbitRadii[m_abs(orbit) + 1] * tree.scaleImage
					local dx, dy = o.x - n.x, o.y - n.y
					local dist = m_sqrt(dx * dx + dy * dy)
					if dist < r * 2 then
						local perp = m_sqrt(r * r - dist * dist / 4) * (orbit > 0 and 1 or -1)
						e.kind, e.cx, e.cy, e.r = "arc", round1(n.x + dx / 2 + perp * (dy / dist)), round1(n.y + dy / 2 - perp * (dx / dist)), r
					end
				elseif orbit == 0 and n.g == o.g and n.o == o.o then
					e.kind, e.cx, e.cy, e.r = "arc", round1(n.group.x * tree.scaleImage), round1(n.group.y * tree.scaleImage), tree.orbitRadii[n.o + 1] * tree.scaleImage
				end
				t_insert(out.edges, e)
			end
		end
	end

	for cid, c in pairs(tree.classes) do
		local cls = { id = cid, name = c.name, startNodeId = c.startNodeId, ascendancies = {} }
		if c.background then
			cls.bg = bgInfo(c.background, tree.scaleImage)
			local act, bg = c.background.active, c.background.bg
			if act then cls.bg.active = { w = act.width, h = act.height } end
			if bg then cls.bg.bg = { w = bg.width, h = bg.height } end
		end
		for idx, a in pairs(c.classes) do
			if idx ~= 0 then
				t_insert(cls.ascendancies, { id = idx, name = a.name, key = a.id, replace = a.replace, replaceBy = a.replaceBy,
					startNodeId = a.startNodeId, bg = bgInfo(a.background, tree.scaleImage) })
			end
		end
		t_sort(cls.ascendancies, function(a, b) return a.id < b.id end)
		t_insert(out.classes, cls)
	end
	t_sort(out.classes, function(a, b) return a.id < b.id end)

	local art = { scaleImage = tree.scaleImage, overlays = {}, decor = {}, groups = {} }
	for typ, o in pairs(tree.nodeOverlay or {}) do art.overlays[typ] = overlayNames(o) end
	-- OnlyImage nodes are the art in the middle of many groups (drawn at 15% alpha); they are not nodes for the client.
	for id, tn in pairs(tree.nodes) do
		if tn.type == "OnlyImage" and tn.activeEffectImage and tn.x then
			local ts = tn.targetSize or {}
			t_insert(art.decor, { id = id, x = round1(tn.x), y = round1(tn.y), img = tn.activeEffectImage, w = ts.width or 0,
				unlockConstraint = tn.unlockConstraint and tn.unlockConstraint.nodes or nil })
		end
	end
	t_sort(art.decor, function(a, b) return a.id < b.id end)
	-- Group backgrounds (group.background). No 0_1..0_5 group has one; kept for parity with PoB, untested. -- verify this
	for gid, g in pairs(tree.groups) do
		if g.background and not g.isProxy then
			local b = g.background
			t_insert(art.groups, { id = gid, x = round1(g.x * tree.scaleImage), y = round1(g.y * tree.scaleImage), image = b.image,
				half = b.isHalfImage ~= nil or nil, offsetX = b.offsetX, offsetY = b.offsetY })
		end
	end
	t_sort(art.groups, function(a, b) return a.id < b.id end)
	out.art = art
	return out
end

ctx.register("treeData", function()
	local version = build.spec.treeVersion
	if treeDataCache.version ~= version then
		treeDataCache.json = require("dkjson").encode(buildTreeData())
		treeDataCache.version = version
	end
	local json = treeDataCache.json
	-- dkjson inserts a __tojson result verbatim, so the 1+ MB payload is encoded only once per tree version.
	return setmetatable({}, { __tojson = function() return json end })
end)

---------------------------------------------------------------- state provider
ctx.provideState("tree", function()
	local spec, tree = build.spec, build.spec.tree
	local alloc, allocMode, overrides = {}, emptyObject(), emptyObject()
	for id, node in pairs(spec.allocNodes) do
		t_insert(alloc, id)
		if node.allocMode and node.allocMode > 0 then allocMode[tostring(id)] = node.allocMode end
	end
	t_sort(alloc)
	-- ReplaceNode assigns sd by reference (PassiveSpec.lua:2094-2110), so identity tells us the text was replaced
	-- (attribute choice, class/ascendancy-switchable node, conquered node).
	for id, node in pairs(spec.nodes) do
		local tn = tree.nodes[id]
		if tn and (node.sd ~= tn.sd or node.dn ~= tn.dn or node.icon ~= tn.icon) and node.type ~= "OnlyImage" then
			-- ReplaceNode also swaps the icon (attribute choice, conquered nodes).
			overrides[tostring(id)] = { dn = node.dn, sd = node.sd, icon = node.icon ~= tn.icon and node.icon or nil }
		end
	end
	local used, ascUsed, _, _, ws1, ws2 = spec:CountAllocNodes()
	local out = build.calcsTab and build.calcsTab.mainOutput or {}
	local extra = out.ExtraPoints or 0
	local wsExtra = out.PassivePointsToWeaponSetPoints or 0
	return {
		version = spec.treeVersion,
		alloc = alloc,
		allocMode = allocMode,
		overrides = overrides,
		classId = spec.curClassId,
		className = spec.curClassName,
		ascendancyId = spec.curAscendClassId,
		ascendancyName = effectiveAscendancy(spec),
		allocModeCurrent = spec.allocMode,
		-- Point maths from Build.lua EstimatePlayerProgress (Modules/Build.lua:1025-1054).
		points = {
			used = used - math.min(ws1, ws2), max = 99 + build.maxWeaponSets + extra,
			ascUsed = ascUsed, ascMax = 8,
			ws1 = ws1, ws2 = ws2, wsMax = build.maxWeaponSets + wsExtra,
		},
	}
end)

---------------------------------------------------------------- allocate / refund
local function allocNode(args)
	local spec = build.spec
	local node = resolveNode(args.id, function(n) return not n.alloc end)
	local attr = parseAttr(args.attr)
	local weaponSet = parseWeaponSet(args.weaponSet)
	if isStartNode(node) then error(node.dn .. " is a start node; use setClass / setAscendancy", 0) end
	if node.alloc then
		if node.isAttribute and attr then return switchAttribute(node, attr) end
		return nil, false
	end
	local locked = lockedBy(node)
	if locked then error(node.dn .. " is locked until " .. locked .. " is allocated", 0) end

	local before = allocSet()
	local prefix = ""
	-- Clicking a node of another ascendancy switches to it (PassiveTreeView.lua:445-536).
	if node.ascendancyName and node.ascendancyName ~= effectiveAscendancy(spec) then
		local classId, ascIndex, asc = findAscendancy(node.ascendancyName)
		if not classId then error("unknown ascendancy " .. node.ascendancyName, 0) end
		if classId ~= spec.curClassId then
			switchClass(classId, { force = args.force, connect = args.connect })
			prefix = "Switched to " .. spec.curClassName .. " / " .. asc.name .. "; "
		else
			prefix = "Switched ascendancy to " .. asc.name .. "; "
		end
		spec:SelectAscendClass(ascIndex)
	end
	if not node.path then error(node.dn .. " (" .. node.id .. ") is not reachable from the allocated tree", 0) end
	if isGlobalNode(node) and (weaponSet > 0 or build.treeTab.viewer:IsConnectedToWeaponSetNodes(node)) then
		error(node.type .. " " .. node.dn .. " can only be allocated in the main tree, not through weapon-set nodes", 0)
	end

	-- AllocNode re-switches every attribute node on the path (target included) to spec.attributeIndex or Strength
	-- (PassiveSpec.lua:1004-1012), so the chosen attr must go into spec.attributeIndex, not only into SwitchAttributeNode.
	if attr then spec.attributeIndex = attr end
	if node.isAttribute then
		local a = attr or spec.attributeIndex or 1
		spec:SwitchAttributeNode(node.id, a)
		spec.attributeIndex = a
	end
	-- spec.allocMode is not saved and the spec is recreated on every load, so the weapon set is a per-call input.
	local prevMode = spec.allocMode
	spec.allocMode = weaponSet
	spec:AllocNode(node)
	spec.allocMode = prevMode
	-- AllocNode silently does nothing when no path exists for the weapon set (PassiveSpec.lua:961-995).
	if not node.alloc then
		error("could not allocate " .. node.dn .. (weaponSet > 0 and (" in weapon set " .. weaponSet .. " (no path through compatible nodes)") or ""), 0)
	end

	local added, removed = allocDiff(before, allocSet())
	local summary = prefix .. "Allocated " .. nodeLabel(node)
	if weaponSet > 0 and not node.ascendancyName then summary = summary .. " in weapon set " .. weaponSet end
	local extras = {}
	if #added > 1 then t_insert(extras, "+" .. plural(#added - 1, "path node")) end
	if #removed > 0 then t_insert(extras, "-" .. plural(#removed, "node") .. " refunded") end
	if #extras > 0 then summary = summary .. " (" .. t_concat(extras, ", ") .. ")" end
	return { id = node.id, dn = node.dn, added = added, removed = removed }, summary
end
ctx.register("allocNode", allocNode, { mutates = true })

ctx.register("deallocNode", function(args)
	local spec = build.spec
	local node = resolveNode(args.id, function(n) return n.alloc end)
	local weaponSet = parseWeaponSet(args.weaponSet)
	if isStartNode(node) then error(node.dn .. " is a start node and cannot be refunded", 0) end
	if not node.alloc then return nil, false end
	if isGlobalNode(node) and (node.allocMode or 0) == 0 and weaponSet > 0 then
		error(node.dn .. " was allocated in the main tree; refund it from the main tree (weaponSet 0)", 0)
	end
	local label = nodeLabel(node)
	local before = allocSet()
	-- DeallocNode also clears hashOverrides of attribute dependents (PassiveSpec.lua:1050-1054); the clicked
	-- node is reset explicitly like PassiveTreeView.lua:434.
	if node.isAttribute then spec.hashOverrides[node.id] = nil end
	spec:DeallocNode(node)
	local _, removed = allocDiff(before, allocSet())
	local summary = "Refunded " .. label
	if #removed > 1 then summary = summary .. " (+" .. plural(#removed - 1, "dependent node") .. ")" end
	return { id = node.id, removed = removed }, summary
end, { mutates = true })

ctx.register("setAttribute", function(args)
	local node = resolveNode(args.id, function(n) return n.alloc and n.isAttribute end)
	local attr = parseAttr(args.attr)
	if not attr then error("missing attr (1/'str', 2/'dex', 3/'int')", 0) end
	if not node.isAttribute then error(node.dn .. " is not an attribute node", 0) end
	if not node.alloc then error(node.dn .. " (" .. node.id .. ") is not allocated; use allocNode {id, attr}", 0) end
	return switchAttribute(node, attr)
end, { mutates = true })

ctx.register("setClass", function(args)
	local spec = build.spec
	local classId, class = resolveClass(args.id or args.name)
	if classId == spec.curClassId then return nil, false end
	local before = allocSet()
	switchClass(classId, { force = args.force, connect = args.connect })
	local added, removed = allocDiff(before, allocSet())
	local summary = "Changed class to " .. class.name
	if #added > 0 then summary = summary .. " (+" .. plural(#added, "connecting node") .. ")" end
	if #removed > 0 then summary = summary .. " (" .. plural(#removed, "node") .. " refunded)" end
	return { classId = classId, className = class.name, added = added, removed = removed }, summary
end, { mutates = true })

ctx.register("setAscendancy", function(args)
	local spec = build.spec
	local ref = args.id
	if ref == nil then ref = args.name end
	if ref == nil then error("missing ascendancy id or name (0 or 'None' clears it)", 0) end
	local idx, classId, asc = tonumber(ref), nil, nil
	if idx then
		if idx ~= 0 and not spec.curClass.classes[idx] then idx = nil end
	elseif tostring(ref):lower() == "none" then
		idx = 0
	else
		classId, idx, asc = findAscendancy(ref)
	end
	if not idx then
		local names = { "0 None" }
		for i, a in pairs(spec.curClass.classes) do if i ~= 0 then t_insert(names, i .. " " .. a.name) end end
		t_sort(names)
		error("unknown ascendancy '" .. tostring(ref) .. "' for " .. spec.curClassName .. "; valid: " .. t_concat(names, ", ") ..
			" (or any other class's ascendancy name)", 0)
	end
	local before = allocSet()
	local prefix = ""
	if classId and classId ~= spec.curClassId then
		switchClass(classId, { force = args.force, connect = args.connect })
		prefix = "Changed class to " .. spec.curClassName .. "; "
	end
	if idx == spec.curAscendClassId then return nil, false end
	spec:SelectAscendClass(idx)
	local _, removed = allocDiff(before, allocSet())
	local summary = prefix .. (idx == 0 and "Cleared ascendancy" or ("Ascendancy set to " .. spec.curAscendClassName))
	if #removed > 0 then summary = summary .. " (" .. plural(#removed, "node") .. " refunded)" end
	return { classId = spec.curClassId, ascendancyId = idx, ascendancyName = spec.curAscendClassName, removed = removed }, summary
end, { mutates = true })

---------------------------------------------------------------- previews (read-only)
-- Stat diff rows like buildMode:CompareStatList (Modules/Build.lua:2585-2626).
local function statDiff(rows, statList, actor, base, new, minion)
	local flags = actor and actor.mainSkill and actor.mainSkill.activeEffect and actor.mainSkill.activeEffect.statSet.skillFlags or {}
	for _, sd in ipairs(statList) do
		if sd.stat and (not sd.flag or flags[sd.flag]) and not sd.childStat and sd.stat ~= "SkillDPS" then
			local v1, v2 = new[sd.stat] or 0, base[sd.stat] or 0
			local diff = v1 - v2
			if sd.stat == "FullDPS" and not new[sd.stat] then diff = 0 end
			if (diff > 0.001 or diff < -0.001) and (not sd.condFunc or sd.condFunc(v1, new) or sd.condFunc(v2, base)) then
				local mult = (sd.pc or sd.mod) and 100 or 1
				t_insert(rows, {
					stat = sd.stat, label = (minion and "Minion " or "") .. sd.label, minion = minion or nil,
					before = v2 * mult, after = v1 * mult, diff = diff * mult, fmt = sd.fmt,
					better = (sd.lowerIsBetter and diff < 0) or (not sd.lowerIsBetter and diff > 0),
				})
			end
		end
	end
end

local function compareOutputs(base, new)
	local env = build.calcsTab.mainEnv
	local rows = {}
	if env.player.mainSkill and env.player.mainSkill.minion and base.Minion and new.Minion then
		statDiff(rows, build.minionDisplayStats, env.minion, base.Minion, new.Minion, true)
	end
	statDiff(rows, build.displayStats, env.player, base, new)
	return rows
end

-- A detached copy of an attribute node switched to option attr (the spec node is left untouched).
local function attributeCopy(node, attr)
	local copy = copyTableSafe(node, true, true)
	build.spec:ReplaceNode(copy, build.spec.tree.nodes[node.id].options[attr])
	return copy
end

ctx.register("previewNode", function(args)
	local spec = build.spec
	local node = resolveNode(args.id)
	local attr = parseAttr(args.attr) or spec.attributeIndex or 1
	-- GetMiscCalculator closures are rebuilt by every calc; always fetch them fresh (Classes/CalcsTab.lua:524-526).
	local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
	local res = { id = node.id, dn = node.dn, alloc = node.alloc and true or false, pathIds = {}, node = {}, path = {} }
	if isStartNode(node) then return res end
	if node.alloc then
		res.node = compareOutputs(calcBase, calcFunc({ removeNodes = { [node] = true } }))
		local set = {}
		for _, n in ipairs(node.depends) do
			set[n] = true
			t_insert(res.pathIds, n.id)
		end
		if #node.depends > 1 then res.path = compareOutputs(calcBase, calcFunc({ removeNodes = set })) end
	elseif build.calcsTab.mainEnv.grantedPassives[node.id] then
		-- Granted passives are keyed by id, not node (map_3 recipe 3); this branch has not been exercised. -- verify this
		res.node = compareOutputs(calcBase, calcFunc({ removeNodes = { [node.id] = true } }))
	else
		local key = node.isAttribute and attributeCopy(node, attr) or node
		res.node = compareOutputs(calcBase, calcFunc({ addNodes = { [key] = true } }))
		if node.path and not lockedBy(node) then
			-- node.path runs target -> ... -> first node after the allocated root; report it root-side first.
			local set = {}
			for i = #node.path, 1, -1 do
				local n = node.path[i]
				t_insert(res.pathIds, n.id)
				-- The real AllocNode turns every attribute node on the path into the chosen attribute, so preview that.
				if n == node then set[key] = true
				elseif n.isAttribute then set[attributeCopy(n, attr)] = true
				else set[n] = true end
			end
			res.pathRoot = node.path.root and node.path.root.id or (node.pathRoot and node.pathRoot.id)
			if #node.path > 1 then res.path = compareOutputs(calcBase, calcFunc({ addNodes = set })) end
		else
			res.unreachable = true
		end
	end
	return res
end)

---------------------------------------------------------------- node power heat map (read-only, chunked)
-- Mirrors CalcsTab:PowerBuilder (Classes/CalcsTab.lua:551-680), which runs as a coroutine yielding every 100 ms; here each
-- nodePower call computes for up to budgetMs and keeps the rest of the job for the next call.
local POWER_ALIASES = { dps = "FullDPS", life = "Life", es = "EnergyShield", ehp = "TotalEHP" }
local POWER_MAX_JOBS = 4 -- jobs kept per build revision (different stat/attr/refund/path combinations)
local power = { rev = nil, jobs = {}, count = 0 }

local function powerStatEntry(name)
	local stat = POWER_ALIASES[tostring(name):lower()] or tostring(name)
	for _, e in ipairs(data.powerStatList) do
		if e.stat == stat and not e.ignoreForNodes then return e end
	end
	error("unknown power stat '" .. stat .. "'; use dps, life, es, ehp or a stat from PoB's node power list (e.g. Armour, Mana)", 0)
end

local function newPowerJob(entry, attr, refund, withPath)
	local spec = build.spec
	local granted = build.calcsTab.mainEnv.grantedPassives
	local list = {}
	for id, node in pairs(spec.nodes) do
		-- Generic attribute nodes have modKey "" (PoB skips them); they are evaluated as the chosen attribute instead.
		if (node.modKey ~= "" or node.isAttribute) and not granted[id] and not isStartNode(node) and node.type ~= "OnlyImage" then
			-- node.path is nil for unreachable nodes, other ascendancies and locked unlockConstraint nodes.
			if (node.alloc and refund) or (not node.alloc and node.path) then t_insert(list, node) end
		end
	end
	-- Nearby nodes first (allocated nodes have pathDist 0), like PoB's distance-ordered pass.
	t_sort(list, function(a, b)
		local da, db = a.alloc and 0 or a.pathDist, b.alloc and 0 or b.pathDist
		if da ~= db then return da < db end
		return a.id < b.id
	end)
	local queue = {}
	for i, node in ipairs(list) do queue[i] = node.id end
	local _, calcBase = build.calcsTab:GetMiscCalculator()
	-- GetFromOutput falls back to CombinedDPS (+ minion) when no group is in Full DPS (calcBase.FullDPS is nil then).
	local label = (entry.stat == "FullDPS" and calcBase.FullDPS == nil) and "Combined DPS" or entry.label
	return {
		entry = entry, label = label, attr = attr, withPath = withPath,
		useFullDPS = entry.stat == "FullDPS",
		base = data.powerStatList.GetFromOutput(calcBase, entry),
		queue = queue, nextIndex = 1, results = {}, cache = {}, errors = 0,
	}
end

local function powerValue(job, output)
	local v = data.powerStatList.GetFromOutput(output, job.entry) - job.base
	if v ~= v or v == math.huge or v == -math.huge then return 0 end
	return math.floor(v * 1000 + 0.5) / 1000
end

local function computePower(job, node, calcFunc)
	local function calc(override) return powerValue(job, calcFunc(override, job.useFullDPS)) end
	local r = { id = node.id }
	if node.alloc then
		r.alloc = true
		-- Same-modKey nodes are assumed to have the same effect, as PoB does (this ignores jewel-radius differences). -- verify this
		local key = "-" .. node.modKey
		if job.cache[key] == nil then job.cache[key] = calc({ removeNodes = { [node] = true } }) end
		r.node = job.cache[key]
		if job.withPath and #node.depends > 1 then
			local set = {}
			for _, n in ipairs(node.depends) do set[n] = true end
			r.path = calc({ removeNodes = set })
			r.dist = #node.depends
			r.perPoint = math.floor(r.path / r.dist * 1000 + 0.5) / 1000
		end
		return r
	end
	local target = node.isAttribute and attributeCopy(node, job.attr) or node
	local key = node.isAttribute and ("\0attr" .. job.attr) or node.modKey
	if job.cache[key] == nil then job.cache[key] = calc({ addNodes = { [target] = true } }) end
	r.node = job.cache[key]
	r.dist = node.pathDist
	if node.ascendancyName then r.asc = true end
	if job.withPath and node.pathDist > 1 then
		-- Same substitution as previewNode: AllocNode turns every attribute node on the path into the chosen attribute.
		local set = {}
		for _, n in ipairs(node.path) do
			if n == node then set[target] = true
			elseif n.isAttribute then set[attributeCopy(n, job.attr)] = true
			else set[n] = true end
		end
		r.path = calc({ addNodes = set })
		r.perPoint = math.floor(r.path / node.pathDist * 1000 + 0.5) / 1000
	end
	return r
end

ctx.register("nodePower", function(args)
	local spec = build.spec
	local entry = powerStatEntry(args.stat or "dps")
	local attr = parseAttr(args.attr) or spec.attributeIndex or 1
	local refund = args.refund == true
	local withPath = args.path ~= false
	-- Jobs hold only ids and numbers and are valid for one build revision.
	if power.rev ~= ctx.rev then
		power.rev, power.jobs, power.count = ctx.rev, {}, 0
	end
	local jobKey = t_concat({ entry.stat, attr, tostring(refund), tostring(withPath) }, ":")
	local job = power.jobs[jobKey]
	if not job then
		if power.count >= POWER_MAX_JOBS then power.jobs, power.count = {}, 0 end
		job = newPowerJob(entry, attr, refund, withPath)
		power.jobs[jobKey] = job
		power.count = power.count + 1
	end

	local budget = math.max(1, math.min(tonumber(args.budgetMs) or 150, 2000)) / 1000
	local from = math.floor(tonumber(args.cursor) or 0)
	-- A cursor from another revision indexes a different result list: start the caller over.
	if args.rev ~= nil and tonumber(args.rev) ~= ctx.rev then from = 0 end
	from = math.max(0, math.min(from, #job.results))

	if job.queue[job.nextIndex] then
		local calcFunc = build.calcsTab:GetMiscCalculator()
		-- With viewMode "TREE" (saved in the build) calcFunc also runs Full DPS for every call, even when asked not to
		-- (Modules/Calcs.lua:124,136). Non-DPS stats don't need it; skipping it measured ~2.7x faster (one small build). -- verify this
		local viewMode = build.viewMode
		if not job.useFullDPS then build.viewMode = "CALCS" end
		local deadline = os.clock() + budget
		local ok, err = pcall(function()
			repeat
				local node = spec.nodes[job.queue[job.nextIndex]]
				job.nextIndex = job.nextIndex + 1
				local okNode, r = pcall(computePower, job, node, calcFunc)
				if okNode then t_insert(job.results, r) else job.errors = job.errors + 1 end
			until not job.queue[job.nextIndex] or os.clock() >= deadline
		end)
		build.viewMode = viewMode
		if not ok then error(err, 0) end
	end

	local out, maxV, minV = {}, 0, 0
	for i = from + 1, #job.results do t_insert(out, job.results[i]) end
	-- Scale over unallocated non-ascendancy nodes, like PoB's powerMax.
	for _, r in ipairs(job.results) do
		if not r.alloc and not r.asc then
			if r.node > maxV then maxV = r.node end
			if r.node < minV then minV = r.node end
		end
	end
	local done = job.queue[job.nextIndex] == nil
	return {
		rev = ctx.rev, stat = entry.stat, label = job.label, attr = attr,
		from = from, cursor = (not done) and #job.results or nil, done = done,
		computed = job.nextIndex - 1, total = #job.queue, errors = job.errors, -- computed counts failed nodes too
		results = out, max = maxV, min = minV,
	}
end)

---------------------------------------------------------------- search (read-only)
local TYPE_RANK = { Keystone = 1, Notable = 2, Socket = 3, Normal = 4 }

ctx.register("findNodes", function(args)
	local spec = build.spec
	local q = args.q or args.query
	if type(q) ~= "string" or q == "" then error("missing q (text to find in node names or stats)", 0) end
	q = q:lower()
	local limit = math.max(1, math.min(tonumber(args.limit) or 30, 500))
	local hits = {}
	for id, node in pairs(spec.nodes) do
		if node.type ~= "OnlyImage" and not isStartNode(node) then
			local match = node.dn and node.dn:lower():find(q, 1, true)
			if not match and node.sd then
				for _, line in ipairs(node.sd) do
					if line:lower():find(q, 1, true) then match = true break end
				end
			end
			if match then t_insert(hits, node) end
		end
	end
	t_sort(hits, function(a, b)
		if (a.alloc or false) ~= (b.alloc or false) then return a.alloc == true end
		local ra, rb = TYPE_RANK[a.type] or 5, TYPE_RANK[b.type] or 5
		if ra ~= rb then return ra < rb end
		local da, db = a.pathDist or 1000, b.pathDist or 1000
		if da ~= db then return da < db end
		return a.id < b.id
	end)
	local out = {}
	for i = 1, math.min(#hits, limit) do
		local n = hits[i]
		out[i] = {
			id = n.id, dn = n.dn, type = n.type, sd = n.sd, alloc = n.alloc and true or false, asc = n.ascendancyName,
			pathDist = (not n.alloc and n.pathDist and n.pathDist < 1000) and n.pathDist or nil, -- 1000 = unreachable
		}
	end
	return out
end)

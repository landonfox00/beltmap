-- Copyright (C) 2026 Landon Fox
--
-- This work may be distributed and/or modified under the conditions of the
-- LaTeX Project Public License, either version 1.3c of this license or (at your
-- option) any later version. The latest version of this license is in
--   https://www.latex-project.org/lppl.txt
-- and version 1.3c or later is part of all distributions of LaTeX version
-- 2008 or later.
--
-- This work has the LPPL maintenance status `maintained'.
-- The Current Maintainer of this work is Landon Fox.
--
-- This work consists of the files beltmap.sty, tikzlibrarybeltmap.code.tex,
-- beltmap.lua, beltmap-net.lua, beltmap_export.py, beltmap-doc.tex, and the
-- files in examples/.

-- beltmap.lua: reads belt layouts, traces their belts, and writes TikZ for beltmap.sty.
--
-- Inputs: Factorio-SAT tiles (JSON), search records (JSONL), blueprint strings and books
-- (Factorio 1.1 and 2.0), and the character grid of the beltgrid environment.  The tracer
-- numbers the belts in the order it meets them, which fixes their colors.
--  Runs under LuaLaTeX, and under texlua for the
-- tests (no tex or token library needed until emit()).

local M = { version = '0.2' }
local NET = require('beltmap-net')
M.NET = NET

local VEC = { [0] = { 1, 0 }, { 0, -1 }, { -1, 0 }, { 0, 1 } }
local DIRS = { right = 0, up = 1, left = 2, down = 3 }
local DIRNAME = { [0] = 'right', 'up', 'left', 'down' }
local TIERS = {
	yellow = { prefix = '', gap = 4, name = 'yellow' },
	red = { prefix = 'fast-', gap = 6, name = 'red' },
	blue = { prefix = 'express-', gap = 8, name = 'blue' },
	turbo = { prefix = 'turbo-', gap = 10, name = 'turbo' },
}
local TIER_ORDER = { 'yellow', 'red', 'blue', 'turbo' }
local PREFIX = { [''] = 'yellow', ['fast-'] = 'red', ['express-'] = 'blue', ['turbo-'] = 'turbo' }
local TIER_RGB = { yellow = { 240, 184, 32 }, red = { 226, 66, 50 }, blue = { 64, 150, 236 }, turbo = { 132, 204, 56 } }

-- Geometry in tiles.
local LW, MARGIN, UNDER, HOOD_MOUTH, HOOD_END = 0.29, 0.16, 0.05, 0.06, 0.42

local function fail(msg)
	error({ beltmap = msg }, 0)
end

-- ------------------------------------------------------------------ JSON

local function json_decode(s)
	local pos = 1
	local value
	local function ws()
		pos = s:find('[^ \t\r\n]', pos) or #s + 1
	end
	local function bad(what)
		fail(string.format('bad JSON (%s) at character %d', what, pos))
	end
	local ESC = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }
	local function str()
		if s:sub(pos, pos) ~= '"' then bad('string expected') end
		local out, i = {}, pos + 1
		while true do
			local c = s:sub(i, i)
			if c == '"' then
				pos = i + 1
				return table.concat(out)
			elseif c == '\\' then
				local e = s:sub(i + 1, i + 1)
				if e == 'u' then
					out[#out + 1] = utf8.char(tonumber(s:sub(i + 2, i + 5), 16))
					i = i + 6
				else
					out[#out + 1] = ESC[e] or e
					i = i + 2
				end
			elseif c == '' then
				bad('unterminated string')
			else
				local j = s:find('["\\]', i) or #s + 1
				out[#out + 1] = s:sub(i, j - 1)
				i = j
			end
		end
	end
	function value()
		ws()
		local c = s:sub(pos, pos)
		if c == '{' then
			local t = {}
			pos = pos + 1
			ws()
			if s:sub(pos, pos) == '}' then
				pos = pos + 1
				return t
			end
			while true do
				ws()
				local k = str()
				ws()
				if s:sub(pos, pos) ~= ':' then bad('":" expected') end
				pos = pos + 1
				t[k] = value()
				ws()
				local d = s:sub(pos, pos)
				pos = pos + 1
				if d == '}' then return t end
				if d ~= ',' then bad('"," or "}" expected') end
			end
		elseif c == '[' then
			local t, n = {}, 0
			pos = pos + 1
			ws()
			if s:sub(pos, pos) == ']' then
				pos = pos + 1
				return t
			end
			while true do
				n = n + 1
				t[n] = value()
				ws()
				local d = s:sub(pos, pos)
				pos = pos + 1
				if d == ']' then return t end
				if d ~= ',' then bad('"," or "]" expected') end
			end
		elseif c == '"' then
			return str()
		elseif s:sub(pos, pos + 3) == 'true' then
			pos = pos + 4
			return true
		elseif s:sub(pos, pos + 4) == 'false' then
			pos = pos + 5
			return false
		elseif s:sub(pos, pos + 3) == 'null' then
			pos = pos + 4
			return nil
		else
			local num = s:match('^-?%d+%.?%d*[eE]?[-+]?%d*', pos)
			if not num or num == '' then bad('value expected') end
			pos = pos + #num
			local v = tonumber(num)
			return math.tointeger(v) or v
		end
	end
	local v = value()
	return v
end
M.json_decode = json_decode

-- ------------------------------------------------------------------ positions and layouts
-- A layout is { w, h, cells = { [key] = tile } }; every tile carries pos = { x, y, k }.

local function P(x, y)
	return { x = x, y = y, k = x .. ',' .. y }
end

local function less(a, b)
	if a.x ~= b.x then return a.x < b.x end
	return a.y < b.y
end

local function add(p, d, n)
	n = n or 1
	return P(p.x + n * VEC[d][1], p.y + n * VEC[d][2])
end

local function out_dir(t)
	if t.type == 'belt' then return t.output_direction end
	return t.direction
end

local function copy(t)
	local u = {}
	for k, v in pairs(t) do u[k] = v end
	return u
end

-- The input direction of every belt that has none, by Factorio's rule: a belt turns when exactly
-- one neighbor feeds it from a side and none from behind.
local function settle_turns(L)
	local function feeds(c, d)
		local n = L.cells[add(c, d, -1).k]
		if n == nil or (n.type == 'underground_belt' and n.is_input) then return false end
		return out_dir(n) == d
	end
	for _, t in pairs(L.cells) do
		if t.type == 'belt' and t.input_direction == nil then
			local o = t.output_direction
			local sides = {}
			for _, d in ipairs({ (o + 1) % 4, (o + 3) % 4 }) do
				if feeds(t.pos, d) then sides[#sides + 1] = d end
			end
			t.input_direction = (#sides == 1 and not feeds(t.pos, o)) and sides[1] or o
		end
	end
	return L
end

-- Belt tiles {x, y, tile} at the given coordinates, as the cells of a layout of w by h tiles.
local function place_cells(list, dx, dy, w, h)
	local L = { w = w, h = h, cells = {} }
	for _, e in ipairs(list) do
		local t = e[3]
		t.pos = P(e[1] - dx, e[2] - dy)
		if L.cells[t.pos.k] then fail('two entities on the tile ' .. t.pos.k) end
		L.cells[t.pos.k] = t
	end
	return settle_turns(L)
end

-- {[{x,y}] = tile} with any coordinates -> a layout moved to start at 0.  things (optional) are
-- the other entities of a production layout, { x, y, w, h, ... } with x, y their top left tile:
-- they move with the belts but do not change the layout's size, so the belts are traced and
-- analyzed as without them.  A layout without belts takes its size from the things.
local function from_cells(list, things)
	things = things or {}
	if #list == 0 and #things == 0 then fail('the layout holds no belts, underground belts or splitters') end
	local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
	for _, e in ipairs(list) do
		x0, y0 = math.min(x0, e[1]), math.min(y0, e[2])
		x1, y1 = math.max(x1, e[1]), math.max(y1, e[2])
	end
	if #list == 0 then
		for _, t in ipairs(things) do
			x0, y0 = math.min(x0, t.x), math.min(y0, t.y)
			x1, y1 = math.max(x1, t.x + t.w - 1), math.max(y1, t.y + t.h - 1)
		end
	end
	local L = place_cells(list, x0, y0, x1 - x0 + 1, y1 - y0 + 1)
	if #things > 0 then
		for _, t in ipairs(things) do t.x, t.y = t.x - x0, t.y - y0 end
		L.things = things
	end
	return L
end

local function from_tile_rows(rows)
	local list = {}
	for y, row in ipairs(rows) do
		for x, t in ipairs(row) do
			if t.type == 'belt' or t.type == 'underground_belt' or t.type == 'splitter' then
				list[#list + 1] = { x - 1, y - 1, copy(t) }
			end
		end
	end
	local L = from_cells(list)
	-- Keep the grid of the file, empty border included.
	L.w = math.max(L.w, #rows[1])
	L.h = math.max(L.h, #rows)
	local ox, oy = math.huge, math.huge
	for _, e in ipairs(list) do ox, oy = math.min(ox, e[1]), math.min(oy, e[2]) end
	if ox > 0 or oy > 0 then
		local moved = {}
		for _, t in pairs(L.cells) do
			t.pos = P(t.pos.x + ox, t.pos.y + oy)
			moved[t.pos.k] = t
		end
		L.cells = moved
	end
	return L
end

-- Whether the way an entity faces matters to its picture: a machine's, another building's, or a
-- pipe to ground's, a pump's or an offshore pump's.
local function has_facing(kind, sub) return kind == 'machine' or kind == 'building' or (kind == 'pipe' and sub ~= 'pipe') end

-- A quarter turn counterclockwise, turns times.  The tile in column x, row y goes to column y,
-- row w - 1 - x; a production layout's other entities, lane items and repeat turn with it.
function M.rotate(L, turns)
	for _ = 1, turns % 4 do
		local N = { w = L.h, h = L.w, cells = {} }
		for _, t in pairs(L.cells) do
			local u = copy(t)
			for _, key in ipairs({ 'direction', 'input_direction', 'output_direction' }) do
				if u[key] ~= nil then u[key] = (u[key] + 1) % 4 end
			end
			u.pos = P(t.pos.y, L.w - 1 - t.pos.x)
			N.cells[u.pos.k] = u
		end
		if L.things then
			N.things = {}
			for i, t in ipairs(L.things) do
				local u = copy(t)
				u.x, u.y, u.w, u.h = t.y, L.w - t.x - t.w, t.h, t.w
				if u.dir then u.dir = (u.dir + 1) % 4 end
				if has_facing(u.kind, u.pipe) then
					u.facing = ((u.facing or 0) + 3) % 4
					if u.facing == 0 then u.facing = nil end
				end
				N.things[i] = u
			end
		end
		if L.lanes then
			N.lanes = {}
			for k, v in pairs(L.lanes) do
				local x, y = k:match('^(-?%d+),(-?%d+)$')
				N.lanes[P(tonumber(y), L.w - 1 - tonumber(x)).k] = v
			end
		end
		if L.window then
			local r = L.window
			N.window = { r[2], L.w - r[3], r[4], L.w - r[1] }
		end
		if L.period then
			-- a point of the tile grid (X, Y) goes to (Y, w - X), a vector (u, v) to (v, -u)
			local p = copy(L.period)
			p.cuts = {}
			for i, c in ipairs(L.period.cuts) do p.cuts[i] = { c[2], L.w - c[1], c[4], L.w - c[3] } end
			p.side = { L.period.side[2], -L.period.side[1] }
			N.period = p
		end
		N.production = L.production
		L = N
	end
	return L
end

local function with_tier(L, tier)
	for _, t in pairs(L.cells) do
		if t.tier == nil then t.tier = tier end
	end
end

local function tiers_of(L)
	local seen, out = {}, {}
	for _, t in pairs(L.cells) do
		if t.tier and TIERS[t.tier] then seen[t.tier] = true end
	end
	for _, name in ipairs(TIER_ORDER) do
		if seen[name] then out[#out + 1] = name end
	end
	return out
end

-- ------------------------------------------------------------------ blueprints

function M.decode_blueprint(text)
	text = text:gsub('^%s+', ''):gsub('%s+$', '')
	if text:sub(1, 1) == '{' then return json_decode(text) end
	text = text:gsub('%s+', '')
	if text:sub(1, 1) ~= '0' then fail('a blueprint string starts with the version byte 0') end
	local mime = require('mime')
	local ok, raw = pcall(function() return zlib.decompress(mime.unb64(text:sub(2))) end)
	if not ok or not raw then fail('the blueprint string does not decode (base64, then zlib)') end
	return json_decode(raw)
end

local function blueprints_in(obj, path, out)
	out = out or {}
	path = path or ''
	if obj.blueprint then
		out[#out + 1] = { label = path .. (obj.blueprint.label or '(no label)'), bp = obj.blueprint }
	elseif obj.blueprint_book then
		local book = obj.blueprint_book
		for _, item in ipairs(book.blueprints or {}) do
			blueprints_in(item, path .. (book.label or 'book') .. ' / ', out)
		end
	end
	return out
end
M.blueprints_in = blueprints_in

local KINDS = { { 'underground-belt', 'underground_belt' }, { 'transport-belt', 'belt' }, { 'splitter', 'splitter' } }

-- The entities of production layouts besides belts: crafting machines, beacons, inserters and
-- electric poles, with their size in tiles: a number for a square, { w, h } facing north
-- otherwise.  An inserter's reach is 2 for the long-handed one.
local MACHINE_SIZE = {
	['assembling-machine-1'] = 3, ['assembling-machine-2'] = 3, ['assembling-machine-3'] = 3,
	['stone-furnace'] = 2, ['steel-furnace'] = 2, ['electric-furnace'] = 3,
	['chemical-plant'] = 3, ['centrifuge'] = 3, ['lab'] = 3, ['oil-refinery'] = 5, ['rocket-silo'] = 9,
	['biochamber'] = 3, ['foundry'] = 5, ['electromagnetic-plant'] = 4, ['cryogenic-plant'] = 5,
	['crusher'] = { 2, 3 }, ['recycler'] = { 2, 4 }, ['captive-biter-spawner'] = 5, ['biolab'] = 5,
}
-- Other buildings: mining, power, storage, defense, rails and space platforms, with their size
-- facing north as for machines.  They have no recipe; a mining drill may hold modules.
local BUILDING_SIZE = {
	['burner-mining-drill'] = 2, ['electric-mining-drill'] = 3, ['big-mining-drill'] = 5, ['pumpjack'] = 3,
	['boiler'] = { 3, 2 }, ['steam-engine'] = { 3, 5 }, ['steam-turbine'] = { 3, 5 }, ['heat-exchanger'] = { 3, 2 },
	['nuclear-reactor'] = 5, ['heat-pipe'] = 1, ['solar-panel'] = 3, ['accumulator'] = 2,
	['wooden-chest'] = 1, ['iron-chest'] = 1, ['steel-chest'] = 1, ['active-provider-chest'] = 1, ['passive-provider-chest'] = 1,
	['storage-chest'] = 1, ['buffer-chest'] = 1, ['requester-chest'] = 1, ['storage-tank'] = 3,
	['stone-wall'] = 1, ['gate'] = 1, ['gun-turret'] = 2, ['laser-turret'] = 2, ['flamethrower-turret'] = { 2, 3 },
	['artillery-turret'] = 3, ['rocket-turret'] = 3, ['tesla-turret'] = 4, ['radar'] = 3, ['roboport'] = 4, ['small-lamp'] = 1,
	['straight-rail'] = 2, ['train-stop'] = 2,
	['asteroid-collector'] = 3, ['thruster'] = { 4, 5 }, ['cargo-bay'] = 4, ['space-platform-hub'] = 8,
	['agricultural-tower'] = 3, ['heating-tower'] = 3,
}
-- Factorio 1.1's names of the logistic chests
local OLD_NAME = { ['logistic-chest-active-provider'] = 'active-provider-chest', ['logistic-chest-passive-provider'] = 'passive-provider-chest',
	['logistic-chest-storage'] = 'storage-chest', ['logistic-chest-buffer'] = 'buffer-chest', ['logistic-chest-requester'] = 'requester-chest' }
local POLE_SIZE = { ['small-electric-pole'] = 1, ['medium-electric-pole'] = 1, ['big-electric-pole'] = 2, ['substation'] = 2 }
-- Pipes: the plain pipe, the pipe to ground (one end of an underground pipe) and the pump, 1 by 2.
-- An offshore pump is one tile, open on the side away from the water.
local PIPE_KIND = { ['pipe'] = { 'pipe', 1, 1 }, ['pipe-to-ground'] = { 'underground', 1, 1 }, ['pump'] = { 'pump', 1, 2 },
	['offshore-pump'] = { 'offshore', 1, 1 } }
-- The kind of an inserter, which picks its color.  Factorio 1.1's filter inserters became 2.0's
-- fast and bulk inserters, and its stack inserter 2.0's bulk inserter (the blueprint reader sees
-- to that one).
local INSERTER_TIER = { ['burner-inserter'] = 'burner', ['inserter'] = 'basic', ['long-handed-inserter'] = 'long',
	['fast-inserter'] = 'fast', ['filter-inserter'] = 'fast', ['bulk-inserter'] = 'bulk', ['stack-inserter'] = 'stack',
	['stack-filter-inserter'] = 'bulk' }
-- The kinds in the legend, in the game's order.
local INSERTER_KINDS = { { 'burner', 'burner inserter' }, { 'basic', 'inserter' }, { 'long', 'long-handed inserter' },
	{ 'fast', 'fast inserter' }, { 'bulk', 'bulk inserter' }, { 'stack', 'stack inserter' }, { 'other', 'other inserter' } }
-- The fluid boxes of the entities that have them, facing north, as in the game's data.  boxes
-- lists them in order: 'in' and 'out' are a crafting machine's, which its recipe's fluids fill in
-- order; a fluid is a box that holds that fluid only; an empty box (a storage tank's) holds what
-- the pipes bring.  ports gives each fluid connection: the tile inside the entity (from its
-- center), the side the connection leaves by, and its box.  Fluid passes through a box with two
-- connections.  closes: the game closes the boxes when the recipe takes no fluid.
local FLUID = {
	['assembling-machine-2'] = { boxes = { 'in', 'out' }, ports = { { 0, -1, 'N', 1 }, { 0, 1, 'S', 2 } }, closes = true },
	['assembling-machine-3'] = { boxes = { 'in', 'out' }, ports = { { 0, -1, 'N', 1 }, { 0, 1, 'S', 2 } }, closes = true },
	['chemical-plant'] = { boxes = { 'in', 'in', 'out', 'out' },
		ports = { { -1, -1, 'N', 1 }, { 1, -1, 'N', 2 }, { -1, 1, 'S', 3 }, { 1, 1, 'S', 4 } } },
	['oil-refinery'] = { boxes = { 'in', 'in', 'out', 'out', 'out' },
		ports = { { -1, 2, 'S', 1 }, { 1, 2, 'S', 2 }, { -2, -2, 'N', 3 }, { 0, -2, 'N', 4 }, { 2, -2, 'N', 5 } } },
	['foundry'] = { boxes = { 'in', 'in', 'out', 'out' },
		ports = { { -1, 2, 'S', 1 }, { 1, 2, 'S', 2 }, { -1, -2, 'N', 3 }, { 1, -2, 'N', 4 } }, closes = true },
	['electromagnetic-plant'] = { boxes = { 'in', 'in', 'out', 'out' },
		ports = { { -1.5, 0.5, 'W', 1 }, { 1.5, -0.5, 'E', 2 }, { 0.5, 1.5, 'S', 3 }, { -0.5, -1.5, 'N', 4 } }, closes = true },
	['cryogenic-plant'] = { boxes = { 'in', 'in', 'in', 'out', 'out', 'out' },
		ports = { { -2, 2, 'S', 1 }, { 0, 2, 'S', 2 }, { 2, 2, 'S', 3 }, { -2, -2, 'N', 4 }, { 0, -2, 'N', 5 }, { 2, -2, 'N', 6 } }, closes = true },
	['biochamber'] = { boxes = { 'in', 'in', 'out', 'out' },
		ports = { { -1, -1, 'N', 1 }, { 1, -1, 'N', 2 }, { 1, 1, 'S', 3 }, { -1, 1, 'S', 4 } }, closes = true },
	['boiler'] = { boxes = { 'water', 'steam' }, ports = { { -1, 0.5, 'W', 1 }, { 1, 0.5, 'E', 1 }, { 0, -0.5, 'N', 2 } } },
	['heat-exchanger'] = { boxes = { 'water', 'steam' }, ports = { { -1, 0.5, 'W', 1 }, { 1, 0.5, 'E', 1 }, { 0, -0.5, 'N', 2 } } },
	['steam-engine'] = { boxes = { 'steam' }, ports = { { 0, 2, 'S', 1 }, { 0, -2, 'N', 1 } } },
	['steam-turbine'] = { boxes = { 'steam' }, ports = { { 0, 2, 'S', 1 }, { 0, -2, 'N', 1 } } },
	['storage-tank'] = { boxes = { '' }, ports = { { -1, -1, 'N', 1 }, { -1, -1, 'W', 1 }, { 1, 1, 'E', 1 }, { 1, 1, 'S', 1 } } },
	['pumpjack'] = { boxes = { 'crude-oil' }, ports = { { 1, -1, 'N', 1 } } },
	['thruster'] = { boxes = { 'thruster-fuel', 'thruster-oxidizer' },
		ports = { { -1.5, -2, 'W', 1 }, { 1.5, 0, 'E', 1 }, { 1.5, -2, 'E', 2 }, { -1.5, 0, 'W', 2 } } },
}

-- kind, width, height (facing north), reach and pipe kind of an entity name that is not a belt,
-- or nil.
local function thing_kind(name)
	local m = MACHINE_SIZE[name]
	if type(m) == 'table' then return 'machine', m[1], m[2] end
	if m then return 'machine', m, m end
	m = BUILDING_SIZE[name]
	if type(m) == 'table' then return 'building', m[1], m[2] end
	if m then return 'building', m, m end
	if name == 'beacon' then return 'beacon', 3, 3 end
	if POLE_SIZE[name] then return 'pole', POLE_SIZE[name], POLE_SIZE[name] end
	local pk = PIPE_KIND[name]
	if pk then return 'pipe', pk[2], pk[3], nil, pk[1] end
	if name == 'inserter' or name:match('%-inserter$') then
		return 'inserter', 1, 1, name == 'long-handed-inserter' and 2 or 1
	end
	return nil
end
M.thing_kind = thing_kind

-- The modules of a blueprint entity's "items": in 1.1 { [name] = count }, in 2.0 a list of
-- { id = { name }, items = { in_inventory = { ... } } }, one inventory slot per module.
-- Other items (fuel, for instance) are not modules and are left out.
local function modules_of(items)
	local out = {}
	if type(items) ~= 'table' then return out end
	if items[1] ~= nil then
		for _, it in ipairs(items) do
			local name = (type(it.id) == 'table' and it.id.name) or it.name
			local slots = type(it.items) == 'table' and type(it.items.in_inventory) == 'table' and #it.items.in_inventory or nil
			local n = math.tointeger(slots or it.count or 1) or 1
			if type(name) == 'string' and name:find('module', 1, true) then
				for _ = 1, n do out[#out + 1] = name end
			end
		end
	else
		local names = {}
		for name in pairs(items) do names[#names + 1] = name end
		table.sort(names)
		for _, name in ipairs(names) do
			if name:find('module', 1, true) then
				for _ = 1, math.tointeger(items[name]) or 1 do out[#out + 1] = name end
			end
		end
	end
	return out
end

-- The items an inserter's filters let through: a whitelist that is in use.  In 1.1 the filter
-- inserters always use theirs; in 2.0 use_filters says so, and filter_mode may make it a blacklist.
local function inserter_filters(e)
	local out = {}
	if type(e.filters) ~= 'table' or e.use_filters == false or e.filter_mode == 'blacklist' then return out end
	local list = {}
	for i, f in ipairs(e.filters) do list[#list + 1] = { index = (type(f) == 'table' and f.index) or i, name = type(f) == 'table' and f.name or f } end
	table.sort(list, function(a, b) return (tonumber(a.index) or 0) < (tonumber(b.index) or 0) end)
	for _, f in ipairs(list) do
		if type(f.name) == 'string' and f.name ~= '' then out[#out + 1] = f.name end
	end
	return out
end

-- Directions: Factorio 1.1 counts 8 (north 0, east 2, south 4, west 6), Factorio 2.0
-- counts 16 (north 0, east 4, south 8, west 12).  "version" holds the game version with the
-- major number in its highest 16 bits and the minor in the next 16; 2.0 was numbered 1.2
-- before its release, and its blueprints count 16 too.  A direction above 7 also means 16.
-- numbering (8 or 16) overrides all this.  A splitter filter is a string in 1.1 and
-- { name, quality, comparator } in 2.0.
--
-- Machines, beacons, inserters and poles become the layout's things.  An inserter's direction
-- in a blueprint points to where it picks up (the prototypes place the pickup north of an
-- inserter facing north), so items move the opposite way.
function M.blueprint_layout(bp, numbering)
	local version = bp.version
	local major = math.type(version) == 'integer' and (version >> 48) or nil
	local minor = major and ((version >> 32) & 0xffff) or nil
	if not numbering then
		numbering = (major and (major >= 2 or (major == 1 and minor >= 2))) and 16 or 8
		for _, e in ipairs(bp.entities or {}) do
			if (tonumber(e.direction) or 0) > 7 then numbering = 16 end
		end
	end
	local step = numbering // 4
	local list, skipped, things = {}, {}, {}
	for _, e in ipairs(bp.entities or {}) do
		local name, kind, suffix = e.name or '', nil, nil
		for _, ks in ipairs(KINDS) do
			if name == ks[1] or name:sub(-#ks[1] - 1) == '-' .. ks[1] then
				kind, suffix = ks[2], ks[1]
				break
			end
		end
		local raw = math.tointeger(e.direction or 0) or 0
		local tk, tw, th, reach, sub = nil, nil, nil, nil, nil
		if kind == nil then
			name = OLD_NAME[name] or name
			tk, tw, th, reach, sub = thing_kind(name)
		end
		-- an inserter or a building set diagonally (a diagonal rail) is left out
		if tk and type(e.position) == 'table' and ((tk ~= 'inserter' and tk ~= 'building') or raw % step == 0) then
			-- a machine or a pump facing east or west lies on its side
			local facing = has_facing(tk, sub) and (raw // step) % 4 or 0
			if facing % 2 == 1 then tw, th = th, tw end
			local t = { kind = tk, name = name, w = tw, h = th, reach = reach, facing = facing ~= 0 and facing or nil, pipe = sub,
				x = math.floor(e.position.x - tw / 2 + 0.5), y = math.floor(e.position.y - th / 2 + 0.5) }
			if tk == 'inserter' then
				t.tier = (numbering == 8 and name == 'stack-inserter') and 'bulk' or INSERTER_TIER[name]
				t.dir = (({ [0] = 1, 0, 3, 2 })[(raw // step) % 4] + 2) % 4
				local f = inserter_filters(e)
				if #f > 0 then t.filters = f end
			elseif tk == 'machine' or tk == 'beacon' or tk == 'building' then
				local m = modules_of(e.items)
				if #m > 0 then t.modules = m end
				if tk == 'machine' and type(e.recipe) == 'string' and e.recipe ~= '' then t.recipe = e.recipe end
			end
			things[#things + 1] = t
		elseif kind == nil or raw % step ~= 0 then
			skipped[#skipped + 1] = name
		else
			local tier = PREFIX[name:sub(1, #name - #suffix)]
			local d = ({ [0] = 1, 0, 3, 2 })[(raw // step) % 4]
			local x, y = e.position.x, e.position.y
			if kind == 'belt' then
				list[#list + 1] = { math.floor(x), math.floor(y), { type = 'belt', output_direction = d, tier = tier } }
			elseif kind == 'underground_belt' then
				list[#list + 1] = { math.floor(x), math.floor(y), { type = 'underground_belt', direction = d, is_input = (e.type or 'input') == 'input', tier = tier } }
			else
				local n = VEC[(d + 1) % 4]
				local hx, hy = math.floor(x - n[1] / 2), math.floor(y - n[2] / 2)
				local t = { type = 'splitter', direction = d, is_head = true, tier = tier }
				if e.input_priority == 'left' or e.input_priority == 'right' then t.input_priority = e.input_priority end
				if e.output_priority == 'left' or e.output_priority == 'right' then t.output_priority = e.output_priority end
				local f = e.filter
				if type(f) == 'table' then
					-- Kept as read, so that writing the layout again gives the same filter: the
					-- game leaves out quality and comparator when the filter takes any quality.
					t.filter_object = { quality = f.quality, comparator = f.comparator }
					local note = ''
					if f.quality == nil then
						note = ' (any quality)'
					elseif f.quality ~= 'normal' or (f.comparator and f.comparator ~= '=' and f.comparator ~= '==') then
						note = string.format(' (quality %s %s)', f.comparator or '=', f.quality)
					end
					f = (f.name or 'any item') .. note
				end
				if f and f ~= '' then t.filter = f end
				list[#list + 1] = { hx, hy, t }
				list[#list + 1] = { hx + n[1], hy + n[2], { type = 'splitter', direction = d, is_head = false, tier = tier } }
			end
		end
	end
	local L = from_cells(list, things)
	L.numbering, L.skipped, L.label = numbering, skipped, bp.label
	if L.things then L.production = true end
	if major then
		L.version = string.format('%d.%d.%d', version >> 48, (version >> 32) & 0xffff, (version >> 16) & 0xffff)
	end
	return L
end

-- ------------------------------------------------------------------ production layout files
-- A JSON object with a list "entities", each with the game's "name" and the column "x" and row
-- "y" of its top left tile (x to the right, y down); "dir" (N, E, S, W) is the way a belt runs,
-- the way an inserter moves items, or the way a machine, a pipe to ground or a pump faces.  Optional: "size" [w, h], the layout's frame; "repeat" {"rows": p},
-- the layout repeats downward every p rows (rows are taken modulo p), and opts.periods periods
-- (2 by default) are drawn.
-- Belts and underground belts may name the item on each lane ("left", "right": as seen going the
-- belt's way); machines take "recipe", "modules" and "note", beacons "modules" and "note",
-- inserters "filter" (a name or a list), pipes, pipes to ground and pumps "fluid".  An entity beltmap does not know is drawn as a box when
-- it has a "size", and left out otherwise.

local COMPASS = { N = 1, E = 0, S = 3, W = 2, north = 1, east = 0, south = 3, west = 2 }

function M.entities_layout(obj, opts)
	opts = opts or {}
	if type(obj.entities) ~= 'table' then fail('a layout file needs a list "entities"') end
	local function where(i, e) return 'entity ' .. i .. ' (' .. tostring(e.name) .. ')' end
	local function int(v, what)
		local n = math.tointeger(tonumber(v))
		if n == nil then fail(what) end
		return n
	end
	local function item_list(v)
		if type(v) == 'string' then return v ~= '' and { v } or nil end
		if type(v) == 'table' and #v > 0 then
			local out = {}
			for _, s in ipairs(v) do out[#out + 1] = tostring(s) end
			return out
		end
		return nil
	end
	local belts, things, lanes, skipped = {}, {}, {}, {}
	local ux0, uy0, ux1, uy1 = math.huge, math.huge, -math.huge, -math.huge
	local function extend(x, y, w, h)
		ux0, uy0 = math.min(ux0, x), math.min(uy0, y)
		ux1, uy1 = math.max(ux1, x + w), math.max(uy1, y + h)
	end
	for i, e in ipairs(obj.entities) do
		if type(e) ~= 'table' or type(e.name) ~= 'string' then fail('entity ' .. i .. ' has no "name"') end
		local name = e.name
		local x = int(e.x, where(i, e) .. ' has no column "x"')
		local y = int(e.y, where(i, e) .. ' has no row "y"')
		local d
		if e.dir ~= nil then
			d = COMPASS[tostring(e.dir)]
			if d == nil then fail(where(i, e) .. ': "dir" is N, E, S or W, not ' .. tostring(e.dir)) end
		end
		local kind, suffix
		for _, ks in ipairs(KINDS) do
			if name == ks[1] or name:sub(-#ks[1] - 1) == '-' .. ks[1] then
				kind, suffix = ks[2], ks[1]
				break
			end
		end
		if kind then
			if d == nil then fail(where(i, e) .. ' needs "dir"') end
			local tier = PREFIX[name:sub(1, #name - #suffix)]
			local lane = { left = item_list(e.left), right = item_list(e.right) }
			lane.left, lane.right = lane.left and lane.left[1], lane.right and lane.right[1]
			if kind == 'belt' then
				belts[#belts + 1] = { x, y, { type = 'belt', output_direction = d, tier = tier }, lane }
				extend(x, y, 1, 1)
			elseif kind == 'underground_belt' then
				if e.type ~= nil and e.type ~= 'input' and e.type ~= 'output' then fail(where(i, e) .. ': "type" is input or output') end
				belts[#belts + 1] = { x, y, { type = 'underground_belt', direction = d, is_input = (e.type or 'input') == 'input', tier = tier }, lane }
				extend(x, y, 1, 1)
			else
				-- two tiles across the splitter's direction, x, y the top left one; the head is the
				-- one whose partner lies to its left
				local across = (d % 2 == 0) and { 0, 1 } or { 1, 0 }
				local a, b = { x, y }, { x + across[1], y + across[2] }
				local left = VEC[(d + 1) % 4]
				local head, other = a, b
				if not (a[1] + left[1] == b[1] and a[2] + left[2] == b[2]) then head, other = b, a end
				local t = { type = 'splitter', direction = d, is_head = true, tier = tier }
				for _, key in ipairs({ 'input_priority', 'output_priority' }) do
					if e[key] ~= nil then
						if e[key] ~= 'left' and e[key] ~= 'right' then fail(where(i, e) .. ': "' .. key .. '" is left or right') end
						t[key] = e[key]
					end
				end
				if type(e.filter) == 'string' and e.filter ~= '' then t.filter = e.filter end
				belts[#belts + 1] = { head[1], head[2], t }
				belts[#belts + 1] = { other[1], other[2], { type = 'splitter', direction = d, is_head = false, tier = tier } }
				extend(x, y, 1 + across[1], 1 + across[2])
			end
		else
			name = OLD_NAME[name] or name
			local tk, w, h, reach, sub = thing_kind(name)
			-- a machine, a building, a pipe to ground or a pump faces "dir" (north when not given);
			-- facing east or west it lies on its side
			local facing
			if has_facing(tk, sub) and d ~= nil then
				facing = (1 - d) % 4
				if facing % 2 == 1 then w, h = h, w end
				if facing == 0 then facing = nil end
			end
			if type(e.size) == 'table' then
				w = int(e.size[1], where(i, e) .. ': "size" is [width, height]')
				h = int(e.size[2], where(i, e) .. ': "size" is [width, height]')
				tk = tk or 'box'
			end
			if not tk then
				skipped[#skipped + 1] = name
			else
				local t = { kind = tk, name = name, x = x, y = y, w = w, h = h, reach = reach, facing = facing, pipe = sub }
				if (tk == 'pipe' or tk == 'building') and type(e.fluid) == 'string' and e.fluid ~= '' then t.fluid = e.fluid end
				if tk == 'inserter' then
					if d == nil then fail(where(i, e) .. ' needs "dir", the way it moves items') end
					t.dir = d
					t.tier = INSERTER_TIER[name]
					t.filters = item_list(e.filter)
				end
				if tk == 'machine' and type(e.recipe) == 'string' and e.recipe ~= '' then t.recipe = e.recipe end
				if tk == 'machine' or tk == 'beacon' or tk == 'building' then t.modules = item_list(e.modules) end
				if e.note ~= nil and tostring(e.note) ~= '' then t.note = tostring(e.note) end
				things[#things + 1] = t
				extend(x, y, w, h)
			end
		end
	end
	if ux0 == math.huge then fail('the layout file holds no entity beltmap draws') end
	local W, H
	local rep = obj['repeat']
	local period
	if rep ~= nil then
		period = type(rep) == 'table' and math.tointeger(tonumber(rep.rows)) or nil
		if not period or period < 1 then fail('"repeat" is {"rows": p}, p a whole number of rows') end
	end
	local dx, dy = 0, 0
	if type(obj.size) == 'table' then
		W = int(obj.size[1], '"size" is [width, height]')
		H = int(obj.size[2], '"size" is [width, height]')
	else
		dx = ux0
		if not period then dy = uy0 end
		W, H = ux1 - ux0, uy1 - uy0
	end
	local n = 1
	if period then
		n = math.tointeger(tonumber(opts.periods or 2))
		if not n or n < 1 then fail('periods is a whole number from 1') end
		H = n * period
	end
	-- the belts of every period drawn; the other entities of every period that reaches into the
	-- window, the periods before and after included (a machine may reach past the period's last row)
	local list, all = {}, {}
	-- in a repeating layout a row is taken modulo the period
	local function row(y) return period and (y % period) or y end
	for c = 0, n - 1 do
		local off = c * (period or 0)
		for _, b in ipairs(belts) do
			local t = (c == 0) and b[3] or copy(b[3])
			local x, y = b[1] - dx, row(b[2] - dy) + off
			list[#list + 1] = { x, y, t }
			if b[4] and (b[4].left or b[4].right) then lanes[P(x, y).k] = b[4] end
		end
	end
	local wx0, wx1 = math.min(0, ux0 - dx), math.max(W, ux1 - dx)
	for c = (period and -1 or 0), (period and n or 0) do
		local off = c * (period or 0)
		for _, t in ipairs(things) do
			local u = copy(t)
			u.x, u.y, u.copy = t.x - dx, row(t.y - dy) + off, c
			if not period or (u.y < H and u.y + u.h > 0) then
				if period and (u.y < 0 or u.y + u.h > H) then u.clip = true end
				all[#all + 1] = u
			end
		end
	end
	local L = place_cells(list, 0, 0, W, H)
	L.things = all
	L.production = true
	if next(lanes) then L.lanes = lanes end
	L.skipped = skipped
	if period then
		L.window = { wx0, 0, wx1, H }
		local cuts = {}
		for c = 0, n do cuts[#cuts + 1] = { wx0, c * period, wx1, c * period } end
		L.period = { size = period, count = n, cuts = cuts, side = { 1, 0 } }
	end
	return L
end

-- ------------------------------------------------------------------ writing blueprints

local function json_encode(v)
	local t = type(v)
	if t == 'table' then
		local parts = {}
		if v[1] ~= nil then
			for i, x in ipairs(v) do parts[i] = json_encode(x) end
			return '[' .. table.concat(parts, ',') .. ']'
		end
		local keys = {}
		for k in pairs(v) do keys[#keys + 1] = k end
		table.sort(keys)
		for i, k in ipairs(keys) do parts[i] = json_encode(k) .. ':' .. json_encode(v[k]) end
		return '{' .. table.concat(parts, ',') .. '}'
	elseif t == 'string' then
		return '"' .. v:gsub('[%c"\\]', function(c)
			return ({ ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' })[c] or string.format('\\u%04x', c:byte())
		end) .. '"'
	elseif t == 'number' then
		if math.type(v) == 'integer' then return string.format('%d', v) end
		if v == math.floor(v) then return string.format('%d', math.floor(v)) end
		return string.format('%.1f', v)
	end
	return tostring(v)
end
M.json_encode = json_encode

-- The item of a filter as blueprint_layout() shows it, without its quality note.
function M.filter_item(s)
	return (s:gsub(' %(quality [^()]*%)$', ''):gsub(' %(any quality%)$', ''))
end

-- Game versions written into the blueprint, packed as the game packs them.
local function pack_version(a, b, c) return (a << 48) | (b << 32) | (c << 16) end
local VERSION = { [8] = pack_version(1, 1, 110), [16] = pack_version(2, 0, 28) }

-- The blueprint of a layout: belts, underground belts and splitters, in the numbering of
-- Factorio 2.0 (16) or 1.1 (8).  Tiles without a tier become yellow (plain) entities.
-- Belt turns are not stored in a blueprint: the game works them out from the neighbors,
-- as from_cells() does, so check_blueprint() can tell when a turn would come out wrong.
function M.blueprint_of(L, opts)
	opts = opts or {}
	local numbering = opts.numbering or 16
	local step = numbering // 4
	local function dir(d) return ({ [0] = 1, 0, 3, 2 })[d] * step end
	local function name(t, kind)
		local tier = (t.tier and TIERS[t.tier]) and t.tier or (opts.tier or 'yellow')
		return TIERS[tier].prefix .. kind
	end
	local order = {}
	for _, t in pairs(L.cells) do order[#order + 1] = t end
	table.sort(order, function(a, b)
		if a.pos.y ~= b.pos.y then return a.pos.y < b.pos.y end
		return a.pos.x < b.pos.x
	end)
	local ents, partner_of = {}, {}
	for _, t in ipairs(order) do
		local x, y = t.pos.x, t.pos.y
		local e
		if t.type == 'belt' then
			e = { name = name(t, 'transport-belt'), position = { x = x + 0.5, y = y + 0.5 }, direction = dir(t.output_direction) }
		elseif t.type == 'underground_belt' then
			e = { name = name(t, 'underground-belt'), position = { x = x + 0.5, y = y + 0.5 }, direction = dir(t.direction), type = t.is_input and 'input' or 'output' }
		elseif t.is_head then
			local d = t.direction
			local n = VEC[(d + 1) % 4]
			local o = L.cells[add(t.pos, (d + 1) % 4).k]
			if not o or o.type ~= 'splitter' or o.is_head or o.direction ~= d then
				fail('the splitter at column ' .. (x + 1) .. ', row ' .. (y + 1) .. ' has no second tile, so it has no blueprint')
			end
			partner_of[o.pos.k] = true
			e = { name = name(t, 'splitter'), position = { x = x + 0.5 + n[1] / 2, y = y + 0.5 + n[2] / 2 }, direction = dir(d) }
			if t.input_priority then e.input_priority = t.input_priority end
			if t.output_priority then e.output_priority = t.output_priority end
			if t.filter then
				local item = M.filter_item(t.filter)
				if numbering == 8 then
					e.filter = item
				elseif t.filter_object then
					e.filter = { name = item, quality = t.filter_object.quality, comparator = t.filter_object.comparator }
				else
					-- What the game makes of a 1.1 filter: this item in normal quality.
					e.filter = { name = item, quality = 'normal', comparator = '=' }
				end
			end
		end
		if e then
			e.entity_number = #ents + 1
			ents[#ents + 1] = e
		end
	end
	for _, t in ipairs(order) do
		if t.type == 'splitter' and not t.is_head and not partner_of[t.pos.k] then
			fail('the splitter tile at column ' .. (t.pos.x + 1) .. ', row ' .. (t.pos.y + 1) .. ' has no head, so it has no blueprint')
		end
	end
	local belt = ents[1] and ents[1].name or 'transport-belt'
	local icon = (numbering == 16) and { name = belt } or { type = 'item', name = belt }
	return {
		blueprint = {
			item = 'blueprint',
			label = opts.label or L.label or 'Belt layout',
			icons = { { index = 1, signal = icon } },
			entities = ents,
			version = VERSION[numbering],
		},
	}
end

function M.encode_blueprint(obj)
	local mime = require('mime')
	return '0' .. (mime.b64(zlib.compress(json_encode(obj), 9)))
end

-- Reads a blueprint string back and compares it with the layout, tile by tile.  Returns a
-- list of differences; a belt whose turn the game would work out differently is one.
function M.check_blueprint(L, s, numbering)
	local back = M.blueprint_layout(M.decode_blueprint(s).blueprint, numbering)
	local x0, y0 = math.huge, math.huge
	for _, t in pairs(L.cells) do x0, y0 = math.min(x0, t.pos.x), math.min(y0, t.pos.y) end
	local diffs, n = {}, 0
	for _, t in pairs(L.cells) do
		n = n + 1
		local u = back.cells[P(t.pos.x - x0, t.pos.y - y0).k]
		local where = 'column ' .. (t.pos.x + 1) .. ', row ' .. (t.pos.y + 1)
		if not u or u.type ~= t.type then
			diffs[#diffs + 1] = where .. ': missing'
		elseif t.type == 'belt' then
			if u.output_direction ~= t.output_direction then diffs[#diffs + 1] = where .. ': belt points another way' end
			if u.input_direction ~= t.input_direction then diffs[#diffs + 1] = where .. ': the game would turn this belt differently' end
		elseif t.type == 'underground_belt' then
			if u.direction ~= t.direction or u.is_input ~= t.is_input then diffs[#diffs + 1] = where .. ': underground belt differs' end
		elseif u.direction ~= t.direction or u.is_head ~= (t.is_head and true or false) then
			diffs[#diffs + 1] = where .. ': splitter differs'
		elseif t.is_head and (u.input_priority ~= t.input_priority or u.output_priority ~= t.output_priority) then
			diffs[#diffs + 1] = where .. ': splitter priorities differ'
		end
	end
	local m = 0
	for _ in pairs(back.cells) do m = m + 1 end
	if m ~= n then diffs[#diffs + 1] = string.format('%d tiles written, %d read back', n, m) end
	table.sort(diffs)
	return diffs
end

-- ------------------------------------------------------------------ the beltgrid environment
-- Cells separated by spaces, rows by \\.  > < ^ v belt; I> underground entrance and O> exit
-- (any direction letter); S> a splitter tile, typed on both of its tiles, with options in
-- brackets on either: S>[in=left,out=right,filter=iron-ore]; . or _ an empty tile.

local ARROW = { ['>'] = 0, ['^'] = 1, ['<'] = 2, ['v'] = 3 }

local function parse_options(s)
	local t = {}
	for item in s:gmatch('[^,]+') do
		local k, v = item:match('^%s*([%w ]-)%s*=%s*(.-)%s*$')
		if not k then fail('splitter option without "=": ' .. item) end
		k = k:gsub('%s+', ' ')
		if k == 'in' or k == 'input priority' then t.input_priority = v
		elseif k == 'out' or k == 'output priority' then t.output_priority = v
		elseif k == 'filter' then t.filter = v
		elseif k == 'tier' then t.tier = v
		else fail('unknown splitter option ' .. k) end
	end
	for _, key in ipairs({ 'input_priority', 'output_priority' }) do
		if t[key] and t[key] ~= 'left' and t[key] ~= 'right' then fail(key:gsub('_', ' ') .. ' is left or right, not ' .. t[key]) end
	end
	return t
end

function M.grid_layout(body)
	body = body:gsub('\\par%s', '\\\\ ')
	local list, splits = {}, {}
	local y = 0
	for row in (body .. '\\\\'):gmatch('(.-)\\\\') do
		local x, any = 0, false
		local rest = row
		while true do
			rest = rest:gsub('^%s+', '')
			if rest == '' then break end
			any = true
			local tok, opts, after = rest:match('^([^%s%[]+)(%b[])(.*)$')
			if not tok then
				tok, after = rest:match('^(%S+)(.*)$')
			end
			rest = after
			opts = opts and parse_options(opts:sub(2, -2)) or {}
			local d = ARROW[tok]
			if d then
				list[#list + 1] = { x, y, { type = 'belt', output_direction = d, tier = opts.tier } }
			elseif tok == '.' or tok == '_' then
				-- empty
			else
				local kind, a = tok:sub(1, 1), ARROW[tok:sub(2)]
				if a == nil or #tok ~= 2 then fail('unknown grid cell "' .. tok .. '" in row ' .. (y + 1)) end
				if kind == 'I' or kind == 'O' then
					list[#list + 1] = { x, y, { type = 'underground_belt', direction = a, is_input = kind == 'I', tier = opts.tier } }
				elseif kind == 'S' then
					local t = { type = 'splitter', direction = a, is_head = false }
					for k, v in pairs(opts) do t[k] = v end
					list[#list + 1] = { x, y, t }
					splits[x .. ',' .. y] = t
				else
					fail('unknown grid cell "' .. tok .. '" in row ' .. (y + 1))
				end
			end
			x = x + 1
		end
		if any then y = y + 1 end
	end
	-- Pair splitter tiles side by side across their direction; the head is the right-hand one.
	local done = {}
	local keys = {}
	for _, e in ipairs(list) do
		if e[3].type == 'splitter' then keys[#keys + 1] = e end
	end
	for _, e in ipairs(keys) do
		local k = e[1] .. ',' .. e[2]
		if not done[k] then
			local t = e[3]
			local d = t.direction
			local across = (d % 2 == 0) and 3 or 0       -- the partner is below, or to the right
			local ok = P(e[1] + VEC[across][1], e[2] + VEC[across][2]).k
			local u = splits[ok]
			if not u or done[ok] or u.direction ~= d then
				fail('splitter tile at column ' .. (e[1] + 1) .. ', row ' .. (e[2] + 1) .. ' has no partner ' .. ((d % 2 == 0) and 'below it' or 'to its right'))
			end
			done[k], done[ok] = true, true
			-- The head's partner lies in direction d + 1 (to its left).
			local left = VEC[(d + 1) % 4]
			local head, other = t, u
			if not (left[1] == VEC[across][1] and left[2] == VEC[across][2]) then head, other = u, t end
			head.is_head = true
			for _, key in ipairs({ 'input_priority', 'output_priority', 'filter', 'tier' }) do
				if other[key] and not head[key] then head[key] = other[key] end
				if key ~= 'tier' then other[key] = nil end
			end
		end
	end
	return from_cells(list)
end

-- ------------------------------------------------------------------ the tracer

function M.trace(L, gap)
	local cell = L.cells
	local tr = { w = L.w, h = L.h, cell = cell, splitters = {}, splitter_of = {}, segs = {}, on = {}, tunnels = {}, into = {}, outof = {} }
	local order = {}
	for _, t in pairs(cell) do order[#order + 1] = t.pos end
	table.sort(order, less)

	for _, c in ipairs(order) do
		local t = cell[c.k]
		if t.type == 'splitter' and t.is_head then
			local d = t.direction
			local o = add(c, (d + 1) % 4)
			local u = cell[o.k]
			if u == nil or u.type ~= 'splitter' or u.is_head or u.direction ~= d or tr.splitter_of[o.k] then
				o, u = nil, {}
			end
			local idx = #tr.splitters + 1
			tr.splitter_of[c.k] = idx
			if o then tr.splitter_of[o.k] = idx end
			local function opt(key, values)
				local v = t[key] or u[key]
				if v and (values == nil or values[v]) then return v end
				return nil
			end
			local lr = { left = true, right = true }
			tr.splitters[idx] = { tiles = { c, o }, d = d, input = opt('input_priority', lr), output = opt('output_priority', lr), filter = opt('filter'), tier = opt('tier') }
		end
	end
	for _, c in ipairs(order) do
		local t = cell[c.k]
		if t.type == 'splitter' and not tr.splitter_of[c.k] then
			local idx = #tr.splitters + 1
			tr.splitter_of[c.k] = idx
			tr.splitters[idx] = { tiles = { c, nil }, d = t.direction, tier = t.tier }
		end
	end
	tr.filters = {}
	for _, s in ipairs(tr.splitters) do
		if s.filter then
			local found = false
			for _, f in ipairs(tr.filters) do found = found or f == s.filter end
			if not found then tr.filters[#tr.filters + 1] = s.filter end
		end
	end

	local function partner(c)
		local t = cell[c.k]
		local d = t.direction
		local reach = (t.tier and TIERS[t.tier]) and TIERS[t.tier].gap or gap
		for k = 1, reach + 1 do
			local e = add(c, d, k)
			local u = cell[e.k]
			if u and u.type == 'underground_belt' and u.direction == d and u.tier == t.tier then
				if u.is_input then return nil end
				return e
			end
		end
		return nil
	end

	-- Where the contents of tile c go: (tile, how), how one of cont tunnel side out dead.
	local function step(c)
		local t = cell[c.k]
		if t.type == 'underground_belt' and t.is_input then
			local e = partner(c)
			if e then return e, 'tunnel' end
			return nil, 'dead'
		end
		local d = out_dir(t)
		local e = add(c, d)
		local u = cell[e.k]
		if u == nil then
			if e.x >= 0 and e.x < L.w and e.y >= 0 and e.y < L.h then return e, 'dead' end
			return e, 'out'
		end
		local back = (d + 2) % 4
		if u.type == 'belt' then
			if u.output_direction == back then return e, 'dead' end
			return e, (u.input_direction == d) and 'cont' or 'side'
		elseif u.type == 'splitter' then
			return e, (u.direction == d) and 'cont' or 'dead'
		end
		if u.direction == d then return e, u.is_input and 'cont' or 'dead' end
		return e, (u.direction == back) and 'dead' or 'side'
	end
	tr.step = step

	local fed = {}
	for _, c in ipairs(order) do
		local e, how = step(c)
		if how == 'cont' or how == 'tunnel' then fed[e.k] = true end
	end

	local function walk(c, src)
		local k = #tr.segs + 1
		local seg = { src = src, tiles = {}, ['end'] = { 'dead' } }
		tr.segs[k] = seg
		if src then tr.outof[src.k] = k end
		while true do
			local t = cell[c.k]
			if t.type == 'splitter' then
				tr.into[c.k] = k
				seg['end'] = { 'splitter', c }
				return
			end
			if tr.on[c.k] then return end
			tr.on[c.k] = k
			seg.tiles[#seg.tiles + 1] = c
			local e, how = step(c)
			if how == 'tunnel' then tr.tunnels[#tr.tunnels + 1] = { c, e, k } end
			if how ~= 'cont' and how ~= 'tunnel' then
				seg['end'] = { how, e, out_dir(t) }
				return
			end
			c = e
		end
	end

	for _, c in ipairs(order) do
		if not fed[c.k] and cell[c.k].type ~= 'splitter' then walk(c, nil) end
	end
	local outs = {}
	for _, c in ipairs(order) do
		if cell[c.k].type == 'splitter' then
			local e, how = step(c)
			outs[#outs + 1] = { e = e, c = c, how = how }
		end
	end
	table.sort(outs, function(a, b)
		if a.e.k ~= b.e.k then return less(a.e, b.e) end
		return less(a.c, b.c)
	end)
	for _, o in ipairs(outs) do
		if o.how == 'cont' then
			walk(o.e, o.c)
		else
			local k = #tr.segs + 1
			tr.outof[o.c.k] = k
			tr.segs[k] = { src = o.c, tiles = {}, ['end'] = { o.how, o.e, cell[o.c.k].direction } }
		end
	end
	for _, c in ipairs(order) do
		if not tr.on[c.k] and cell[c.k].type ~= 'splitter' then walk(c, nil) end
	end

	-- A belt that starts where others side-load onto it is fed by them: it is not an input.
	local side_fed = {}
	for _, s in ipairs(tr.segs) do
		if s['end'][1] == 'side' and s['end'][2] then side_fed[s['end'][2].k] = true end
	end
	tr.side_fed = side_fed
	tr.inputs, tr.outputs = {}, {}
	for _, s in ipairs(tr.segs) do
		if s.src == nil and #s.tiles > 0 and cell[s.tiles[1].k].type == 'belt' and not side_fed[s.tiles[1].k] then
			tr.inputs[#tr.inputs + 1] = s.tiles[1]
		end
		if s['end'][1] == 'out' then tr.outputs[#tr.outputs + 1] = { s['end'][2], s['end'][3] } end
	end
	local w, h = L.w, L.h
	for f = 0, 3 do
		local function line(c, last)
			if f % 2 == 0 then return c.x == (((f == 0) == last) and (w - 1) or 0) end
			return c.y == (((f == 3) == last) and (h - 1) or 0)
		end
		local ok = #tr.inputs > 0 and #tr.outputs > 0
		for _, c in ipairs(tr.inputs) do
			ok = ok and line(c, false) and cell[c.k].input_direction == f
		end
		for _, o in ipairs(tr.outputs) do
			ok = ok and o[2] == f and line(add(o[1], f, -1), true)
		end
		if ok then tr.flow = f end
	end
	return tr
end

-- ------------------------------------------------------------------ colors

local function hsv(hue, s, v)
	-- colorsys.hsv_to_rgb
	if s == 0 then return v, v, v end
	local i = math.floor(hue * 6.0)
	local f = hue * 6.0 - i
	local p, q, t = v * (1 - s), v * (1 - s * f), v * (1 - s * (1 - f))
	i = i % 6
	if i == 0 then return v, t, p elseif i == 1 then return q, v, p elseif i == 2 then return p, v, t
	elseif i == 3 then return p, q, v elseif i == 4 then return t, p, v end
	return v, p, q
end

function M.palette(n)
	local out = {}
	for k = 0, n - 1 do
		local hue = (0.07 + k * 0.6180339887) % 1.0
		local s = ({ 0.78, 0.6, 0.9 })[k % 3 + 1]
		local v = ({ 0.86, 0.7, 0.78 })[k % 3 + 1]
		local r, g, b = hsv(hue, s, v)
		out[k + 1] = { math.floor(255 * r), math.floor(255 * g), math.floor(255 * b) }
	end
	return out
end

-- ------------------------------------------------------------------ mixing
-- The flow model: every input carries one unit of an item of its own; a splitter sends half of
-- what enters it out of each side, or all of it to its output-priority side, or all of it to
-- the one side that leads anywhere; a side-load adds to the belt it joins.  Belts never fill
-- up, so the model says nothing about throughput.  A belt that leads nowhere carries nothing.
-- Filters are ignored: every item is the same item.

-- OKLab to sRGB, clipped to the gamut.
local function oklab(L, a, b)
	local l = (L + 0.3963377774 * a + 0.2158037573 * b) ^ 3
	local m = (L - 0.1055613458 * a - 0.0638541728 * b) ^ 3
	local s = (L - 0.0894841775 * a - 1.2914855480 * b) ^ 3
	local lin = {
		4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
		-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
		-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
	}
	local out = {}
	for i, x in ipairs(lin) do
		x = math.max(0, math.min(1, x))
		x = (x <= 0.0031308) and 12.92 * x or (1.055 * x ^ (1 / 2.4) - 0.055)
		out[i] = math.floor(255 * x + 0.5)
	end
	return out
end

-- sRGB (0 to 255) to OKLab.
local function srgb_lab(c)
	local function lin(v)
		v = v / 255
		return v <= 0.04045 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4
	end
	local r, g, b = lin(c[1]), lin(c[2]), lin(c[3])
	local l = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b) ^ (1 / 3)
	local m = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b) ^ (1 / 3)
	local s = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b) ^ (1 / 3)
	return {
		0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
		1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
		0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
	}
end

-- Okabe and Ito's eight colors for color-blind readers, with gray for their black.
local OKABE = { { 230, 159, 0 }, { 86, 180, 233 }, { 0, 158, 115 }, { 240, 228, 66 }, { 0, 114, 178 }, { 213, 94, 0 }, { 204, 121, 167 }, { 150, 150, 150 } }

-- The colors of n inputs in OKLab.
--   wheel      hues evenly round the circle at one chroma, so the even blend of all of them
--              is a neutral gray; the lightness wobbles so that two opposite inputs do not
--              also blend to that same gray.
--   okabe-ito  Okabe and Ito's colors (repeated past eight inputs).
--   lightness  dark blue to light yellow: told apart by lightness alone, so by every reader.
--   gray       black to light gray, for print.
local PALETTES = { wheel = true, ['okabe-ito'] = true, lightness = true, gray = true }
local function input_labs(n, palette)
	local labs = {}
	for k = 0, n - 1 do
		local t = (n == 1) and 0.5 or k / (n - 1)
		if palette == 'okabe-ito' then
			labs[k + 1] = srgb_lab(OKABE[k % #OKABE + 1])
		elseif palette == 'lightness' then
			local h = math.rad(265 - 170 * t)
			labs[k + 1] = { 0.38 + 0.52 * t, 0.11 * math.cos(h), 0.11 * math.sin(h) }
		elseif palette == 'gray' then
			labs[k + 1] = { 0.22 + 0.68 * t, 0, 0 }
		else
			local h = 0.5 + 2 * math.pi * k / n
			labs[k + 1] = { 0.70 + 0.07 * math.cos(4 * math.pi * k / n + 0.4), 0.13 * math.cos(h), 0.13 * math.sin(h) }
		end
	end
	return labs
end

-- ------------------------------------------------------------------ analysis
-- The network of the trace and what is computed on it live in beltmap-net.lua; here the
-- results become colors and sentences.

-- Exact equality of shares (rationals when exact, else within 1e-9).
local function same(a, b)
	if type(a) == 'table' and type(b) == 'table' then return a == b end
	return math.abs(NET.float(a) - NET.float(b)) < 1e-9
end

local function pct(v)
	return (string.format('%.1f', 100 * NET.float(v)):gsub('%.0$', '')) .. '\\%'
end

-- A share as TeX: a fraction when exact, else a decimal.
local function frac_tex(v)
	if type(v) == 'table' then
		if v.d == 1 then return tostring(v.n) end
		-- \frac, not \tfrac: in text math they are the same, and \tfrac needs amsmath
		return string.format('\\frac{%d}{%d}', v.n, v.d)
	end
	return (string.format('%.4f', v):gsub('0+$', ''):gsub('%.$', ''))
end

-- The network of state.tr, built once; false when it cannot be built.
function M.network(state)
	if state.net == nil then
		local ok, net = pcall(NET.build, state.tr)
		state.net = ok and net or false
		if not ok then state.net_error = type(net) == 'table' and (net.beltmap or 'error') or tostring(net) end
	end
	return state.net
end

-- Balance and lane verdicts as sentences (nil when there is no input).
function M.balance(state)
	if state.bal ~= nil then return state.bal end
	local net = M.network(state)
	state.bal = false
	if not net then return false end
	if net.n == 0 then
		state.bal = { verdict = 'no input leads out of the layout' }
		return state.bal
	end
	local v = NET.verdicts(net)
	if not v then
		state.bal = { verdict = 'a loop keeps items forever, so the flow has no steady state' }
		return state.bal
	end
	local n, m = net.n, net.m
	local text
	if m == 0 then
		text = 'no belt leaves the layout'
	elseif v.balanced and m == 1 then
		text = string.format('balanced: the one output carries all of each of the %d inputs', n)
	elseif v.balanced then
		text = string.format('balanced: each of the %d outputs carries %s of each of the %d inputs', m, pct(v.target), n)
	else
		local b = v.worst
		text = string.format('not balanced: output %d carries %s of input %d, not %s', b.o, pct(b.v), b.i, pct(v.target))
	end
	local SIDE = { 'left', 'right' }
	local lanes
	if m == 0 then
		lanes = text
	elseif v.lanes then
		lanes = string.format('lanes kept: each output lane carries %s of each input lane on its side, and nothing of the other side', pct(v.target))
	else
		local b = v.lane_bad
		lanes = string.format('lanes not kept: the %s lane of output %d carries %s of the %s lane of input %d, not %s',
			SIDE[b.l], b.o, pct(b.v), SIDE[b.l2], b.i, pct(b.want))
	end
	state.bal = { verdict = text, balanced = v.balanced, lanes = v.lanes, lane_verdict = lanes, exact = net.exact }
	return state.bal
end

-- The max-flow test as a sentence.
function M.throughput(state)
	if state.tp ~= nil then return state.tp end
	local net = M.network(state)
	state.tp = false
	if not net or net.n == 0 or net.m == 0 then return false end
	local r = M.cached(state, 'throughput', function() return NET.throughput(net) end)
	local text
	if not r.limited and r.partial then
		text = string.format('max-flow test undecided: %d of %.0f choices of equal size tried, none short', r.tested, r.total)
	elseif not r.limited then
		text = string.format('passes the max-flow test: no choice of inputs and outputs is held below min($|I|$, $|O|$) belts by a cut (%d choices of equal size decide it; necessary for throughput-unlimited, not sufficient)', r.tested)
	else
		local L = r.limited
		local belts = {}
		for _, c in ipairs(L.cut) do belts[net.pieces[c[1]].k] = true end
		local nb = 0
		for _ in pairs(belts) do nb = nb + 1 end
		local flow = (L.flow == math.floor(L.flow)) and string.format('%d', L.flow) or string.format('%.1f', L.flow)
		text = string.format('limited: inputs %s to outputs %s get at most %s of %d belt%s', table.concat(L.I, ', '), table.concat(L.O, ', '),
			flow, L.need, L.need == 1 and '' or 's')
		if #L.cut == 0 then
			text = text .. ' (no belt leads from those inputs to those outputs)'
		else
			text = text .. string.format(' (the %d lane%s marked form a cut)', #L.cut, #L.cut == 1 and '' or 's')
		end
	end
	local verdict_ok = false
	if not r.limited then
		if r.partial then verdict_ok = nil else verdict_ok = true end
	end
	state.tp = { verdict = text, ok = verdict_ok, limited = r.limited, tested = r.tested, partial = r.partial }
	return state.tp
end

-- lane balance=true: the two lanes of every output carry the same of every input lane.
function M.lane_balance(state)
	if state.lbal ~= nil then return state.lbal end
	state.lbal = false
	local net = M.network(state)
	if not net or net.n == 0 or net.m == 0 then return false end
	local r = NET.lane_balance(net)
	if not r then
		state.lbal = { verdict = 'no lane-balance verdict: a loop keeps items forever' }
		return state.lbal
	end
	local text
	if r.balanced then
		text = 'lane balanced: the two lanes of every output carry the same amount of every input lane (at light load)'
	else
		local w = r.worst
		text = string.format('not lane balanced: of the %s lane of input %d, output %d carries %s on its left lane and %s on its right (at light load)',
			w.l == 1 and 'left' or 'right', w.i, w.o, pct(w.left), pct(w.right))
	end
	state.lbal = { verdict = text, balanced = r.balanced }
	return state.lbal
end

-- full load=true: the fluid model of full belts, for every choice of inputs and outputs.
function M.full_load(state)
	if state.full ~= nil then return state.full end
	state.full = false
	local net = M.network(state)
	if not net or net.n == 0 or net.m == 0 then return false end
	local r = M.cached(state, 'full load', function() return NET.full_load(net) end)
	local text, ok
	if r.worst then
		local w = r.worst
		ok = false
		text = string.format('limited at full load: inputs %s to outputs %s pass %.2f of %d belt%s in the fluid model',
			table.concat(w.I, ', '), table.concat(w.O, ', '), w.flow, w.need, w.need == 1 and '' or 's')
	elseif r.partial then
		text = string.format('full load undecided: %d of %.0f choices tried, none short in the fluid model', r.tested, r.total)
	else
		ok = true
		text = string.format('passes at full load: every choice of inputs and outputs carries min($|I|$, $|O|$) belts in the fluid model (%d choices)', r.tested)
	end
	state.full = { verdict = text, ok = ok, worst = r.worst, tested = r.tested, partial = r.partial }
	return state.full
end

-- same network=file: the same network as the layout in the file, up to renaming.
function M.same_network(state, path)
	if state.same ~= nil then return state.same end
	state.same = false
	local net = M.network(state)
	if not net then return false end
	local L = M.layout_from_file(path, {})
	local other = NET.build(M.trace(L, L.gap or 10))
	local r = NET.same_network(net, other)
	local name = path:gsub('.*/', ''):gsub('_', '\\_')
	local text
	if r == nil then
		text = 'same network undecided: the search for a match ran too long'
	elseif r then
		text = 'the same network as ' .. name
	else
		text = 'a different network from ' .. name
	end
	state.same = { verdict = text, ok = r }
	return state.same
end

-- Input balance (beltmap-net.lua's N.input_balance), as a verdict: at full backpressure, each
-- input supplies 1/n of every output's demand.
function M.input_balance(state)
	if state.ibal ~= nil then return state.ibal end
	state.ibal = false
	local net = M.network(state)
	if not net or net.n == 0 or net.m == 0 then return false end
	local r = NET.input_balance(net)
	if not r then
		state.ibal = { verdict = 'no input-balance verdict: the demand has no steady state' }
		return state.ibal
	end
	local text
	if r.balanced then
		text = string.format('input balanced: each of the %d inputs supplies %s of every output\'s demand (at full backpressure)', net.n, pct(1 / net.n))
	else
		local w = r.worst
		text = string.format('not input balanced: input %d supplies %s of output %d\'s demand, not %s (at full backpressure)', w.i, pct(w.v), w.o, pct(w.target))
	end
	state.ibal = { verdict = text, balanced = r.balanced, per_input = r.per_input }
	return state.ibal
end

-- marks: a check or a cross on every input (input balance) and output (balance of that output:
-- it carries 1/m of every input).
function M.marks(state)
	if state.marks ~= nil then return state.marks end
	state.marks = false
	local net = M.network(state)
	if not net or net.n == 0 or net.m == 0 or not NET.shares(net) then return false end
	local outs = {}
	for _, out in ipairs(net.outputs) do
		local per = NET.belt(net, net.last[out.k])
		local ok = true
		for i = 1, net.n do
			if not same(per[i], net.exact and NET.q(1, net.m) or 1 / net.m) then ok = false end
		end
		outs[out.index] = ok
	end
	local ib = M.input_balance(state)
	state.marks = { outs = outs, ins = ib and ib.per_input or {} }
	return state.marks
end

-- blocked: balance with outputs blocked (beltmap-net.lua's N.blocked), as a verdict.
function M.blocked(state)
	if state.blk ~= nil then return state.blk end
	state.blk = false
	local why
	local r = M.cached(state, 'blocked', function()
		local res, reason = NET.blocked(state.tr)
		why = reason
		return res
	end)
	if not r then
		state.blk = { verdict = 'no blocked-output test: ' .. why }
		return state.blk
	end
	local text
	if r.fails == 0 then
		text = string.format('stays balanced with any outputs blocked: every open output carries an even share of every input (%d choices, at light load)', r.tested)
	else
		local w = r.worst
		local which = string.format('output%s %s', #w.B == 1 and '' or 's', table.concat(w.B, ', '))
		if w.none then
			text = string.format('with %s blocked the flow has no steady state', which)
		else
			text = string.format('not balanced with %s blocked: output %d carries %s of input %d, not %s', which, w.o, pct(w.v), w.i, pct(w.target))
		end
		text = text .. string.format(' (%d of %d choices fail, at light load)', r.fails, r.tested)
	end
	state.blk = { verdict = text, ok = (r.fails == 0), tested = r.tested, fails = r.fails }
	return state.blk
end

-- mix=strict and mix=check: colors that are gray exactly when a belt is balanced.
--   vals   what the belt carries of each of k kinds (floats); labs: the k colors in OKLab
--   target the share each kind should have, as an amount (outputs, input belts of the demand
--          view), or nil for an even mix whatever the amount (every other belt)
--   even   whether the belt is balanced, decided exactly by the caller
-- strict: the blend of the kinds, as mix=blend, except that a belt that is not balanced stays at
-- least STRICT_GAP from the balanced gray (pushed along its own tint, or toward the kind it has
-- most of when its tint is nil), and a target belt is lighter when it carries too much and
-- darker when too little.  check: gray, or the color of the kind most in excess at a strength
-- that grows with log2 of the largest error from a floor, or slate when short of every kind.
local STRICT_GAP, CHECK_FLOOR, SLATE = 0.045, 0.45, { 0.40, -0.005, -0.045 }
local function shade(mode, vals, labs, target, even)
	local k = #vals
	local tot = 0
	for i = 1, k do tot = tot + vals[i] end
	local G = { 0, 0, 0 }
	for i = 1, k do for c = 1, 3 do G[c] = G[c] + labs[i][c] / k end end
	if even then return oklab(G[1], G[2], G[3]) end
	local err, best, beste = {}, 1, -math.huge
	for i = 1, k do
		err[i] = target and (vals[i] - target) or (vals[i] / tot - 1 / k)
		if err[i] > beste then best, beste = i, err[i] end
	end
	if mode == 'check' then
		if beste <= 1e-12 then return oklab(SLATE[1], SLATE[2], SLATE[3]) end
		local d = 0
		for i = 1, k do d = math.max(d, math.abs(err[i])) end
		local t = math.max(0, math.min(1, (math.log(math.max(d, 1e-300), 2) + 10) / 9))
		local s = CHECK_FLOOR + (1 - CHECK_FLOOR) * t
		local c = labs[best]
		return oklab(G[1] + s * (c[1] - G[1]), G[2] + s * (c[2] - G[2]), G[3] + s * (c[3] - G[3]))
	end
	-- strict
	local p = { -G[1], -G[2], -G[3] }
	for i = 1, k do for c = 1, 3 do p[c] = p[c] + vals[i] / tot * labs[i][c] end end
	local mixed_even = true
	for i = 1, k do if math.abs(vals[i] / tot - 1 / k) > 1e-12 then mixed_even = false end end
	if not mixed_even then
		local norm = math.sqrt(p[1] ^ 2 + p[2] ^ 2 + p[3] ^ 2)
		if norm < STRICT_GAP then
			local d = (norm > 1e-9) and p or { labs[best][1] - G[1], labs[best][2] - G[2], labs[best][3] - G[3] }
			local dn = math.sqrt(d[1] ^ 2 + d[2] ^ 2 + d[3] ^ 2)
			if dn > 0 then for c = 1, 3 do p[c] = d[c] * STRICT_GAP / dn end end
		end
	end
	if target then
		local want = target * k
		if math.abs(tot - want) > 1e-12 then
			local dL = math.max(-0.25, math.min(0.25, 0.15 * math.log(tot / want, 2)))
			if math.abs(dL) < STRICT_GAP then dL = (tot > want) and STRICT_GAP or -STRICT_GAP end
			p[1] = p[1] + dL
		end
	end
	return oklab(G[1] + p[1], G[2] + p[2], G[3] + p[3])
end

-- The colors of a mixed picture.  opts.mix: blend or bands; opts.focus: an input number;
-- opts.step: a frame of the animation; opts.palette.  Returns the table M.tikz reads, or nil
-- and the reason.
function M.mixing(state)
	local opts = state.opts
	local net = M.network(state)
	if not net then return nil, state.net_error or 'the belts could not be followed' end
	if net.n == 0 then return nil, 'no input leads out of the layout' end
	local x
	if opts.step then
		state.frames = state.frames or NET.frames(net)
		if not state.frames then return nil, 'a loop keeps items forever, so the flow has no steady state' end
		x = state.frames[math.min(opts.step + 1, #state.frames)]
	else
		x = NET.shares(net)
		if not x then return nil, 'a loop keeps items forever, so the flow has no steady state' end
	end
	local n = net.n
	local palette = opts.palette or ((opts.theme == 'print') and 'gray' or 'wheel')
	local labs = input_labs(n, palette)
	local inputs = {}
	for i = 1, n do inputs[i] = oklab(labs[i][1], labs[i][2], labs[i][3]) end
	local function blend_of(per, tot)
		local L, a, b = 0, 0, 0
		for i = 1, n do
			local w = per[i] / tot
			L, a, b = L + w * labs[i][1], a + w * labs[i][2], b + w * labs[i][3]
		end
		return oklab(L, a, b)
	end
	-- per piece and per lane: what it carries of each input (floats), its total, its color
	local mix = { n = n, net = net, inputs = inputs, piece_at = net.piece_at, first = net.first, pieces = net.pieces,
		comp = {}, rgb = {}, expr = {}, lane = {}, focus = opts.focus }
	if mix.focus and (mix.focus < 1 or mix.focus > n) then
		return nil, string.format('focus=%d, but the layout has %d inputs', mix.focus, n)
	end
	local function color(id, per, tot)
		if tot <= 1e-9 then return nil, nil, 'bm-idle' end
		if mix.focus then
			local s = per[mix.focus] / tot
			return nil, nil, string.format('bmi%d!%d!bm-idle', mix.focus - 1, math.floor(100 * s + 0.5))
		end
		local comp = {}
		for i = 1, n do comp[i] = per[i] / tot end
		return comp, blend_of(per, tot), id
	end
	for p = 1, #net.pieces do
		local per, tot = {}, 0
		local lanes = { {}, {} }
		local ltot = { 0, 0 }
		for i = 1, n do
			local v = 0
			for l = 1, 2 do
				local lv = NET.float(x[p][l][2 * i - 1]) + NET.float(x[p][l][2 * i])
				lanes[l][i] = lv
				ltot[l] = ltot[l] + lv
				v = v + lv
			end
			per[i] = v
			tot = tot + v
		end
		mix.comp[p], mix.rgb[p], mix.expr[p] = color('bmp' .. (p - 1), per, tot)
		mix.lane[p] = {}
		for l = 1, 2 do
			local c, rgb, expr = color('bmq' .. (p - 1) .. 'l' .. l, lanes[l], ltot[l])
			mix.lane[p][l] = { comp = c, rgb = rgb, expr = expr }
		end
		mix.total = mix.total or {}
		mix.total[p] = tot
	end
	local mode = (opts.mix == 'strict' or opts.mix == 'check') and opts.mix or nil
	-- mix=strict, mix=check: each belt gray exactly when balanced.  An output is balanced when it
	-- carries 1/m of every input (amounts); any other belt when it carries every input alike.
	-- Exact on the steady state; within 1e-9 on an animation frame.
	if mode and not mix.focus and not opts.demand then
		local outpiece = {}
		for _, out in ipairs(net.outputs) do outpiece[net.last[out.k]] = out.index end
		local m = net.m
		for p = 1, #net.pieces do
			if mix.total[p] and mix.total[p] > 1e-9 then
				local per
				if opts.step then
					per = {}
					for i = 1, n do per[i] = (NET.float(x[p][1][2 * i - 1]) + NET.float(x[p][1][2 * i]) + NET.float(x[p][2][2 * i - 1]) + NET.float(x[p][2][2 * i])) / 2 end
				else
					per = NET.belt(net, p)
				end
				local even = true
				local target = outpiece[p] and (1 / m) or nil
				for i = 1, n do
					if outpiece[p] then
						if not same(per[i], net.exact and not opts.step and NET.q(1, m) or 1 / m) then even = false end
					elseif not same(per[i], per[1]) then
						even = false
					end
				end
				local vals = {}
				for i = 1, n do vals[i] = NET.float(per[i]) end
				mix.rgb[p], mix.expr[p] = shade(mode, vals, labs, target, even), 'bmp' .. (p - 1)
			end
		end
	end
	-- demand: color each belt by the outputs whose demand passes through it (beltmap-net.lua's
	-- N.demand), with blend, strict or check.  Input belts are judged by amount: balanced when
	-- they supply 1/n of every output's demand.
	if opts.demand and not mix.focus then
		if opts.mix == 'bands' then return nil, 'demand works with mix=blend, strict or check, not bands' end
		local D = NET.demand(net)
		if not D then return nil, 'the demand has no steady state' end
		local m = net.m
		local olabs = input_labs(m, palette)
		mix.outputs = {}
		for o = 1, m do mix.outputs[o] = oklab(olabs[o][1], olabs[o][2], olabs[o][3]) end
		for p = 1, #net.pieces do mix.rgb[p], mix.expr[p] = nil, 'bm-idle' end
		for idx, a in ipairs(D.g.arcs) do
			local p = a[3]
			if p then
				local v = D.arc[idx]
				local vals, tot = {}, 0
				for o = 1, m do vals[o] = NET.float(v[o]); tot = tot + vals[o] end
				if tot > 1e-9 then
					local isin = a[1]:sub(1, 2) == 'in'
					local even = true
					for o = 1, m do
						if isin then
							if not same(v[o], D.exact and NET.q(1, n) or 1 / n) then even = false end
						elseif not same(v[o], v[1]) then
							even = false
						end
					end
					local rgb
					if mode then
						rgb = shade(mode, vals, olabs, isin and (1 / n) or nil, even)
					else
						local L, A, B = 0, 0, 0
						for o = 1, m do
							L, A, B = L + vals[o] / tot * olabs[o][1], A + vals[o] / tot * olabs[o][2], B + vals[o] / tot * olabs[o][3]
						end
						rgb = oklab(L, A, B)
					end
					mix.rgb[p], mix.expr[p] = rgb, 'bmp' .. (p - 1)
				end
			end
		end
		for p = 1, #net.pieces do
			for l = 1, 2 do mix.lane[p][l] = { comp = nil, rgb = mix.rgb[p], expr = mix.expr[p] } end
		end
	end
	-- With focus: the share of the input that reaches each output.
	if mix.focus then
		mix.reach = {}
		for _, out in ipairs(net.outputs) do
			local per = NET.belt(net, net.last[out.k])
			mix.reach[out.index] = per[mix.focus]
		end
	end
	return mix
end

-- The share matrix as a TeX tabular: rows inputs, columns outputs.
function M.matrix_tex(state)
	local net = M.network(state)
	if not net or net.n == 0 or net.m == 0 then return '(no matrix: ' .. (state.net_error or 'no inputs or outputs') .. ')' end
	if not NET.shares(net) then return '(no matrix: the flow has no steady state)' end
	local n, m = net.n, net.m
	local rows = {}
	rows[#rows + 1] = '\\begingroup\\renewcommand\\arraystretch{1.45}\\begin{tabular}{@{}r@{\\quad}' .. string.rep('c', m) .. '@{}}'
	rows[#rows + 1] = string.format('& \\multicolumn{%d}{c@{}}{output} \\\\', m)
	local head = { 'input' }
	for o = 1, m do head[#head + 1] = tostring(o) end
	rows[#rows + 1] = table.concat(head, ' & ') .. ' \\\\[2pt]'
	for i = 1, n do
		local cells = { tostring(i) }
		for _, out in ipairs(net.outputs) do
			local per = NET.belt(net, net.last[out.k])
			cells[#cells + 1] = '$' .. frac_tex(per[i]) .. '$'
		end
		rows[#rows + 1] = table.concat(cells, ' & ') .. ' \\\\'
	end
	rows[#rows + 1] = '\\end{tabular}\\endgroup'
	return table.concat(rows, '\n')
end

-- ------------------------------------------------------------------ TikZ

local function at(c, d, a, b)
	a, b = a or 0, b or 0
	local f, n = VEC[d], VEC[(d + 1) % 4]
	return { c.x + 0.5 + a * f[1] + b * n[1], c.y + 0.5 + a * f[2] + b * n[2] }
end

local function num(v)
	local s = string.format('%.3f', v):gsub('0+$', ''):gsub('%.$', '')
	if s == '-0' then s = '0' end
	return s
end

local function pt(p)
	return '(' .. num(p[1]) .. ',' .. num(-p[2]) .. ')'
end

local function split_list(s)
	-- Top-level commas of a TeX list; braces kept balanced, the outer pair dropped.
	local out, depth, cur = {}, 0, {}
	for ch in s:gmatch('.') do
		if ch == '{' then depth = depth + 1 end
		if ch == '}' then depth = depth - 1 end
		if ch == ',' and depth == 0 then
			out[#out + 1] = table.concat(cur)
			cur = {}
		else
			cur[#cur + 1] = ch
		end
	end
	out[#out + 1] = table.concat(cur)
	for i, v in ipairs(out) do
		v = v:gsub('^%s+', ''):gsub('%s+$', '')
		if v:sub(1, 1) == '{' and v:sub(-1) == '}' then v = v:sub(2, -2) end
		out[i] = v
	end
	if #out == 1 and out[1] == '' then return {} end
	return out
end
M.split_list = split_list

-- opts: gap, tier, trim ('auto' or boolean), color ('belt' or 'tier'), flow (name or nil),
-- grid, ends, heads, lanes, labels (booleans), inputs, outputs (lists); mix (blend, bands),
-- lanemix, focus, step, palette, throughput, numbers, compare (a file), view (graph).
function M.prepare(L, opts)
	opts = opts or {}
	local gap = opts.gap or L.gap or 10
	if opts.tier and TIERS[opts.tier] then
		with_tier(L, opts.tier)
	end
	local turns = 0
	if opts.flow and DIRS[opts.flow] then
		local f = M.trace(L, gap).flow
		if f == nil then fail('flow= needs a layout with an entry line and an exit line') end
		turns = (DIRS[opts.flow] - f) % 4
		L = M.rotate(L, turns)
	end
	local tr = M.trace(L, gap)
	local trim = opts.trim
	-- The industrial theme always shows the tier; elsewhere only when a tier is given or mixed.
	if trim == nil or trim == 'auto' then trim = (opts.tier ~= nil) or #tiers_of(L) > 1 or opts.theme == 'industrial' end
	local state = { L = L, tr = tr, opts = opts, trim = trim }
	if opts.focus or opts.step then
		opts.mix = (opts.mix == 'bands' or opts.mix == 'strict' or opts.mix == 'check') and opts.mix or 'blend'
	end
	if opts.demand and not opts.mix then opts.mix = 'blend' end
	if opts.palette and not PALETTES[opts.palette] then fail('unknown palette ' .. opts.palette) end
	if opts.mix == 'blend' or opts.mix == 'bands' or opts.mix == 'strict' or opts.mix == 'check' then
		local mix, why = M.mixing(state)
		if mix then
			state.mix = mix
		else
			state.mix_failed = why
		end
		M.balance(state)
		M.input_balance(state)
	end
	if opts.marks then M.marks(state) end
	if opts.throughput then M.throughput(state) end
	if opts.blocked then M.blocked(state) end
	if opts.lane_balance then M.lane_balance(state) end
	if opts.full_load then M.full_load(state) end
	if opts.same_network then M.same_network(state, opts.same_network) end
	if opts.compare then state.diff = M.diff(L, M.rotate(M.layout_from_file(opts.compare, {}), turns)) end
	return state
end

-- Tiles of layout A (as drawn) that differ from layout B, after lining up their top left
-- entities: { list = { {x, y, kind} }, added, removed, changed }.
local function signature(t)
	if t == nil then return nil end
	return table.concat({ t.type, tostring(t.direction), tostring(t.input_direction), tostring(t.output_direction),
		tostring(t.is_input), tostring(t.is_head), tostring(t.input_priority), tostring(t.output_priority),
		tostring(t.filter), tostring(t.tier) }, '|')
end
function M.diff(A, B)
	local function corner(L)
		local x0, y0 = math.huge, math.huge
		for _, t in pairs(L.cells) do x0, y0 = math.min(x0, t.pos.x), math.min(y0, t.pos.y) end
		return x0, y0
	end
	local ax, ay = corner(A)
	local bx, by = corner(B)
	local moved = {}
	for _, t in pairs(B.cells) do moved[P(t.pos.x - bx + ax, t.pos.y - by + ay).k] = t end
	local d = { list = {}, added = 0, removed = 0, changed = 0 }
	local keys = {}
	for k in pairs(A.cells) do keys[k] = true end
	for k in pairs(moved) do keys[k] = true end
	for k in pairs(keys) do
		local a, b = A.cells[k], moved[k]
		local kind
		if a and not b then kind = 'added' elseif b and not a then kind = 'removed'
		elseif signature(a) ~= signature(b) then kind = 'changed' end
		if kind then
			local x, y = k:match('^(-?%d+),(-?%d+)$')
			d.list[#d.list + 1] = { tonumber(x), tonumber(y), kind }
			d[kind] = d[kind] + 1
		end
	end
	table.sort(d.list, function(p, q) return p[2] < q[2] or (p[2] == q[2] and p[1] < q[1]) end)
	return d
end

-- Width of the band strokes, in tiles, per theme (as bm band width in the TikZ library).
local BAND_W = { schematic = 0.46, dark = 0.46, transit = 0.26, print = 0.2, industrial = 0.46 }

-- A polyline of right angles moved sideways by delta (positive: to the left of travel).
local function offset(pts, delta)
	local res = {}
	local function nrm(a, b)
		local dx, dy = b[1] - a[1], b[2] - a[2]
		local len = math.abs(dx) + math.abs(dy)
		return { dy / len, -dx / len }
	end
	for i, p in ipairs(pts) do
		local n1 = (i > 1) and nrm(pts[i - 1], p) or nil
		local n2 = (i < #pts) and nrm(p, pts[i + 1]) or nil
		local ox, oy
		if n1 and n2 and math.abs(n1[1] * n2[1] + n1[2] * n2[2]) < 1e-6 then
			ox, oy = n1[1] + n2[1], n1[2] + n2[2]
		else
			local nn = n1 or n2
			ox, oy = nn[1], nn[2]
		end
		res[i] = { p[1] + delta * ox, p[2] + delta * oy }
	end
	return res
end

local function path_of(pts)
	local s = {}
	for j, p in ipairs(pts) do s[j] = pt(p) end
	return table.concat(s, ' -- ')
end

function M.tikz(state)
	if state.opts.view == 'wires' then
		local code, why = M.wires_tikz(state)
		if code then return code end
		-- No wire diagram for this network: say why, and draw the splitter graph instead.
		state.opts.view = 'graph'
		state.wires_failed = why
		if texio then texio.write_nl('term and log', 'beltmap warning: view=wires: ' .. why .. '; drawn as view=graph') end
	end
	if state.opts.view == 'graph' then return M.graph_tikz(state) end
	local tr, opts, trim = state.tr, state.opts, state.trim
	local cell = tr.cell
	local out = {}
	local function w(s) out[#out + 1] = s end
	local cols = M.palette(#tr.segs)
	for k, seg in ipairs(tr.segs) do
		local col = cols[k]
		if opts.color == 'tier' then
			local first = seg.tiles[1] or seg.src
			local tier = first and cell[first.k].tier
			if tier and TIER_RGB[tier] then col = TIER_RGB[tier] end
		end
		w(string.format('\\definecolor{bmc%d}{RGB}{%d,%d,%d}', k - 1, col[1], col[2], col[3]))
	end
	-- With mixing, each piece of belt has the blend of what it carries; an idle piece is bm-idle.
	local mix = state.mix
	local function piece_color(k, p)
		if not mix then return 'bmc' .. (k - 1) end
		return mix.expr[p]
	end
	if mix then
		for i, col in ipairs(mix.inputs) do
			w(string.format('\\definecolor{bmi%d}{RGB}{%d,%d,%d}', i - 1, col[1], col[2], col[3]))
		end
		for p = 1, #mix.pieces do
			local col = mix.rgb[p]
			if col then w(string.format('\\definecolor{bmp%d}{RGB}{%d,%d,%d}', p - 1, col[1], col[2], col[3])) end
			if opts.lanemix then
				for l = 1, 2 do
					local c = mix.lane[p][l].rgb
					if c then w(string.format('\\definecolor{bmq%dl%d}{RGB}{%d,%d,%d}', p - 1, l, c[1], c[2], c[3])) end
				end
			end
		end
	end
	local flow = tr.flow
	-- A production layout: its other entities may lie outside the belts' frame, so the grid and
	-- the frame cover all of them (or the window of a repeating layout).
	local prod = state.L.production and M.production_prep(state) or nil
	local ext = prod and prod.extent
	-- A production layout: the belts that cross its edge run one tile further out, into an entry
	-- or exit line on that side, as in a balancer's picture.  The picture widens by that tile.
	local inside = ext and { ext[1], ext[2], ext[3], ext[4] }
	local docks, pad = nil, { [0] = 0, 0, 0, 0 }
	if prod and opts.ends ~= false then
		docks = M.production_docks(state.L, ext)
		for _, d in pairs(docks) do
			if d.inp then pad[d.inp] = 1 end
			if d.out then pad[d.out] = 1 end
		end
		ext[1], ext[2], ext[3], ext[4] = ext[1] - pad[2], ext[2] - pad[1], ext[3] + pad[0], ext[4] + pad[3]
	end
	state.pad = pad
	local function box(style, kind)
		if ext then
			return string.format('\\path[%s] (%s,%s) %s (%s,%s);', style, num(ext[1]), num(-ext[2]), kind, num(ext[3]), num(-ext[4]))
		end
		return string.format('\\path[%s] (0,0) %s (%d,%d);', style, kind, tr.w, -tr.h)
	end
	if prod then
		for _, l in ipairs(prod.defs) do w(l) end
	end
	-- The inside of the layout: the tiles between the entry and exit lines, which the search
	-- records count as its size.  Major lines, rulers and dimensions count from its corner.
	local gx0, gx1, gy0, gy1 = 0, tr.w, 0, tr.h
	-- the whole picture: the layout's frame, or a production layout's with its entry and exit lines
	local fx0, fy0, fx1, fy1 = 0, 0, tr.w, tr.h
	if ext then fx0, fy0, fx1, fy1 = ext[1], ext[2], ext[3], ext[4] end
	if inside then
		gx0, gy0, gx1, gy1 = inside[1], inside[2], inside[3], inside[4]
	elseif flow ~= nil then
		if flow % 2 == 0 then gx0, gx1 = 1, tr.w - 1 else gy0, gy1 = 1, tr.h - 1 end
	end
	local level = opts.grid_level or 'normal'
	local GRID_STYLE = { faint = 'bm grid, bm grid faint', normal = 'bm grid', strong = 'bm grid strong' }
	if opts.grid ~= false and level ~= 'strong' then
		w(box(GRID_STYLE[level] or 'bm grid', 'grid[step=1]'))
	end
	if flow ~= nil and opts.ends ~= false and not prod then
		for _, last in ipairs({ false, true }) do
			if flow % 2 == 0 then
				local x = ((flow == 0) == last) and (tr.w - 1) or 0
				w(string.format('\\path[bm end] (%d,0) rectangle (%d,%d);', x, x + 1, -tr.h))
			else
				local y = ((flow == 3) == last) and (tr.h - 1) or 0
				w(string.format('\\path[bm end] (0,%d) rectangle (%d,%d);', -y, tr.w, -(y + 1)))
			end
		end
	end
	-- the entry and exit lines of a production layout, the length of their side
	if docks then
		local x0, y0, x1, y1 = inside[1], inside[2], inside[3], inside[4]
		local strips = { [2] = { x0 - 1, ext[2], x0, ext[4] }, [0] = { x1, ext[2], x1 + 1, ext[4] },
			[1] = { ext[1], y0 - 1, ext[3], y0 }, [3] = { ext[1], y1, ext[3], y1 + 1 } }
		for d = 0, 3 do
			if pad[d] == 1 then
				local r = strips[d]
				w(string.format('\\path[bm end] (%s,%s) rectangle (%s,%s);', num(r[1]), num(-r[2]), num(r[3]), num(-r[4])))
			end
		end
	end
	-- A strong grid goes over the entry and exit lines too, so every tile can be counted.
	if opts.grid ~= false and level == 'strong' then
		w(box('bm grid strong', 'grid[step=1]'))
	end
	local major = opts.grid_major
	if major and major > 0 then
		for x = gx0, gx1 do
			if (x - gx0) % major == 0 then w(string.format('\\path[bm grid major] (%d,%d) -- (%d,%d);', x, -fy0, x, -fy1)) end
		end
		for y = gy0, gy1 do
			if (y - gy0) % major == 0 then w(string.format('\\path[bm grid major] (%d,%d) -- (%d,%d);', fx0, -y, fx1, -y)) end
		end
	end
	if opts.grid ~= false or (flow ~= nil and opts.ends ~= false) then
		w(box('bm frame', 'rectangle'))
	end
	-- Rulers: the columns of the inside numbered along the top, its rows down the left, every
	-- opts.rulers-th tile and the first; pushed past the input labels when those are on the left.
	local labels_left = (flow == 0 and (opts.labels or opts.inputs)) or (flow == 2 and (opts.labels or opts.outputs))
	local left_x = fx0 + (labels_left and -1.25 or -0.3)
	if opts.rulers then
		local r = opts.rulers
		for x = gx0, gx1 - 1 do
			local i = x - gx0 + 1
			if i == 1 or i % r == 0 then w(string.format('\\node[bm ruler, anchor=south] at (%s,%s) {%d};', num(x + 0.5), num(-fy0 + 0.08), i)) end
		end
		for y = gy0, gy1 - 1 do
			local i = y - gy0 + 1
			if i == 1 or i % r == 0 then w(string.format('\\node[bm ruler, anchor=east] at (%s,%s) {%d};', num(left_x + 0.2), num(-(y + 0.5)), i)) end
		end
	end
	-- Dimensions: the size of the inside, below the layout and to its left.
	if opts.dimensions then
		local yb = -fy1 - ((flow == 3 and (opts.labels or opts.outputs)) and 1.2 or 0.45)
		w(string.format('\\draw[bm dim] (%d,%s) -- node[bm dim label, below] {%d tiles} (%d,%s);', gx0, num(yb), gx1 - gx0, gx1, num(yb)))
		local xl = left_x - (opts.rulers and 0.55 or 0)
		w(string.format('\\draw[bm dim] (%s,%d) -- node[bm dim label, above, sloped] {%d tiles} (%s,%d);', num(xl), -gy1, gy1 - gy0, num(xl), -gy0))
	end
	-- compare=: tiles added, changed, and removed (the last drawn over everything, below).
	if state.diff then
		for _, d in ipairs(state.diff.list) do
			if d[3] ~= 'removed' then
				w(string.format('\\path[bm diff %s] (%d,%d) rectangle (%d,%d);', d[3], d[1], -d[2], d[1] + 1, -(d[2] + 1)))
			end
		end
	end
	local lane_of = prod and prod.lanes_on and state.L.lanes or nil

	-- Tunnels under everything; two tunnels along one line side by side.
	local spans = {}
	for i, tu in ipairs(tr.tunnels) do
		local a, b = tu[1], tu[2]
		local d = cell[a.k].direction
		local n = math.abs(b.x - a.x) + math.abs(b.y - a.y)
		local s = {}
		for j = 0, n do
			local p = add(a, d, j)
			s[p.k .. '/' .. (d % 2)] = true
		end
		spans[i] = s
	end
	for i, tu in ipairs(tr.tunnels) do
		local a, b, k = tu[1], tu[2], tu[3]
		local d = cell[a.k].direction
		local same, crossed = { i }, false
		for j = 1, #spans do
			if j ~= i then
				local meets = false
				for key in pairs(spans[i]) do meets = meets or spans[j][key] end
				if meets then
					crossed = true
					if cell[tr.tunnels[j][1].k].direction == d then same[#same + 1] = j end
				end
			end
		end
		local off = 0
		if crossed then
			table.sort(same)
			local idx
			for j, v in ipairs(same) do if v == i then idx = j - 1 end end
			if #same == 1 then off = -0.1 else off = ((idx % 2 == 1) and 0.1 or -0.1) * (d < 2 and 1 or -1) end
		end
		local tcol = 'bmc' .. (k - 1)
		if mix then
			local j
			for jj, c in ipairs(tr.segs[k].tiles) do if c.k == a.k then j = jj end end
			tcol = piece_color(k, j and mix.piece_at[k][j] or mix.first[k])
		end
		local ln = lane_of and lane_of[a.k]
		if lane_of and not (ln and (ln.left or ln.right)) then tcol = 'bm-idle' end
		if ln and (ln.left or ln.right) then
			-- the lanes of a production layout: half a chevron on each side, in its item's color
			for _, side in ipairs({ { 'left', 1 }, { 'right', -1 } }) do
				local item = ln[side[1]]
				if item then
					w(string.format('\\path[bm tunnel lane={%d}{%s}] %s -- %s;', side[2], prod.color[item], pt(at(a, d, HOOD_END, off)), pt(at(b, d, -HOOD_END, off))))
				end
			end
		else
			w(string.format('\\path[bm tunnel=%s] %s -- %s;', tcol, pt(at(a, d, HOOD_END, off)), pt(at(b, d, -HOOD_END, off))))
		end
	end
	-- Production layouts: machines, beacons and boxes over the tunnels (which pass under them)
	-- and under the belts.
	if prod then M.production_under(state, prod, w) end

	-- Belts: one path per piece of belt, broken where it goes underground.
	local heads, lines_all = {}, {}
	local net = (mix or state.tp) and M.network(state) or nil
	-- Production layouts: each lane in its item's color, in runs of tiles that carry one item.
	local runs, open = {}, {}
	local function lane_close(side)
		if open[side] and #open[side].pts > 1 then runs[#runs + 1] = open[side] end
		open[side] = nil
	end
	local function lane_put(c, pts, before, after)
		for side, key in ipairs({ 'left', 'right' }) do
			local item = (lane_of[c.k] or {})[key]
			if before or not item or (open[side] and open[side].item ~= item) then lane_close(side) end
			if item then
				open[side] = open[side] or { side = side, item = item, pts = {} }
				local list = open[side].pts
				for _, p in ipairs(pts) do
					local q = list[#list]
					if not q or math.abs(q[1] - p[1]) + math.abs(q[2] - p[2]) > 1e-6 then list[#list + 1] = p end
				end
			end
			if after then lane_close(side) end
		end
	end
	for k, seg in ipairs(tr.segs) do
		local lines, cur = {}, {}
		local curp = net and net.first[k] or 0
		local function flush()
			cur.p = curp
			if #cur > 1 then lines[#lines + 1] = cur end
		end
		local function put(p)
			local q = cur[#cur]
			if not q or math.abs(q[1] - p[1]) + math.abs(q[2] - p[2]) > 1e-6 then cur[#cur + 1] = p end
		end
		local e = seg['end']
		if seg.src and e[1] ~= 'dead' and not (opts.open_ends == false and e[1] == 'out') then
			local sd = cell[seg.src.k].direction
			put(at(seg.src, sd, 0.5 - MARGIN - UNDER))
			put(at(seg.src, sd, 0.5))
			if docks and docks[seg.src.k] and docks[seg.src.k].out then put(at(seg.src, sd, 1.5)) end
		end
		for j, c in ipairs(seg.tiles) do
			local t = cell[c.k]
			-- A side-load starts a new piece at the edge of the tile it joins.
			if net and net.piece_at[k][j] ~= curp then
				local edge = at(c, t.type == 'belt' and t.input_direction or t.direction, -0.5)
				put(edge)
				flush()
				cur = { edge }
				curp = net.piece_at[k][j]
			end
			-- a belt that crosses the edge of a production layout: one tile more, into the line
			local dk = docks and docks[c.k] or {}
			if t.type == 'belt' then
				local i, o = t.input_direction, t.output_direction
				local pts = { at(c, i, -0.5) }
				if dk.inp then table.insert(pts, 1, at(c, i, -1.5)) end
				if i ~= o then pts[#pts + 1] = at(c, o, 0) end
				pts[#pts + 1] = at(c, o, 0.5)
				if dk.out then pts[#pts + 1] = at(c, o, 1.5) end
				for _, p in ipairs(pts) do put(p) end
				heads[#heads + 1] = { at(c, o, 0.25), o }
				if lane_of then lane_put(c, pts) end
			else
				local d = t.direction
				if t.is_input then
					local pts = { at(c, d, -0.5), at(c, d, -HOOD_MOUTH + UNDER) }
					if dk.inp then table.insert(pts, 1, at(c, d, -1.5)) end
					for _, p in ipairs(pts) do put(p) end
					flush()
					cur = {}
					if lane_of then lane_put(c, pts, false, true) end
				else
					flush()
					cur = {}
					local pts = { at(c, d, HOOD_MOUTH - UNDER), at(c, d, 0.5) }
					if dk.out then pts[#pts + 1] = at(c, d, 1.5) end
					for _, p in ipairs(pts) do put(p) end
					if lane_of then lane_put(c, pts, true) end
				end
			end
		end
		if lane_of then lane_close(1); lane_close(2) end
		if e[1] == 'splitter' then
			local d = cell[e[2].k].direction
			put(at(e[2], d, -0.5))
			put(at(e[2], d, -0.5 + MARGIN + UNDER))
		elseif e[1] == 'side' then
			put(at(e[2], e[3], -LW / 2 + 0.02))
			heads[#heads + 1] = { at(e[2], e[3], -LW / 2 - 0.13), e[3] }
		end
		flush()
		for _, pts in ipairs(lines) do
			local keep = { pts[1] }
			for j = 2, #pts - 1 do
				local a, p, q = keep[#keep], pts[j], pts[j + 1]
				if math.abs((p[1] - a[1]) * (q[2] - p[2]) - (p[2] - a[2]) * (q[1] - p[1])) > 1e-6 then keep[#keep + 1] = p end
			end
			keep[#keep + 1] = pts[#pts]
			lines_all[#lines_all + 1] = { k = k, p = pts.p, pts = keep, path = path_of(keep) }
		end
	end

	-- throughput: the cut of the worst choice glows under its belts.
	if opts.throughput and state.tp and state.tp.limited then
		local cut = {}
		for _, c in ipairs(state.tp.limited.cut) do cut[c[1]] = true end
		for _, ln in ipairs(lines_all) do
			if cut[ln.p] then w(string.format('\\path[bm cut] %s;', ln.path)) end
		end
	end

	-- Bands: one stroke per input, each narrower than the last by that input's share, so each
	-- input shows as a pair of stripes as wide as its share of the stroke.
	local function bands(comp, path, scale)
		local width = 1
		for i = 1, mix.n do
			local f = comp[i]
			if f > 1e-9 then
				w(string.format('\\path[bm band={bmi%d}{%s}] %s;', i - 1, num(width * scale), path))
			end
			width = width - f
		end
	end
	local delta = (BAND_W[opts.theme or 'schematic'] or 0.46) / 4
	for _, ln in ipairs(lines_all) do
		local col = lane_of and 'bm-idle' or piece_color(ln.k, ln.p)
		local lanes = opts.lanes and (', bm lanes=' .. col) or ''
		w(string.format('\\path[bm belt=%s%s] %s;', col, lanes, ln.path))
		if mix and opts.lanemix then
			for l = 1, 2 do
				local lane = mix.lane[ln.p][l]
				local lpath = path_of(offset(ln.pts, (l == 1) and delta or -delta))
				if opts.mix == 'bands' and lane.comp then
					bands(lane.comp, lpath, 0.5)
				else
					w(string.format('\\path[bm band={%s}{0.5}] %s;', lane.expr, lpath))
				end
			end
		elseif mix and opts.mix == 'bands' and mix.comp[ln.p] then
			bands(mix.comp[ln.p], ln.path, 1)
		end
	end
	for _, r in ipairs(runs) do
		w(string.format('\\path[bm band={%s}{0.5}] %s;', prod.color[r.item], path_of(offset(r.pts, (r.side == 1) and delta or -delta))))
	end
	if opts.heads ~= false then
		for _, hd in ipairs(heads) do
			w(string.format('\\pic at %s {bm head=%s};', pt(hd[1]), DIRNAME[hd[2]]))
		end
	end

	local order = {}
	for _, t in pairs(cell) do order[#order + 1] = t.pos end
	table.sort(order, less)
	for _, c in ipairs(order) do
		local t = cell[c.k]
		if t.type == 'underground_belt' then
			local o = DIRNAME[t.direction]
			-- With trim on, a tile without a tier shows yellow, the tier of the plain belt.
			if trim then o = o .. ',trim=' .. ((t.tier and TIERS[t.tier]) and t.tier or 'yellow') end
			w(string.format('\\pic at %s {bm %s={%s}};', pt(at(c, t.direction)), t.is_input and 'entrance' or 'exit', o))
		end
	end
	for si, s in ipairs(tr.splitters) do
		local c, d = s.tiles[1], s.d
		local ctr = s.tiles[2] and at(c, d, 0, 0.5) or at(c, d)
		local o = { DIRNAME[d] }
		if s.input then o[#o + 1] = 'in=' .. s.input end
		if s.output then o[#o + 1] = 'out=' .. s.output end
		if s.filter then
			local idx = 0
			for j, f in ipairs(tr.filters) do if f == s.filter then idx = j - 1 end end
			o[#o + 1] = 'filter, filter color=bmf' .. (idx % 6)
			-- the filtered item's icon over the diamond, when the reader's copy of the game has it;
			-- otherwise the plain diamond, without a warning
			if opts.icons ~= false and M.icon_opts then
				local icon = M.icon_tex(M.filter_item(s.filter), '0.62\\bmunit', true)
				if icon then o[#o + 1] = 'filter icon={' .. icon .. '}' end
			end
		end
		if trim then o[#o + 1] = 'trim=' .. ((s.tier and TIERS[s.tier]) and s.tier or 'yellow') end
		if opts.numbers then o[#o + 1] = 'number=' .. si end
		w(string.format('\\pic at %s {bm splitter={%s}};', pt(ctr), table.concat(o, ', ')))
	end
	if state.diff then
		for _, d in ipairs(state.diff.list) do
			if d[3] == 'removed' then
				w(string.format('\\path[bm diff removed] (%d,%d) rectangle (%d,%d);', d[1], -d[2], d[1] + 1, -(d[2] + 1)))
			end
		end
	end
	if prod then
		M.production_over(state, prod, w)
		M.production_period(state, w)
		M.production_legend(state, prod, w)
	end

	-- Labels beside the entry and exit lines; with focus, the share of that input at each output.
	if flow ~= nil then
		local function sorted(list)
			table.sort(list, function(a, b)
				if flow % 2 == 0 then
					if a.y ~= b.y then return a.y < b.y end
					return a.x < b.x
				end
				return less(a, b)
			end)
			return list
		end
		local ins = sorted({ table.unpack(tr.inputs) })
		local outs = {}
		for _, o in ipairs(tr.outputs) do outs[#outs + 1] = add(o[1], flow, -1) end
		outs = sorted(outs)
		local ANCHOR = { [0] = 'west', 'south', 'east', 'north' }
		-- marks: a check or cross just past the belt end, the label beyond it
		local function place(names, tiles, away, extra, marks)
			if names == true then
				names = {}
				for i = 1, #tiles do names[i] = tostring(i) end
			end
			for i, c in ipairs(tiles) do
				local off = 0.5
				if marks and marks[i] ~= nil then
					w(string.format('\\pic at %s {bm mark=%s};', pt(at(c, away, 0.78)), marks[i] and 'ok' or 'bad'))
					off = 1.12
				end
				local name = names and names[i]
				if name then
					if extra and extra[i] then name = name .. '~' .. extra[i] end
					w(string.format('\\node[bm label, anchor=%s] at %s {%s};', ANCHOR[away], pt(at(c, away, off)), name))
				end
			end
		end
		local reach
		if mix and mix.reach then
			reach = {}
			for o, v in pairs(mix.reach) do reach[o] = '{\\scriptsize(' .. pct(v) .. ')}' end
		end
		local mk = opts.marks and state.marks or nil
		place(opts.inputs or (opts.labels and true or nil), ins, (flow + 2) % 4, nil, mk and mk.ins)
		place(opts.outputs or ((opts.labels or reach) and true or nil), outs, flow, reach, mk and mk.outs)
	end
	return out
end

-- view=graph: the splitter network on its own, without the positions of the layout.  Inputs
-- stand in a column on the left and outputs on the right; splitters (numbered as numbers=true
-- numbers them on the layout) and the merges where a belt side-loads are placed by the force
-- layout of beltmap-net.lua.  Arcs are curves that leave each node to the right and enter the
-- next from the left, each at its own point, so the two belts into or out of a splitter part;
-- they take the colors of the layout, mix included.
-- The belt colors (bmc*), and with mix the input and piece colors (bmi*, bmp*), as TeX.
local function color_defs(state, w)
	local tr, mix = state.tr, state.mix
	local cols = M.palette(#tr.segs)
	for k = 1, #tr.segs do
		local col = cols[k]
		w(string.format('\\definecolor{bmc%d}{RGB}{%d,%d,%d}', k - 1, col[1], col[2], col[3]))
	end
	if mix then
		for i, col in ipairs(mix.inputs) do w(string.format('\\definecolor{bmi%d}{RGB}{%d,%d,%d}', i - 1, col[1], col[2], col[3])) end
		for p = 1, #mix.pieces do
			local col = mix.rgb[p]
			if col then w(string.format('\\definecolor{bmp%d}{RGB}{%d,%d,%d}', p - 1, col[1], col[2], col[3])) end
		end
	end
end

-- The color of piece p of the network: its mix, else its belt's color.
local function piece_color(state, net, p)
	if not p then return 'bm-idle' end
	return state.mix and state.mix.expr[p] or ('bmc' .. (net.pieces[p].k - 1))
end

function M.graph_tikz(state)
	local net = M.network(state)
	if not net then fail('view=graph: ' .. (state.net_error or 'the belts could not be followed')) end
	local g = NET.graph(net)
	local pos, info = NET.layout(g)
	local tr, mix = state.tr, state.mix
	local out = {}
	local function w(s) out[#out + 1] = s end
	color_defs(state, w)
	-- Layout units are about a centimeter at the default tile of 4.4mm; the graph scales with tile.
	local S = 2.3
	local function xy(p) return string.format('(%s,%s)', num(p[1] * S), num(p[2] * S)) end
	for _, nd in ipairs(g.nodes) do
		w(string.format('\\node[bm g %s] (%s) at %s {%s};', nd.kind, nd.name, xy(pos[nd.name]), nd.label))
	end
	-- The point where each arc leaves and enters: arcs into a node are spread over its height
	-- from top to bottom in the order of their other ends, and so are arcs out of it.
	local into, outof = {}, {}
	for idx, a in ipairs(g.arcs) do
		into[a[2]] = into[a[2]] or {}
		table.insert(into[a[2]], idx)
		outof[a[1]] = outof[a[1]] or {}
		table.insert(outof[a[1]], idx)
	end
	local SPREAD = { splitter = 0.62, input = 0, output = 0, merge = 0 }
	local kind_of = {}
	for _, nd in ipairs(g.nodes) do kind_of[nd.name] = nd.kind end
	local function offsets(list, other)
		table.sort(list, function(i, j)
			local yi, yj = pos[other(g.arcs[i])][2], pos[other(g.arcs[j])][2]
			if yi ~= yj then return yi > yj end
			return i < j
		end)
		local off = {}
		for r, idx in ipairs(list) do
			off[idx] = (#list == 1) and 0 or (0.5 - (r - 1) / (#list - 1))
		end
		return off
	end
	local in_off, out_off = {}, {}
	for name, list in pairs(into) do
		for idx, v in pairs(offsets(list, function(a) return a[1] end)) do in_off[idx] = v * (SPREAD[kind_of[name]] or 0) end
	end
	for name, list in pairs(outof) do
		for idx, v in pairs(offsets(list, function(a) return a[2] end)) do out_off[idx] = v * (SPREAD[kind_of[name]] or 0) end
	end
	w('\\begin{pgfonlayer}{bmarcs}')
	for idx, a in ipairs(g.arcs) do
		local p = a[3]
		local col = 'bm-idle'
		if p then col = mix and mix.expr[p] or ('bmc' .. (net.pieces[p].k - 1)) end
		local from, to = pos[a[1]], pos[a[2]]
		local function anchor(name, side, off)
			if kind_of[name] == 'merge' then return '(' .. name .. ')' end
			if off == 0 then return '(' .. name .. '.' .. side .. ')' end
			return string.format('([yshift=%s\\bmunit]%s.%s)', num(off), name, side)
		end
		local a1, a2 = anchor(a[1], 'east', out_off[idx] or 0), anchor(a[2], 'west', in_off[idx] or 0)
		if info.back[idx] or to[1] - from[1] < 0.3 then
			-- An arc that closes a loop leaves to the right and swings round, below the two
			-- nodes when they sit low and above when they sit high, into its node from the left.
			local low = (from[2] + to[2]) / 2 <= 0
			local y = low and (math.min(from[2], to[2]) - 1.1) or (math.max(from[2], to[2]) + 1.1)
			w(string.format('\\draw[bm g arc={%s}] %s .. controls %s and %s .. %s;', col, a1,
				xy({ from[1] + 1.3, y }), xy({ to[1] - 1.3, y }), a2))
		else
			w(string.format('\\draw[bm g arc={%s}] %s to[out=0, in=180, looseness=0.8] %s;', col, a1, a2))
		end
	end
	w('\\end{pgfonlayer}')
	return out
end

-- view=wires: the canonical wire diagram of beltmap-net.lua's N.wires.  Wire 0 is on top;
-- inputs on the left, outputs on the right, one column per layer of splitters, and each loop
-- wire leaving on the right and coming back round underneath.  Returns nil and the reason
-- when the network has no wire diagram.
-- The wire diagram of a picture, searched once and kept: the alternative text needs it before
-- the picture is drawn.
function M.wires_data(state)
	if state.wires == nil then
		local net = M.network(state)
		local D, why
		if net then D, why = NET.wires(NET.graph(net)) else why = state.net_error or 'the belts could not be followed' end
		state.wires, state.wires_failed = D or false, why
	end
	return state.wires or nil, state.wires_failed
end

function M.wires_tikz(state)
	local D, why = M.wires_data(state)
	if not D then return nil, why end
	local net = M.network(state)
	local opts = state.opts
	local out = {}
	local function w(s) out[#out + 1] = s end
	color_defs(state, w)
	local DX, DY = 2.3, 1.4
	local nl = 0
	for _, l in pairs(D.layer) do nl = math.max(nl, l) end
	local xR = (nl + 1) * DX
	local function Y(l) return -l * DY end
	-- Bars in one layer whose spans overlap step sideways.
	local xbar, by = {}, {}
	for _, b in ipairs(D.bars) do
		by[b[1]] = by[b[1]] or {}
		table.insert(by[b[1]], b)
	end
	for lyr, list in pairs(by) do
		table.sort(list, function(a, b) return a[2] < b[2] or (a[2] == b[2] and a[3] < b[3]) end)
		local slot, used = {}, {}
		for _, b in ipairs(list) do
			local k = 0
			while true do
				local clash = false
				for _, u in ipairs(used) do
					if u[3] == k and not (b[3] < u[1] or b[2] > u[2]) then clash = true end
				end
				if not clash then break end
				k = k + 1
			end
			used[#used + 1] = { b[2], b[3], k }
			slot[b] = k
		end
		local ks = 0
		for _, u in ipairs(used) do ks = math.max(ks, u[3] + 1) end
		for _, b in ipairs(list) do xbar[b[4]] = lyr * DX + (slot[b] - (ks - 1) / 2) * 0.7 end
	end
	local loopline = {}
	for _, id in ipairs(D.loops) do loopline[D.line[id]] = id end
	-- the line an arc runs on: its own token; a loop arc's two ends share one line
	w('\\begin{pgfonlayer}{bmarcs}')
	local lowest = {}
	for _, id in ipairs(D.loops) do lowest[#lowest + 1] = D.line[id] end
	table.sort(lowest, function(a, b) return a > b end)
	local ring = {}
	for k, l in ipairs(lowest) do ring[l] = k end
	local ybot = Y(D.w - 1)
	for _, a in ipairs(D.arcs) do
		local col = piece_color(state, net, a.piece)
		local l = D.line[a.id]
		local y = Y(l)
		local x1 = (D.kind[a[1]] == 'input') and 0 or xbar[a[1]]
		local x2 = (D.kind[a[2]] == 'output') and xR or xbar[a[2]]
		if D.F[a.id] then
			-- leaves its tail to the right end, round underneath, and in from the left end
			local k = ring[l]
			local yb = ybot - 0.9 - (k - 1) * 0.75
			local r = 0.8 + (k - 1) * 0.35
			w(string.format('\\draw[bm w wire={%s}] (%s,%s) -- (%s,%s) .. controls (%s,%s) and (%s,%s) .. (%s,%s) -- (%s,%s) .. controls (%s,%s) and (%s,%s) .. (%s,%s) -- (%s,%s);',
				col, num(x1), num(y), num(xR), num(y), num(xR + 1.4 * r), num(y), num(xR + 1.4 * r), num(yb), num(xR), num(yb),
				num(0), num(yb), num(-1.4 * r), num(yb), num(-1.4 * r), num(y), num(0), num(y), num(x2), num(y)))
		else
			w(string.format('\\draw[bm w wire={%s}] (%s,%s) -- (%s,%s);', col, num(x1), num(y), num(x2), num(y)))
		end
	end
	w('\\end{pgfonlayer}')
	for _, b in ipairs(D.bars) do
		local x = xbar[b[4]]
		w(string.format('\\draw[bm w bar] (%s,%s) -- (%s,%s);', num(x), num(Y(b[2])), num(x), num(Y(b[3]))))
		local label = opts.numbers and b[4]:sub(2) or ''
		w(string.format('\\node[bm w pad] at (%s,%s) {%s};', num(x), num(Y(b[2])), label))
		w(string.format('\\node[bm w pad] at (%s,%s) {};', num(x), num(Y(b[3]))))
	end
	local mk = opts.marks and state.marks or nil
	for _, a in ipairs(D.arcs) do
		local y = Y(D.line[a.id])
		if D.kind[a[1]] == 'input' then
			w(string.format('\\node[bm g input] at (%s,%s) {%s};', num(0), num(y), opts.labels and a[1]:sub(3) or ''))
			local ok = mk and mk.ins[tonumber(a[1]:sub(3))]
			if ok ~= nil then w(string.format('\\pic at (%s,%s) {bm mark=%s};', num(-1.0), num(y), ok and 'ok' or 'bad')) end
		end
		if D.kind[a[2]] == 'output' then
			w(string.format('\\node[bm g output] at (%s,%s) {%s};', num(xR), num(y), opts.labels and a[2]:sub(4) or ''))
			local ok = mk and mk.outs[tonumber(a[2]:sub(4))]
			if ok ~= nil then w(string.format('\\pic at (%s,%s) {bm mark=%s};', num(xR + 1.0), num(y), ok and 'ok' or 'bad')) end
		end
	end
	return out
end

-- A sentence for the alternative text of a tagged PDF.
function M.describe(state)
	local tr = state.tr
	state.opts = state.opts or {}
	local n_split, n_tunnel = #tr.splitters, #tr.tunnels
	local parts = {}
	local D = (state.opts.view == 'wires') and M.wires_data(state)
	if D then
		parts[#parts + 1] = string.format('Wire diagram of a splitter network: %d splitter%s as bars across %d wire%s, %d of them loop%s',
			n_split, n_split == 1 and '' or 's', D.w, D.w == 1 and '' or 's', #D.loops, #D.loops == 1 and '' or 's')
	elseif state.opts.view == 'graph' then
		parts[#parts + 1] = string.format('Splitter graph of a belt layout with %d splitter%s', n_split, n_split == 1 and '' or 's')
	elseif state.L.production then
		parts[#parts + 1] = M.production_describe(state)
	else
		parts[#parts + 1] = string.format('Belt layout of %d by %d tiles with %d splitter%s and %d underground tunnel%s',
			tr.w, tr.h, n_split, n_split == 1 and '' or 's', n_tunnel, n_tunnel == 1 and '' or 's')
	end
	if tr.flow ~= nil then
		local SIDE = { [0] = { 'left', 'right' }, { 'bottom', 'top' }, { 'right', 'left' }, { 'top', 'bottom' } }
		parts[#parts] = parts[#parts] .. string.format('; %d input%s enter on the %s and %d output%s leave on the %s',
			#tr.inputs, #tr.inputs == 1 and '' or 's', SIDE[tr.flow][1], #tr.outputs, #tr.outputs == 1 and '' or 's', SIDE[tr.flow][2])
	end
	local ins, outs, filters = 0, 0, {}
	for _, s in ipairs(tr.splitters) do
		if s.input then ins = ins + 1 end
		if s.output and not s.filter then outs = outs + 1 end
		if s.filter then filters[#filters + 1] = s.filter .. ' to the ' .. (s.output or 'left') end
	end
	local opt = {}
	if ins > 0 then opt[#opt + 1] = ins .. ' with input priority' end
	if outs > 0 then opt[#opt + 1] = outs .. ' with output priority' end
	if #filters > 0 then opt[#opt + 1] = 'filters: ' .. table.concat(filters, ', ') end
	if #opt > 0 then parts[#parts + 1] = 'Splitters ' .. table.concat(opt, '; ') end
	local function plain(s) return (s:gsub('\\%%', ' percent'):gsub('%$', '')) end
	if state.mix and state.bal then
		local how = state.mix.focus and ('Belts are shaded by how much of input ' .. state.mix.focus .. ' they carry') or 'Belts are colored by the inputs they carry'
		parts[#parts + 1] = how .. '; the layout is ' .. plain(state.bal.verdict)
		if state.opts.lanemix then parts[#parts + 1] = 'Each lane is colored on its own; ' .. plain(state.bal.lane_verdict) end
	end
	if state.tp then parts[#parts + 1] = 'Throughput: ' .. plain(state.tp.verdict) end
	if state.blk then parts[#parts + 1] = 'With outputs blocked: ' .. plain(state.blk.verdict) end
	if state.ibal and state.opts.marks then parts[#parts + 1] = 'Input balance: ' .. plain(state.ibal.verdict) end
	if state.lbal then parts[#parts + 1] = 'Lanes: ' .. plain(state.lbal.verdict) end
	if state.full then parts[#parts + 1] = 'At full load: ' .. plain(state.full.verdict) end
	if state.same then parts[#parts + 1] = 'Network: ' .. plain(state.same.verdict):gsub('\\_', '_') end
	if state.diff then
		parts[#parts + 1] = string.format('Compared with another layout: %d tiles added, %d removed, %d changed', state.diff.added, state.diff.removed, state.diff.changed)
	end
	return table.concat(parts, '. ') .. '.'
end

-- A short caption: inputs and outputs, size, splitters, tunnels, and the verdicts computed.
function M.caption(state)
	local tr = state.tr
	local w_, h_ = tr.w, tr.h
	if tr.flow ~= nil then
		if tr.flow % 2 == 0 then w_ = w_ - 2 else h_ = h_ - 2 end
	end
	local net = M.network(state)
	local parts = {}
	if state.L.production and state.opts.view ~= 'graph' and state.opts.view ~= 'wires' then return M.production_caption(state) end
	if net then parts[#parts + 1] = string.format('%d--%d', net.n, net.m) end
	parts[#parts + 1] = string.format('%d$\\times$%d', w_, h_)
	parts[#parts + 1] = string.format('%d splitter%s', #tr.splitters, #tr.splitters == 1 and '' or 's')
	parts[#parts + 1] = string.format('%d tunnel%s', #tr.tunnels, #tr.tunnels == 1 and '' or 's')
	if state.bal and state.bal.balanced ~= nil then parts[#parts + 1] = state.bal.balanced and 'balanced' or 'not balanced' end
	if state.opts.lanemix and state.bal and state.bal.lanes ~= nil then parts[#parts + 1] = state.bal.lanes and 'lanes kept' or 'lanes not kept' end
	if state.tp then
		local t = 'throughput limited'
		if state.tp.ok then t = 'passes max-flow' elseif state.tp.ok == nil then t = 'max-flow undecided' end
		parts[#parts + 1] = t
	end
	if state.blk and state.blk.ok ~= nil then parts[#parts + 1] = state.blk.ok and 'balanced when blocked' or 'unbalanced when blocked' end
	if state.ibal and state.ibal.balanced ~= nil and state.opts.marks then parts[#parts + 1] = state.ibal.balanced and 'input balanced' or 'not input balanced' end
	if state.lbal and state.lbal.balanced ~= nil then parts[#parts + 1] = state.lbal.balanced and 'lane balanced' or 'not lane balanced' end
	if state.full then
		local t = 'full load undecided'
		if state.full.ok then t = 'passes full load' elseif state.full.ok == false then t = 'limited at full load' end
		parts[#parts + 1] = t
	end
	if state.same and state.same.ok ~= nil then parts[#parts + 1] = state.same.ok and 'same network' or 'different network' end
	if state.diff then
		parts[#parts + 1] = string.format('+%d $-$%d $\\sim$%d tiles', state.diff.added, state.diff.removed, state.diff.changed)
	end
	return table.concat(parts, ' \\textperiodcentered\\ ')
end

-- ------------------------------------------------------------------ loading

local function read(path)
	local found = path
	if kpse then
		-- Under texlua without a program name, kpse refuses; the path is then used as given.
		local ok, hit = pcall(function() return kpse.find_file(path, 'tex') or kpse.find_file(path) end)
		found = ok and hit or path
	end
	local f = io.open(found, 'rb')
	if not f then fail('cannot open ' .. path) end
	local s = f:read('a')
	f:close()
	return s
end

-- A layout from the text of a file or string; opts.kind is json, jsonl or blueprint.
function M.layout_from_text(text, kind, opts)
	opts = opts or {}
	text = text:gsub('^\239\187\191', '')
	if kind == 'jsonl' then
		local best, n = nil, 0
		local recs = {}
		for line in text:gmatch('[^\r\n]+') do
			if line:find('%S') then
				local r = json_decode(line)
				if r.status == 'sat' and (opts.pick == nil or r.file == opts.pick) then recs[#recs + 1] = r end
			end
		end
		if #recs == 0 then fail('no record with status "sat"' .. (opts.pick and (' for ' .. opts.pick) or '')) end
		if opts.record then
			best = recs[opts.record + 1]
			if not best then fail('record ' .. opts.record .. ' does not exist; there are ' .. #recs) end
		else
			for _, r in ipairs(recs) do
				if best == nil or r.area < best.area or (r.area == best.area and r.W < best.W) then best = r end
			end
		end
		local L = from_tile_rows(best.tiles)
		L.gap = best.gap
		return L
	end
	local trimmed = text:gsub('^%s+', '')
	if kind == 'json' or (kind == nil and trimmed:sub(1, 1) == '[') then
		local obj = json_decode(text)
		if obj.tiles or obj[1] then
			local L = from_tile_rows(obj.tiles or obj)
			L.gap = obj.gap
			L.inputs, L.outputs, L.tier = obj.inputs, obj.outputs, obj.tier
			return L
		end
		kind = 'blueprint'
	end
	local obj = M.decode_blueprint(text)
	if obj.entities then
		local L = M.entities_layout(obj, opts)
		L.gap = obj.gap
		return L
	end
	if obj.tiles then
		local L = from_tile_rows(obj.tiles)
		L.gap = obj.gap
		L.inputs, L.outputs, L.tier = obj.inputs, obj.outputs, obj.tier
		return L
	end
	local found = blueprints_in(obj)
	if #found == 0 then fail('no blueprint found') end
	local pick = found[1]
	if opts.label then
		pick = nil
		for _, f in ipairs(found) do
			if not pick and f.label:lower():find(opts.label:lower(), 1, true) then pick = f end
		end
		if not pick then fail('no blueprint with a label containing "' .. opts.label .. '"') end
	elseif opts.index then
		pick = found[opts.index + 1]
		if not pick then fail('the book has ' .. #found .. ' blueprints, numbered from 0') end
	end
	return M.blueprint_layout(pick.bp, opts.numbering)
end

function M.layout_from_file(path, opts)
	local kind = path:match('%.jsonl$') and 'jsonl' or (path:match('%.json$') and 'json') or nil
	return M.layout_from_text(read(path), kind, opts)
end

-- Inline glyphs for running text and captions.
local GLYPHS = {
	belt = '> >',
	splitter = 'S^ S^',
	entrance = '> I>',
	exit = 'O> >',
	tunnel = 'I> . O>',
	['input priority'] = 'S^[in=left] S^',
	['output priority'] = 'S^[out=right] S^',
	filter = 'S^[filter=item] S^',
	-- A lone feed from the side turns a belt; a side-load needs a belt behind as well.
	['side-load'] = '. v . \\\\ > > >',
}
local GLYPH_ALT = {
	belt = 'belt', splitter = 'splitter', entrance = 'underground belt entrance', exit = 'underground belt exit',
	tunnel = 'underground belt', ['input priority'] = 'splitter with input priority', ['output priority'] = 'splitter with output priority',
	filter = 'splitter with a filter', ['side-load'] = 'side-loading',
}

-- ------------------------------------------------------------------ the TeX side

-- Where files written during the run belong: -output-directory, as kpathsea reports it, or as
-- given on the command line.  Returns a prefix ending in a slash, or ''.
local function output_prefix()
	local d = os.getenv('TEXMF_OUTPUT_DIRECTORY')
	if not d or d == '' then
		for _, a in ipairs(arg or {}) do
			local v = a:match('^%-%-?output%-directory=(.+)$')
			if v then d = v end
		end
	end
	if not d or d == '' or d == '.' then return '' end
	d = d:gsub('\\', '/')
	if d:sub(-1) ~= '/' then d = d .. '/' end
	return d
end
M.output_prefix = output_prefix

local current
local function topt(name)
	local v = token.get_macro('l__beltmap_' .. name .. '_tl')
	if v == nil then return nil end
	v = v:gsub('^%s+', ''):gsub('%s+$', '')
	if v == '' then return nil end
	return v
end

-- A key that takes a number: a value that is not one is an error, never ignored.
local function number(name, key)
	local v = topt(name)
	if v == nil then return nil end
	local x = tonumber(v)
	if x == nil then fail(key .. '=' .. v .. ': a number is needed') end
	return x
end

local function bool(name)
	local v = topt(name)
	if v == nil then return nil end
	return v == 'true'
end

local function tex_options(L)
	local o = {}
	o.gap = number('gap', 'gap')
	o.tier = topt('tier')
	local trim = topt('trim')
	o.trim = (trim == nil or trim == 'auto') and 'auto' or trim == 'true'
	o.color = topt('color') or 'belt'
	o.flow = topt('flow')
	o.theme = topt('theme')
	o.mix = topt('mix')
	if o.mix == 'none' then o.mix = nil end
	o.lanemix = bool('mixlanes')
	o.focus = number('focus', 'focus')
	o.step = number('step', 'step')
	o.palette = topt('palette')
	o.throughput = bool('throughput')
	o.blocked = bool('blocked')
	o.lane_balance = bool('lanebalance')
	o.full_load = bool('fullload')
	o.same_network = topt('samenetwork')
	M.cache_on = bool('cache') or false
	o.marks = bool('marks')
	o.demand = bool('demand')
	o.numbers = bool('numbers')
	o.compare = topt('compare')
	o.view = topt('view')
	M.icon_opts = { data = topt('factoriodata'), off = (topt('icons') == 'false') }
	o.icons = not M.icon_opts.off
	o.ends, o.heads, o.lanes = bool('ends'), bool('heads'), bool('lanes')
	o.legend, o.notes, o.fluids = bool('legend'), bool('notes'), bool('fluids')
	o.inserters = topt('inserters')
	o.item_colors = M.item_colors_opt(topt('itemcolors'))
	local grid = topt('grid')
	if grid == 'false' or grid == 'none' then
		o.grid = false
	else
		o.grid = true
		o.grid_level = (grid == 'faint' or grid == 'strong') and grid or 'normal'
	end
	o.grid_major = number('gridmajor', 'grid major')
	local rulers = topt('rulers')
	if rulers == 'none' then
		o.rulers = nil
	elseif rulers then
		o.rulers = number('rulers', 'rulers')
	end
	o.dimensions = bool('dimensions')
	o.labels = bool('labels')
	o.open_ends = bool('openends')
	local ins, outs = topt('inputs'), topt('outputs')
	o.inputs = ins and split_list(ins) or (L and L.inputs)
	o.outputs = outs and split_list(outs) or (L and L.outputs)
	if not o.tier and L and L.tier then o.tier = L.tier end
	return o
end

local function load_opts()
	local numbering = topt('factorio')
	return {
		periods = number('periods', 'periods'),
		pick = topt('pick'),
		record = number('record', 'record'),
		index = number('index', 'index'),
		label = topt('label'),
		numbering = numbering == '1.1' and 8 or (numbering == '2.0' and 16 or nil),
	}
end

local function plain(s) return (s:gsub('\\%%', '%%'):gsub('%$', '')) end

-- expect={balanced, unbalanced, lanes, throughput, limited, blocked, blocked-unbalanced, input-balanced,
-- input-unbalanced, lane-balanced, lane-unbalanced, full-load, full-load-limited, same-network,
-- different-network}: stop with an error when the layout is not what the document says it is.
local function check_expect(state, list)
	for _, e in ipairs(list) do
		local ok, why
		if e == 'balanced' or e == 'unbalanced' or e == 'lanes' then
			local b = M.balance(state)
			if not b or b.balanced == nil then
				ok, why = false, b and b.verdict or 'the flow could not be computed'
			elseif e == 'balanced' then
				ok, why = b.balanced, b.verdict
			elseif e == 'unbalanced' then
				ok, why = not b.balanced, b.verdict
			else
				ok, why = b.lanes, b.lane_verdict
			end
		elseif e == 'input-balanced' or e == 'input-unbalanced' then
			local b = M.input_balance(state)
			if not b or b.balanced == nil then
				ok, why = false, b and b.verdict or 'the demand could not be computed'
			else
				ok, why = (e == 'input-balanced') == b.balanced, b.verdict
			end
		elseif e == 'blocked' or e == 'blocked-unbalanced' then
			local b = M.blocked(state)
			if b.ok == nil then
				ok, why = false, b.verdict
			else
				ok, why = (e == 'blocked') == b.ok, b.verdict
			end
		elseif e == 'throughput' or e == 'limited' then
			local t = M.throughput(state)
			if not t then
				ok, why = false, 'the layout has no inputs or no outputs'
			else
				ok, why = (e == 'throughput') == t.ok, t.verdict
			end
		elseif e == 'lane-balanced' or e == 'lane-unbalanced' then
			local b = M.lane_balance(state)
			if not b or b.balanced == nil then
				ok, why = false, b and b.verdict or 'the layout has no inputs or no outputs'
			else
				ok, why = (e == 'lane-balanced') == b.balanced, b.verdict
			end
		elseif e == 'full-load' or e == 'full-load-limited' then
			local b = M.full_load(state)
			if not b or b.ok == nil then
				ok, why = false, b and b.verdict or 'the layout has no inputs or no outputs'
			else
				ok, why = (e == 'full-load') == b.ok, b.verdict
			end
		elseif e == 'same-network' or e == 'different-network' then
			local path = state.opts.same_network
			if not path then fail('expect=' .. e .. ' needs the key same network=file') end
			local b = M.same_network(state, path)
			if not b or b.ok == nil then
				ok, why = false, b and b.verdict or 'the belts could not be followed'
			else
				ok, why = (e == 'same-network') == b.ok, b.verdict
			end
		else
			ok, why = false, 'unknown value (the values are balanced, unbalanced, lanes, throughput, limited, blocked, blocked-unbalanced, input-balanced, input-unbalanced, lane-balanced, lane-unbalanced, full-load, full-load-limited, same-network, different-network)'
		end
		if not ok then tex.error('beltmap: expect=' .. e .. ' fails: ' .. plain(why)) end
	end
end

M.collected = {}

local function finish(getL, alt_override)
	local ok, err = pcall(function()
		local L = getL()
		current = M.prepare(L, tex_options(L))
		local expect = topt('expect')
		if expect then check_expect(current, split_list(expect)) end
		current.alt = alt_override or M.describe(current)
		if L.skipped and #L.skipped > 0 and texio then
			texio.write_nl('log', 'beltmap: left out ' .. #L.skipped .. ' entities of other kinds')
		end
		if current.mix_failed then
			texio.write_nl('term and log', 'beltmap warning: mix is off for this picture: ' .. current.mix_failed)
		end
		if current.bal and current.bal.verdict and texio then
			texio.write_nl('log', 'beltmap: ' .. plain(current.bal.verdict))
			local net = current.net
			for _, out in ipairs(net and net.outputs or {}) do
				local per = NET.belt(net, net.last[out.k])
				local f = {}
				for i = 1, net.n do f[i] = tostring(per[i]) end
				texio.write_nl('log', string.format('beltmap: output %d carries %s', out.index, table.concat(f, ' ')))
			end
		end
		if current.tp and texio then texio.write_nl('log', 'beltmap: ' .. plain(current.tp.verdict)) end
	end)
	if not ok then
		current = nil
		local msg = type(err) == 'table' and err.beltmap or tostring(err)
		tex.error('beltmap: ' .. msg)
	end
	-- The blueprint string of the picture; with blueprint=file or attach also a text file.
	local bpstring, bpfile = '', ''
	if current then
		local okb, res = pcall(function()
			local L = current.L
			local f = topt('factorio')
			local numbering = (f == '1.1' and 8) or (f == '2.0' and 16) or L.numbering or 16
			local obj = M.blueprint_of(L, { numbering = numbering, label = topt('bplabel') })
			local s = M.encode_blueprint(obj)
			local diffs = M.check_blueprint(L, s, numbering)
			if #diffs > 0 and topt('blueprint') then
				texio.write_nl('term and log', 'beltmap warning: the blueprint differs from the picture: ' .. table.concat(diffs, '; '))
			end
			return { s = s, obj = obj }
		end)
		local mode = topt('blueprint')
		if mode and current.L.production then
			texio.write_nl('term and log', 'beltmap warning: the blueprint of a production layout holds only its belts')
		end
		if okb then
			bpstring = res.s
			if mode == 'file' or mode == 'attach' then M.collected[#M.collected + 1] = res.obj end
		elseif mode then
			texio.write_nl('term and log', 'beltmap warning: no blueprint: ' .. (type(res) == 'table' and res.beltmap or tostring(res)))
		end
		if bpstring ~= '' and (mode == 'file' or mode == 'attach') then
			M.bp_count = (M.bp_count or 0) + 1
			bpfile = (tex.jobname or 'beltmap') .. '-blueprint-' .. M.bp_count .. '.txt'
			local fh = io.open(output_prefix() .. bpfile, 'wb')
			if fh then
				fh:write(bpstring, '\n')
				fh:close()
			else
				texio.write_nl('term and log', 'beltmap warning: cannot write ' .. bpfile)
				bpfile = ''
			end
		end
	end
	token.set_macro('beltmapstring', bpstring, 'global')
	token.set_macro('l__beltmap_bpfile_tl', bpfile)
	token.set_macro('l__beltmap_outdir_tl', output_prefix())
	token.set_macro('l__beltmap_auto_alt_tl', current and current.alt or 'Belt layout')
	local verdict = current and ((current.bal and current.bal.verdict) or current.mix_failed) or ''
	token.set_macro('beltmapverdict', verdict, 'global')
	token.set_macro('beltmaplanes', current and current.bal and current.bal.lane_verdict or '', 'global')
	token.set_macro('beltmapthroughput', current and current.tp and current.tp.verdict or '', 'global')
	token.set_macro('beltmapblocked', current and current.blk and current.blk.verdict or '', 'global')
	token.set_macro('beltmapinputs', current and current.ibal and current.ibal.verdict or '', 'global')
	token.set_macro('beltmaplanebalance', current and current.lbal and current.lbal.verdict or '', 'global')
	token.set_macro('beltmapfullload', current and current.full and current.full.verdict or '', 'global')
	token.set_macro('beltmapsame', current and current.same and current.same.verdict or '', 'global')
	local okc, cap = pcall(function() return current and M.caption(current) or '' end)
	token.set_macro('beltmapcaption', okc and cap or '', 'global')
end

function M.from_file(path) finish(function() return M.layout_from_file(path, load_opts()) end) end
function M.from_string(s) finish(function() return M.layout_from_text(s, nil, load_opts()) end) end
function M.from_grid(body) finish(function() return M.grid_layout(body) end) end
function M.from_glyph(kind)
	local g = GLYPHS[kind]
	if not g then
		local names = {}
		for k in pairs(GLYPHS) do names[#names + 1] = k end
		table.sort(names)
		tex.error('beltmap: unknown glyph "' .. kind .. '"; the glyphs are ' .. table.concat(names, ', '))
		g = 'belt'
	end
	finish(function() return M.grid_layout(g) end, GLYPH_ALT[kind] or kind)
end

local function catcodes()
	return luatexbase and luatexbase.registernumber('catcodetable@latex') or nil
end
local function print_lines(lines)
	local ctab = catcodes()
	for _, line in ipairs(lines) do
		if ctab then tex.print(ctab, line) else tex.print(line) end
	end
end

-- The last blueprint string, typeset so that a line may break after any character.
function M.print_string()
	local s = token.get_macro('beltmapstring') or ''
	local ctab = catcodes()
	local body = s:gsub('(.)', '%1\\allowbreak ')
	if ctab then tex.sprint(ctab, body) else tex.sprint(body) end
end

-- \beltmapmatrix: the shares of the last picture, exact when they fit.
function M.print_matrix()
	if not current then return end
	local ok, s = pcall(M.matrix_tex, current)
	if not ok then s = '(no matrix)' end
	local lines = {}
	for line in s:gmatch('[^\n]+') do lines[#lines + 1] = line end
	print_lines(lines)
end

-- \beltanimation: the number of frames of a layout file, into \l__beltmap_frames_tl.
function M.count_frames(path)
	local n = 1
	local ok, err = pcall(function()
		local L = M.layout_from_file(path, load_opts())
		local o = tex_options(L)
		o.step = 0
		local st = M.prepare(L, o)
		n = st.frames and #st.frames or 1
	end)
	if not ok then tex.error('beltmap: ' .. (type(err) == 'table' and err.beltmap or tostring(err))) end
	token.set_macro('l__beltmap_frames_tl', tostring(n))
end

-- \beltgallery: one cell per record with status "sat" of a .jsonl file (pick= keeps one
-- family, limit= the first so many), columns= per row.
function M.gallery(path)
	local recs = {}
	local ok, err = pcall(function()
		local fh = io.open((kpse and kpse.find_file(path, 'tex')) or path, 'rb') or io.open(path, 'rb')
		if not fh then fail('cannot open ' .. path) end
		local pick = topt('pick')
		for line in fh:lines() do
			if line:find('%S') then
				local r = json_decode(line)
				if r.status == 'sat' and (pick == nil or r.file == pick) then recs[#recs + 1] = r end
			end
		end
		fh:close()
	end)
	if not ok then
		tex.error('beltmap: ' .. (type(err) == 'table' and err.beltmap or tostring(err)))
		return
	end
	local limit = number('limit', 'limit') or #recs
	local cols = (tex and tex.count and tex.count['l__beltmap_columns_int']) or 3
	if cols < 1 then cols = 1 end
	local lines = {}
	for i = 1, math.min(limit, #recs) do
		local r = recs[i]
		local name = tostring(r.file or ('record ' .. (i - 1)))
		if r.W and r.H then name = name .. string.format(', %d$\\times$%d', r.W, r.H) end
		if r.area then name = name .. ', area ' .. r.area end
		name = name:gsub('_', '\\_')
		lines[#lines + 1] = string.format('\\BeltmapGalleryCell{%d}{%s}', i - 1, name)
		if i % cols == 0 or i == math.min(limit, #recs) then
			lines[#lines + 1] = '\\par\\medskip\\noindent'
		else
			lines[#lines + 1] = '\\hfill'
		end
	end
	print_lines(lines)
end

-- \beltmapbook: every blueprint written with blueprint=file or attach, as one book, written to
-- <jobname>-book.txt; its string goes to \l__beltmap_bookstring_tl and the file name to
-- \l__beltmap_bookfile_tl (empty when there is nothing to collect).
function M.book(label)
	token.set_macro('l__beltmap_bookfile_tl', '')
	token.set_macro('l__beltmap_bookstring_tl', '')
	if #M.collected == 0 then
		texio.write_nl('term and log', 'beltmap warning: \\beltmapbook: no picture has blueprint=file or blueprint=attach')
		return
	end
	local list, version = {}, 0
	for i, obj in ipairs(M.collected) do
		list[i] = { index = i - 1, blueprint = obj.blueprint }
		version = math.max(version, obj.blueprint.version or 0)
	end
	local book = { blueprint_book = { item = 'blueprint-book', label = label ~= '' and label or 'beltmap', blueprints = list,
		active_index = 0, version = version } }
	local s = M.encode_blueprint(book)
	local name = (tex.jobname or 'beltmap') .. '-book.txt'
	local fh = io.open(output_prefix() .. name, 'wb')
	if fh then
		fh:write(s, '\n')
		fh:close()
		token.set_macro('l__beltmap_bookfile_tl', name)
	end
	token.set_macro('l__beltmap_outdir_tl', output_prefix())
	token.set_macro('l__beltmap_bookstring_tl', s)
	texio.write_nl('log', string.format('beltmap: wrote %s with %d blueprints', name, #list))
end

function M.emit()
	if not current then return end
	print_lines(M.tikz(current))
end

-- ------------------------------------------------------------------ the analysis cache
-- cache=true keeps the results of the exhaustive tests (max-flow, blocked outputs, full load) in
-- <jobname>.beltmap-cache between runs.  An entry is keyed by the layout and the test, and the
-- file by a hash of the code that computes them, so a new version of beltmap starts afresh.  The
-- file is JSON, read as data; one that cannot be read is ignored.

local cache_data, cache_used, cache_dirty, cache_stamp

local function code_stamp()
	if cache_stamp ~= nil then return cache_stamp end
	cache_stamp = false
	local path
	if kpse then
		local ok, hit = pcall(kpse.find_file, 'beltmap-net.lua', 'lua')
		path = ok and hit or nil
	end
	path = path or package.searchpath('beltmap-net', package.path)
	local fh = path and io.open(path, 'rb')
	if fh then
		cache_stamp = md5.sumhexa(fh:read('a'))
		fh:close()
	end
	return cache_stamp
end

-- JSON that keeps floats to the last bit, exact fractions, and infinity.
local function ser(v)
	local t = type(v)
	if t == 'table' then
		if getmetatable(v) == getmetatable(NET.q(1, 2)) then
			return string.format('{"$q":["%d","%d"]}', v.n, v.d)
		end
		if v[1] ~= nil then
			local parts = {}
			for i, x in ipairs(v) do parts[i] = ser(x) end
			return '[' .. table.concat(parts, ',') .. ']'
		end
		local keys, parts = {}, {}
		for k in pairs(v) do keys[#keys + 1] = k end
		table.sort(keys)
		for i, k in ipairs(keys) do parts[i] = json_encode(k) .. ':' .. ser(v[k]) end
		return '{' .. table.concat(parts, ',') .. '}'
	elseif t == 'number' then
		if v == math.huge then return '{"$inf":true}' end
		if math.type(v) == 'integer' then return string.format('%d', v) end
		return string.format('{"$f":"%a"}', v)
	end
	return json_encode(v)
end

local function unser(v)
	if type(v) ~= 'table' then return v end
	if v['$q'] then return NET.q(math.tointeger(tonumber(v['$q'][1])), math.tointeger(tonumber(v['$q'][2]))) end
	if v['$inf'] then return math.huge end
	if v['$f'] then return tonumber(v['$f']) end
	for k, x in pairs(v) do v[k] = unser(x) end
	return v
end
M.cache_ser, M.cache_unser = ser, unser

local function cache_file() return output_prefix() .. (tex and tex.jobname or 'beltmap') .. '.beltmap-cache' end

local function cache_load()
	if cache_data then return end
	cache_data, cache_used = {}, {}
	local stamp = code_stamp()
	local fh = stamp and io.open(cache_file(), 'rb')
	if not fh then return end
	local text = fh:read('a')
	fh:close()
	local ok, obj = pcall(json_decode, text)
	if ok and type(obj) == 'table' and obj.stamp == stamp and type(obj.entries) == 'table' then cache_data = obj.entries end
end

local function layout_key(state)
	local rows = {}
	for _, t in pairs(state.L.cells) do rows[#rows + 1] = t.pos.k .. '=' .. signature(t) end
	table.sort(rows)
	return md5.sumhexa(table.concat(rows, ';') .. '|' .. tostring(state.opts.gap or state.L.gap or 10))
end

-- The result of compute(), from the cache when it is on and holds one.
function M.cached(state, what, compute)
	if not M.cache_on or not code_stamp() then return compute() end
	cache_load()
	local key = md5.sumhexa(what .. '|' .. layout_key(state))
	local hit = cache_data[key]
	if hit ~= nil then
		local ok, value = pcall(unser, hit)
		if ok then
			cache_used[key] = hit
			return value
		end
	end
	local value = compute()
	if value then
		local ok, text = pcall(ser, value)
		if ok then
			local decoded = json_decode(text)
			cache_data[key], cache_used[key], cache_dirty = decoded, decoded, true
		end
	end
	return value
end

-- At the end of the document: keep the entries this run used.
function M.cache_write()
	if not cache_data or not cache_stamp then return end
	local stale = false
	for key in pairs(cache_data) do
		if not cache_used[key] then stale = true end
	end
	if not cache_dirty and not stale then return end
	local parts, keys = {}, {}
	for key in pairs(cache_used) do keys[#keys + 1] = key end
	table.sort(keys)
	for i, key in ipairs(keys) do parts[i] = json_encode(key) .. ':' .. ser(cache_used[key]) end
	local fh = io.open(cache_file(), 'wb')
	if fh then
		fh:write('{"stamp":"', cache_stamp, '","entries":{', table.concat(parts, ','), '}}\n')
		fh:close()
	end
end

-- For the tests: forget everything held in memory.
function M.cache_reset() cache_data, cache_used, cache_dirty = nil, nil, nil end

-- ------------------------------------------------------------------ game icons
-- beltmap ships no game graphics.  With icons on, it reads them from the reader's own copy of
-- Factorio: the data folder given by factorio data=, else $FACTORIO_DATA, else the usual Steam
-- places.  An item's icon file is the one its prototype names (icon = "__mod__/..."), read from
-- the prototype sources of every mod in the data folder; a game icon holds mipmaps side by side,
-- and only the full-size square on the left is shown.  Without a data folder, or for an unknown
-- name, a placeholder with the item's initials is drawn instead, and the log says why.

local ICON_PLACES = {
	'C:/Program Files (x86)/Steam/steamapps/common/Factorio/data',
	'C:/Program Files/Steam/steamapps/common/Factorio/data',
	'C:/Program Files/Factorio/data',
	'~/.steam/steam/steamapps/common/Factorio/data',
	'~/.local/share/Steam/steamapps/common/Factorio/data',
	'~/Library/Application Support/Steam/steamapps/common/Factorio/factorio.app/Contents/data',
	'/Applications/factorio.app/Contents/data',
}

local icon_index, icon_dir, icon_warned = nil, nil, {}

local function is_dir(p)
	return lfs and lfs.attributes(p, 'mode') == 'directory'
end

local icon_given
local function factorio_data()
	local given = M.icon_opts and M.icon_opts.data
	if icon_dir ~= nil and icon_given == given then return icon_dir or nil end
	icon_given, icon_index = given, nil
	local home = os.getenv('HOME') or os.getenv('USERPROFILE') or ''
	local list = {}
	if given then list[#list + 1] = given end
	if os.getenv('FACTORIO_DATA') then list[#list + 1] = os.getenv('FACTORIO_DATA') end
	-- BELTMAP_NO_ICON_SEARCH=1: only the folders named above, for builds that must not depend on
	-- what happens to be installed on the machine
	if (os.getenv('BELTMAP_NO_ICON_SEARCH') or '') == '' then
		for _, p in ipairs(ICON_PLACES) do list[#list + 1] = p end
	end
	for _, p in ipairs(list) do
		p = p:gsub('^~', home):gsub('\\', '/'):gsub('/$', '')
		if is_dir(p .. '/base/graphics/icons') then
			icon_dir = p
			if texio then texio.write_nl('log', 'beltmap: game icons from ' .. p) end
			return p
		end
	end
	icon_dir = false
	return nil
end

-- name -> { mod, path } from the prototype sources: the first icon = "__mod__/..." after each
-- name = "...", item files first.
local function build_index(data)
	local idx = {}
	local files = {}
	local function walk(dir)
		for f in lfs.dir(dir) do
			if f ~= '.' and f ~= '..' then
				local p = dir .. '/' .. f
				if is_dir(p) then walk(p) elseif f:match('%.lua$') then files[#files + 1] = p end
			end
		end
	end
	for mod in lfs.dir(data) do
		if mod ~= '.' and mod ~= '..' and is_dir(data .. '/' .. mod .. '/prototypes') then walk(data .. '/' .. mod .. '/prototypes') end
	end
	table.sort(files, function(a, b)
		local ia, ib = a:match('/item[^/]*%.lua$') and 0 or 1, b:match('/item[^/]*%.lua$') and 0 or 1
		if ia ~= ib then return ia < ib end
		return a < b
	end)
	for _, p in ipairs(files) do
		local fh = io.open(p, 'r')
		if fh then
			local text = fh:read('*a')
			fh:close()
			-- A prototype's text runs to the next name.  The name of an ingredient or a result
			-- ({ name = ..., amount = ... }) does not end it: a recipe may give its icon after them.
			local names = {}
			for pos, nm, after in text:gmatch('()name%s*=%s*"([^"]+)"%s*,?%s*()') do
				if not text:find('^amount', after) then names[#names + 1] = { pos, nm } end
			end
			for i, nm in ipairs(names) do
				if not idx[nm[2]] then
					local stop = names[i + 1] and names[i + 1][1] or #text
					local seg = text:sub(nm[1], stop)
					local mod, path = seg:match('icon%s*=%s*"__([%w%-_]+)__/([^"]+%.png)"')
					-- a technology's picture is not an item's icon
					if mod and not path:find('graphics/technology/', 1, true) then idx[nm[2]] = { mod, path } end
				end
			end
		end
	end
	return idx
end

-- The icon file of an item, or nil and the reason.
function M.icon_file(name)
	local data = factorio_data()
	if not data then return nil, 'no Factorio data folder was found (set factorio data=)' end
	if not icon_index then icon_index = build_index(data) end
	local e = icon_index[name]
	local p
	if e then p = data .. '/' .. e[1] .. '/' .. e[2] end
	if not (p and lfs.attributes(p)) then
		p = data .. '/base/graphics/icons/' .. name .. '.png'
		if not lfs.attributes(p) then return nil, 'no icon for ' .. name end
	end
	return p
end

local function initials(name)
	local s = ''
	for part in name:gmatch('[^%-_ ]+') do s = s .. part:sub(1, 1):upper() end
	return s:sub(1, 3)
end

-- The size of a PNG in big points, as LuaTeX sets it (pixels at the pHYs resolution, else
-- 72 dpi), read from the file itself: or nil when the file is not a PNG.  img.scan is not used
-- for this because LuaTeX crashes, uncatchably, on a file that is not a valid image.
local function png_size(path)
	local f = io.open(path, 'rb')
	if not f then return nil end
	local head = f:read(8)
	if head ~= '\137PNG\r\n\26\n' then f:close() return nil end
	local w, h, xppm, yppm
	while true do
		local len_type = f:read(8)
		if not len_type or #len_type < 8 then break end
		local len = string.unpack('>I4', len_type)
		local typ = len_type:sub(5, 8)
		if typ == 'IHDR' then
			local d = f:read(len)
			if not d or #d < 8 then break end
			w, h = string.unpack('>I4>I4', d)
		elseif typ == 'pHYs' then
			local d = f:read(len)
			if d and #d >= 9 and d:byte(9) == 1 then xppm, yppm = string.unpack('>I4>I4', d) end
		elseif typ == 'IDAT' or typ == 'IEND' then
			break
		else
			f:seek('cur', len)
		end
		f:seek('cur', 4) -- the CRC
	end
	f:close()
	if not (w and h and w > 0 and h > 0) then return nil end
	local function bp(px, ppm) return (ppm and ppm > 0) and (px * 72 / (ppm * 0.0254)) or px end
	return bp(w, xppm), bp(h, yppm)
end
M.png_size = png_size

-- TeX for the icon of item name at the given width: the game's icon, or a placeholder.  With
-- quiet, nil instead of a placeholder and no warning: a picture's filter keeps its plain diamond
-- when the game's icon is not at hand.
function M.icon_tex(name, width, quiet)
	local p, why
	if not (M.icon_opts and M.icon_opts.off) then p, why = M.icon_file(name) else why = 'icons=false' end
	if p then
		local wbp, hbp = png_size(p)
		if wbp then
			-- the leftmost square: a game icon holds its mipmaps side by side
			local vp = string.format('0 0 %.4f %.4f', hbp * math.min(1, wbp / hbp), hbp)
			return string.format('\\BeltmapIconImage{%s}{%s}{%s}', vp, width, p)
		end
		why = 'the icon of ' .. name .. ' is not a PNG file'
	end
	if quiet then return nil end
	if why and why ~= 'icons=false' and not icon_warned[why] and texio then
		icon_warned[why] = true
		texio.write_nl('term and log', 'beltmap warning: ' .. why .. '; drawing a placeholder')
	end
	return string.format('\\BeltmapIconMissing{%s}{%s}', width, initials(name))
end

-- \beltmapicon[width]{name}
function M.icon(name, width)
	M.icon_opts = { data = topt('factoriodata'), off = (topt('icons') == 'false') }
	tex.sprint(M.icon_tex(name, width ~= '' and width or '1.2em'))
end

-- ------------------------------------------------------------------ production layouts: drawing
-- Each item has one color for the whole document (the first item seen takes the first color),
-- so a recipe, the lanes that carry it and the inserters that move it match from picture to
-- picture.  The print theme takes grays.  item colors= sets a color by name.

local ITEM_RGB = { { 0, 114, 178 }, { 213, 94, 0 }, { 0, 158, 115 }, { 204, 121, 167 }, { 230, 159, 0 },
	{ 86, 180, 233 }, { 120, 90, 200 }, { 150, 150, 40 }, { 110, 110, 110 }, { 200, 60, 90 } }
local ITEM_GRAY = { 40, 150, 95, 200, 65, 175, 120, 225, 30, 140 }
-- The fluids of the game and of Space Age keep colors near their colors in the game, so that water
-- is blue in every picture.
local FLUID_RGB = { water = { 40, 120, 210 }, steam = { 150, 162, 188 }, ['crude-oil'] = { 60, 50, 45 },
	['heavy-oil'] = { 180, 70, 20 }, ['light-oil'] = { 230, 160, 20 }, ['petroleum-gas'] = { 130, 60, 140 },
	lubricant = { 80, 160, 60 }, ['sulfuric-acid'] = { 195, 195, 30 }, ['ammoniacal-solution'] = { 20, 80, 170 },
	ammonia = { 40, 40, 190 }, fluorine = { 30, 160, 100 }, ['fluoroketone-cold'] = { 40, 170, 160 },
	['fluoroketone-hot'] = { 150, 160, 60 }, ['holmium-solution'] = { 200, 110, 190 }, electrolyte = { 210, 20, 70 },
	['lithium-brine'] = { 175, 190, 175 }, lava = { 240, 100, 25 }, ['molten-iron'] = { 40, 120, 220 },
	['molten-copper'] = { 225, 130, 40 }, ['thruster-fuel'] = { 230, 150, 50 }, ['thruster-oxidizer'] = { 50, 150, 230 },
	['fusion-plasma'] = { 60, 170, 240 } }
local MODULE_RGB = { speed = { 40, 110, 215 }, productivity = { 220, 80, 40 }, efficiency = { 50, 160, 70 },
	effectivity = { 50, 160, 70 }, quality = { 150, 85, 205 } }
local POLE_KIND = { ['small-electric-pole'] = 'small', ['medium-electric-pole'] = 'medium', ['big-electric-pole'] = 'big', substation = 'substation' }

M.item_slots, M.item_count = {}, 0
function M.reset_items() M.item_slots, M.item_count = {}, 0 end

local function item_slot(name)
	local s = M.item_slots[name]
	if not s then
		M.item_count = M.item_count + 1
		s = M.item_count
		M.item_slots[name] = s
	end
	return s
end

local function lighten(c, f)
	return { math.floor(c[1] + (255 - c[1]) * f + 0.5), math.floor(c[2] + (255 - c[2]) * f + 0.5), math.floor(c[3] + (255 - c[3]) * f + 0.5) }
end

local function item_rgb(s, theme)
	local i, round = (s - 1) % #ITEM_RGB + 1, (s - 1) // #ITEM_RGB
	local c = ITEM_RGB[i]
	if theme == 'print' then c = { ITEM_GRAY[i], ITEM_GRAY[i], ITEM_GRAY[i] } end
	if round > 0 then c = lighten(c, math.min(0.6, 0.3 * round)) end
	return c
end

-- A module's color: its family's, lighter for a lower tier.
local function module_rgb(name, theme)
	local fam = name:match('^(%a+)')
	local c = MODULE_RGB[fam] or { 128, 128, 128 }
	if theme == 'print' then
		local g = ({ speed = 60, productivity = 120, efficiency = 180, effectivity = 180, quality = 220 })[fam] or 150
		c = { g, g, g }
	end
	local tier = tonumber(name:match('(%d+)$')) or 3
	return lighten(c, math.max(0, 3 - tier) * 0.28)
end

-- Text of a name or note for TeX: special characters printed as themselves.
local TEX_SPECIAL = { ['\\'] = '\\textbackslash{}', ['{'] = '\\{', ['}'] = '\\}', ['$'] = '\\$', ['&'] = '\\&',
	['#'] = '\\#', ['%'] = '\\%', ['_'] = '\\_', ['~'] = '\\textasciitilde{}', ['^'] = '\\textasciicircum{}' }
local function tex_text(s)
	return (tostring(s):gsub('[\\{}$&#%%_~^]', TEX_SPECIAL))
end
M.tex_text = tex_text

-- iron-gear-wheel -> iron gear wheel
local function pretty(name)
	return tex_text((name:gsub('[%-_]', ' ')))
end

-- item colors={iron-plate=blue!60, ...}: name -> TeX color.
local function item_colors_opt(s)
	if not s then return nil end
	local out = {}
	for _, kv in ipairs(split_list(s)) do
		local k, v = kv:match('^%s*([^=]-)%s*=%s*(.-)%s*$')
		if k and k ~= '' and v ~= '' then out[k] = v end
	end
	return out
end
M.item_colors_opt = item_colors_opt

-- The tile keys covered by a thing.
local function tiles_of(t)
	local out = {}
	for x = t.x, t.x + t.w - 1 do
		for y = t.y, t.y + t.h - 1 do out[#out + 1] = P(x, y).k end
	end
	return out
end

-- What an inserter without a filter moves, when the layout tells: the recipe of the machine it
-- takes from, or the item of the belt it takes from when that belt's lanes carry one item.
local function inserter_item(L, t, at_tile)
	if t.filters then return t.filters[1] end
	local v = VEC[t.dir]
	local r = t.reach or 1
	local k = P(t.x - r * v[1], t.y - r * v[2]).k
	local src = at_tile[k]
	if src then return src.recipe end
	local ln = L.lanes and L.lanes[k]
	if ln then
		local a, b = ln.left, ln.right
		if a and b and a ~= b then return nil end
		return a or b
	end
	return nil
end

-- The extent of a production layout's picture: the belts' frame and every entity, or the window
-- of a repeating layout; { x0, y0, x1, y1 } in tiles.
local function production_extent(L, tr)
	if L.window then return { L.window[1], L.window[2], L.window[3], L.window[4] } end
	local ext = { 0, 0, tr.w, tr.h }
	for _, t in ipairs(L.things or {}) do
		ext[1], ext[2] = math.min(ext[1], t.x), math.min(ext[2], t.y)
		ext[3], ext[4] = math.max(ext[3], t.x + t.w), math.max(ext[4], t.y + t.h)
	end
	return ext
end

-- The belt tiles of a production layout that cross the edge of the picture ext: key -> { inp =
-- the side items come in across, out = the side they leave across }.  The edges across which a
-- repeating layout goes on are not crossed; nor does an underground belt's tunnel or a splitter's
-- input count, since no belt runs there to draw on.
function M.production_docks(L, ext)
	local skip = {}
	local cut = L.period and L.period.cuts and L.period.cuts[1]
	if cut then
		if cut[2] == cut[4] then skip[1], skip[3] = true, true else skip[0], skip[2] = true, true end
	end
	local function at_edge(p, d)
		if d == 0 then return p.x == ext[3] - 1 elseif d == 2 then return p.x == ext[1]
		elseif d == 1 then return p.y == ext[2] else return p.y == ext[4] - 1 end
	end
	local out = {}
	for k, t in pairs(L.cells) do
		local under = t.type == 'underground_belt'
		local din = t.type == 'belt' and t.input_direction or t.direction
		local dout = out_dir(t)
		local from = din and (din + 2) % 4
		local d = {}
		if dout and not (under and t.is_input) and not skip[dout] and at_edge(t.pos, dout) then d.out = dout end
		if from and t.type ~= 'splitter' and not (under and not t.is_input) and not skip[from] and at_edge(t.pos, from) then d.inp = from end
		if d.out or d.inp then out[k] = d end
	end
	return out
end

-- What M.tikz needs for a production layout: the extent of the picture, the color definitions,
-- and the items and modules for the legend.
function M.production_prep(state)
	local L, tr, opts = state.L, state.tr, state.opts
	local things = L.things or {}
	local ext = production_extent(L, tr)
	local at_tile = {}
	for _, t in ipairs(things) do
		if t.kind == 'machine' or t.kind == 'box' or t.kind == 'building' then
			for _, k in ipairs(tiles_of(t)) do at_tile[k] = t end
		end
	end
	local used, mods = {}, {}
	local function use(name) if name then used[name] = true end end
	local inserter_items = {}
	for _, t in ipairs(things) do
		if t.kind == 'machine' then use(t.recipe) end
		if t.kind == 'inserter' then
			local it = inserter_item(L, t, at_tile)
			inserter_items[t] = it
			use(it)
		end
		for _, m in ipairs(t.modules or {}) do mods[m] = true end
	end
	-- the fluids in the pipes
	if opts.fluids ~= false then
		local piece, keys = M.pipe_network(things)
		for _, k in ipairs(keys) do use(piece[k].fluid) end
	end
	-- the lanes of the belts drawn
	local lanes_on = L.lanes ~= nil and not state.mix
	if L.lanes then
		for k, ln in pairs(L.lanes) do
			if tr.cell[k] then use(ln.left); use(ln.right) end
		end
	end
	local over = opts.item_colors or {}
	local items = {}
	for name in pairs(used) do items[#items + 1] = name end
	-- slots in the order a reader meets them: by name, so a document's colors do not depend on
	-- the order of a table
	table.sort(items)
	local defs, color = {}, {}
	for _, name in ipairs(items) do
		local s = item_slot(name)
		color[name] = 'bmx' .. s
		if over[name] then
			defs[#defs + 1] = string.format('\\colorlet{bmx%d}{%s}', s, over[name])
		elseif FLUID_RGB[name] then
			local c = FLUID_RGB[name]
			if opts.theme == 'print' then
				local g = math.floor(0.3 * c[1] + 0.59 * c[2] + 0.11 * c[3] + 0.5)
				c = { g, g, g }
			end
			defs[#defs + 1] = string.format('\\definecolor{bmx%d}{RGB}{%d,%d,%d}', s, c[1], c[2], c[3])
		else
			local c = item_rgb(s, opts.theme)
			defs[#defs + 1] = string.format('\\definecolor{bmx%d}{RGB}{%d,%d,%d}', s, c[1], c[2], c[3])
		end
	end
	local mlist = {}
	for m in pairs(mods) do mlist[#mlist + 1] = m end
	table.sort(mlist)
	local mcolor = {}
	for i, m in ipairs(mlist) do
		local c = module_rgb(m, opts.theme)
		mcolor[m] = 'bmm' .. (i - 1)
		defs[#defs + 1] = string.format('\\definecolor{bmm%d}{RGB}{%d,%d,%d}', i - 1, c[1], c[2], c[3])
	end
	return { extent = ext, defs = defs, items = items, color = color, modules = mlist, mcolor = mcolor,
		inserter_item = inserter_items, lanes_on = lanes_on }
end

local function rect(x0, y0, x1, y1)
	return string.format('(%s,%s) rectangle (%s,%s)', num(x0), num(-y0), num(x1), num(-y1))
end

-- The mark on a recipe plate or in the legend: the game's icon, or the item's initials.
local function plate_mark(state, name, width)
	if state.opts.icons ~= false and M.icon_opts then
		local icon = M.icon_tex(name, width, true)
		if icon then return icon, true end
	end
	return initials(name), false
end

local function clip_scope(state, w)
	local win = state.L.window
	if not win then return function() end end
	w('\\begin{scope}')
	w(string.format('\\clip %s;', rect(win[1], win[2], win[3], win[4])))
	return function() w('\\end{scope}') end
end

-- A beacon's supply area reaches this many tiles past its edge.
local BEACON_REACH = 3

-- The colors of a beacon's modules (the theme's beacon edge for an empty beacon), and the
-- color of its supply area: its modules' colors blended, or nil for an empty beacon.
local function beacon_colors(t, prod)
	local cols, same = {}, true
	for _, m in ipairs(t.modules or {}) do
		cols[#cols + 1] = prod.mcolor[m]
		same = same and cols[#cols] == cols[1]
	end
	if #cols == 0 then return { 'bm-p-beacon-edge' }, nil end
	if same then return cols, cols[1] end
	local blend = cols[1]
	for k = 2, #cols do blend = string.format('%s!%d!%s', blend, math.floor(100 * (k - 1) / k + 0.5), cols[k]) end
	return cols, blend
end

-- A beacon centered at (cx, cy) in TikZ's coordinates, side tiles wide: an octagon (a square
-- with its corners cut), with a ring of eight pieces, one a side, and a hub of four quarters, in
-- its modules' colors in turn.
local function beacon_tex(w, cx, cy, side, cols)
	local k = side / 3
	local h = side / 2 - 0.1
	local function P(x, y) return string.format('(%s,%s)', num(cx + x), num(cy + y)) end
	local function octagon(r)
		local c = 0.42 * r
		return { { r, -r + c }, { r, r - c }, { r - c, r }, { -r + c, r }, { -r, r - c }, { -r, -r + c }, { -r + c, -r }, { r - c, -r } }
	end
	local body = {}
	for _, q in ipairs(octagon(h)) do body[#body + 1] = P(q[1], q[2]) end
	w(string.format('\\path[bm beacon] %s -- cycle;', table.concat(body, ' -- ')))
	local v = octagon(0.62 * h)
	for j = 1, 8 do
		local a, b = v[j], v[j % 8 + 1]
		local function at(t) return P(a[1] + t * (b[1] - a[1]), a[2] + t * (b[2] - a[2])) end
		w(string.format('\\path[bm beacon ring=%s] %s -- %s;', cols[(j - 1) % #cols + 1], at(0.05), at(0.95)))
	end
	w(string.format('\\path[bm beacon hub] (%s,%s) circle[radius=%s];', num(cx), num(cy), num(0.36 * k)))
	local r = 0.27 * k
	for j = 0, 3 do
		local a = 45 + 90 * j
		w(string.format('\\path[bm beacon light=%s] (%s,%s) -- +(%d:%s) arc[start angle=%d, end angle=%d, radius=%s] -- cycle;',
			cols[j % #cols + 1], num(cx), num(cy), a, num(r), a, a + 90, num(r)))
	end
end
M.beacon_colors = beacon_colors

-- ----------------------------------------------------------------- pipes
-- The pieces of the pipes: a tile each, its sides that join another piece or a machine's fluid
-- connection (arms), the pairs of pipes to ground, and the fluid of each piece, which a whole
-- network takes from any piece that names one.
local MAX_UNDER_PIPE = 10
local function vec_index(dx, dy)
	for i = 0, 3 do if VEC[i][1] == dx and VEC[i][2] == dy then return i end end
end
-- The fluids of each recipe in the game's data, when beltmap finds it: name ->
-- { ins = { fluid, ... }, outs = { fluid, ... } }, in the order of the recipe's ingredients and
-- results.  Recipes made by code in the data files (barrels, recycling) are not among them.
local recipe_tables = {}
local function fluids_of(list)
	local out = {}
	if not list then return out end
	for entry in list:sub(2, -2):gmatch('%b{}') do
		if entry:find('type%s*=%s*"fluid"') then
			local nm = entry:match('name%s*=%s*"([^"]+)"')
			if nm then out[#out + 1] = nm end
		end
	end
	return out
end
local function read_recipes(data)
	local rt = {}
	local files = {}
	local function walk(dir)
		for f in lfs.dir(dir) do
			if f ~= '.' and f ~= '..' then
				local p = dir .. '/' .. f
				if is_dir(p) then walk(p) elseif f:match('%.lua$') and p:find('recipe', #data + 1, true) then files[#files + 1] = p end
			end
		end
	end
	for mod in lfs.dir(data) do
		if mod ~= '.' and mod ~= '..' and is_dir(data .. '/' .. mod .. '/prototypes') then walk(data .. '/' .. mod .. '/prototypes') end
	end
	table.sort(files)
	for _, p in ipairs(files) do
		local fh = io.open(p, 'r')
		if fh then
			local text = fh:read('*a')
			fh:close()
			local starts = {}
			for pos in text:gmatch('()type%s*=%s*"recipe"') do starts[#starts + 1] = pos end
			for i, pos in ipairs(starts) do
				local block = text:sub(pos, (starts[i + 1] or #text + 1) - 1)
				local nm = block:match('name%s*=%s*"([^"]+)"')
				if nm and not rt[nm] then
					rt[nm] = { ins = fluids_of(block:match('ingredients%s*=%s*(%b{})')), outs = fluids_of(block:match('results%s*=%s*(%b{})')) }
				end
			end
		end
	end
	return rt
end
-- A recipe's fluids, or nil when the game's data is not found or does not hold the recipe.
local function recipe_fluids(recipe)
	if not recipe or not lfs then return nil end
	local data = factorio_data()
	if not data then return nil end
	recipe_tables[data] = recipe_tables[data] or read_recipes(data)
	return recipe_tables[data][recipe]
end
M.recipe_fluids = recipe_fluids

-- The pieces of the pipes: a tile each, its sides that join another piece or a fluid connection
-- (arms), the pairs of pipes to ground, and the fluid of each piece.  A network takes its fluid
-- from a piece or a building that names one, else from a fluid box: a box that holds one fluid,
-- or a crafting machine's box filled by its recipe.
local function pipe_network(things)
	local piece, ports, boxfluid = {}, {}, {}
	local function at(x, y) return x .. ',' .. y end
	for i, t in ipairs(things) do
		local f = t.facing or 0
		local d = (1 - f) % 4
		local spec = FLUID[t.name]
		if t.kind == 'pipe' and t.pipe == 'pump' then
			-- the front tile and the back tile, each open at its end
			local cx, cy = t.x + t.w / 2, t.y + t.h / 2
			local v = VEC[d]
			for _, s in ipairs({ 1, -1 }) do
				local x, y = math.floor(cx + s * v[1] * 0.5), math.floor(cy + s * v[2] * 0.5)
				piece[at(x, y)] = { x = x, y = y, t = t, kind = 'pump', open = s == 1 and d or (d + 2) % 4 }
			end
		elseif t.kind == 'pipe' and t.pipe == 'offshore' then
			-- open away from the water, which is ahead of it
			piece[at(t.x, t.y)] = { x = t.x, y = t.y, t = t, kind = 'offshore', open = (d + 2) % 4, source = t.fluid or 'water' }
		elseif t.kind == 'pipe' then
			piece[at(t.x, t.y)] = { x = t.x, y = t.y, t = t, kind = t.pipe, open = t.pipe == 'underground' and d or nil }
		elseif spec and not (spec.closes and t.kind == 'machine' and not t.recipe) then
			-- a crafting machine's boxes take its recipe's fluids, when the game's data tells them;
			-- a machine whose recipe takes no fluid, or that has no recipe, may close them
			local rf = t.recipe and recipe_fluids(t.recipe)
			if not (spec.closes and rf and #rf.ins == 0 and #rf.outs == 0) then
				local nin, nout = 0, 0
				for b, kind in ipairs(spec.boxes) do
					local key = 'box ' .. i .. ' ' .. b
					if kind == 'in' then
						nin = nin + 1
						boxfluid[key] = rf and rf.ins[nin] or false
					elseif kind == 'out' then
						nout = nout + 1
						boxfluid[key] = rf and rf.outs[nout] or false
					else
						boxfluid[key] = kind ~= '' and kind or false
					end
				end
				if t.fluid then
					for b in ipairs(spec.boxes) do boxfluid['box ' .. i .. ' ' .. b] = boxfluid['box ' .. i .. ' ' .. b] or t.fluid end
				end
				local cx, cy = t.x + t.w / 2, t.y + t.h / 2
				for _, p in ipairs(spec.ports) do
					local px, py = p[1], p[2]
					local v = VEC[COMPASS[p[3]]]
					local dx, dy = v[1], v[2]
					for _ = 1, f do px, py, dx, dy = -py, px, -dy, dx end
					local x, y = math.floor(cx + px + dx), math.floor(cy + py + dy)
					local k = at(x, y)
					ports[k] = ports[k] or {}
					ports[k][vec_index(-dx, -dy)] = 'box ' .. i .. ' ' .. p[4]
				end
			end
		end
	end
	-- the arms of each piece; a pipe joins a piece that has an arm toward it, and a fluid connection
	for k, pc in pairs(piece) do
		pc.arms = {}
		if pc.kind == 'pipe' then
			for d = 0, 3 do
				local u = piece[at(pc.x + VEC[d][1], pc.y + VEC[d][2])]
				if (u and (u.kind == 'pipe' or u.open == (d + 2) % 4)) or (ports[k] and ports[k][d]) then pc.arms[#pc.arms + 1] = d end
			end
		else
			pc.arms[1] = pc.open
		end
	end
	-- networks
	local parent = {}
	local function find(k)
		while parent[k] and parent[k] ~= k do k = parent[k] end
		return k
	end
	local function union(a, b)
		local ra, rb = find(a), find(b)
		if ra ~= rb then if ra < rb then parent[rb] = ra else parent[ra] = rb end end
	end
	local keys = {}
	for k in pairs(piece) do keys[#keys + 1] = k; parent[k] = k end
	table.sort(keys)
	for key in pairs(boxfluid) do parent[key] = key end
	for _, k in ipairs(keys) do
		local pc = piece[k]
		for _, d in ipairs(pc.arms) do
			local uk = at(pc.x + VEC[d][1], pc.y + VEC[d][2])
			local u = piece[uk]
			if u then
				for _, e in ipairs(u.arms) do if e == (d + 2) % 4 then union(k, uk) end end
			end
			if ports[k] and ports[k][d] then union(k, ports[k][d]) end
		end
	end
	-- a pump's two tiles, and pairs of pipes to ground: each looks back along its tunnel for the
	-- nearest that faces it, and two that find each other are a pair, so a pipe to ground has at
	-- most one partner
	local pairs_, nearest = {}, {}
	for _, k in ipairs(keys) do
		local pc = piece[k]
		if pc.kind == 'pump' then
			for _, k2 in ipairs(keys) do if k2 ~= k and piece[k2].t == pc.t then union(k, k2) end end
		elseif pc.kind == 'underground' then
			local back = (pc.open + 2) % 4
			for n = 1, MAX_UNDER_PIPE do
				local uk = at(pc.x + VEC[back][1] * n, pc.y + VEC[back][2] * n)
				local u = piece[uk]
				if u and u.kind == 'underground' and u.open == back then
					nearest[k] = uk
					break
				end
			end
		end
	end
	for _, k in ipairs(keys) do
		local uk = nearest[k]
		if uk and nearest[uk] == k and k < uk then
			pairs_[#pairs_ + 1] = { piece[k], piece[uk] }
			union(k, uk)
		end
	end
	-- the fluid of each network: named on a piece first, then a box's
	local fluid = {}
	for _, k in ipairs(keys) do
		local r = find(k)
		if piece[k].t.fluid and not fluid[r] then fluid[r] = piece[k].t.fluid end
	end
	local bkeys = {}
	for key in pairs(boxfluid) do bkeys[#bkeys + 1] = key end
	table.sort(bkeys)
	for _, key in ipairs(bkeys) do
		local r = find(key)
		if boxfluid[key] and not fluid[r] then fluid[r] = boxfluid[key] end
	end
	for _, k in ipairs(keys) do
		local r = find(k)
		if piece[k].source and not fluid[r] then fluid[r] = piece[k].source end
	end
	for _, k in ipairs(keys) do piece[k].fluid = fluid[find(k)] end
	return piece, keys, pairs_
end
M.pipe_network = pipe_network

-- The lines under the ground between pipes to ground: under everything.
local function pipes_under(state, w)
	local _, _, pairs_ = pipe_network(state.L.things or {})
	for _, pr in ipairs(pairs_) do
		w(string.format('\\path[bm pipe under] (%s,%s) -- (%s,%s);', num(pr[1].x + 0.5), num(-(pr[1].y + 0.5)), num(pr[2].x + 0.5), num(-(pr[2].y + 0.5))))
	end
end

-- The pipes: over the machines, so that a flange shows where a pipe meets one.
local function pipes_over(state, prod, w)
	local piece, keys = pipe_network(state.L.things or {})
	if #keys == 0 then return end
	local function P(x, y) return string.format('(%s,%s)', num(x), num(-y)) end
	local segs, by_color, flanges, ends, domes, holes, done = {}, {}, {}, {}, {}, {}, {}
	for _, k in ipairs(keys) do
		local pc = piece[k]
		local cx, cy = pc.x + 0.5, pc.y + 0.5
		local function arm_end(d) return P(cx + VEC[d][1] * 0.5, cy + VEC[d][2] * 0.5) end
		local a = pc.arms
		local seg
		if #a == 0 then
			seg = { P(cx, cy) .. ' -- ' .. P(cx, cy) }
		elseif #a == 2 then
			seg = { arm_end(a[1]) .. ' -- ' .. P(cx, cy) .. ' -- ' .. arm_end(a[2]) }
		else
			seg = {}
			for _, d in ipairs(a) do seg[#seg + 1] = P(cx, cy) .. ' -- ' .. arm_end(d) end
		end
		for _, sg in ipairs(seg) do
			segs[#segs + 1] = sg
			local col = pc.fluid and state.opts.fluids ~= false and prod.color[pc.fluid]
			if col then
				by_color[col] = by_color[col] or {}
				table.insert(by_color[col], sg)
			end
		end
		-- a flange at the end of each arm, once a boundary
		for _, d in ipairs(a) do
			local bx, by = cx + VEC[d][1] * 0.5, cy + VEC[d][2] * 0.5
			local bk = num(bx) .. ',' .. num(by)
			if not done[bk] then
				done[bk] = true
				if VEC[d][1] ~= 0 then
					flanges[#flanges + 1] = rect(bx - 0.06, by - 0.27, bx + 0.06, by + 0.27)
				else
					flanges[#flanges + 1] = rect(bx - 0.27, by - 0.06, bx + 0.27, by + 0.06)
				end
			end
		end
		if pc.kind == 'pipe' and #a <= 1 then ends[#ends + 1] = P(cx, cy) .. ' circle[radius=0.2]' end
		if pc.kind == 'underground' then
			domes[#domes + 1] = P(cx, cy) .. ' circle[radius=0.3]'
			holes[#holes + 1] = P(cx, cy) .. ' circle[radius=0.14]'
		end
	end
	w('\\path[bm pipe edge] ' .. table.concat(segs, ' ') .. ';')
	w('\\path[bm pipe fill] ' .. table.concat(segs, ' ') .. ';')
	local cols = {}
	for c in pairs(by_color) do cols[#cols + 1] = c end
	table.sort(cols)
	for _, c in ipairs(cols) do w(string.format('\\path[bm pipe core=%s] %s;', c, table.concat(by_color[c], ' '))) end
	if #flanges > 0 then w('\\path[bm pipe flange] ' .. table.concat(flanges, ' ') .. ';') end
	if #ends > 0 then w('\\path[bm pipe cap] ' .. table.concat(ends, ' ') .. ';') end
	if #domes > 0 then
		w('\\path[bm pipe cap] ' .. table.concat(domes, ' ') .. ';')
		w('\\path[bm pipe hole] ' .. table.concat(holes, ' ') .. ';')
	end
	-- pumps, drawn facing north and turned
	for _, t in ipairs(state.L.things or {}) do
		if t.kind == 'pipe' and (t.pipe == 'pump' or t.pipe == 'offshore') then
			local f = t.facing or 0
			local bw, bh = t.w, t.h
			if f % 2 == 1 then bw, bh = t.h, t.w end
			w(string.format('\\pic%s at (%s,%s) {bm building={%s}{%s}{%s}};', f ~= 0 and string.format('[rotate=%d]', -90 * f) or '',
				num(t.x + t.w / 2), num(-(t.y + t.h / 2)), t.name, num(bw), num(bh)))
		end
	end
end

-- Beacons, boxes, machines and pipes: under the belts.
function M.production_under(state, prod, w)
	local opts = state.opts
	local close = clip_scope(state, w)
	pipes_under(state, w)
	local ORDER = { beacon = 1, box = 2, machine = 3, building = 3 }
	local list = {}
	for _, t in ipairs(state.L.things or {}) do
		if ORDER[t.kind] then list[#list + 1] = t end
	end
	table.sort(list, function(a, b)
		if ORDER[a.kind] ~= ORDER[b.kind] then return ORDER[a.kind] < ORDER[b.kind] end
		if a.y ~= b.y then return a.y < b.y end
		return a.x < b.x
	end)
	local function modules(t, size, y)
		local m = t.modules
		if not m or #m == 0 then return end
		local gap = 0.08
		local s = math.min(size, (t.w - 0.5 - gap * (#m - 1)) / #m)
		local x = t.x + (t.w - (#m * s + (#m - 1) * gap)) / 2
		for _, name in ipairs(m) do
			w(string.format('\\path[bm module=%s] %s;', prod.mcolor[name], rect(x, y - s / 2, x + s, y + s / 2)))
			x = x + s + gap
		end
	end
	-- each beacon's supply area, in its modules' colors blended, under everything and inside the
	-- layout; where areas overlap the color deepens
	local inner = production_extent(state.L, state.tr)
	local wash = {}
	for _, t in ipairs(list) do
		local blend
		if t.kind == 'beacon' then blend = select(2, beacon_colors(t, prod)) end
		if blend then
			local r = BEACON_REACH
			wash[#wash + 1] = string.format('\\path[bm beacon range=%s] %s;', blend, rect(t.x - r, t.y - r, t.x + t.w + r, t.y + t.h + r))
		end
	end
	if #wash > 0 then
		w('\\begin{scope}')
		w(string.format('\\clip %s;', rect(inner[1], inner[2], inner[3], inner[4])))
		for _, l in ipairs(wash) do w(l) end
		w('\\end{scope}')
	end
	for _, t in ipairs(list) do
		local cx, cy, side = t.x + t.w / 2, t.y + t.h / 2, math.min(t.w, t.h)
		if t.kind == 'beacon' then
			beacon_tex(w, cx, -cy, side, (beacon_colors(t, prod)))
		elseif t.kind == 'box' then
			w(string.format('\\path[bm box] %s;', rect(t.x + 0.1, t.y + 0.1, t.x + t.w - 0.1, t.y + t.h - 0.1)))
			w(string.format('\\node[bm note, align=center] at (%s,%s) {%s};', num(cx), num(-cy), pretty(t.name)))
		else
			-- the building, drawn facing north and turned the way it faces
			local f = t.facing or 0
			local bw, bh = t.w, t.h
			if f % 2 == 1 then bw, bh = t.h, t.w end
			w(string.format('\\pic%s at (%s,%s) {bm building={%s}{%s}{%s}};', f ~= 0 and string.format('[rotate=%d]', -90 * f) or '',
				num(cx), num(-cy), t.name, num(bw), num(bh)))
			if t.recipe then
				local p = math.min(side * 0.42, 1.5)
				local col = prod.color[t.recipe]
				local mark, icon = plate_mark(state, t.recipe, num(p * 0.86) .. '\\bmunit')
				if icon then
					w(string.format('\\path[bm plate={%s!22!bm-p-base}] %s;', col, rect(cx - p / 2, cy - p / 2, cx + p / 2, cy + p / 2)))
					w(string.format('\\node[bm plate icon] at (%s,%s) {%s};', num(cx), num(-cy), mark))
				else
					w(string.format('\\path[bm plate=%s] %s;', col, rect(cx - p / 2, cy - p / 2, cx + p / 2, cy + p / 2)))
					w(string.format('\\node[bm plate text] at (%s,%s) {\\BeltmapInk{%s}{%s}};', num(cx), num(-cy), col, mark))
				end
			end
			modules(t, 0.36, t.y + t.h - 0.42)
		end
		if t.note and opts.notes ~= false then
			-- one node a line (see production_period)
			local i = 0
			for line in (t.note .. '\n'):gmatch('([^\n]*)\n') do
				w(string.format('\\node[bm note, anchor=north] at (%s,%s) {%s};', num(cx), num(-(t.y + 0.2 + 0.46 * i)), tex_text(line)))
				i = i + 1
			end
		end
	end
	pipes_over(state, prod, w)
	close()
end

-- Poles and inserters: over the belts.
function M.production_over(state, prod, w)
	local close = clip_scope(state, w)
	for _, t in ipairs(state.L.things or {}) do
		if t.kind == 'pole' then
			w(string.format('\\pic at (%s,%s) {bm pole=%s};', num(t.x + t.w / 2), num(-(t.y + t.h / 2)), POLE_KIND[t.name] or 'medium'))
		end
	end
	for _, t in ipairs(state.L.things or {}) do
		if t.kind == 'inserter' then
			local o = { DIRNAME[t.dir] }
			local it = prod.inserter_item[t]
			if it then o[#o + 1] = 'item=' .. prod.color[it] end
			if (t.reach or 1) > 1 then o[#o + 1] = 'long' end
			o[#o + 1] = 'tier=' .. (t.tier or 'other')
			w(string.format('\\pic at (%s,%s) {bm inserter={%s}};', num(t.x + 0.5), num(-(t.y + 0.5)), table.concat(o, ', ')))
		end
	end
	close()
end

-- A repeating layout: a dashed line where each period starts, and beside the first period a
-- dimension "repeats every p rows" on the side the layout continues.
function M.production_period(state, w)
	local per = state.L.period
	if not per then return end
	for _, c in ipairs(per.cuts) do
		w(string.format('\\path[bm period] (%s,%s) -- (%s,%s);', num(c[1]), num(-c[2]), num(c[3]), num(-c[4])))
	end
	local s = per.side
	local pad = state.pad or {}
	local gap = 0.7 + ((s[1] > 0 and pad[0]) or (s[1] < 0 and pad[2]) or (s[2] > 0 and pad[3]) or (s[2] < 0 and pad[1]) or 0)
	local function far(c)
		local a, b = { c[1], c[2] }, { c[3], c[4] }
		if a[1] * s[1] + a[2] * s[2] < b[1] * s[1] + b[2] * s[2] then a = b end
		return { a[1] + gap * s[1], a[2] + gap * s[2] }
	end
	local A, B = far(per.cuts[1]), far(per.cuts[2])
	local rows = per.cuts[1][2] == per.cuts[1][4]
	w(string.format('\\draw[bm dim] %s -- %s;', pt(A), pt(B)))
	local mid = { (A[1] + B[1]) / 2 + 0.12 * s[1], (A[2] + B[2]) / 2 + 0.12 * s[2] }
	-- beside a column of periods the words stand on two lines, so that a short period holds them;
	-- one node a line, since \\ in a node breaks inside a tagged table
	if rows then
		local side = (s[1] > 0) and 'west' or 'east'
		w(string.format('\\node[bm dim label, anchor=south %s] at %s {repeats every};', side, pt(mid)))
		w(string.format('\\node[bm dim label, anchor=north %s] at %s {%d rows};', side, pt(mid), per.size))
	else
		w(string.format('\\node[bm dim label, anchor=%s] at %s {repeats every %d columns};', (s[2] > 0) and 'north' or 'south', pt(mid), per.size))
	end
end

-- The legend under the picture: each item with its plate, then each module.
function M.production_legend(state, prod, w)
	if state.opts.legend == false then return end
	local ext = prod.extent
	local parts = {}
	for _, name in ipairs(prod.items) do
		local mark, icon = plate_mark(state, name, '1.1em')
		parts[#parts + 1] = string.format('\\BeltmapLegendItem{%s}{%s}{%s}{%s}', prod.color[name], icon and 'icon' or 'text', mark, pretty(name))
	end
	for _, m in ipairs(prod.modules) do
		parts[#parts + 1] = string.format('\\BeltmapLegendModule{%s}{%s}', prod.mcolor[m], pretty(m))
	end
	-- the kinds of inserter, in every look that shows them by color: the key's look, or the theme's
	if (state.opts.inserters or (state.opts.theme == 'print' and 'arrow' or 'arm')) ~= 'arrow' then
		local seen = {}
		for _, t in ipairs(state.L.things or {}) do
			if t.kind == 'inserter' then seen[t.tier or 'other'] = true end
		end
		for _, k in ipairs(INSERTER_KINDS) do
			if seen[k[1]] then parts[#parts + 1] = string.format('\\BeltmapLegendInserter{bm-i-%s}{%s}', k[1], k[2]) end
		end
	end
	if #parts == 0 then return end
	local below = ext[4] + ((state.opts.dimensions and 1.4) or 0.6)
	local width = math.max(ext[3] - ext[1], 14)
	w(string.format('\\node[bm legend, anchor=north west, text width=%s\\bmunit] at (%s,%s) {%s};', num(width), num(ext[1]), num(-below),
		table.concat(parts, '\\BeltmapLegendSep ')))
end

-- The entities of one period (or of the whole layout), counted by kind, and the recipes made.
local function production_counts(L)
	local n, recipes, order = { machine = 0, beacon = 0, inserter = 0, pole = 0, box = 0, pipe = 0, underground = 0, pump = 0, offshore = 0, building = 0 }, {}, {}
	local built, border = {}, {}
	for _, t in ipairs(L.things or {}) do
		if not t.copy or t.copy == 0 then
			local key = t.kind == 'pipe' and t.pipe or t.kind
			n[key] = n[key] + 1
			if t.kind == 'machine' and t.recipe then
				if not recipes[t.recipe] then order[#order + 1] = t.recipe end
				recipes[t.recipe] = (recipes[t.recipe] or 0) + 1
			end
			if t.kind == 'building' then
				if not built[t.name] then border[#border + 1] = t.name end
				built[t.name] = (built[t.name] or 0) + 1
			end
		end
	end
	table.sort(order)
	table.sort(border)
	n.built, n.border = built, border
	return n, recipes, order
end

local function count(n, one, many)
	return string.format('%d %s', n, n == 1 and one or many)
end

-- The size of one period (or of the layout), whether it repeats down rows (or, turned by flow=,
-- across columns), and a test for a tile of the first period.
local function period_frame(L, tr)
	local per, win = L.period, L.window
	if not per then
		local ext = production_extent(L, tr)
		return ext[3] - ext[1], ext[4] - ext[2], true, function() return true end
	end
	local c1, c2 = per.cuts[1], per.cuts[2]
	local rows = c1[2] == c1[4]
	local a, b
	if rows then a, b = math.min(c1[2], c2[2]), math.max(c1[2], c2[2]) else a, b = math.min(c1[1], c2[1]), math.max(c1[1], c2[1]) end
	local function first(x, y)
		local v = rows and y or x
		return v >= a and v < b
	end
	if rows then return win[3] - win[1], per.size, rows, first end
	return per.size, win[4] - win[2], rows, first
end

function M.production_describe(state)
	local L, tr = state.L, state.tr
	local n, recipes, order = production_counts(L)
	local per = L.period
	local w_, h_, rows, first = period_frame(L, tr)
	local s = string.format('Production layout of %d by %d tiles', w_, h_)
	local list = {}
	if n.machine > 0 then
		local made = {}
		for _, r in ipairs(order) do made[#made + 1] = recipes[r] .. ' ' .. r:gsub('[%-_]', ' ') end
		list[#list + 1] = count(n.machine, 'machine', 'machines') .. (#made > 0 and (' (' .. table.concat(made, ', ') .. ')') or '')
	end
	if n.beacon > 0 then list[#list + 1] = count(n.beacon, 'beacon', 'beacons') end
	if n.inserter > 0 then list[#list + 1] = count(n.inserter, 'inserter', 'inserters') end
	if n.pole > 0 then list[#list + 1] = count(n.pole, 'electric pole', 'electric poles') end
	if n.pipe > 0 then list[#list + 1] = count(n.pipe, 'pipe', 'pipes') end
	if n.underground > 0 then list[#list + 1] = count(n.underground, 'pipe to ground', 'pipes to ground') end
	if n.pump > 0 then list[#list + 1] = count(n.pump, 'pump', 'pumps') end
	if n.offshore > 0 then list[#list + 1] = count(n.offshore, 'offshore pump', 'offshore pumps') end
	if n.building > 0 then
		local each = {}
		for _, b in ipairs(n.border) do each[#each + 1] = n.built[b] .. ' ' .. b:gsub('[%-_]', ' ') .. (n.built[b] > 1 and 's' or '') end
		list[#list + 1] = count(n.building, 'other building', 'other buildings') .. ' (' .. table.concat(each, ', ') .. ')'
	end
	if n.box > 0 then list[#list + 1] = count(n.box, 'other entity', 'other entities') end
	local cells = 0
	for _, t in pairs(L.cells) do
		if first(t.pos.x, t.pos.y) then cells = cells + 1 end
	end
	if cells > 0 then list[#list + 1] = count(cells, 'belt tile', 'belt tiles') end
	if #list > 0 then s = s .. ': ' .. table.concat(list, ', ') end
	if per then
		s = s .. string.format('. It repeats every %d %s; %d periods are drawn', per.size, rows and 'rows' or 'columns', per.count)
	end
	if L.lanes and not state.mix then s = s .. '. Belt lanes are colored by the item they carry' end
	return s
end

function M.production_caption(state)
	local L, tr = state.L, state.tr
	local n, recipes, order = production_counts(L)
	local per = L.period
	local w_, h_, rows = period_frame(L, tr)
	local parts = { string.format('%d$\\times$%d', w_, h_) }
	if n.machine > 0 then parts[#parts + 1] = count(n.machine, 'machine', 'machines') end
	if n.beacon > 0 then parts[#parts + 1] = count(n.beacon, 'beacon', 'beacons') end
	if n.inserter > 0 then parts[#parts + 1] = count(n.inserter, 'inserter', 'inserters') end
	if per then parts[#parts + 1] = string.format('repeats every %d %s', per.size, rows and 'rows' or 'columns') end
	return table.concat(parts, ' \\textperiodcentered\\ ')
end

M.TIERS, M.DIRS, M.GLYPHS = TIERS, DIRS, GLYPHS
return M

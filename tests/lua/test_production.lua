-- Production layouts: machines, beacons, inserters and poles, from layout files and from
-- blueprint strings; lanes by item, repeating layouts, and the pictures.
local T = require('lib')
local bm = T.bm

local function layout(text, opts) return bm.layout_from_text(text, 'json', opts or {}) end

local function things(L, kind)
	local out = {}
	for _, t in ipairs(L.things or {}) do
		if t.kind == kind then out[#out + 1] = t end
	end
	return out
end

local function picture(L, opts)
	bm.reset_items()
	return table.concat(bm.tikz(bm.prepare(L, opts or {})), '\n')
end

local function has(s, needle) return s:find(needle, 1, true) ~= nil end

local function fails(f, pattern)
	local ok, err = pcall(f)
	T.ok(not ok, 'expected an error matching ' .. pattern)
	local msg = type(err) == 'table' and err.beltmap or tostring(err)
	T.ok(msg:find(pattern, 1, true), 'error was: ' .. msg)
end

-- A blueprint string of the given entities, in the format of Factorio 2.0 or 1.1.
local function blueprint(entities, version)
	local v = version or { 2, 0, 28 }
	local packed = (v[1] << 48) | (v[2] << 32) | (v[3] << 16)
	return bm.encode_blueprint({ blueprint = { item = 'blueprint', version = packed, entities = entities } })
end

local function belt_row(x0, x1, y, dir, extra)
	local out = {}
	for x = x0, x1 do
		local e = { name = 'transport-belt', position = { x = x + 0.5, y = y + 0.5 }, direction = dir }
		for k, v in pairs(extra or {}) do e[k] = v end
		out[#out + 1] = e
	end
	return out
end

return {
	{ 'layout file: entities, lanes, filters, modules and notes', function()
		local L = T.example('circuits.json')
		T.ok(L.production, 'a production layout')
		T.eq(L.w, 8)
		T.eq(L.h, 7)
		T.eq(#things(L, 'machine'), 2)
		T.eq(#things(L, 'inserter'), 4)
		T.eq(#things(L, 'pole'), 2)
		local cable, circuit = things(L, 'machine')[1], things(L, 'machine')[2]
		T.eq(cable.recipe, 'copper-cable')
		T.eq(#cable.modules, 2)
		T.eq(circuit.note, '+8%')
		T.eq(circuit.x, 4)
		T.eq(circuit.w, 3)
		local filtered = things(L, 'inserter')[1]
		T.eq(filtered.filters[1], 'copper-plate')
		T.eq(filtered.dir, 3, 'S: items move down')
		T.eq(L.lanes['0,0'].left, 'iron-plate')
		T.eq(L.lanes['0,0'].right, 'copper-plate')
		T.eq(L.lanes['7,6'].right, 'electronic-circuit')
		T.eq(L.lanes['7,6'].left, nil)
	end },
	{ 'layout file: a size keeps the coordinates, and unknown entities', function()
		local L = layout([[{"size": [6, 4], "entities": [
			{"name": "fast-transport-belt", "x": 2, "y": 1, "dir": "E"},
			{"name": "constant-combinator", "x": 4, "y": 1, "size": [1, 1]},
			{"name": "decider-combinator", "x": 0, "y": 0}]}]])
		T.eq(L.w, 6)
		T.eq(L.h, 4)
		T.eq(L.cells['2,1'].tier, 'red')
		local box = things(L, 'box')[1]
		T.eq(box.name, 'constant-combinator')
		T.eq(box.x, 4)
		T.eq(#L.skipped, 1)
		T.eq(L.skipped[1], 'decider-combinator')
	end },
	{ 'layout file: without a size, the layout starts at its top left entity', function()
		local L = layout([[{"entities": [
			{"name": "assembling-machine-1", "x": 10, "y": 20},
			{"name": "inserter", "x": 13, "y": 21, "dir": "W"},
			{"name": "transport-belt", "x": 14, "y": 21, "dir": "N"}]}]])
		T.eq(L.w, 5)
		T.eq(L.h, 3)
		T.eq(things(L, 'machine')[1].x, 0)
		T.eq(things(L, 'inserter')[1].x, 3)
		T.ok(L.cells['4,1'], 'the belt moved with the rest')
	end },
	{ 'layout file: mistakes are reported', function()
		fails(function() layout('{"entities": [{"name": "transport-belt", "x": 0, "y": 0}]}') end, 'needs "dir"')
		fails(function() layout('{"entities": [{"name": "inserter", "x": 0, "y": 0, "dir": "Q"}]}') end, '"dir" is N, E, S or W')
		fails(function() layout('{"entities": [{"name": "inserter", "y": 0, "dir": "N"}]}') end, 'no column "x"')
		fails(function() layout('{"entities": [{"name": "decider-combinator", "x": 0, "y": 0}]}') end, 'no entity beltmap draws')
		fails(function() layout('{"repeat": {"rows": 0}, "entities": [{"name": "beacon", "x": 0, "y": 0}]}') end, '"repeat" is {"rows": p}')
		fails(function() layout('{"entities": [{"name": "underground-belt", "x": 0, "y": 0, "dir": "E", "type": "in"}]}') end, '"type" is input or output')
	end },
	{ 'layout file: a splitter covers two tiles across its direction', function()
		local L = layout([[{"entities": [
			{"name": "splitter", "x": 1, "y": 0, "dir": "E", "output_priority": "left"},
			{"name": "transport-belt", "x": 0, "y": 0, "dir": "E"},
			{"name": "transport-belt", "x": 0, "y": 1, "dir": "E"},
			{"name": "transport-belt", "x": 2, "y": 0, "dir": "E"},
			{"name": "transport-belt", "x": 2, "y": 1, "dir": "E"}]}]])
		local tr = bm.trace(L, 10)
		T.eq(#tr.splitters, 1)
		T.eq(tr.splitters[1].output, 'left')
		T.eq(tr.splitters[1].tiles[1].y, 1, 'the head is the tile whose partner lies to its left')
	end },
	{ 'repeating layout: belts in every period, entities clipped at the window', function()
		local L = layout([[{"repeat": {"rows": 4}, "entities": [
			{"name": "transport-belt", "x": 0, "y": 0, "dir": "S", "left": "coal"},
			{"name": "transport-belt", "x": 0, "y": 1, "dir": "S", "left": "coal"},
			{"name": "transport-belt", "x": 0, "y": 2, "dir": "S", "left": "coal"},
			{"name": "transport-belt", "x": 0, "y": 3, "dir": "S", "left": "coal"},
			{"name": "steel-furnace", "x": 1, "y": 3}]}]], { periods = 3 })
		T.eq(L.h, 12)
		local n = 0
		for _ in pairs(L.cells) do n = n + 1 end
		T.eq(n, 12, 'four belts in each of three periods')
		T.eq(L.lanes['0,11'].left, 'coal')
		local f = things(L, 'machine')
		-- the furnace of rows 3-4 sticks out of each period: the copy above the window shows its
		-- last row, the last copy is cut at the bottom
		T.eq(#f, 4)
		T.eq(f[1].y, -1)
		T.ok(f[1].clip and f[4].clip and not f[2].clip, 'the copies at the edges are clipped')
		T.eq(L.period.size, 4)
		T.eq(#L.period.cuts, 4)
		T.eq(L.window[4], 12)
		local tr = bm.trace(L, 10)
		T.eq(#tr.segs, 1, 'the periods join into one belt')
	end },
	{ 'repeating layout: rows are taken modulo the period', function()
		local L = layout([[{"repeat": {"rows": 3}, "entities": [
			{"name": "transport-belt", "x": 0, "y": 4, "dir": "E"},
			{"name": "beacon", "x": 1, "y": -3}]}]])
		T.ok(L.cells['0,1'] and L.cells['0,4'], 'the belt in row 1 of each period')
		T.eq(L.cells['0,7'], nil)
		local b = things(L, 'beacon')
		T.eq(#b, 2)
		T.eq(b[1].y, 0)
		T.eq(b[2].y, 3)
		fails(function()
			layout('{"repeat": {"rows": 2}, "entities": [{"name": "transport-belt", "x": 0, "y": 0, "dir": "E"}, {"name": "transport-belt", "x": 0, "y": 2, "dir": "E"}]}')
		end, 'two entities on the tile 0,0')
	end },
	{ 'repeating layout: turning it turns the period and the window', function()
		local L = bm.layout_from_file(T.root .. '/examples/smelting.json', { periods = 2 })
		local R = bm.rotate(L, 1)
		T.eq(R.w, L.h)
		T.eq(R.h, L.w)
		T.eq(R.period.cuts[1][1], R.period.cuts[1][3], 'the cuts are columns now')
		local back = bm.rotate(R, 3)
		for i, t in ipairs(L.things) do
			T.eq(back.things[i].x, t.x)
			T.eq(back.things[i].y, t.y)
			T.eq(back.things[i].dir, t.dir)
		end
		for k, ln in pairs(L.lanes) do T.eq(back.lanes[k].left, ln.left) end
		T.eq(back.window[3], L.window[3])
		local s = picture(R)
		T.ok(has(s, 'repeats every 4 columns'), 'the mark names columns')
	end },
	{ 'blueprint 2.0: machines, beacons, inserters and poles', function()
		local ents = belt_row(0, 4, 0, 4)
		ents[#ents + 1] = { name = 'assembling-machine-3', position = { x = 1.5, y = 2.5 }, recipe = 'iron-gear-wheel',
			items = { { id = { name = 'productivity-module-3' }, items = { in_inventory = { { inventory = 4, stack = 0 }, { inventory = 4, stack = 1 } } } },
				{ id = { name = 'coal' }, items = { in_inventory = { { inventory = 1, stack = 0 } } } } } }
		ents[#ents + 1] = { name = 'beacon', position = { x = 6.5, y = 2.5 },
			items = { { id = { name = 'speed-module-3', quality = 'normal' }, items = { in_inventory = { { inventory = 1, stack = 0 }, { inventory = 1, stack = 1 } } } } } }
		-- direction south (8): it picks up south of itself, so items move north
		ents[#ents + 1] = { name = 'fast-inserter', position = { x = 3.5, y = 1.5 }, direction = 8, use_filters = true,
			filters = { { index = 2, name = 'iron-plate', quality = 'normal', comparator = '=' }, { index = 1, name = 'copper-plate' } } }
		ents[#ents + 1] = { name = 'long-handed-inserter', position = { x = 4.5, y = 1.5 }, direction = 0 }
		ents[#ents + 1] = { name = 'bulk-inserter', position = { x = 0.5, y = 1.5 }, direction = 4, filter_mode = 'blacklist',
			use_filters = true, filters = { { index = 1, name = 'coal' } } }
		ents[#ents + 1] = { name = 'substation', position = { x = 9, y = 1 } }
		ents[#ents + 1] = { name = 'medium-electric-pole', position = { x = 5.5, y = 1.5 } }
		ents[#ents + 1] = { name = 'decider-combinator', position = { x = 1.5, y = 6.5 } }
		local L = bm.layout_from_text(blueprint(ents), nil, {})
		T.ok(L.production)
		T.eq(L.numbering, 16)
		local m = things(L, 'machine')[1]
		T.eq(m.recipe, 'iron-gear-wheel')
		T.eq(#m.modules, 2, 'two module slots; the coal is fuel, not a module')
		T.eq(m.x, 0)
		T.eq(m.y, 1)
		T.eq(#things(L, 'beacon')[1].modules, 2)
		local ins = things(L, 'inserter')
		T.eq(ins[1].dir, 1, 'items move north')
		T.eq(ins[1].filters[1], 'copper-plate', 'filters in the order of their index')
		T.eq(ins[2].dir, 3, 'direction north: items move south')
		T.eq(ins[2].reach, 2)
		T.eq(ins[3].dir, 2, 'direction east: items move west')
		T.eq(ins[3].filters, nil, 'a blacklist is not an item to show')
		local poles = things(L, 'pole')
		T.eq(poles[1].w, 2)
		T.eq(poles[1].x, 8)
		T.eq(poles[1].y, 0)
		T.eq(#L.skipped, 1)
	end },
	{ 'blueprint 1.1 and 1.2: module counts, filters, directions', function()
		local ents = belt_row(0, 2, 0, 2)
		ents[#ents + 1] = { name = 'assembling-machine-2', position = { x = 1.5, y = 2.5 }, recipe = 'copper-cable',
			items = { ['speed-module-2'] = 2 } }
		ents[#ents + 1] = { name = 'filter-inserter', position = { x = 0.5, y = 0.5 + 4 }, direction = 4,
			filters = { { index = 1, name = 'copper-plate' } } }
		local L = bm.layout_from_text(blueprint(ents, { 1, 1, 110 }), nil, {})
		T.eq(L.numbering, 8)
		T.eq(#things(L, 'machine')[1].modules, 2)
		local ins = things(L, 'inserter')[1]
		T.eq(ins.dir, 1, 'direction south in 1.1 (4): items move north')
		T.eq(ins.filters[1], 'copper-plate')
		-- 2.0 before its release called itself 1.2 and counted 16 directions
		local L2 = bm.layout_from_text(blueprint(belt_row(0, 2, 0, 4), { 1, 2, 3 }), nil, {})
		T.eq(L2.numbering, 16)
		T.eq(L2.cells['0,0'].output_direction, 0, 'east')
	end },
	{ 'analyses: the other entities change nothing about the belts', function()
		local s = T.read(T.root .. '/examples/f04_11x8.txt')
		local obj = bm.decode_blueprint(s)
		local found = bm.blueprints_in(obj)
		local bp = found[1].bp
		local plain = bm.blueprint_layout(bp)
		local more = {}
		for _, e in ipairs(bp.entities) do more[#more + 1] = e end
		local x0, y0 = math.huge, math.huge
		for _, e in ipairs(bp.entities) do x0, y0 = math.min(x0, e.position.x), math.min(y0, e.position.y) end
		more[#more + 1] = { name = 'assembling-machine-2', position = { x = x0 - 3, y = y0 + 1 }, recipe = 'iron-gear-wheel' }
		-- west, counted as the blueprint counts its directions
		more[#more + 1] = { name = 'inserter', position = { x = x0 - 1, y = y0 }, direction = plain.numbering == 16 and 12 or 6 }
		more[#more + 1] = { name = 'medium-electric-pole', position = { x = x0, y = y0 - 2 } }
		local with = bm.blueprint_layout({ entities = more, version = bp.version })
		T.ok(with.production and not plain.production)
		local a = bm.prepare(plain, { mix = 'blend' })
		local b = bm.prepare(with, { mix = 'blend' })
		T.eq(b.tr.w, a.tr.w)
		T.eq(b.tr.h, a.tr.h)
		T.eq(#b.tr.segs, #a.tr.segs)
		T.eq(b.tr.flow, a.tr.flow)
		T.eq(b.bal.verdict, a.bal.verdict)
		local na, nb = T.net(plain), T.net(with)
		for o = 1, #na.outputs do
			T.eq(table.concat(T.output_shares(nb, o), ' '), table.concat(T.output_shares(na, o), ' '))
		end
	end },
	{ 'picture: machines, inserters, poles, lanes, tunnels and the legend', function()
		local s = picture(T.example('circuits.json'))
		for _, needle in ipairs({ '{bm building={assembling-machine-', '\\BeltmapInk{bmx', '\\path[bm module=bmm',
			'{bm inserter={down, item=bmx', '{bm inserter={right, item=bmx1, tier=fast}}', '{bm pole=medium}',
			'\\path[bm band={bmx', '\\path[bm belt=bm-idle]', '\\BeltmapLegendItem{bmx1}{text}{CC}{copper cable}',
			'\\BeltmapLegendModule{bmm', '{+8\\%}' }) do
			T.ok(has(s, needle), 'missing ' .. needle)
		end
		-- the belts that cross the edge run one tile further, into the entry and exit lines
		T.ok(has(s, '\\path[bm end]'), 'entry and exit lines')
		T.ok(not has(picture(T.example('circuits.json'), { ends = false }), 'bm end'), 'ends=false: none')
		T.ok(not has(s, '\\clip'), 'nothing to clip without a repeat')
		-- the cable assembler hands its cable to the next one: that inserter takes the cable's color
		local L = T.example('circuits.json')
		local st = bm.prepare(L, {})
		local prod = bm.production_prep(st)
		local direct = things(L, 'inserter')[3]
		T.eq(prod.inserter_item[direct], 'copper-cable')
		T.eq(prod.inserter_item[things(L, 'inserter')[4]], 'electronic-circuit')
	end },
	{ 'picture: a repeating layout clips, marks its periods, and the lanes of a tunnel', function()
		local s = picture(bm.layout_from_file(T.root .. '/examples/smelting.json', { periods = 2 }))
		T.ok(has(s, '\\clip (0,0) rectangle (6,-8);'), 'the window')
		T.ok(has(s, '\\path[bm period] (0,-4) -- (6,-4);'), 'a period line')
		T.ok(has(s, '{repeats every};') and has(s, '{4 rows};'), 'the period mark')
		T.ok(has(s, '{bm pole=small}'))
		local t = picture(layout([[{"entities": [
			{"name": "underground-belt", "x": 0, "y": 0, "dir": "E", "type": "input", "left": "coal", "right": "stone"},
			{"name": "underground-belt", "x": 3, "y": 0, "dir": "E", "type": "output"}]}]]))
		T.ok(has(t, '\\path[bm tunnel lane={1}{bmx1}]'), 'the left lane: coal')
		T.ok(has(t, '\\path[bm tunnel lane={-1}{bmx2}]'), 'the right lane: stone')
	end },
	{ 'picture: item colors last the document; item colors= and the print theme', function()
		bm.reset_items()
		local L = T.example('circuits.json')
		local first = table.concat(bm.tikz(bm.prepare(L, {})), '\n')
		local second = table.concat(bm.tikz(bm.prepare(bm.layout_from_file(T.root .. '/examples/smelting.json', {}), {})), '\n')
		T.ok(has(first, '\\definecolor{bmx4}'), 'iron plate is the fourth item met')
		T.ok(has(second, '\\definecolor{bmx4}'), 'and keeps its color in the next picture')
		T.ok(has(second, '\\definecolor{bmx5}') and not has(second, '\\definecolor{bmx1}'), 'coal is new')
		local over = picture(L, { item_colors = bm.item_colors_opt('copper-cable=red!70!black, iron-plate = gray') })
		T.ok(has(over, '\\colorlet{bmx1}{red!70!black}'))
		T.ok(has(over, '\\colorlet{bmx4}{gray}'))
		local print_ = picture(L, { theme = 'print' })
		for r, g, b in print_:gmatch('\\definecolor{bmx%d+}{RGB}{(%d+),(%d+),(%d+)}') do
			T.ok(r == g and g == b, 'grays in the print theme')
		end
		local off = picture(L, { legend = false, notes = false })
		T.ok(not has(off, 'BeltmapLegend') and not has(off, '+8'), 'legend=false, notes=false')
	end },
	{ 'picture: an entity outside the belts widens the frame', function()
		local ents = belt_row(0, 2, 0, 4)
		ents[#ents + 1] = { name = 'beacon', position = { x = 1.5, y = 3.5 } }
		local L = bm.layout_from_text(blueprint(ents), nil, {})
		local s = picture(L, { ends = false })
		T.ok(has(s, '\\path[bm frame] (0,0) rectangle (3,-5);'), s:match('\\path%[bm frame%][^\n]*') or 'no frame')
	end },
	{ 'picture: a beacon is an octagon with its modules in turn, its supply area washed', function()
		local s = picture(layout([[{"entities": [
			{"name": "beacon", "x": 0, "y": 0, "modules": ["speed-module", "efficiency-module"]},
			{"name": "beacon", "x": 3, "y": 0, "modules": ["speed-module", "speed-module"]},
			{"name": "beacon", "x": 6, "y": 0}]}]]))
		local rings = {}
		for c in s:gmatch('\\path%[bm beacon ring=([^%]]+)%]') do rings[#rings + 1] = c end
		T.eq(#rings, 24, 'eight pieces of ring a beacon')
		local a, b = rings[1], rings[2]
		T.ok(a ~= b and rings[3] == a and rings[8] == b, 'speed and efficiency in turn')
		for i = 9, 16 do T.eq(rings[i], a, 'two speed modules') end
		for i = 17, 24 do T.eq(rings[i], 'bm-p-beacon-edge', 'an empty beacon') end
		T.ok(has(s, '\\path[bm beacon range=' .. a .. '!50!' .. b .. ']'), 'the mixed beacon\'s area, its colors blended')
		T.ok(has(s, '\\path[bm beacon range=' .. a .. '] (0,3) rectangle (9,-6);'), 'three tiles around the beacon')
		local _, n = s:gsub('bm beacon range=', '')
		T.eq(n, 2, 'none for the empty beacon')
		T.ok(has(s, '\\clip (0,0) rectangle (9,-3);'), 'the areas stay inside the layout')
	end },
	{ 'picture: belts that cross the edge run into entry and exit lines', function()
		-- a belt west to east across the whole layout, a beacon under it
		local ents = belt_row(0, 2, 0, 4)
		ents[#ents + 1] = { name = 'beacon', position = { x = 1.5, y = 3.5 } }
		local L = bm.layout_from_text(blueprint(ents), nil, {})
		local docks = bm.production_docks(L, { 0, 0, 3, 5 })
		T.eq(docks['0,0'].inp, 2, 'in across the west edge')
		T.eq(docks['2,0'].out, 0, 'out across the east edge')
		T.ok(docks['1,0'] == nil, 'a belt inside crosses nothing')
		local s = picture(L)
		T.ok(has(s, '\\path[bm frame] (-1,0) rectangle (4,-5);'), s:match('\\path%[bm frame%][^\n]*') or 'no frame')
		T.ok(has(s, '\\path[bm end] (-1,0) rectangle (0,-5);'), 'the entry line')
		T.ok(has(s, '\\path[bm end] (3,0) rectangle (4,-5);'), 'the exit line')
		T.ok(has(s, '(-1,-0.5)') and has(s, '(4,-0.5)'), 'the belt runs through both')
		-- the layout itself keeps its size
		T.ok(has(bm.describe(bm.prepare(L, {})), '3 by 5 tiles'))
		-- a repeating layout does not end at the edges it repeats across
		local per = bm.layout_from_file(T.root .. '/examples/smelting.json', { periods = 2 })
		for _, d in pairs(bm.production_docks(per, { per.window[1], per.window[2], per.window[3], per.window[4] })) do
			T.ok(d.inp ~= 1 and d.inp ~= 3 and d.out ~= 1 and d.out ~= 3, 'nothing across a period edge')
		end
	end },
	{ 'machines of other sizes, and the way a machine faces', function()
		local L = layout('{"entities": [{"name": "crusher", "x": 0, "y": 0}, {"name": "recycler", "x": 3, "y": 0, "dir": "E"},' ..
			' {"name": "assembling-machine-2", "x": 0, "y": 5, "dir": "S"}, {"name": "rocket-silo", "x": 8, "y": 0, "recipe": "rocket-part"},' ..
			' {"name": "captive-biter-spawner", "x": 0, "y": 9}, {"name": "biolab", "x": 6, "y": 9}]}')
		local m = things(L, 'machine')
		T.eq(#m, 6, 'all six are machines')
		T.eq(m[1].w .. 'x' .. m[1].h, '2x3', 'a crusher facing north')
		T.eq(m[1].facing, nil)
		T.eq(m[2].w .. 'x' .. m[2].h, '4x2', 'a recycler facing east lies on its side')
		T.eq(m[2].facing, 1)
		T.eq(m[3].facing, 2)
		T.eq(m[5].w .. 'x' .. m[6].h, '5x5')
		local s = picture(L)
		T.ok(has(s, '\\pic at (1,-1.5) {bm building={crusher}{2}{3}};'), 'drawn facing north')
		T.ok(has(s, '\\pic[rotate=-90] at (5,-1) {bm building={recycler}{2}{4}};'), 'drawn facing north and turned')
		T.ok(has(s, '\\pic[rotate=-180] at (1.5,-6.5) {bm building={assembling-machine-2}{3}{3}};'))
		T.ok(has(s, '\\path[bm plate=bmx1] (11.75,-3.75) rectangle (13.25,-5.25);'), 'a plate is at most 1.5 tiles')
		-- turning the layout turns the way each machine faces
		local R = bm.rotate(L, 1)
		local r = things(R, 'machine')
		T.eq(r[1].w .. 'x' .. r[1].h, '3x2')
		T.eq(r[1].facing, 3)
		T.eq(r[2].w .. 'x' .. r[2].h, '2x4')
		T.eq(r[2].facing, nil)
		local back = bm.rotate(R, 3)
		for i, t in ipairs(things(back, 'machine')) do
			T.eq(t.facing, m[i].facing)
			T.eq(t.w .. 'x' .. t.h, m[i].w .. 'x' .. m[i].h)
		end
		-- in a blueprint, from the entity's direction, in 2.0's numbering and 1.1's
		for _, v in ipairs({ { { 2, 0, 28 }, 4 }, { { 1, 1, 110 }, 2 } }) do
			local B = bm.layout_from_text(blueprint({ { entity_number = 1, name = 'recycler', position = { x = 2, y = 1 }, direction = v[2] },
				{ entity_number = 2, name = 'crusher', position = { x = 6, y = 1.5 } } }, v[1]), 'blueprint', {})
			local b = things(B, 'machine')
			T.eq(b[1].w .. 'x' .. b[1].h .. ' at ' .. b[1].x .. ',' .. b[1].y, '4x2 at 0,0', 'version ' .. v[1][1])
			T.eq(b[1].facing, 1)
			T.eq(b[2].w .. 'x' .. b[2].h .. ' at ' .. b[2].x .. ',' .. b[2].y, '2x3 at 5,0')
		end
	end },
	{ 'pipes: pieces, joins, pairs under the ground, and the fluid of a network', function()
		-- a chemical plant with a pipe at each south connection, joined by a line that goes under
		-- the ground to a pump; a pipe beside the plant that meets no connection
		local L = layout([[{"entities": [
			{"name": "chemical-plant", "x": 0, "y": 1},
			{"name": "pipe", "x": 0, "y": 4}, {"name": "pipe", "x": 1, "y": 4}, {"name": "pipe", "x": 2, "y": 4, "fluid": "water"},
			{"name": "pipe-to-ground", "x": 3, "y": 4, "dir": "W"}, {"name": "pipe-to-ground", "x": 7, "y": 4, "dir": "E"},
			{"name": "pump", "x": 8, "y": 4, "dir": "E"},
			{"name": "pipe", "x": 3, "y": 2},
			{"name": "fast-inserter", "x": 1, "y": 0, "dir": "S"}]}]])
		local p = things(L, 'pipe')
		T.eq(#p, 7)
		T.eq(p[4].pipe, 'underground')
		T.eq(p[4].facing, 3, 'open to the west')
		T.eq(p[6].pipe, 'pump')
		T.eq(p[6].w .. 'x' .. p[6].h, '2x1', 'a pump pumping east lies on its side')
		local piece, keys, pairs_ = bm.pipe_network(L.things)
		T.eq(#keys, 8, 'a pump is two pieces')
		local function arms(k) local a = {} for _, d in ipairs(piece[k].arms) do a[#a + 1] = d end table.sort(a) return table.concat(a, ' ') end
		T.eq(arms('0,4'), '0 1', 'east to the next pipe, north into the plant')
		T.eq(arms('1,4'), '0 2', 'no connection of the plant above the middle')
		T.eq(arms('2,4'), '0 1 2', 'into the plant, and east into the pipe to ground')
		T.eq(arms('3,2'), '', 'beside the plant, where it has no connection')
		T.eq(#pairs_, 1, 'one pair under the ground')
		T.eq(piece['9,4'].fluid, 'water', 'the fluid crosses the pair and the pump')
		T.eq(piece['3,2'].fluid, nil)
		local s = picture(L)
		for _, needle in ipairs({ '\\path[bm pipe under] (3.5,-4.5) -- (7.5,-4.5);', '\\path[bm pipe edge] ', '\\path[bm pipe core=bmx',
			'\\path[bm pipe cap] (3.5,-2.5) circle[radius=0.2]', '\\path[bm pipe hole] ', '\\path[bm pipe flange] ',
			'\\pic[rotate=-90] at (9,-4.5) {bm building={pump}{1}{2}};', '{bm inserter={down, tier=fast}}' }) do
			T.ok(has(s, needle), 'missing ' .. needle)
		end
		T.ok(not has(picture(L, { fluids = false }), 'bm pipe core'), 'fluids=false')
		T.ok(has(s, '\\BeltmapLegendInserter{bm-i-fast}{fast inserter}'), 'the kinds of inserter in the legend')
		T.ok(not has(picture(L, { inserters = 'arrow' }), 'BeltmapLegendInserter'), 'not with arrows, which show no kind')
		T.ok(not has(picture(L, { theme = 'print' }), 'BeltmapLegendInserter'), 'nor in print, which draws arrows')
		T.ok(has(picture(L, { theme = 'print', inserters = 'plate' }), 'BeltmapLegendInserter'))
		T.ok(has(bm.describe(bm.prepare(L, {})), '1 machine, 1 inserter, 4 pipes, 2 pipes to ground, 1 pump'), bm.describe(bm.prepare(L, {})))
		-- turned, a pump faces another way, and a plain pipe faces no way
		local R = bm.rotate(L, 1)
		local r = things(R, 'pipe')
		T.eq(r[6].facing, nil, 'pumping north')
		T.eq(r[6].w .. 'x' .. r[6].h, '1x2')
		T.eq(r[1].facing, nil)
		T.eq(#select(3, bm.pipe_network(R.things)), 1, 'still a pair')
		-- a pipe to ground pairs with the nearest that faces it, and only if that one pairs back
		local U = layout('{"entities": [{"name": "pipe-to-ground", "x": 0, "y": 0, "dir": "W", "fluid": "steam"}, {"name": "pipe-to-ground", "x": 3, "y": 0, "dir": "W"},' ..
			' {"name": "pipe-to-ground", "x": 6, "y": 0, "dir": "E"}]}')
		local up, _, upairs = bm.pipe_network(U.things)
		T.eq(#upairs, 1, 'one pair, not two')
		T.eq(upairs[1][1].x + upairs[1][2].x, 9, 'the two at 3 and 6')
		T.eq(up['6,0'].fluid, nil, 'no fluid from the one left alone')
	end },
	{ 'pipes and inserters read from a blueprint', function()
		for _, v in ipairs({ { { 2, 0, 28 }, 4 }, { { 1, 1, 110 }, 2 } }) do
			local B = bm.layout_from_text(blueprint({
				{ entity_number = 1, name = 'pump', position = { x = 1, y = 0.5 }, direction = v[2] },
				{ entity_number = 2, name = 'pipe-to-ground', position = { x = 3.5, y = 0.5 }, direction = 3 * v[2] },
				{ entity_number = 3, name = 'pipe', position = { x = 2.5, y = 0.5 } },
				{ entity_number = 4, name = 'stack-inserter', position = { x = 0.5, y = 2.5 } },
				{ entity_number = 5, name = 'filter-inserter', position = { x = 1.5, y = 2.5 } } }, v[1]), 'blueprint', {})
			local p = things(B, 'pipe')
			T.eq(p[1].w .. 'x' .. p[1].h .. ' at ' .. p[1].x .. ',' .. p[1].y, '2x1 at 0,0', 'version ' .. v[1][1])
			T.eq(p[1].facing, 1)
			T.eq(p[2].facing, 3, 'a pipe to ground open to the west')
			local ins = things(B, 'inserter')
			T.eq(ins[1].tier, v[2] == 2 and 'bulk' or 'stack', '1.1\'s stack inserter is 2.0\'s bulk inserter')
			T.eq(ins[2].tier, 'fast')
			local piece, keys = bm.pipe_network(B.things)
			T.eq(#keys, 4)
		end
	end },
	{ 'other buildings: sizes, the way they face, old names, and the description', function()
		local L = layout([[{"entities": [
			{"name": "boiler", "x": 0, "y": 0, "dir": "E"}, {"name": "steam-engine", "x": 3, "y": 0},
			{"name": "logistic-chest-requester", "x": 7, "y": 0}, {"name": "electric-mining-drill", "x": 8, "y": 0, "modules": ["speed-module"]},
			{"name": "straight-rail", "x": 12, "y": 0, "dir": "E"}]}]])
		local b = things(L, 'building')
		T.eq(#b, 5)
		T.eq(b[1].w .. 'x' .. b[1].h, '2x3', 'a boiler facing east lies on its side')
		T.eq(b[2].w .. 'x' .. b[2].h, '3x5')
		T.eq(b[3].name, 'requester-chest', 'a 1.1 name')
		T.eq(#b[4].modules, 1, 'a drill holds modules')
		local s = picture(L)
		T.ok(has(s, '{bm building={boiler}{3}{2}};'), 'drawn facing north and turned')
		T.ok(has(s, '{bm building={requester-chest}{1}{1}};'))
		T.ok(has(bm.describe(bm.prepare(L, {})), '5 other buildings (1 boiler, 1 electric mining drill, 1 requester chest, 1 steam engine, 1 straight rail)'),
			bm.describe(bm.prepare(L, {})))
		-- in a blueprint, a diagonal rail is left out
		local B = bm.layout_from_text(blueprint({ { entity_number = 1, name = 'straight-rail', position = { x = 1, y = 1 }, direction = 0 },
			{ entity_number = 2, name = 'straight-rail', position = { x = 5, y = 1 }, direction = 2 },
			{ entity_number = 3, name = 'storage-tank', position = { x = 9.5, y = 1.5 }, direction = 4 } }), 'blueprint', {})
		local bb = things(B, 'building')
		T.eq(#bb, 2)
		T.eq(B.skipped[1], 'straight-rail')
		T.eq(bb[2].facing, 1)
	end },
	{ 'fluid boxes: buildings that hold one fluid, a tank it passes through, and machines that close theirs', function()
		local L = layout([[{"entities": [
			{"name": "offshore-pump", "x": 0, "y": 0}, {"name": "pipe", "x": 0, "y": 1}, {"name": "pipe", "x": 0, "y": 2},
			{"name": "boiler", "x": 1, "y": 1}, {"name": "pipe", "x": 2, "y": 0},
			{"name": "pumpjack", "x": 6, "y": 0}, {"name": "pipe", "x": 8, "y": -1}, {"name": "pipe", "x": 9, "y": -1},
			{"name": "storage-tank", "x": 10, "y": -1}, {"name": "pipe", "x": 13, "y": 1},
			{"name": "assembling-machine-2", "x": 15, "y": 0}, {"name": "pipe", "x": 16, "y": -1},
			{"name": "chemical-plant", "x": 19, "y": 0, "recipe": "sulfur"}, {"name": "pipe", "x": 19, "y": -1}]}]])
		local piece = bm.pipe_network(L.things)
		local function at(x, y) return x .. ',' .. (y + 1) end
		T.eq(piece[at(0, 2)].fluid, 'water', 'an offshore pump gives water, into the boiler')
		T.eq(#piece[at(0, 2)].arms, 2, 'into the boiler')
		T.eq(piece[at(2, 0)].fluid, 'steam', 'out of the boiler')
		T.eq(piece[at(8, -1)].fluid, 'crude-oil', 'a pumpjack gives crude oil')
		T.eq(piece[at(13, 1)].fluid, 'crude-oil', 'through the tank, corner to corner')
		T.eq(#piece[at(16, -1)].arms, 0, 'a machine without a recipe closes its fluid boxes')
		T.eq(#piece[at(19, -1)].arms, 1, 'a chemical plant keeps them')
		-- with the game's data, a recipe's fluids fill its machine's boxes, and a recipe without
		-- fluids closes them
		local dir = T.root .. '/tests/tmp/factorio-recipes'
		T.mkdirs(dir .. '/base/prototypes/recipe')
		T.mkdirs(dir .. '/base/graphics/icons')
		T.write(dir .. '/base/prototypes/recipe/recipe.lua', 'data:extend({\n' ..
			'  { type = "recipe", name = "sulfur", ingredients = {{type = "fluid", name = "water", amount = 30}, {type = "fluid", name = "petroleum-gas", amount = 30}},\n' ..
			'    results = {{type = "item", name = "sulfur", amount = 2}} },\n' ..
			'  { type = "recipe", name = "gear", ingredients = {{type = "item", name = "iron-plate", amount = 2}}, results = {{type = "item", name = "gear", amount = 1}} },\n' ..
			'  { type = "recipe", name = "fluid-gear", ingredients = {{type = "item", name = "gear", amount = 1}}, results = {{type = "fluid", name = "lubricant", amount = 10}} },\n})\n')
		bm.icon_opts = { data = dir }
		local rf = bm.recipe_fluids('sulfur')
		T.eq(table.concat(rf.ins, ' '), 'water petroleum-gas')
		T.eq(#rf.outs, 0)
		local M2 = layout([[{"entities": [
			{"name": "chemical-plant", "x": 0, "y": 1, "recipe": "sulfur"}, {"name": "pipe", "x": 0, "y": 0}, {"name": "pipe", "x": 2, "y": 0, "dir": "N"},
			{"name": "assembling-machine-2", "x": 4, "y": 1, "recipe": "gear"}, {"name": "pipe", "x": 5, "y": 0},
			{"name": "assembling-machine-3", "x": 8, "y": 1, "recipe": "fluid-gear"}, {"name": "pipe", "x": 9, "y": 4}]}]])
		local p2 = bm.pipe_network(M2.things)
		T.eq(p2['0,0'].fluid, 'water', 'the first fluid ingredient in the first input')
		T.eq(p2['2,0'].fluid, 'petroleum-gas')
		T.eq(#p2['5,0'].arms, 0, 'a recipe without fluids closes them')
		T.eq(p2['9,4'].fluid, 'lubricant', 'a fluid result in the output')
		bm.icon_opts = nil
	end },
	{ 'describe and caption', function()
		local st = bm.prepare(T.example('circuits.json'), {})
		local d = bm.describe(st)
		T.ok(has(d, 'Production layout of 8 by 7 tiles: 2 machines (1 copper cable, 1 electronic circuit), 4 inserters, 2 electric poles'), d)
		T.ok(has(d, 'colored by the item they carry'), d)
		T.eq(bm.caption(st), '8$\\times$7 \\textperiodcentered\\ 2 machines \\textperiodcentered\\ 4 inserters')
		local rep = bm.prepare(bm.layout_from_file(T.root .. '/examples/smelting.json', { periods = 3 }), {})
		T.ok(has(bm.describe(rep), 'Production layout of 6 by 4 tiles: 2 machines (2 iron plate), 4 inserters, 2 electric poles, 8 belt tiles. It repeats every 4 rows; 3 periods are drawn'), bm.describe(rep))
		T.ok(has(bm.caption(rep), 'repeats every 4 rows'))
	end },
	{ 'a layout of machines alone draws', function()
		local L = layout('{"entities": [{"name": "assembling-machine-1", "x": 0, "y": 0, "recipe": "iron-chest"}, {"name": "inserter", "x": 3, "y": 1, "dir": "E"}]}')
		T.eq(next(L.cells), nil)
		local s = picture(L)
		T.ok(has(s, '{bm inserter={right, item=bmx1, tier=basic}}'), 'the chest maker hands out chests')
		T.ok(has(bm.describe(bm.prepare(L, {})), '1 machine (1 iron chest), 1 inserter'))
	end },
	{ 'names and notes are printed as written', function()
		T.eq(bm.tex_text('50% & #1_a {b} ~^\\'), '50\\% \\& \\#1\\_a \\{b\\} \\textasciitilde{}\\textasciicircum{}\\textbackslash{}')
		local s = picture(layout('{"entities": [{"name": "lab", "x": 0, "y": 0, "note": "a_b\\nc"}]}'))
		T.ok(has(s, 'at (1.5,-0.2) {a\\_b};') and has(s, 'at (1.5,-0.66) {c};'), 'a line break in a note')
	end },
}

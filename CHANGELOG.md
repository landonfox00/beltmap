# Changelog

## 0.7 (2026-12-11)

Added:

- Production layouts: crafting machines with their recipes and modules, beacons, inserters with the way they move items and their filter item, pipes, pipes to ground, pumps, and electric poles, drawn with the belts. They are read from blueprint strings and from a new layout file, a JSON object with a list `"entities"`, which also takes the item on each belt lane, notes on machines, and `"repeat": {"rows": p}` for a layout that repeats downward. A belt that crosses the edge of the layout runs one tile further, into an entry or exit line along that side, as in a belt layout.
- Each crafting machine of the game and of Space Age is drawn after its look in the game, seen from above and turned the way it faces in the blueprint or the layout file (`"dir"`). A crusher or a recycler facing east or west lies on its side.
- Keys `periods` (periods drawn of a repeating layout), `legend`, `notes`, and `item colors`. Each item keeps one color for the whole document.
- `inserters=arrow|claw|plate|arm` and `pipes=steel|brass|outline` set the look of inserters and pipes; each theme picks its own. Every look but `arrow` shows each kind of inserter in its color in the game, and the legend names the kinds.
- Pipes join as in the game: to the pipes beside them, to the open end of a pipe to ground or a pump, and to a machine's fluid connections. A dashed line joins the two pipes to ground of a pair. A layout file names a pipe's fluid (`"fluid"`), which the pieces joined to it take, and its color runs down the middle of the pipes; `fluids=false` leaves it out. The fluids of the game and of Space Age keep colors near their colors in the game.
- Other buildings of the game and of Space Age, drawn from above and turned the way they face: mining drills, the pumpjack and the offshore pump, the boiler, heat exchanger, steam engine and turbine, nuclear reactor, heat pipe, solar panel, accumulator, chests, storage tank, walls, gates, turrets, radar, roboport, lamp, straight rails, train stop, the agricultural and heating towers, and the asteroid collector, cargo bay, thruster, and hub of a space platform. Blueprints from Factorio 1.1 name the logistic chests by their old names; `beltmap` reads those too. Diagonal and curved rails are left out.
- A storage tank, an offshore pump, a pumpjack, a boiler, a heat exchanger, a steam engine, a steam turbine, and a thruster join pipes at their fluid connections, and a network that names no fluid takes one from them: water from an offshore pump, crude oil from a pumpjack, steam from a boiler. When `beltmap` finds the game's data, a crafting machine's recipe fills its fluid connections in order.
- A machine the game closes when its recipe takes no fluid (assembling machine 2 and 3, foundry, electromagnetic plant, cryogenic plant, biochamber) has no fluid connections without a recipe, or, with the game's data, with a recipe that takes no fluid.
- `examples/circuits.json`, `examples/smelting.json`, and `examples/plastic.json`.
- A beacon is drawn as an octagon whose ring and hub take its modules' colors in turn, over its supply area washed in its modules' colors blended. Where supply areas overlap, the color deepens.
- In the TikZ library, the pics `bm inserter`, `bm pole`, and `bm building` (a pump among the buildings), the keys `bm inserters` and `bm pipes`, and the styles `bm machine`, `bm beacon`, `bm beacon ring`, `bm beacon hub`, `bm beacon light`, `bm beacon range`, and `bm tunnel lane`. The `industrial` theme draws machines in steel housings, and the `print` theme draws the buildings in grays.

Fixed:

- A theme named by a macro, such as a `\foreach` variable, reached the Lua side unexpanded, so `print` drew items in color.
- A blueprint whose version reads 1.2 (Factorio 2.0 before its release) or whose directions go past 7 was read with 8 directions. Both now count 16.

## 0.6 (2026-11-23)

Added:

- `full load`: a fluid model of full belts, for every choice of inputs and outputs, with `\beltmapfullload` and `expect=full-load` or `full-load-limited`. Compared with 1392 measurements from Factorio 2.1.24.
- `lane balance`: whether every output's two lanes carry the same of every input lane, with `\beltmaplanebalance` and `expect=lane-balanced` or `lane-unbalanced`.
- `same network=file`: whether two layouts are one network up to renaming, with `\beltmapsame` and `expect=same-network` or `different-network`.
- `cache`: keeps the results of `throughput`, `blocked`, and `full load` between runs.

Fixed:

- A side-load onto an underground belt took both incoming lanes. As measured in the game, an entrance takes only the upstream lane and an exit only the downstream lane.
- A belt fed only by side-loads was counted as an input.
- `throughput` ran for hours on wide layouts. It now tries choices of equal size, which decide all the others, and stops at 20000 choices with an undecided verdict that `expect=throughput` refuses.
- With `-output-directory`, written blueprints and books landed beside the source.
- A key that takes a number ignored anything else (`focus=abc`). It now stops with an error.
- Manual: the claim that input and output balance imply each other now excludes priorities, and the 5-input gray example adds up to 100%.
- Manual: the title is tagged, and data tables declare their header rows.

Changed:

- The manual is reorganized around tasks, with a table of contents and a command reference.

## 0.5.1 (2026-11-21)

CI and tests in the repository. Fixed `\beltmapbook` without `\DocumentMetadata`, `\beltmapmatrix` without `amsmath`, a crash on a corrupt icon file, a placeholder drawn for a filter without an icon, and macros in `compare=` and `factorio data=`.

## 0.5 (2026-11-21)

`mix=strict`, `mix=check`, `marks`, and `demand`.

## 0.4 (2026-11-21)

`blocked`: balance with every set of outputs blocked.

## 0.3 (2026-11-21)

Game icons read from the reader's own copy of Factorio.

## 0.2 (2026-11-21)

`view=wires`: a canonical wire diagram.

## 0.1.1 (2026-11-21)

Manual: gray outputs and equal stripes do not prove balance.

## 0.1 (2026-11-19)

First release.

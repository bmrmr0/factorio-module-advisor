-- Module Swap Advisor
-- Marks crafting machines, mining drills and beacons that would make more items per second if
-- some speed or productivity modules were swapped for other ones: speed for productivity (or the
-- other way round), or for another module of the same kind (speed 3 for an overclock module).
-- Only modules the force has made are suggested (see "modules made"). Output rate is taken as
--   (1 + max(speed, -0.8)) * (1 + clamp(productivity + research, 0, recipe max))
-- which is what the game uses; other effects (power, pollution, quality) are ignored.
-- A machine that its inputs (or a full output) keep from working all the time can't use more
-- speed: its output is capped at what it makes now, plus some headroom (see measure).
-- A beacon gets advice only when every machine it reaches would make more.

local MOD = "module-swap-advisor"
local SPEED, PROD = "speed", "productivity"
local TYPES = {"assembling-machine", "furnace", "rocket-silo", "mining-drill", "lab", "beacon"}
local CRAFTER = {["assembling-machine"] = true, ["furnace"] = true, ["rocket-silo"] = true, ["mining-drill"] = true, ["lab"] = true}
-- machines without a recipe: drills (capacity 1 + speed, wait only for room for their output) and
-- labs (capacity 1 + speed, wait only for science packs)
local NO_RECIPE = {["mining-drill"] = true, ["lab"] = true}
local MIN_SPEED = -0.8
local MADE_REFRESH = 600 -- ticks between two reads of the production statistics
local TO_PROD_COLOR = {r = 0.35, g = 1, b = 0.35}
local TO_SPEED_COLOR = {r = 1, g = 0.7, b = 0.2}
local WARN_COLOR = {r = 1, g = 0.3, b = 0.25}
local RESEARCH_REFRESH = 3600 -- ticks; research bonuses are also refreshed on research events
local USE_WINDOW = 600  -- ticks of crafting behind one measurement of how busy a machine is
local BOTTLENECK = 0.97 -- busier than this: the machine's own speed limits its output
local HEADROOM = 1.1    -- a busy-limited machine keeps 10% more speed than its inputs need
local IDLE = 0.05       -- busy less than this: no advice
local LOOK_EVERY = 120  -- ticks between two looks at what a machine waits for
local OUTPUT_HELD = 0.2 -- share of waiting with a backed-up output from which no swap is advised

---------------------------------------------------------------- settings (cached)

local FAMILIES = require("families")

local cfg = {}
local function read_settings()
  local g = settings.global
  cfg.alt_only = g["msa-alt-mode-only"].value
  cfg.min_gain = g["msa-min-gain"].value / 100
  cfg.pass_seconds = g["msa-pass-seconds"].value
  cfg.pref = {[SPEED] = g["msa-speed-module"].value, [PROD] = g["msa-prod-module"].value}
  cfg.quality_any = g["msa-quality-mode"].value == "any"
  cfg.same_kind = g["msa-same-kind"].value
  cfg.made_only = g["msa-made-only"].value
  cfg.fill_empty = g["msa-fill-empty"].value
  cfg.auto_min_gain = g["msa-auto-min-gain"].value / 100
  cfg.auto_steady = g["msa-auto-steady-seconds"].value
  cfg.auto_cooldown = g["msa-auto-cooldown-seconds"].value
  cfg.exclude = {}
  for _, family in pairs(FAMILIES.list) do cfg.exclude[family] = g["msa-exclude-" .. family].value end
end

---------------------------------------------------------------- caches (rebuilt on load)

local modules        -- name -> {name, category, tier, spoils}; speed/productivity only
local by_category    -- category -> array of module records
local qualities      -- quality names that aren't hidden, lowest level first
local effect_cache   -- name .. "/" .. quality -> {speed, prod}
local machine_cache  -- entity name -> {family, cats, effects}
local candidate_cache -- force index .. "|" .. quality -> modules a swap can put in (see candidates)
local recipe_cache   -- recipe name -> {name, max_prod, energy, cats, effects} or false
-- research bonuses are cached in storage.research (force index -> recipe name -> bonus): they can
-- change without an event, so a cache outside storage could differ between players and desync.
-- candidate_cache only holds what storage.made, settings and prototypes give, and is dropped on
-- every change to them, so it is the same for every player.

local function reset_caches()
  modules, by_category, qualities = nil, nil, nil
  effect_cache, machine_cache, candidate_cache, recipe_cache = {}, {}, {}, {}
end
reset_caches()

local function catalogue()
  if modules then return modules end
  modules, by_category = {}, {[SPEED] = {}, [PROD] = {}}
  for name, item in pairs(prototypes.get_item_filtered{{filter = "type", type = "module"}}) do
    local list = by_category[item.category]
    if list and not item.hidden then
      local record = {name = name, category = item.category, tier = item.tier, spoils = (item.get_spoil_ticks() or 0) > 0}
      modules[name] = record
      table.insert(list, record)
    end
  end
  qualities = {}
  for name, quality in pairs(prototypes.quality) do
    if not quality.hidden then table.insert(qualities, {name = name, level = quality.level}) end
  end
  table.sort(qualities, function(a, b) return a.level < b.level end)
  for i, quality in pairs(qualities) do qualities[i] = quality.name end
  return modules
end

local function effects_of(name, quality)
  local key = name .. "/" .. quality
  local cached = effect_cache[key]
  if not cached then
    local effects = prototypes.item[name].get_module_effects(quality) or {}
    cached = {effects.speed or 0, effects.productivity or 0}
    effect_cache[key] = cached
  end
  return cached[1], cached[2]
end

local function family_of(proto)
  if proto.type == "mining-drill" then return "mining-drill" end
  if proto.type == "lab" then return "lab" end
  if proto.type == "beacon" then return "beacon" end
  local categories = {}
  for category in pairs(proto.crafting_categories or {}) do
    categories[(category:gsub("__.*$", ""):gsub("%-%d+$", ""))] = true
  end
  for _, rule in pairs(FAMILIES.order) do
    if categories[rule[1]] then return rule[2] end
  end
  return "other"
end

local function machine_info(entity)
  local info = machine_cache[entity.name]
  if not info then
    local proto = entity.prototype
    info = {
      family = family_of(proto),
      cats = proto.allowed_module_categories,
      effects = proto.allowed_effects,
    }
    machine_cache[entity.name] = info
  end
  return info
end

local function recipe_info(name)
  local info = recipe_cache[name]
  if info == nil then
    local proto = prototypes.recipe[name]
    -- productivity adds nothing when every product is ignored by it (an item recycled into itself,
    -- module calibration)
    local no_gain = proto ~= nil and #proto.products > 0
    for _, product in pairs(proto and proto.products or {}) do
      if (product.ignored_by_productivity or 0) < (product.amount or product.amount_max or 0) then
        no_gain = false
        break
      end
    end
    info = proto and {
      name = name,
      max_prod = proto.maximum_productivity or math.huge,
      energy = proto.energy,
      cats = proto.allowed_module_categories,
      effects = proto.allowed_effects,
      no_prod_gain = no_gain,
    } or false
    recipe_cache[name] = info
  end
  return info or nil
end

local MINING = {} -- key for the mining drill bonus
local function research_bonus(entity, recipe_name)
  local index = entity.force_index
  local cache = storage.research
  if not cache then
    cache = {}
    storage.research = cache
  end
  local per_force = cache[index]
  if not per_force then
    per_force = {}
    cache[index] = per_force
  end
  local lab = not recipe_name and entity.type == "lab"
  local key = recipe_name or (lab and "\0lab" or MINING)
  local bonus = per_force[key]
  if bonus == nil then
    local force = entity.force
    if recipe_name then
      local recipe = force.recipes[recipe_name]
      bonus = recipe and recipe.productivity_bonus or 0
    elseif lab then
      bonus = force.laboratory_productivity_bonus
    else
      bonus = force.mining_drill_productivity_bonus
    end
    per_force[key] = bonus
  end
  return bonus
end

--- whether a module of `record`'s kind can go in `machine` (a machine or beacon) on `recipe`
local function allowed(record, machine, recipe)
  local category = record.category
  if machine.cats and not machine.cats[category] then return false end
  if machine.effects and not machine.effects[category] then return false end
  if recipe then
    if recipe.cats and not recipe.cats[category] then return false end
    if recipe.effects and not recipe.effects[category] then return false end
  end
  return true
end

--- whether `effect` (speed or productivity) works on `machine` making `recipe`. The game lists
--- beacon productivity in entity.effects even for a recipe that doesn't allow it, but doesn't apply it.
local function effect_works(effect, machine, recipe)
  if machine.effects and not machine.effects[effect] then return false end
  if recipe and recipe.effects and not recipe.effects[effect] then return false end
  if recipe and effect == PROD and recipe.no_prod_gain then return false end
  return true
end

---------------------------------------------------------------- modules made
-- storage.made: force index -> module name -> quality name -> true. A module counts as made once
-- the force's production statistics (any surface, any way of making it) show it, or once it is
-- seen in a module slot. The statistics keep all-time totals, so a save that had the mod added
-- later gets everything it made before. Only modules made are suggested (setting msa-made-only).

local function made_of(index)
  local made = storage.made
  if not made then
    made = {}
    storage.made = made
  end
  local mine = made[index]
  if not mine then
    mine = {}
    made[index] = mine
  end
  return mine
end

--- remembers a module of `quality` as made by force `index`; true if it is new
local function note_made(index, name, quality)
  catalogue()
  if not modules[name] then return false end
  local mine = made_of(index)
  local per_quality = mine[name]
  if not per_quality then
    per_quality = {}
    mine[name] = per_quality
  end
  if per_quality[quality] then return false end
  per_quality[quality] = true
  candidate_cache = {}
  return true
end

--- reads the force's production statistics for modules not known as made yet; true if any is new
local function refresh_made(force)
  catalogue()
  local stats = {}
  for _, surface in pairs(game.surfaces) do table.insert(stats, force.get_item_production_statistics(surface)) end
  local mine, changed = made_of(force.index), false
  for name in pairs(modules) do
    for _, quality in pairs(qualities) do
      if not (mine[name] and mine[name][quality]) then
        for _, statistics in pairs(stats) do
          if statistics.get_input_count{name = name, quality = quality} > 0 then
            if note_made(force.index, name, quality) then changed = true end
            break
          end
        end
      end
    end
  end
  return changed
end

local function refresh_all_made()
  for _, force in pairs(game.forces) do
    if #force.players > 0 or force.name == "player" then refresh_made(force) end
  end
end

--- whether `force` has the module (or, with msa-made-only off, can make it)
local function available(force, name, quality)
  local mine = storage.made and storage.made[force.index]
  if mine and mine[name] and mine[name][quality] then return true end
  if cfg.made_only then return false end
  local recipe = force.recipes[name]
  return recipe ~= nil and recipe.enabled and force.is_quality_unlocked(quality)
end

--- the modules a swap can put in place of a module of `quality`: {record, quality, speed, prod}...
--- Same quality only, unless msa-quality-mode is "any". A module named in the preference settings
--- is the only one of its kind (and counts as available at the same quality); modules that spoil
--- are left out otherwise.
local function candidates(force, quality)
  local key = force.index .. "|" .. quality
  local list = candidate_cache[key]
  if list then return list end
  catalogue()
  list = {}
  for _, category in pairs({SPEED, PROD}) do
    local pref = modules[cfg.pref[category]]
    if pref and pref.category ~= category then pref = nil end
    for _, record in pairs(by_category[category]) do
      if (pref and record == pref) or (not pref and not record.spoils) then
        for _, q in pairs(cfg.quality_any and qualities or {quality}) do
          if (pref and q == quality) or available(force, record.name, q) then
            local speed, prod = effects_of(record.name, q)
            table.insert(list, {record = record, quality = q, speed = speed, prod = prod})
          end
        end
      end
    end
  end
  -- a lower tier is only worth suggesting when it costs less productivity than every higher tier of
  -- its kind, at its quality or better (speed module 3 next to overclocks); productivity module 1
  -- or speed module 1 next to their tier 3 never is
  local level = prototypes.quality
  local kept = {}
  for _, a in pairs(list) do
    local outclassed = false
    for _, b in pairs(list) do
      if b.record.category == a.record.category and b.record.tier > a.record.tier
          and level[b.quality].level >= level[a.quality].level and b.prod >= a.prod - 1e-9 then
        outclassed = true
        break
      end
    end
    if not outclassed then table.insert(kept, a) end
  end
  list = kept
  candidate_cache[key] = list
  return list
end

---------------------------------------------------------------- analysis

local function recipe_name_of(entity)
  local recipe = entity.get_recipe()
  if recipe then return recipe.name end
  if entity.type == "furnace" then
    local previous = entity.previous_recipe
    local name = previous and previous.name
    if type(name) ~= "string" and name then name = name.name end
    return name
  end
  return nil
end

--- productivity a crafting machine gets on `recipe` (modules, beacons, base effect, research), capped.
--- Module and beacon productivity only count when the machine and the recipe allow productivity.
local function crafting_prod(entity, recipe)
  local effects = entity.effects or {}
  local prod = effect_works(PROD, machine_info(entity), recipe) and effects.productivity or 0
  prod = prod + research_bonus(entity, recipe.name)
  return math.max(0, math.min(prod, recipe.max_prod))
end

local function pending_proxy(record)
  local proxy = storage.pending[record.unit]
  if not proxy then return nil end
  if proxy.valid then return proxy end
  -- once robots have taken the old modules out, the game replaces the request with a new one
  -- for the modules still to come: that one is still ours
  local entity = record.entity
  proxy = entity.valid and entity.item_request_proxy
  storage.pending[record.unit] = proxy or nil
  return proxy or nil
end

-- what a machine waits for when it isn't working: its ingredients, or room for its products
local status = defines.entity_status
local STARVED = {
  [status.item_ingredient_shortage] = true, [status.fluid_ingredient_shortage] = true,
  [status.no_ingredients] = true, [status.no_input_fluid] = true, [status.low_input_fluid] = true,
}
-- a lab short of science packs, or with nothing to research
if status.missing_science_packs then STARVED[status.missing_science_packs] = true end
if status.no_research_in_progress then STARVED[status.no_research_in_progress] = true end
-- not at full power (or fuel, or heat): a machine slowed down by that looks held back by its inputs,
-- so a window in which it is seen like this doesn't count
local UNPOWERED = {
  [status.low_power] = true, [status.no_power] = true, [status.no_fuel] = true,
  [status.recharging_after_power_outage] = true, [status.not_plugged_in_electric_network] = true,
  [status.frozen] = true, [status.low_temperature] = true,
}
local BLOCKED = {
  [status.waiting_for_space_in_destination] = true, [status.full_output] = true,
  [status.not_enough_space_in_output] = true,
}
-- a rocket silo with a finished rocket waiting to launch makes no parts: like a backed-up output
if status.waiting_to_launch_rocket then BLOCKED[status.waiting_to_launch_rocket] = true end

--- What holds a machine back is measured as a supply: how many crafts per second its inputs (or its
--- output) allow. A supply doesn't change when modules are swapped, so advice made from it still
--- holds after the swap is made.
---   record.meter    the window being measured (at least USE_WINDOW ticks at one capacity). Only
---                   windows at full power count: one in which the machine is seen short of power,
---                   fuel or heat is dropped.
---   record.measured true once a window was measured; until then the machine gets no advice
---   record.warmed   the first window after building or a recipe change (filling up) was skipped
---   record.supply   crafts per second the machine gets to do when that is below its capacity;
---                   nil when the machine itself was the bottleneck
---   record.output_held  0..1: how much of its waiting the machine spends with its output backed up
---                   rather than short of ingredients. A machine whose output is backed up can't
---                   make more items per second with any swap: productivity only lets it make the
---                   same items from fewer crafts.
---   record.output_bound  set when a change of productivity changed its crafts per second the way
---                   a backed-up output does (see close_window)
--- Capacity is crafts per second at the current speed for crafting machines. Mining drills have
--- no craft counter: their capacity is 1 + speed bonus, and what they get to do is the share of
--- looks where their output wasn't blocked.

--- crafts per second the machine could do now (mining drills: 1 + speed bonus); nil if unknown
local function capacity_of(entity)
  if NO_RECIPE[entity.type] then
    local effects = entity.effects or {}
    return 1 + math.max(effects.speed or 0, MIN_SPEED)
  end
  local name = recipe_name_of(entity)
  local recipe = name and recipe_info(name)
  if not (recipe and recipe.energy > 0) then return nil end
  local capacity = entity.crafting_speed / recipe.energy
  return capacity > 0 and capacity or nil, recipe
end

--- a finished window: `rate` done at `capacity`.
---   busy below BOTTLENECK - 0.04: the machine is held back and `rate` is its supply.
---   busier than that, the machine ran close to its capacity, so `rate` only shows that the supply is
---   at least that much: a known supply can be raised by it but never lowered (else each swap to
---   productivity would lower the supply and bring advice to swap even more).
---   from BOTTLENECK on, a known supply below `capacity` was too low: it is raised to just above
---   `capacity`.
local function close_window(record, rate, capacity, meter)
  local busy, supply = rate / capacity, record.supply
  if busy < BOTTLENECK - 0.04 then
    local prod, before = meter.prod, record.supply_prod
    if supply and prod and before and prod ~= before then
      -- productivity changed since the supply was measured (a swap, or research). A machine short of
      -- ingredients still does the same crafts per second; one whose output is backed up does fewer
      -- (more products per craft, same products per second). Inserters stop filling a machine whose
      -- output is full, so its status says "ingredient shortage" and only this tells the two apart.
      local if_output = supply * (1 + before) / (1 + prod)
      record.output_bound = math.abs(rate - if_output) < math.abs(rate - supply) or nil
      record.supply = rate
    else
      record.supply = supply and supply * 0.6 + rate * 0.4 or rate
    end
    record.supply_prod = prod
    local waiting = meter.starved + meter.blocked
    if waiting > 0 then
      local held = meter.blocked / waiting
      record.output_held = record.output_held and record.output_held * 0.6 + held * 0.4 or held
    end
  elseif supply then
    if busy >= BOTTLENECK and supply < capacity then
      -- the supply was underrated: it is at least `capacity`. Taken as a little more, so the advice
      -- adds back speed a step at a time instead of undoing the whole last swap
      record.supply, record.output_bound = capacity * HEADROOM, nil
    elseif rate > supply then
      record.supply = rate
    end
  end
  record.measured = true
end

local function forget_measure(record)
  record.meter, record.measured, record.warmed, record.supply, record.output_held = nil, nil, nil, nil, nil
  record.output_bound, record.supply_prod = nil, nil
end

--- notes whether the machine has full power, and (at most once per LOOK_EVERY ticks) what it waits for
local function look(meter, entity, tick)
  local now = entity.status
  if UNPOWERED[now] then meter.unpowered = true end
  if meter.last and tick - meter.last < LOOK_EVERY then return end
  meter.last = tick
  meter.looks = meter.looks + 1
  if STARVED[now] then meter.starved = meter.starved + 1 elseif BLOCKED[now] then meter.blocked = meter.blocked + 1 end
end

local function measure(record, entity)
  local tick = game.tick
  local meter = record.meter
  if NO_RECIPE[entity.type] then
    local capacity = capacity_of(entity)
    if not meter or meter.capacity ~= capacity then
      meter = {capacity = capacity, tick = tick, looks = 0, starved = 0, blocked = 0}
      record.meter = meter
    end
    look(meter, entity, tick)
    if tick - meter.tick >= USE_WINDOW and meter.looks >= 3 then
      if meter.unpowered then
        -- not at full power at some point: this window doesn't count
      elseif entity.type == "lab" and not record.warmed then
        -- a new lab waits for its first science packs: like a crafting machine filling up
        record.warmed = true
      else
        -- a drill only ever waits for room for its output, a lab only for science packs
        local idle
        if entity.type == "lab" then
          meter.blocked, idle = 0, meter.starved
        else
          meter.starved, idle = 0, meter.blocked
        end
        close_window(record, (meter.looks - idle) / meter.looks * capacity, capacity, meter)
      end
      record.meter = nil
    end
    return
  end
  local capacity, recipe = capacity_of(entity)
  if not capacity then
    forget_measure(record)
    return
  end
  if meter and meter.recipe ~= recipe.name then -- new recipe, new inputs
    forget_measure(record)
    meter = nil
  end
  local prod = crafting_prod(entity, recipe)
  -- products_finished also counts the extra products from productivity
  local finished = entity.products_finished
  if entity.type == "rocket-silo" then
    -- a silo's parts go into its rocket, not to products_finished: parts in the rocket now, plus a
    -- full rocket's worth for each launch (seen as the count going down)
    local parts = entity.rocket_parts
    if record.silo_parts and parts < record.silo_parts then
      record.silo_base = (record.silo_base or 0) + entity.prototype.rocket_parts_required
    end
    record.silo_parts = parts
    finished = (record.silo_base or 0) + parts
  end
  local done = (finished + entity.bonus_progress) / (1 + prod) + entity.crafting_progress
  if meter and meter.capacity == capacity and meter.prod == prod then
    look(meter, entity, tick)
    if tick - meter.tick < USE_WINDOW then return end
    if meter.unpowered then
      -- not at full power at some point: this window doesn't count
    elseif record.warmed then
      close_window(record, (done - meter.done) / ((tick - meter.tick) / 60), capacity, meter)
    else
      record.warmed = true
    end
  end
  meter = {recipe = recipe.name, capacity = capacity, prod = prod, tick = tick, done = done, looks = 0, starved = 0, blocked = 0}
  record.meter = meter
  look(meter, entity, tick)
end

--- the machine is held back, and at least OUTPUT_HELD of its waiting is with its output backed up.
--- Even a part of the time is enough: with more productivity each craft makes more products, so the
--- output backs up sooner and the machine does fewer crafts, not more products.
local function output_held(record)
  return record.supply ~= nil and (record.output_bound or (record.output_held or 0) >= OUTPUT_HELD)
end

--- share of its capacity the machine gets to use now (can be above 1 right after a swap that cut
--- its speed), or nil when it is the bottleneck or not measured yet
local function supply_share(record, entity)
  if not record.supply then return nil end
  local capacity = capacity_of(entity)
  return capacity and record.supply / capacity or nil
end

--- what decides a crafting machine's (or drill's) items per second; nil if it has no recipe.
---   speed, prod  its effects now (prod with research), counting only effects that work on it
---   cap          the most crafts per second it gets to do, from its supply (nil: its speed decides)
--- the machine's total speed bonus before the game clamps it at -80%: entity.effects only says
--- -0.8 there, which would make every speed module look like a huge gain. Summed here from its
--- base effect, its modules and its working beacons.
local function raw_speed(entity, reported)
  if reported > MIN_SPEED + 1e-6 then return reported end
  local total = 0
  local receiver = entity.prototype.effect_receiver
  local base = receiver and receiver.base_effect
  if base and base.speed then total = total + base.speed end
  local inventory = entity.get_module_inventory()
  for i = 1, inventory and #inventory or 0 do
    local stack = inventory[i]
    if stack.valid_for_read then total = total + effects_of(stack.name, stack.quality.name) end
  end
  local beacons = entity.get_beacons() or {}
  local counts = {}
  for _, beacon in pairs(beacons) do counts[beacon.name] = (counts[beacon.name] or 0) + 1 end
  for _, beacon in pairs(beacons) do
    if beacon.status == defines.entity_status.working then
      local proto = beacon.prototype
      local profile = proto.profile or {}
      local n = proto.beacon_counter == "same_type" and counts[beacon.name] or #beacons
      local reach = (proto.distribution_effectivity + (proto.distribution_effectivity_bonus_per_quality_level or 0) * beacon.quality.level)
        * (#profile > 0 and profile[math.min(math.max(n, 1), #profile)] or 1)
      local modules = beacon.get_module_inventory()
      for i = 1, modules and #modules or 0 do
        local stack = modules[i]
        if stack.valid_for_read then total = total + effects_of(stack.name, stack.quality.name) * reach end
      end
    end
  end
  return math.min(total, reported)
end

local function machine_model(entity, machine, record)
  local recipe, research, max_prod = nil, 0, math.huge
  if NO_RECIPE[entity.type] then
    research = research_bonus(entity, nil)
  else
    local name = recipe_name_of(entity)
    if not name then return nil end
    recipe = recipe_info(name)
    if not recipe then return nil end
    max_prod = recipe.max_prod
    research = research_bonus(entity, name)
  end
  local speed_ok, prod_ok = effect_works(SPEED, machine, recipe), effect_works(PROD, machine, recipe)
  -- entity.effects is the machine's total (its modules, beacons, base effect); research comes on top.
  -- The reported speed is clamped at -80%; below that the real total is summed by raw_speed.
  local effects = entity.effects or {}
  local speed = speed_ok and raw_speed(entity, effects.speed or 0) or 0
  local model = {recipe = recipe, speed = speed, prod = (prod_ok and effects.productivity or 0) + research,
    max_prod = max_prod, speed_ok = speed_ok, prod_ok = prod_ok}
  -- a machine held back by its inputs (or its output) can't use more speed: crafts per second are
  -- capped at its supply, plus HEADROOM so that a swap to productivity doesn't make it the bottleneck
  local share = record and supply_share(record, entity)
  if share then model.cap = (1 + math.max(speed, MIN_SPEED)) * share * HEADROOM end
  return model
end

--- speed and productivity after adding `ds` and `dp` (each only if it works on the machine)
local function shifted(model, ds, dp)
  local speed = model.speed + (model.speed_ok and ds or 0)
  local prod = model.prod + (model.prod_ok and dp or 0)
  return math.max(speed, MIN_SPEED), math.max(0, math.min(prod, model.max_prod))
end

--- items per second (relative) after adding `ds` speed and `dp` productivity
local function model_rate(model, ds, dp)
  local speed, prod = shifted(model, ds, dp)
  local crafts = 1 + speed
  if model.cap and crafts > model.cap then crafts = model.cap end
  return crafts * (1 + prod)
end

--- the speed / productivity module stacks in the entity's module slots: {record, quality, count}...
--- (nil without module slots). Every module seen counts as made by the entity's force.
local function module_groups(entity)
  local inventory = entity.get_module_inventory()
  if not inventory then return nil end
  catalogue()
  local groups = {}
  for _, stack in pairs(inventory.get_contents()) do
    local record = modules[stack.name]
    if record then
      local quality = stack.quality or "normal"
      note_made(entity.force_index, stack.name, quality)
      table.insert(groups, {record = record, quality = quality, count = stack.count})
    end
  end
  return groups
end

--- empty module slots, as a group to fill: no module comes out
local EMPTY = {name = "", category = "empty", tier = 0}
local NEIGHBOURS = 32 -- tiles around a machine in which machines making the same thing are compared

--- the highest quality among the modules in `inventory`: name, level (nil, -1 when it has none)
local function best_quality(inventory)
  local best, level = nil, -1
  for _, stack in pairs(inventory.get_contents()) do
    local quality = stack.quality or "normal"
    local l = prototypes.quality[quality].level
    if l > level then best, level = quality, l end
  end
  return best, level
end

--- whether most machines near `entity` that make the same thing (same recipe; same drill for mining
--- drills) have modules: the quality of their best module if so, else nil
local function neighbours_moduled(entity)
  local drill = NO_RECIPE[entity.type] -- drills and labs: the same building
  local recipe = not drill and recipe_name_of(entity) or nil
  if not drill and not recipe then return nil end
  local p = entity.position
  local same, moduled, quality, level = 0, 0, nil, -1
  for _, other in pairs(entity.surface.find_entities_filtered{type = entity.type, force = entity.force,
      area = {{p.x - NEIGHBOURS, p.y - NEIGHBOURS}, {p.x + NEIGHBOURS, p.y + NEIGHBOURS}}}) do
    if other ~= entity and ((drill and other.name == entity.name) or (not drill and recipe_name_of(other) == recipe)) then
      local inventory = other.get_module_inventory()
      if inventory and #inventory > 0 then
        same = same + 1
        if not inventory.is_empty() then
          moduled = moduled + 1
          local q, l = best_quality(inventory)
          if l > level then quality, level = q, l end
        end
      end
    end
  end
  if moduled > 0 and moduled * 2 > same then return quality end
  return nil
end

--- the module most beacons near `entity` hold (each beacon votes for the module it has most of):
--- name, quality, or nil unless most beacons around have modules
local function nearby_beacon_module(entity)
  local p = entity.position
  local beacons, moduled, votes = 0, 0, {}
  for _, other in pairs(entity.surface.find_entities_filtered{type = "beacon", force = entity.force,
      area = {{p.x - NEIGHBOURS, p.y - NEIGHBOURS}, {p.x + NEIGHBOURS, p.y + NEIGHBOURS}}}) do
    local inventory = other ~= entity and other.get_module_inventory()
    if inventory and #inventory > 0 then
      beacons = beacons + 1
      local best, most = nil, 0
      for _, stack in pairs(inventory.get_contents()) do
        if stack.count > most then best, most = stack, stack.count end
      end
      if best then
        moduled = moduled + 1
        local key = best.name .. "/" .. (best.quality or "normal")
        votes[key] = (votes[key] or 0) + 1
      end
    end
  end
  if moduled == 0 or moduled * 2 <= beacons then return nil end
  local pick, top = nil, 0
  for key, n in pairs(votes) do
    if n > top or (n == top and key < pick) then pick, top = key, n end
  end
  return pick:match("^(.*)/([^/]*)$")
end

--- the empty module slots as one more group the search can fill ({record = EMPTY, quality, count,
--- empty = true}), or nil. Only with msa-fill-empty on, and only where the slots look forgotten:
--- the entity has other modules, or (machines) most machines near it making the same thing have
--- modules. Filled at the quality of the best module there.
local function fill_group(entity)
  if not cfg.fill_empty then return nil end
  local inventory = entity.get_module_inventory()
  if not inventory or #inventory == 0 then return nil end
  local empty = inventory.count_empty_stacks()
  if empty == 0 then return nil end
  local quality
  if empty < #inventory then
    quality = best_quality(inventory)
  elseif entity.type == "beacon" then
    -- an empty beacon: the module most beacons around it hold, and only that
    local name, q = nearby_beacon_module(entity)
    if not (name and modules[name]) then return nil end
    return {record = EMPTY, quality = q, count = empty, empty = true, only = name}
  else
    quality = neighbours_moduled(entity)
  end
  if not quality then return nil end
  return {record = EMPTY, quality = quality, count = empty, empty = true}
end

--- what each group can be swapped for: {group, to, to_quality, ds, dp, x = 0}... Only modules the
--- force has (see candidates) that `fits` lets in, and only those no other one beats on both speed
--- and productivity (more of either never lowers the output).
--- Within one kind a swap only goes up: a tier and quality at least as high. The one way down is
--- from a speed module that costs productivity (an overclock) to one that costs less (speed
--- module 3), at the same quality or better.
local function same_kind_ok(from, from_quality, p_from, to, to_quality, p_to)
  if from.category ~= to.category then return true end
  local quality = prototypes.quality
  local up = quality[to_quality].level >= quality[from_quality].level
  if to.tier >= from.tier and up then return true end
  return up and from.category == SPEED and p_from < -1e-9 and p_to > p_from + 1e-9
end

local function swap_options(entity, groups, fits)
  local options = {}
  for _, group in pairs(groups) do
    local s_from, p_from = 0, 0
    if not group.empty then s_from, p_from = effects_of(group.record.name, group.quality) end
    local found = {}
    local list
    if group.only then
      local speed, prod = effects_of(group.only, group.quality)
      list = {{record = modules[group.only], quality = group.quality, speed = speed, prod = prod}}
    else
      list = candidates(entity.force, group.quality)
    end
    for _, candidate in pairs(list) do
      if not (candidate.record == group.record and candidate.quality == group.quality)
          and (cfg.same_kind or candidate.record.category ~= group.record.category) and fits(candidate.record)
          and (group.empty or same_kind_ok(group.record, group.quality, p_from, candidate.record, candidate.quality, candidate.prod)) then
        local ds, dp = candidate.speed - s_from, candidate.prod - p_from
        if ds > 1e-9 or dp > 1e-9 then
          table.insert(found, {group = group, to = candidate.record.name, to_quality = candidate.quality, ds = ds, dp = dp, x = 0})
        end
      end
    end
    for i, a in pairs(found) do
      local beaten = false
      for j, b in pairs(found) do
        if i ~= j and b.ds >= a.ds - 1e-9 and b.dp >= a.dp - 1e-9
            and (b.ds > a.ds + 1e-9 or b.dp > a.dp + 1e-9 or j < i) then
          beaten = true
          break
        end
      end
      if not beaten then table.insert(options, a) end
    end
  end
  return options
end

--- sets option.x (modules to swap) to the counts that raise evaluate(ds, dp) most above 0, its
--- value now; returns that value. Every combination is tried (usually a few groups of a few modules
--- each). Of equal ones the one with the fewest swaps wins ("overclock → speed 3" rather than
--- "overclock → productivity 3, productivity 3 → speed 3"), then the one found first.
local function search(options, evaluate)
  local best, best_swaps, n = 0, 0, #options
  if n == 0 then return best end
  local left, per_group = {}, {}
  for _, option in pairs(options) do
    left[option.group] = option.group.count
    per_group[option.group] = (per_group[option.group] or 0) + 1
  end
  local combinations = 1
  for group, k in pairs(per_group) do
    for i = 1, k do combinations = combinations * (group.count + i) / i end -- C(count + k, k)
  end
  local function better(value, swaps)
    if value > best + 1e-9 then return true end
    return value > best - 1e-9 and best > 0 and swaps < best_swaps
  end
  if combinations > 4096 then -- huge modded machines: one option at a time
    for _ = 1, 8 do
      local changed = false
      for index, option in pairs(options) do
        local used = 0
        for j, other in pairs(options) do
          if j ~= index and other.group == option.group then used = used + other.x end
        end
        for k = 0, option.group.count - used do
          local ds, dp = 0, 0
          for j, other in pairs(options) do
            local count = j == index and k or other.x
            ds, dp = ds + count * other.ds, dp + count * other.dp
          end
          local value = evaluate(ds, dp)
          local swaps = k
          for j, other in pairs(options) do if j ~= index then swaps = swaps + other.x end end
          if better(value, swaps) then best, best_swaps, option.x, changed = value, swaps, k, true end
        end
      end
      if not changed then break end
    end
    return best
  end
  local x = {}
  local function go(i, ds, dp, swaps)
    if i > n then
      local value = evaluate(ds, dp)
      if better(value, swaps) then
        best, best_swaps = value, swaps
        for j = 1, n do options[j].x = x[j] end
      end
      return
    end
    local option = options[i]
    local room = left[option.group]
    for k = 0, room do
      x[i] = k
      left[option.group] = room - k
      go(i + 1, ds + k * option.ds, dp + k * option.dp, swaps + k)
    end
    left[option.group] = room
  end
  go(1, 0, 0, 0)
  return best
end

--- the swaps the search chose: {from, from_quality, to, to_quality, count}..., and their total
--- change of speed and productivity per module slot. A swap into empty slots has fill = true and
--- no from / from_quality.
local function chosen_swaps(options)
  local swaps, ds, dp = {}, 0, 0
  for _, option in pairs(options) do
    if option.x > 0 then
      local empty = option.group.empty
      table.insert(swaps, {from = not empty and option.group.record.name or nil, from_quality = not empty and option.group.quality or nil,
        fill = empty or nil, to = option.to, to_quality = option.to_quality, count = option.x})
      ds, dp = ds + option.x * option.ds, dp + option.x * option.dp
    end
  end
  local function key(swap) return (swap.from or "") .. "/" .. (swap.from_quality or "") .. ">" .. swap.to .. "/" .. swap.to_quality end
  table.sort(swaps, function(a, b) return key(a) < key(b) end)
  return swaps, ds, dp
end

--- a swap that lowers speed trades it for productivity (green badge); one that raises it is orange
local function trades_speed(ds, dp) return ds < -1e-9 or (math.abs(ds) <= 1e-9 and dp > 0) end

--- returns nil, or {swaps = {{from, from_quality, to, to_quality, count}...}, gain = fraction,
--- to_prod = bool, speed, prod, new_speed, new_prod}. `record` (optional) supplies what holds the
--- machine back; an unmeasured machine gets no advice.
local function analyse(entity, machine, record)
  if record and not record.measured then return nil end
  local share = record and supply_share(record, entity)
  if share and (share < IDLE or output_held(record)) then return nil end
  local groups = module_groups(entity)
  if not groups then return nil end
  local fill = fill_group(entity)
  if fill then table.insert(groups, fill) end
  if #groups == 0 then return nil end
  -- a request still open on it or one of its beacons (from the planner or anything else) is about
  -- to change this machine's numbers: wait for it
  if entity.item_request_proxy then return nil end
  for _, beacon in pairs(entity.get_beacons() or {}) do
    if beacon.item_request_proxy then return nil end
  end
  local model = machine_model(entity, machine, record)
  if not model then return nil end
  local current = model_rate(model, 0, 0)
  if current <= 0 then return nil end
  local options = swap_options(entity, groups, function(module) return allowed(module, machine, model.recipe) end)
  local gain = search(options, function(ds, dp) return model_rate(model, ds, dp) / current - 1 end)
  if gain <= 0 then return nil end
  local swaps, ds, dp = chosen_swaps(options)
  local speed, prod = shifted(model, 0, 0)
  local new_speed, new_prod = shifted(model, ds, dp)
  return {swaps = swaps, gain = gain, to_prod = trades_speed(ds, dp), ds = ds, dp = dp,
    speed = speed, prod = prod, new_speed = new_speed, new_prod = new_prod}
end

--- returns nil and a reason, or {swaps, gain = the smallest gain of the machines it reaches,
--- average, machines = how many it reaches, to_prod, beacon = true, reach = unit -> share of a
--- module's effect each machine gets}. A beacon gets advice only when every machine it reaches
--- would make more items per second. Reasons for none:
---   "none" reaches no machine, "untracked" reaches something the advisor doesn't check (a lab),
---   "pending" a machine it reaches, or another beacon reaching one of them, has a swap requested,
---   "measuring" a machine it reaches isn't measured yet, "held" one is almost idle, has its output
---   backed up or has no recipe, "optimal" no swap helps all.
--- Beacons that reach the same machine would each count on the others staying as they are, so only
--- one of them changes at a time. `plan` (the swap planner) lifts that within one drag: plan.fresh
--- holds the units requested in this drag, plan.extra (unit -> {ds, dp}) what those requests
--- change for each machine, which is counted in.
local function analyse_beacon(entity, record, plan)
  local fresh = plan and plan.fresh or {}
  local extra = plan and plan.extra or {}
  local groups = module_groups(entity)
  if not groups then return nil, nil end
  local fill = fill_group(entity)
  if fill then table.insert(groups, fill) end
  if #groups == 0 then return nil, nil end
  local receivers = entity.get_beacon_effect_receivers()
  if #receivers == 0 then return nil, "none" end
  -- every machine it reaches is ignored (or excluded): the beacon is left alone too, without
  -- ticking its own toggle
  local all_ignored = true
  for _, receiver in pairs(receivers) do
    local r = receiver.unit_number and storage.records[receiver.unit_number]
    if not (r and (storage.ignored[r.unit] or cfg.exclude[machine_info(receiver).family])) then
      all_ignored = false
      break
    end
  end
  if all_ignored then return nil, "ignored" end
  -- what a module in this beacon gives a machine: its effect × the beacon's distribution
  -- effectivity (higher with quality) × the profile for the number of beacons reaching the machine
  local proto = entity.prototype
  local effectivity = proto.distribution_effectivity
    + (proto.distribution_effectivity_bonus_per_quality_level or 0) * entity.quality.level
  local profile = proto.profile or {}
  local same_type = proto.beacon_counter == "same_type"
  local models, waiting = {}, nil
  for _, receiver in pairs(receivers) do
    local r = CRAFTER[receiver.type] and receiver.unit_number and storage.records[receiver.unit_number]
    if not r then return nil, "untracked" end
    if receiver.item_request_proxy and not fresh[r.unit] then return nil, "pending" end
    for _, other in pairs(receiver.get_beacons()) do
      if other ~= entity and other.item_request_proxy and not fresh[other.unit_number] then return nil, "pending" end
    end
    if not r.measured then
      waiting = "measuring"
    else
      local share = supply_share(r, receiver)
      local model = machine_model(receiver, machine_info(receiver), r)
      if (share and (share < IDLE or output_held(r))) or not model or model_rate(model, 0, 0) <= 0 then
        waiting = waiting or "held"
      else
        local count = 0
        for _, beacon in pairs(receiver.get_beacons()) do
          if not same_type or beacon.name == entity.name then count = count + 1 end
        end
        model.reach = effectivity * (#profile > 0 and profile[math.min(math.max(count, 1), #profile)] or 1)
        model.unit = r.unit
        local planned = extra[r.unit]
        if planned then
          model.speed = model.speed + (model.speed_ok and planned.ds or 0)
          model.prod = model.prod + (model.prod_ok and planned.dp or 0)
        end
        model.current = model_rate(model, 0, 0)
        if model.current <= 0 then
          waiting = waiting or "held"
        else
          table.insert(models, model)
        end
      end
    end
  end
  if waiting then return nil, waiting end
  local beacon = machine_info(entity)
  local options = swap_options(entity, groups, function(module) return allowed(module, beacon, nil) end)
  local function gains(ds, dp)
    local worst, sum = nil, 0
    for _, model in pairs(models) do
      local gain = model_rate(model, ds * model.reach, dp * model.reach) / model.current - 1
      if not worst or gain < worst then worst = gain end
      sum = sum + gain
    end
    return worst, sum / #models
  end
  local gain = search(options, function(ds, dp) return (gains(ds, dp)) end)
  if gain <= 0 then return nil, "optimal" end
  local swaps, ds, dp = chosen_swaps(options)
  local _, average = gains(ds, dp)
  local reach = {}
  for _, model in pairs(models) do reach[model.unit] = model.reach end
  return {swaps = swaps, gain = gain, average = average, machines = #models, to_prod = trades_speed(ds, dp),
    ds = ds, dp = dp, reach = reach, beacon = true}
end

--- the advice for a tracked machine or beacon (beacons also give the reason when there is none)
local function advise(entity, machine, record, plan)
  if entity.type == "beacon" then return analyse_beacon(entity, record, plan) end
  return analyse(entity, machine, record)
end

--- productivity modules in its slots: how many, and the name of one of them
local function prod_modules(entity)
  local inventory = entity.get_module_inventory()
  if not inventory then return 0, nil end
  local count, item = 0, nil
  for _, stack in pairs(inventory.get_contents()) do
    local proto = prototypes.item[stack.name]
    local effects = proto and proto.module_effects
    if effects and (effects.productivity or 0) > 0 then
      count = count + stack.count
      item = item or stack.name
    end
  end
  return count, item
end

--- why productivity does nothing on a machine: its recipe's name, true for the machine itself, nil
--- when it works (or the machine has no recipe)
local function prod_blocked(entity)
  if not CRAFTER[entity.type] then return nil end
  local machine = machine_info(entity)
  if not effect_works(PROD, machine, nil) then return true end
  if NO_RECIPE[entity.type] then return nil end
  local name = recipe_name_of(entity)
  local recipe = name and recipe_info(name)
  if recipe and not effect_works(PROD, machine, recipe) then return name end
  return nil
end

--- productivity modules that do nothing: in a machine whose recipe doesn't allow productivity, or
--- in a beacon whose machines all have such recipes. {count, item, recipe = name or nil, beacon} or nil
local function wasted_prod(entity)
  local count, item = prod_modules(entity)
  if count == 0 then return nil end
  if entity.type == "beacon" then
    local receivers = entity.get_beacon_effect_receivers()
    if #receivers == 0 then return nil end
    for _, receiver in pairs(receivers) do
      if not prod_blocked(receiver) then return nil end
    end
    return {count = count, item = item, beacon = true}
  end
  local blocked = prod_blocked(entity)
  if not blocked then return nil end
  return {count = count, item = item, recipe = blocked ~= true and blocked or nil}
end

---------------------------------------------------------------- overlay

local function label(result)
  local parts = {}
  for _, swap in pairs(result.swaps) do
    if swap.fill then
      table.insert(parts, string.format("+%d× [item=%s,quality=%s]", swap.count, swap.to, swap.to_quality))
    else
      table.insert(parts, string.format("%d× [item=%s,quality=%s]→[item=%s,quality=%s]",
        swap.count, swap.from, swap.from_quality, swap.to, swap.to_quality))
    end
  end
  return table.concat(parts, "  ") .. string.format("  +%.0f%%", result.gain * 100)
end

local BADGE_MIN_SCALE = 0.5 -- smallest badge, for 1-tile machines
local WHITE_SQUARE_SCALE = 3.2 -- utility/white_square is 10 px = 10/32 tile at scale 1
local PENDING_COLOR = {r = 0.7, g = 0.7, b = 0.7}

local BADGE_BACKGROUND = {r = 0, g = 0, b = 0, a = 0.8}
local WHITE = {r = 1, g = 1, b = 1}

local function destroy_renders(record)
  for _, object in pairs(record.renders or {}) do
    if object.valid then object.destroy() end
  end
  record.renders = nil
end

--- a dark badge at the top edge: "3× [module] +25%" per swap kind, or "swap requested".
--- Narrow machines (crushers, modded 1-2 tile machines) get a smaller badge so neighbours don't overlap.
local function draw_badge(record, machine, result, warn)
  local entity = record.entity
  local objects = {}
  local common = {surface = entity.surface, forces = {entity.force}, only_in_alt_mode = cfg.alt_only}
  -- the placed box (rotation included): badge row 0.5 tiles below its top edge,
  -- clear of the module icons alt mode draws at the bottom
  local box, position = entity.selection_box, entity.position
  local top = box.left_top.y - position.y + 0.5
  local room = box.right_bottom.x - box.left_top.x - 0.15
  local width, color
  if result then
    -- per swap "3× [module]" takes 1.45 tiles, a fill "+3× [module]" 0.3 more
    width = 1.4
    for _, swap in pairs(result.swaps) do width = width + (swap.fill and 1.75 or 1.45) end
    color = result.to_prod and TO_PROD_COLOR or TO_SPEED_COLOR
  elseif warn then
    width, color = 3.7, WARN_COLOR
  else
    width, color = 2.9, PENDING_COLOR
  end
  local k = math.max(BADGE_MIN_SCALE, math.min(1, room / width))
  local function at(dx, dy) return {entity = entity, offset = {dx * k, top + dy * k}} end
  local function add(kind, spec)
    for key, v in pairs(common) do spec[key] = v end
    table.insert(objects, rendering[kind](spec))
  end
  local half = width / 2
  -- shapes and text always draw above every sprite, so the dark background is a sprite too:
  -- a filled rectangle would cover the module icons
  add("draw_sprite", {sprite = "utility/white_square", tint = BADGE_BACKGROUND, target = at(0, 0),
    x_scale = width * k * WHITE_SQUARE_SCALE, y_scale = 0.72 * k * WHITE_SQUARE_SCALE, render_layer = "arrow"})
  add("draw_rectangle", {color = color, width = 2, left_top = at(-half, -0.36), right_bottom = at(half, 0.36)})
  if warn then
    -- "⚠ [module] no effect": productivity modules that do nothing here
    add("draw_sprite", {sprite = "utility/warning_icon", target = at(-half + 0.45, 0), x_scale = 0.5 * k, y_scale = 0.5 * k, render_layer = "cursor"})
    add("draw_sprite", {sprite = "item/" .. warn.item, target = at(-half + 1.25, 0), x_scale = 0.55 * k, y_scale = 0.55 * k, render_layer = "cursor"})
    add("draw_text", {text = {"msa.no-effect"}, target = at(-half + 2.7, 0), color = color, scale = k,
      font = "default-bold", alignment = "center", vertical_alignment = "middle"})
  elseif not result then
    add("draw_text", {text = {"msa.pending"}, target = at(0, 0), color = color, scale = k,
      font = "default-bold", alignment = "center", vertical_alignment = "middle"})
  else
    local x = -half + 0.1
    for _, swap in pairs(result.swaps) do
      local shift = swap.fill and 0.3 or 0
      add("draw_text", {text = (swap.fill and "+" or "") .. swap.count .. "×", target = at(x + 0.3 + shift / 2, 0), color = WHITE, scale = 1.1 * k,
        font = "default-bold", alignment = "center", vertical_alignment = "middle"})
      add("draw_sprite", {sprite = "item/" .. swap.to, target = at(x + 0.95 + shift, 0), x_scale = 0.55 * k, y_scale = 0.55 * k, render_layer = "cursor"})
      if swap.to_quality ~= "normal" then
        add("draw_sprite", {sprite = "quality/" .. swap.to_quality, target = at(x + 0.75 + shift, 0.17), x_scale = 0.25 * k, y_scale = 0.25 * k, render_layer = "cursor"})
      end
      x = x + 1.45 + shift
    end
    add("draw_text", {text = string.format("+%.0f%%", result.gain * 100), target = at(x + 0.6, 0), color = color, scale = 1.1 * k,
      font = "default-bold", alignment = "center", vertical_alignment = "middle"})
  end
  record.renders = objects
end

--- "ignored" (panel toggle), "excluded" (family setting) or nil
local function skip_reason(record, machine)
  if storage.ignored[record.unit] then return "ignored" end
  if cfg.exclude[machine.family] then return "excluded" end
  return nil
end

local auto_request -- set below the swap planner: requests the swap of an automatic machine

local function update(record)
  local entity = record.entity
  local machine = machine_info(entity)
  local sig, result, warn
  -- machines are measured even when ignored or excluded: beacons that reach them need to know
  if entity.type ~= "beacon" then measure(record, entity) end
  if skip_reason(record, machine) then
    sig = nil
  elseif pending_proxy(record) then
    sig = "pending"
  else
    local reason
    result, reason = advise(entity, machine, record)
    if result and result.gain >= cfg.min_gain then
      sig = label(result)
    else
      result = nil
      -- no swap to show: warn about productivity modules that do nothing (not on a beacon left
      -- alone because its machines are all ignored)
      warn = reason ~= "ignored" and wasted_prod(entity) or nil
      if warn then sig = "warn:" .. warn.count .. ":" .. warn.item end
    end
  end
  if result and storage.auto[record.unit] then
    if auto_request(record, result) then return end -- requested: that drew the "swap requested" badge
  else
    record.auto_key, record.auto_note = nil, nil
  end
  local first = record.renders and record.renders[1]
  if sig == record.sig and (sig == nil or (first and first.valid)) then return end
  destroy_renders(record)
  record.sig = sig
  record.to_prod = result ~= nil and result.to_prod
  if sig then draw_badge(record, machine, result, warn) end
end

---------------------------------------------------------------- tracking
-- storage.list    array of records, swept in turn (a full pass takes msa-pass-seconds)
-- storage.records unit number -> record
-- storage.queue   unit number -> true: re-check on the next tick (module or beacon changed)

local function spot(entity)
  local position = entity.position
  return entity.surface_index .. ":" .. position.x .. ":" .. position.y
end

local function track(entity)
  if not (entity and entity.valid and entity.unit_number) then return nil end
  local record = storage.records[entity.unit_number]
  if record then return record end
  local inventory = entity.get_module_inventory()
  if not (inventory and #inventory > 0) then
    -- a machine without module slots is still tracked when beacons reach it, so that a beacon
    -- next to it can be advised
    local receiver = CRAFTER[entity.type] and entity.prototype.effect_receiver
    if not (receiver and receiver.uses_beacon_effects ~= false) then return nil end
  end
  record = {entity = entity, unit = entity.unit_number}
  storage.records[record.unit] = record
  table.insert(storage.list, record)
  return record
end

local function queue(entity)
  if entity and entity.valid and entity.unit_number then storage.queue[entity.unit_number] = true end
end

local function queue_receivers(beacon)
  if not (beacon and beacon.valid and beacon.type == "beacon") then return end
  for _, receiver in pairs(beacon.get_beacon_effect_receivers()) do queue(receiver) end
end

local function rescan()
  storage.list = storage.list or {}
  storage.records = storage.records or {}
  storage.queue = storage.queue or {}
  storage.pending = storage.pending or {}
  storage.panels = storage.panels or {}
  storage.ignored = storage.ignored or {}
  storage.replaced = nil
  storage.ignored_at = storage.ignored_at or {}
  storage.auto = storage.auto or {}
  storage.auto_at = storage.auto_at or {}
  storage.outlines = storage.outlines or {}
  storage.research = storage.research or {}
  storage.made = storage.made or {}
  storage.cursor = storage.cursor or 1
  for _, surface in pairs(game.surfaces) do
    for _, entity in pairs(surface.find_entities_filtered{type = TYPES}) do track(entity) end
  end
  for _, record in pairs(storage.list) do -- 1.6.0 saves: busy shares measured the old way
    record.use, record.limited, record.window, record.running, record.samples, record.sampled = nil, nil, nil, nil, nil, nil
  end
  for unit in pairs(storage.ignored) do -- 1.3 saves: index where ignored machines stand
    local record = storage.records[unit]
    if record and record.entity.valid and not record.spot then
      record.spot = spot(record.entity)
      storage.ignored_at[record.spot] = unit
    end
  end
end

local function redraw_all()
  rendering.clear(MOD)
  for _, record in pairs(storage.list) do record.renders, record.sig = nil, nil end
end

script.on_init(function()
  storage.min_gain_5 = true -- a new game starts on the 5% default
  storage.tracks_174 = true
  read_settings()
  rescan()
  refresh_all_made() -- the mod added to a save: everything made before counts
end)

script.on_load(read_settings)

--- 1.7.3 raised the default minimum gain to show from 1% to 5%. A save keeps the value it was
--- made with, so one still at the old default moves to the new one, once.
local function migrate_min_gain()
  storage.min_gain_5 = true
  if settings.global["msa-min-gain"].value == 1 then
    settings.global["msa-min-gain"] = {value = 5}
    read_settings()
    redraw_all()
  end
end

script.on_configuration_changed(function()
  read_settings()
  reset_caches()
  storage.research = {}
  rescan()
  refresh_all_made() -- first run of 1.7.0 on a save: everything made before counts
  redraw_all()
end)

-- modules made: the production statistics now and then, hand crafting right away
script.on_nth_tick(MADE_REFRESH, refresh_all_made)
script.on_event(defines.events.on_player_crafted_item, function(event)
  local stack = event.item_stack
  local player = game.get_player(event.player_index)
  if player and stack and stack.valid_for_read then note_made(player.force_index, stack.name, stack.quality.name) end
end)

script.on_event(defines.events.on_runtime_mod_setting_changed, function(event)
  if event.setting:sub(1, 4) == "msa-" then
    read_settings()
    candidate_cache = {}
    redraw_all()
  end
end)

local function forget_research() storage.research = {} end
script.on_event(defines.events.on_research_finished, forget_research)
script.on_event(defines.events.on_research_reversed, forget_research)
script.on_event(defines.events.on_technology_effects_reset, forget_research)
script.on_nth_tick(RESEARCH_REFRESH, forget_research)

-- the ignore toggle and the automatic swaps toggle travel with the machine (or beacon):
--   blueprints / copy-paste: a tag on the blueprint entity, read back from the ghost's tags when built
--   fast-replace / upgrades:  built where a flagged machine stood that is gone now
--                             (not when that one was mined by hand or by robots in an earlier tick)
--   destroyed:                the rebuild ghost gets the tag
--   cloned:                   copied from the source
-- storage[flag.store]: unit -> true; storage[flag.at]: spot -> unit of the flagged machine there
local FLAGS = {
  ignored = {store = "ignored", at = "ignored_at", tag = "msa_ignored"},
  auto = {store = "auto", at = "auto_at", tag = "msa_auto"},
}
local IS_MACHINE = {}
for _, type in pairs(TYPES) do IS_MACHINE[type] = true end

--- a flag ("ignored" or "auto") of a machine or a machine ghost
local function flag_of(entity, name)
  local flag = FLAGS[name]
  if entity.type == "entity-ghost" then
    local tags = entity.tags
    return tags ~= nil and tags[flag.tag] == true
  end
  return entity.unit_number ~= nil and storage[flag.store][entity.unit_number] == true
end

--- sets a flag and remembers where the machine stands (for replacements)
local function mark_flag(record, name, on)
  local flag = FLAGS[name]
  local key = record.spot
  if not key and record.entity.valid then key = spot(record.entity); record.spot = key end
  local store, at = storage[flag.store], storage[flag.at]
  if on then
    store[record.unit] = true
    if key then at[key] = record.unit end
  else
    store[record.unit] = nil
    if key and at[key] == record.unit then at[key] = nil end
  end
end

local function tag_ghost(ghost, name, on)
  local tags = ghost.tags or {}
  tags[FLAGS[name].tag] = on and true or nil
  ghost.tags = tags
end

-- built: machines and beacons are tracked and checked next tick; beacons also re-check what they reach
local built_filters = {{filter = "type", type = "beacon"}}
for _, type in pairs(TYPES) do table.insert(built_filters, {filter = "type", type = type}) end
local function on_built(event)
  local entity = event.entity or event.destination
  if not (entity and entity.valid) then return end
  if entity.type == "beacon" then queue_receivers(entity) end
  local record = track(entity)
  if not record then return end
  local source = event.source
  local key = spot(entity)
  for name, flag in pairs(FLAGS) do
    local inherit = event.tags ~= nil and event.tags[flag.tag] == true
    if source and source.valid and flag_of(source, name) then inherit = true end
    local unit = storage[flag.at][key]
    if unit and unit ~= record.unit then
      local old = storage.records[unit]
      if old and not old.entity.valid then
        if not old.mined or old.mined == game.tick then inherit = true end
      else
        storage[flag.at][key] = nil -- stale
      end
    end
    if inherit then mark_flag(record, name, true) end
  end
  queue(entity)
end
for _, id in pairs({
  defines.events.on_built_entity, defines.events.on_robot_built_entity,
  defines.events.on_space_platform_built_entity, defines.events.script_raised_built,
  defines.events.script_raised_revive, defines.events.on_entity_cloned,
}) do
  script.on_event(id, on_built, built_filters)
end

-- removed: a beacon's receivers are re-checked once it is gone (next tick);
-- a flagged machine being mined leaves its spot behind for a replacement built this tick
local MINED = {
  [defines.events.on_pre_player_mined_item] = true,
  [defines.events.on_robot_pre_mined] = true,
  [defines.events.on_space_platform_pre_mined] = true,
}
local function on_removed(event)
  local entity = event.entity
  if not (entity and entity.valid) then return end
  if entity.type == "beacon" then
    queue_receivers(entity)
  elseif MINED[event.name] and entity.unit_number then
    local record = storage.records[entity.unit_number]
    if record then record.mined = game.tick end
  end
end
for _, id in pairs({
  defines.events.on_pre_player_mined_item, defines.events.on_robot_pre_mined,
  defines.events.on_space_platform_pre_mined, defines.events.on_entity_died,
  defines.events.script_raised_destroy,
}) do
  script.on_event(id, on_removed, built_filters)
end

script.on_event(defines.events.on_post_entity_died, function(event)
  local ghost = event.ghost
  if not (ghost and ghost.valid and event.unit_number) then return end
  for name, flag in pairs(FLAGS) do
    if storage[flag.store][event.unit_number] then tag_ghost(ghost, name, true) end
  end
end)

--- marks the blueprint entities that come from ignored (or automatic) machines; returns how many
local function tag_blueprint(target, mapping)
  local tagged = 0
  for index, entity in pairs(mapping) do
    if entity.valid and IS_MACHINE[entity.type] then
      local any = false
      for name, flag in pairs(FLAGS) do
        if flag_of(entity, name) and pcall(target.set_blueprint_entity_tag, index, flag.tag, true) then any = true end
      end
      if any then tagged = tagged + 1 end
    end
  end
  return tagged
end

local function blueprint_target(event, player)
  local stack = event.stack
  if stack and stack.valid_for_read and stack.is_blueprint then return stack end
  local record = event.record
  if record and record.valid and record.type == "blueprint" then return record end
  if player then
    stack = player.cursor_stack
    if stack and stack.valid_for_read and stack.is_blueprint then return stack end
    record = player.cursor_record
    if record and record.valid and record.type == "blueprint" then return record end
  end
  return nil
end

-- new blueprint, Ctrl+C, Ctrl+X
script.on_event(defines.events.on_player_setup_blueprint, function(event)
  if not next(storage.ignored) and not next(storage.auto) then return end
  local mapping = event.mapping
  mapping = mapping and mapping.valid and mapping.get()
  if not mapping or not next(mapping) then return end
  local target = blueprint_target(event, game.get_player(event.player_index))
  if target then tag_blueprint(target, mapping) end
end)

-- modules moved by hand: the machine and its beacons (or the beacon and what it reaches) right away
local function on_touched(event)
  local entity = event.entity
  if not (entity and entity.valid) then return end
  queue(entity)
  if entity.type == "beacon" then
    queue_receivers(entity)
  elseif CRAFTER[entity.type] then
    for _, beacon in pairs(entity.get_beacons() or {}) do queue(beacon) end
  end
end
-- on_gui_closed is registered with the machine window panel below
script.on_event(defines.events.on_player_fast_transferred, on_touched)

-- rotated or flipped: the badge is sized and placed from the machine's box, so draw it again
local function on_turned(event)
  local entity = event.entity
  local record = entity and entity.valid and entity.unit_number and storage.records[entity.unit_number]
  if not record then return end
  record.sig = nil
  destroy_renders(record)
  queue(entity)
end
script.on_event(defines.events.on_player_rotated_entity, on_turned)
script.on_event(defines.events.on_player_flipped_entity, on_turned)

---------------------------------------------------------------- swap planner (robots)

local TOOL = "msa-swap-planner"
local MODULE_INVENTORY = {["mining-drill"] = defines.inventory.mining_drill_modules, ["beacon"] = defines.inventory.beacon_modules,
  ["lab"] = defines.inventory.lab_modules}

--- insert / removal plans that make the swaps `result` lists, slot by slot
local function plans(entity, result)
  local inventory = entity.get_module_inventory()
  local inventory_id = MODULE_INVENTORY[entity.type] or defines.inventory.crafter_modules
  local inserts, removals = {}, {}
  local used, moved = {}, 0
  for _, swap in pairs(result.swaps) do
    local insert_positions, removal_positions = {}, {}
    local left = swap.count
    for slot = 1, #inventory do
      if left == 0 then break end
      local stack = inventory[slot]
      if not used[slot] and swap.fill and not stack.valid_for_read then
        -- an empty slot: only an insert
        used[slot] = true
        left = left - 1
        table.insert(insert_positions, {inventory = inventory_id, stack = slot - 1, count = 1})
      elseif not used[slot] and not swap.fill and stack.valid_for_read and stack.name == swap.from and stack.quality.name == swap.from_quality then
        used[slot] = true
        left = left - 1
        local position = {inventory = inventory_id, stack = slot - 1, count = 1}
        table.insert(removal_positions, position)
        table.insert(insert_positions, position)
      end
    end
    if #insert_positions > 0 then
      moved = moved + #insert_positions
      if #removal_positions > 0 then
        table.insert(removals, {id = {name = swap.from, quality = swap.from_quality}, items = {in_inventory = removal_positions}})
      end
      table.insert(inserts, {id = {name = swap.to, quality = swap.to_quality}, items = {in_inventory = insert_positions}})
    end
  end
  return inserts, removals, moved
end

--- adds what the swap needs to `supply`: machines no construction robots reach, and the modules
--- wanted from each logistic network. Space platforms build from their hub and are not checked.
local function note_supply(supply, entity, inserts)
  if entity.surface.platform then return end
  local network = entity.surface.find_logistic_networks_by_construction_area(entity.position, entity.force)[1]
  if not network then
    supply.unreached = supply.unreached + 1
    return
  end
  local wanted = supply.wanted[network.network_id]
  if not wanted then
    wanted = {network = network, items = {}}
    supply.wanted[network.network_id] = wanted
  end
  for _, insert in pairs(inserts) do
    local key = insert.id.name .. "/" .. insert.id.quality
    local item = wanted.items[key]
    if not item then
      item = {name = insert.id.name, quality = insert.id.quality, count = 0}
      wanted.items[key] = item
    end
    item.count = item.count + #insert.items.in_inventory
  end
end

--- the modules the logistic networks don't have enough of: {{name, quality, count, have}...}
local function shortages(supply)
  local short = {}
  for _, wanted in pairs(supply.wanted) do
    if wanted.network.valid then
      for _, item in pairs(wanted.items) do
        local have = wanted.network.get_item_count{name = item.name, quality = item.quality}
        if have < item.count then
          table.insert(short, {name = item.name, quality = item.quality, count = item.count, have = have})
        end
      end
    end
  end
  table.sort(short, function(a, b) return a.name .. a.quality < b.name .. b.quality end)
  return short
end

--- tells the player about requested swaps that robots can't finish yet
local function warn_supply(player, supply)
  if supply.unreached > 0 then player.print({"msa.unreached", supply.unreached}) end
  local short = shortages(supply)
  if #short > 0 then
    local parts = {}
    for _, item in pairs(short) do
      table.insert(parts, string.format("[item=%s,quality=%s] %d/%d", item.name, item.quality, item.have, item.count))
    end
    player.print({"msa.short", table.concat(parts, "  ")})
  end
end

--- requests the swaps for `entities`; returns machines, modules, busy, supply
--- (supply: {unreached = machines no robots reach, wanted = network id -> {network, items}})
local function request_swaps(entities)
  local machines, modules, busy = 0, 0, 0
  local supply = {unreached = 0, wanted = {}}
  -- machines first, then beacons one by one, each counting what the requests before it change
  local order = {}
  for _, entity in pairs(entities) do
    if entity.valid and entity.unit_number then table.insert(order, entity) end
  end
  table.sort(order, function(a, b)
    local a_beacon, b_beacon = a.type == "beacon", b.type == "beacon"
    if a_beacon ~= b_beacon then return b_beacon end
    return a.unit_number < b.unit_number
  end)
  local plan = {fresh = {}, extra = {}}
  local function add_extra(unit, ds, dp)
    local planned = plan.extra[unit]
    if not planned then
      planned = {ds = 0, dp = 0}
      plan.extra[unit] = planned
    end
    planned.ds, planned.dp = planned.ds + ds, planned.dp + dp
  end
  for _, entity in pairs(order) do
    local record = track(entity)
    if record and not pending_proxy(record) and not skip_reason(record, machine_info(entity)) then
      local result = advise(entity, machine_info(entity), record, plan)
      if result and result.gain >= cfg.min_gain then
        if entity.item_request_proxy then
          busy = busy + 1
        else
          local inserts, removals, moved = plans(entity, result)
          if moved > 0 then
            local proxy = entity.surface.create_entity{
              name = "item-request-proxy",
              position = entity.position,
              force = entity.force,
              target = entity,
              modules = inserts,
              removal_plan = removals,
            }
            if proxy then
              storage.pending[record.unit] = proxy
              plan.fresh[record.unit] = true
              if result.reach then
                for unit, reach in pairs(result.reach) do add_extra(unit, result.ds * reach, result.dp * reach) end
              else
                add_extra(record.unit, result.ds, result.dp)
              end
              machines, modules = machines + 1, modules + moved
              note_supply(supply, entity, inserts)
              update(record)
            end
          end
        end
      end
    end
  end
  return machines, modules, busy, supply
end

--- ignoring a machine also drops a swap the planner requested for it
local function set_ignored(record, ignored)
  mark_flag(record, "ignored", ignored)
  if ignored then
    local proxy = pending_proxy(record)
    if proxy then
      proxy.destroy()
      storage.pending[record.unit] = nil
    end
  end
  update(record)
  -- its beacons may now reach only ignored machines, or not any more
  local entity = record.entity
  if entity.type ~= "beacon" then
    for _, beacon in pairs(entity.get_beacons() or {}) do queue(beacon) end
  end
end

--- Automatic swaps (per machine or beacon, panel toggle or planner right-drag): the advice is
--- requested like the planner does, once it has stayed the same for msa-auto-steady-seconds, gains
--- at least msa-auto-min-gain, the last automatic swap here is msa-auto-cooldown-seconds ago, and
--- construction robots reach it from a logistic network that has the new modules. Otherwise
--- record.auto_note says what it waits for: "steady", "gain", "cooldown", "unreached", "short", "busy".
auto_request = function(record, result)
  local tick = game.tick
  local parts = {}
  for _, swap in pairs(result.swaps) do
    table.insert(parts, swap.count .. (swap.from or "+") .. (swap.from_quality or "") .. swap.to .. swap.to_quality)
  end
  local key = table.concat(parts, "|")
  if record.auto_key ~= key then record.auto_key, record.auto_since = key, tick end
  if result.gain < cfg.auto_min_gain then record.auto_note = "gain" return false end
  if record.auto_last and tick - record.auto_last < cfg.auto_cooldown * 60 then record.auto_note = "cooldown" return false end
  if tick - record.auto_since < cfg.auto_steady * 60 then record.auto_note = "steady" return false end
  local entity = record.entity
  if entity.item_request_proxy then record.auto_note = "busy" return false end
  if not entity.surface.platform then
    local network = entity.surface.find_logistic_networks_by_construction_area(entity.position, entity.force)[1]
    if not network then record.auto_note = "unreached" return false end
    local need = {}
    for _, swap in pairs(result.swaps) do
      local id = swap.to .. "/" .. swap.to_quality
      need[id] = need[id] or {name = swap.to, quality = swap.to_quality, count = 0}
      need[id].count = need[id].count + swap.count
    end
    for _, item in pairs(need) do
      if network.get_item_count{name = item.name, quality = item.quality} < item.count then record.auto_note = "short" return false end
    end
  end
  record.auto_note = nil
  if request_swaps({entity}) > 0 then
    record.auto_last, record.auto_key = tick, nil
    return true
  end
  return false
end

local function set_auto(record, on)
  mark_flag(record, "auto", on)
  record.auto_key, record.auto_note = nil, nil
  update(record)
end

--- turns automatic swaps on or off for the tracked machines and beacons among `entities`; returns
--- how many changed
local function set_auto_in(entities, on)
  local changed = 0
  for _, entity in pairs(entities) do
    local record = track(entity)
    if record and (storage.auto[record.unit] == true) ~= on then
      set_auto(record, on)
      changed = changed + 1
    end
  end
  return changed
end

local function cancel_swaps(entities)
  local cancelled = 0
  for _, entity in pairs(entities) do
    local record = entity.valid and entity.unit_number and storage.records[entity.unit_number]
    if record then
      local proxy = pending_proxy(record)
      if proxy then
        proxy.destroy()
        storage.pending[record.unit] = nil
        cancelled = cancelled + 1
        update(record)
      end
    end
  end
  return cancelled
end

--- the force's machines in a selected area (the tool itself selects no entities)
local function machines_in(event, player)
  return event.surface.find_entities_filtered{area = event.area, force = player.force, type = TYPES}
end

---------------------------------------------------------------- outlines while dragging the planner
-- storage.outlines: player index -> {mode = selection mode, objects = {unit -> render object}}
-- drag: machines with a swap to make (green: to productivity, orange: to speed)
-- shift-drag: machines with a requested swap that would be cancelled (red)
-- right-drag: machines and beacons that would get automatic swaps (blue)
-- shift-right-drag: machines and beacons whose automatic swaps would be turned off (grey)
local CANCEL_COLOR = {r = 1, g = 0.4, b = 0.3}
local AUTO_ON_COLOR = {r = 0.3, g = 0.6, b = 1}
local AUTO_OFF_COLOR = {r = 0.6, g = 0.6, b = 0.6}
local MODE = defines.selection_mode

local function outline_color(record, mode)
  if mode == MODE.alt_select then return pending_proxy(record) and CANCEL_COLOR or nil end
  if mode == MODE.reverse_select then return not storage.auto[record.unit] and AUTO_ON_COLOR or nil end
  if mode == MODE.alt_reverse_select then return storage.auto[record.unit] and AUTO_OFF_COLOR or nil end
  if record.sig == nil or record.sig == "pending" or record.sig:sub(1, 5) == "warn:" then return nil end
  return record.to_prod and TO_PROD_COLOR or TO_SPEED_COLOR
end

local function clear_outlines(index)
  local mine = storage.outlines and storage.outlines[index]
  if not mine then return end
  for _, object in pairs(mine.objects) do
    if object.valid then object.destroy() end
  end
  storage.outlines[index] = nil
end

local function show_outlines(event)
  if event.item ~= TOOL then return end
  local player = game.get_player(event.player_index)
  if not player then return end
  local mode = event.selection_mode
  local mine = storage.outlines[event.player_index]
  if mine and mine.mode ~= mode then
    clear_outlines(event.player_index)
    mine = nil
  end
  if not mine then
    mine = {mode = mode, objects = {}}
    storage.outlines[event.player_index] = mine
  end
  local objects, keep = mine.objects, {}
  for _, entity in pairs(machines_in(event, player)) do
    local record = entity.unit_number and storage.records[entity.unit_number]
    local color = record and outline_color(record, mode)
    if color then
      keep[record.unit] = true
      local object = objects[record.unit]
      if not (object and object.valid) then
        local box = entity.selection_box
        objects[record.unit] = rendering.draw_rectangle{
          color = color, width = 3, left_top = box.left_top, right_bottom = box.right_bottom,
          surface = entity.surface, players = {player},
        }
      end
    end
  end
  for unit, object in pairs(objects) do
    if not keep[unit] then
      if object.valid then object.destroy() end
      objects[unit] = nil
    end
  end
end

script.on_event(defines.events.on_player_start_selected_area, show_outlines)
script.on_event(defines.events.on_player_change_selected_area, show_outlines)
script.on_event(defines.events.on_player_cancel_selected_area, function(event) clear_outlines(event.player_index) end)
script.on_event(defines.events.on_player_cursor_stack_changed, function(event) clear_outlines(event.player_index) end)

script.on_event(defines.events.on_player_selected_area, function(event)
  if event.item ~= TOOL then return end
  clear_outlines(event.player_index)
  local player = game.get_player(event.player_index)
  if not player then return end
  local machines, modules, busy, supply = request_swaps(machines_in(event, player))
  if machines > 0 then
    player.print({"msa.requested", machines, modules})
  elseif busy == 0 then
    player.print({"msa.nothing"})
  end
  if busy > 0 then player.print({"msa.busy", busy}) end
  warn_supply(player, supply)
end)

script.on_event(defines.events.on_player_alt_selected_area, function(event)
  if event.item ~= TOOL then return end
  clear_outlines(event.player_index)
  local player = game.get_player(event.player_index)
  if not player then return end
  player.print({"msa.cancelled", cancel_swaps(machines_in(event, player))})
end)

-- right-drag: automatic swaps on, shift-right-drag: off
script.on_event(defines.events.on_player_reverse_selected_area, function(event)
  if event.item ~= TOOL then return end
  clear_outlines(event.player_index)
  local player = game.get_player(event.player_index)
  if not player then return end
  player.print({"msa.auto-on", set_auto_in(machines_in(event, player), true)})
end)

script.on_event(defines.events.on_player_alt_reverse_selected_area, function(event)
  if event.item ~= TOOL then return end
  clear_outlines(event.player_index)
  local player = game.get_player(event.player_index)
  if not player then return end
  player.print({"msa.auto-off", set_auto_in(machines_in(event, player), false)})
end)

---------------------------------------------------------------- machine window panel

local PANEL = "msa_panel"
local ANCHOR = {
  ["assembling-machine"] = defines.relative_gui_type.assembling_machine_gui,
  ["furnace"] = defines.relative_gui_type.furnace_gui,
  ["rocket-silo"] = defines.relative_gui_type.rocket_silo_gui,
  ["mining-drill"] = defines.relative_gui_type.mining_drill_gui,
  ["lab"] = defines.relative_gui_type.lab_gui,
  ["beacon"] = defines.relative_gui_type.beacon_gui,
}

local function percent(value) return string.format("%+.0f%%", value * 100) end

--- swaps the modules the advice names, using the player's own inventory; returns swapped, missing
local function swap_from_inventory(player, entity)
  local record = track(entity)
  if not record or pending_proxy(record) then return 0, 0 end
  local result = advise(entity, machine_info(entity), record)
  local main = player.get_main_inventory()
  if not (result and main) then return 0, 0 end
  local slots = entity.get_module_inventory()
  local swapped, missing, used = 0, 0, {}
  for _, swap in pairs(result.swaps) do
    local left = swap.count
    for slot = 1, #slots do
      if left == 0 then break end
      local stack = slots[slot]
      if not used[slot] and swap.fill and not stack.valid_for_read then
        -- an empty slot: put the module in
        if main.get_item_count{name = swap.to, quality = swap.to_quality} == 0 then break end
        if stack.set_stack{name = swap.to, quality = swap.to_quality, count = 1} then
          main.remove{name = swap.to, quality = swap.to_quality, count = 1}
          used[slot] = true
          swapped, left = swapped + 1, left - 1
        end
      elseif not used[slot] and not swap.fill and stack.valid_for_read and stack.name == swap.from and stack.quality.name == swap.from_quality then
        if main.get_item_count{name = swap.to, quality = swap.to_quality} == 0 then break end
        main.remove{name = swap.to, quality = swap.to_quality, count = 1}
        stack.set_stack{name = swap.to, quality = swap.to_quality, count = 1}
        local old = {name = swap.from, quality = swap.from_quality, count = 1}
        if player.insert(old) == 0 then
          entity.surface.spill_item_stack{position = player.position, stack = old, force = player.force}
        end
        used[slot] = true
        swapped, left = swapped + 1, left - 1
      end
    end
    missing = missing + left
  end
  if swapped > 0 then update(record) end
  return swapped, missing
end

local function have_count(player, swap)
  local main = player.get_main_inventory()
  return main and main.get_item_count{name = swap.to, quality = swap.to_quality} or 0
end

local function panel_state(player, entity)
  local record = track(entity)
  if not record then return nil end
  local skip = skip_reason(record, machine_info(entity))
  local pending = pending_proxy(record) ~= nil
  local beacon = entity.type == "beacon"
  local result, reason
  if not skip and not pending then result, reason = advise(entity, machine_info(entity), record) end
  if result and result.gain < cfg.min_gain then result, reason = nil, "optimal" end
  -- what holds the machine back, shown when it shapes the advice
  local measuring, use = false, nil
  if not skip and not pending and not beacon then
    if record.measured then
      use = supply_share(record, entity)
      if use and use >= BOTTLENECK then use = nil end
    else
      measuring = capacity_of(entity) ~= nil and (UNPOWERED[entity.status] and "power" or true)
    end
  end
  local warn = wasted_prod(entity)
  local auto = storage.auto[record.unit] == true
  local auto_note, auto_wait = auto and result and record.auto_note or nil, nil
  if auto_note == "steady" then
    auto_wait = math.max(0, math.ceil(cfg.auto_steady - (game.tick - (record.auto_since or game.tick)) / 60))
  elseif auto_note == "cooldown" then
    auto_wait = math.max(0, math.ceil(cfg.auto_cooldown - (game.tick - (record.auto_last or game.tick)) / 60))
  end
  local parts = {pending and "p" or "-", skip or "-", measuring and tostring(measuring) or "-", use and string.format("%.0f", use * 100) or "-",
    output_held(record) and "o" or "-", reason or "-", auto and "a" or "-", auto_note or "-", auto_wait or "-",
    warn and (warn.count .. ":" .. (warn.recipe or "-")) or "-"}
  if result then
    table.insert(parts, label(result))
    for _, swap in pairs(result.swaps) do table.insert(parts, have_count(player, swap)) end
  end
  return {record = record, pending = pending, result = result, skip = skip, use = use, measuring = measuring,
    output = use ~= nil and output_held(record), beacon = beacon, reason = reason, auto = auto, auto_note = auto_note,
    auto_wait = auto_wait, warn = warn, sig = table.concat(parts, "|")}
end

local function fill_panel(player, frame, entity, state)
  frame.clear()
  local inner = frame.add{type = "frame", style = "inside_shallow_frame_with_padding", direction = "vertical"}
  inner.style.maximal_width = 330
  local function line(caption, style)
    local l = inner.add{type = "label", caption = caption, style = style}
    l.style.single_line = false
    return l
  end
  inner.add{type = "checkbox", name = "msa_ignore", caption = {state.beacon and "msa.panel-ignore-beacon" or "msa.panel-ignore"},
    tooltip = {"msa.panel-ignore-tip"}, state = state.skip == "ignored"}
  inner.add{type = "checkbox", name = "msa_auto", caption = {"msa.panel-auto"}, tooltip = {"msa.panel-auto-tip"}, state = state.auto}
  local warn = state.warn
  if warn then
    local text
    if warn.beacon then
      text = {"msa.panel-beacon-prod-wasted", warn.count}
    elseif warn.recipe then
      text = {"msa.panel-prod-wasted", {"", "[recipe=" .. warn.recipe .. "] ", prototypes.recipe[warn.recipe].localised_name}, warn.count}
    else
      text = {"msa.panel-prod-wasted-machine", warn.count}
    end
    line(text).style.font_color = WARN_COLOR
  end
  if state.skip == "ignored" then
    line({"msa.panel-ignored"})
    return
  elseif state.skip == "excluded" then
    line({"msa.panel-excluded", {"mod-setting-name.msa-exclude-" .. machine_info(entity).family}})
    return
  end
  if state.pending then
    line({"msa.panel-pending"}, "bold_label")
    local buttons = inner.add{type = "flow", direction = "horizontal"}
    buttons.add{type = "button", name = "msa_cancel", caption = {"msa.panel-cancel"}}
    return
  end
  if state.beacon and not state.result then
    line({"msa.panel-beacon-" .. (state.reason or "empty")})
    return
  end
  if state.measuring then
    line({state.measuring == "power" and "msa.panel-measuring-power" or "msa.panel-measuring"})
    return
  end
  local result = state.result
  local use = state.use
  if use and use < IDLE then
    line({"msa.panel-idle"})
    return
  end
  if use then
    local busy = line({state.output and "msa.panel-busy-output" or (entity.type == "lab" and "msa.panel-busy-lab" or "msa.panel-busy"), string.format("%.0f%%", use * 100)})
    busy.style.font_color = {r = 0.7, g = 0.7, b = 0.7}
    if state.output then return end
  end
  if not result then
    line({"msa.panel-optimal"})
    return
  end
  line({"msa.panel-swap"}, "bold_label")
  local enough = true
  for _, swap in pairs(result.swaps) do
    local have = have_count(player, swap)
    if have < swap.count then enough = false end
    if swap.fill then
      line({"msa.panel-fill", swap.count, string.format("[item=%s,quality=%s]", swap.to, swap.to_quality)})
    else
      line(string.format("%d× [item=%s,quality=%s] → [item=%s,quality=%s]", swap.count, swap.from, swap.from_quality, swap.to, swap.to_quality))
    end
    local have_line = line({"msa.panel-have", have, string.format("[item=%s,quality=%s]", swap.to, swap.to_quality)})
    have_line.style.font_color = have >= swap.count and {r = 0.7, g = 0.7, b = 0.7} or {r = 1, g = 0.5, b = 0.4}
  end
  local gain_line
  if result.beacon then
    if result.machines == 1 then
      gain_line = line({"msa.panel-beacon-gain-one", string.format("+%.1f%%", result.gain * 100)}, "bold_label")
    else
      gain_line = line({"msa.panel-beacon-gain", string.format("+%.1f%%", result.gain * 100), result.machines,
        string.format("+%.1f%%", result.average * 100)}, "bold_label")
    end
  else
    gain_line = line({entity.type == "lab" and "msa.panel-gain-lab" or "msa.panel-gain", string.format("+%.1f%%", result.gain * 100)}, "bold_label")
  end
  gain_line.style.font_color = result.to_prod and TO_PROD_COLOR or TO_SPEED_COLOR
  if not result.beacon then
    line({"msa.panel-speed", percent(result.speed), percent(result.new_speed)})
    line({"msa.panel-prod", percent(result.prod), percent(result.new_prod)})
  end
  if state.auto_note then
    local note = line({"msa.panel-auto-" .. state.auto_note, state.auto_wait or "", string.format("%.0f%%", cfg.auto_min_gain * 100)})
    note.style.font_color = AUTO_ON_COLOR
  end
  local buttons = inner.add{type = "flow", direction = "horizontal"}
  local swap_button = buttons.add{type = "button", name = "msa_swap_inventory", caption = {"msa.panel-swap-inventory"},
    tooltip = {enough and "msa.panel-swap-inventory-tip" or "msa.panel-swap-inventory-short"}}
  swap_button.enabled = player.get_main_inventory() ~= nil
  buttons.add{type = "button", name = "msa_request", caption = {"msa.panel-request"}, tooltip = {"msa.panel-request-tip"}}
end

local function close_panel(player)
  local frame = player.gui.relative[PANEL]
  if frame then frame.destroy() end
  storage.panels[player.index] = nil
end

local function open_panel(player, entity)
  close_panel(player)
  local anchor_gui = ANCHOR[entity.type]
  local slots = entity.get_module_inventory()
  -- machines without module slots are tracked only for the beacons next to them: no panel
  if not anchor_gui or not (slots and #slots > 0) or not track(entity) then return end
  local frame = player.gui.relative.add{
    type = "frame", name = PANEL, caption = {"msa.panel-title"}, direction = "vertical",
    anchor = {gui = anchor_gui, position = defines.relative_gui_position.right},
  }
  local state = panel_state(player, entity)
  if state then fill_panel(player, frame, entity, state) end
  storage.panels[player.index] = {entity = entity, sig = state and state.sig}
end

local function refresh_panel(player)
  local open = storage.panels[player.index]
  local frame = player.gui.relative[PANEL]
  if not (open and frame and open.entity.valid) then
    close_panel(player)
    return
  end
  local state = panel_state(player, open.entity)
  if state and state.sig ~= open.sig then
    fill_panel(player, frame, open.entity, state)
    open.sig = state.sig
  end
end

script.on_event(defines.events.on_gui_opened, function(event)
  local player = game.get_player(event.player_index)
  if not player then return end
  local entity = event.entity
  if event.gui_type == defines.gui_type.entity and entity and entity.valid and ANCHOR[entity.type] then
    open_panel(player, entity)
  end
end)

script.on_event(defines.events.on_gui_closed, function(event)
  on_touched(event)
  local player = game.get_player(event.player_index)
  if player and event.gui_type == defines.gui_type.entity and storage.panels and storage.panels[player.index] then
    close_panel(player)
  end
end)

-- shift-right-click / shift-left-click (copy settings) also copies the ignore and automatic toggles
script.on_event(defines.events.on_entity_settings_pasted, function(event)
  local source, destination = event.source, event.destination
  if not (source and source.valid and destination and destination.valid) then return end
  local source_type = source.type == "entity-ghost" and source.ghost_type or source.type
  if not IS_MACHINE[source_type] then return end
  if destination.type == "entity-ghost" then
    if IS_MACHINE[destination.ghost_type] then
      for name in pairs(FLAGS) do tag_ghost(destination, name, flag_of(source, name)) end
    end
    return
  end
  if not IS_MACHINE[destination.type] then return end
  local to = track(destination)
  if not to then return end
  mark_flag(to, "auto", flag_of(source, "auto"))
  to.auto_key, to.auto_note = nil, nil
  set_ignored(to, flag_of(source, "ignored"))
  queue(destination) -- the paste usually changes the recipe too
  for index, open in pairs(storage.panels) do
    if open.entity == destination then
      local player = game.get_player(index)
      if player then refresh_panel(player) end
    end
  end
end)

script.on_event(defines.events.on_gui_checked_state_changed, function(event)
  local element = event.element
  if not (element and element.valid and (element.name == "msa_ignore" or element.name == "msa_auto")) then return end
  local player = game.get_player(event.player_index)
  local open = player and storage.panels[player.index]
  local entity = open and open.entity
  if not (entity and entity.valid) then return end
  local record = track(entity)
  if not record then return end
  if element.name == "msa_auto" then set_auto(record, element.state) else set_ignored(record, element.state) end
  refresh_panel(player)
end)

script.on_event(defines.events.on_gui_click, function(event)
  local element = event.element
  if not (element and element.valid) then return end
  local name = element.name
  if name ~= "msa_swap_inventory" and name ~= "msa_request" and name ~= "msa_cancel" then return end
  local player = game.get_player(event.player_index)
  local open = player and storage.panels[player.index]
  local entity = open and open.entity
  if not (entity and entity.valid) then return end
  if name == "msa_swap_inventory" then
    local swapped, missing = swap_from_inventory(player, entity)
    if missing > 0 then
      player.create_local_flying_text{text = {"msa.swapped-short", swapped, missing}, create_at_cursor = true}
    else
      player.create_local_flying_text{text = {"msa.swapped", swapped}, create_at_cursor = true}
    end
  elseif name == "msa_request" then
    local machines, modules, _, supply = request_swaps({entity})
    if machines > 0 then player.create_local_flying_text{text = {"msa.requested", machines, modules}, create_at_cursor = true} end
    warn_supply(player, supply)
  else
    cancel_swaps({entity})
  end
  refresh_panel(player)
end)

-- a request is done when its proxy is gone (robots finished, or it was mined); there is no event
-- for that, so pending machines are looked at once a second and re-checked when it happens
script.on_nth_tick(60, function()
  local pending = storage.pending
  if not pending then return end
  for unit, proxy in pairs(pending) do
    if not proxy.valid then
      local record = storage.records[unit]
      local entity = record and record.entity.valid and record.entity
      local now = entity and entity.item_request_proxy
      if now then
        -- robots took the old modules out and the game made a new request for the rest: still ours
        pending[unit] = now
      else
        pending[unit] = nil
        storage.queue[unit] = true
        if entity and entity.type == "beacon" then queue_receivers(entity) end
      end
    end
  end
end)

script.on_nth_tick(15, function()
  local panels = storage.panels
  if not panels or not next(panels) then return end
  for index in pairs(panels) do
    local player = game.get_player(index)
    if player and player.valid then refresh_panel(player) else panels[index] = nil end
  end
end)

-- for other mods (and tests): same as dragging / alt-dragging the planner over these entities
remote.add_interface(MOD, {
  request_swaps = function(entities) return request_swaps(entities) end,
  cancel_swaps = function(entities) return cancel_swaps(entities) end,
  swap_from_inventory = function(player, entity) return swap_from_inventory(player, entity) end,
  set_ignored = function(entity, ignored)
    local record = track(entity)
    if not record then return false end
    set_ignored(record, ignored)
    return true
  end,
  set_auto = function(entity, on)
    local record = track(entity)
    if not record then return false end
    set_auto(record, on)
    return true
  end,
  tag_blueprint = function(target, mapping) return tag_blueprint(target, mapping) end,
  -- for tests: what dragging the planner over `area` outlines (alt = alt-drag); returns {unit -> color}
  -- (mode: "select", "alt", "reverse" or "alt-reverse"; true means "alt")
  preview_selection = function(player_index, surface, area, alt)
    local modes = {select = MODE.select, alt = MODE.alt_select, reverse = MODE.reverse_select, ["alt-reverse"] = MODE.alt_reverse_select}
    local mode = alt == true and MODE.alt_select or modes[alt or "select"] or MODE.select
    show_outlines{item = TOOL, player_index = player_index, surface = surface, area = area, selection_mode = mode}
    local mine = storage.outlines[player_index]
    local out = {}
    for unit, object in pairs(mine and mine.objects or {}) do
      local c = object.color
      out[unit] = (c.b > 0.9 and "blue") or (c.r == c.g and c.g == c.b and "grey") or (c.g > 0.9 and "green")
        or (c.b < 0.25 and "orange") or "red"
    end
    return out
  end,
  clear_selection = function(player_index) clear_outlines(player_index) end,
  describe = function(entity)
    local record = track(entity)
    if not record then return nil end
    local machine = machine_info(entity)
    -- use: share of its capacity its inputs (or output) let the machine use; nil when it is the
    -- bottleneck or not measured yet (measured = false). supply: crafts per second it gets to do,
    -- capacity: crafts per second it could do, output_held: held back by a backed-up output,
    -- advice: what the badge shows (nil for none), wasted_prod: productivity modules that do nothing
    -- here ({count, item, recipe, beacon}, nil for none)
    local auto = storage.auto[record.unit] == true
    if entity.type == "beacon" then
      local advice, reason = analyse_beacon(entity, record)
      return {family = machine.family, skip = skip_reason(record, machine), pending = pending_proxy(record) ~= nil,
        reason = reason, advice = advice, auto = auto, auto_note = record.auto_note, wasted_prod = wasted_prod(entity)}
    end
    return {family = machine.family, skip = skip_reason(record, machine), pending = pending_proxy(record) ~= nil,
      auto = auto, auto_note = record.auto_note,
      measured = record.measured == true, use = record.measured and supply_share(record, entity) or nil,
      supply = record.supply, capacity = capacity_of(entity), output_held = output_held(record),
      advice = analyse(entity, machine, record), wasted_prod = wasted_prod(entity)}
  end,
  -- modules the force counts as made: {name -> {quality -> true}}
  made_modules = function(force)
    force = type(force) == "string" and game.forces[force] or force
    return storage.made and storage.made[force.index] or {}
  end,
})

script.on_event(defines.events.on_tick, function()
  if not storage.min_gain_5 then migrate_min_gain() end
  if not storage.tracks_174 then -- 1.7.4 tracks rocket silos, labs and machines without module slots
    storage.tracks_174 = true
    for _, surface in pairs(game.surfaces) do
      for _, entity in pairs(surface.find_entities_filtered{type = TYPES}) do track(entity) end
    end
  end
  -- queued checks first
  local pending = storage.queue
  if pending and next(pending) then
    storage.queue = {}
    for unit in pairs(pending) do
      local record = storage.records[unit]
      if record and record.entity.valid then update(record) end
    end
  end

  -- background sweep: every machine once per msa-pass-seconds
  local list = storage.list
  local count = list and #list or 0
  if count == 0 then return end
  local i = storage.cursor
  for _ = 1, math.min(count, math.ceil(count / (cfg.pass_seconds * 60))) do
    if #list == 0 then break end
    if i > #list then i = 1 end
    local record = list[i]
    if record.entity.valid then
      update(record)
      i = i + 1
    else
      destroy_renders(record)
      storage.records[record.unit] = nil
      for _, flag in pairs(FLAGS) do
        storage[flag.store][record.unit] = nil
        local at = storage[flag.at]
        if record.spot and at[record.spot] == record.unit then at[record.spot] = nil end
      end
      list[i] = list[#list]
      list[#list] = nil
    end
  end
  storage.cursor = i
end)

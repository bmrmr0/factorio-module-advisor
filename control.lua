-- Module Swap Advisor
-- Marks crafting machines and mining drills that would make more items per second if some
-- speed-category modules were swapped for productivity-category modules (or the other way
-- round), keeping each module's quality. Output rate is taken as
--   (1 + max(speed, -0.8)) * (1 + clamp(productivity + research, 0, recipe max))
-- which is what the game uses; other effects (power, pollution, quality) are ignored.
-- A machine that its inputs (or a full output) keep from working all the time can't use more
-- speed: its output is capped at what it makes now, plus some headroom (see measure).

local MOD = "module-swap-advisor"
local SPEED, PROD = "speed", "productivity"
local OTHER = {[SPEED] = PROD, [PROD] = SPEED}
local TYPES = {"assembling-machine", "furnace", "mining-drill"}
local MIN_SPEED = -0.8
local TO_PROD_COLOR = {r = 0.35, g = 1, b = 0.35}
local TO_SPEED_COLOR = {r = 1, g = 0.7, b = 0.2}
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
  cfg.exclude = {}
  for _, family in pairs(FAMILIES.list) do cfg.exclude[family] = g["msa-exclude-" .. family].value end
end

---------------------------------------------------------------- caches (rebuilt on load)

local modules        -- name -> {name, category, tier, spoils, primary_normal}; speed/productivity only
local by_category    -- category -> array of module records
local effect_cache   -- name .. "/" .. quality -> {speed, prod}
local machine_cache  -- entity name -> {cats, effects, offset}
local counterpart_cache
local recipe_cache   -- recipe name -> {name, max_prod, energy, cats, effects} or false
-- research bonuses are cached in storage.research (force index -> recipe name -> bonus): they can
-- change without an event, so a cache outside storage could differ between players and desync

local function reset_caches()
  modules, by_category, effect_cache, machine_cache, counterpart_cache, recipe_cache = nil, nil, {}, {}, {}, {}
end
reset_caches()

local function catalogue()
  if modules then return modules end
  modules, by_category = {}, {[SPEED] = {}, [PROD] = {}}
  for name, item in pairs(prototypes.get_item_filtered{{filter = "type", type = "module"}}) do
    local list = by_category[item.category]
    if list and not item.hidden then
      local effects = item.get_module_effects("normal") or {}
      local record = {
        name = name, category = item.category, tier = item.tier,
        spoils = (item.get_spoil_ticks() or 0) > 0,
        primary_normal = effects[item.category] or 0,
      }
      modules[name] = record
      table.insert(list, record)
    end
  end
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
    info = proto and {
      name = name,
      max_prod = proto.maximum_productivity or math.huge,
      energy = proto.energy,
      cats = proto.allowed_module_categories,
      effects = proto.allowed_effects,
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
  local key = recipe_name or MINING
  local bonus = per_force[key]
  if bonus == nil then
    local force = entity.force
    if recipe_name then
      local recipe = force.recipes[recipe_name]
      bonus = recipe and recipe.productivity_bonus or 0
    else
      bonus = force.mining_drill_productivity_bonus
    end
    per_force[key] = bonus
  end
  return bonus
end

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

--- the module of `category` to put in when taking out `removed` (both module records)
local function counterpart(category, removed, present_best, entity_name, machine, recipe)
  local present = present_best[category]
  local key = table.concat({category, removed.name, present and present.name or "", entity_name, recipe and recipe.name or ""}, "|")
  local cached = counterpart_cache[key]
  if cached ~= nil then return cached or nil end
  local pick
  local pref = modules[cfg.pref[category]]
  if pref and pref.category == category then
    pick = pref
  elseif present then
    pick = present
  else
    for _, candidate in pairs(by_category[category]) do
      if candidate.tier <= removed.tier and not candidate.spoils and allowed(candidate, machine, recipe) then
        if not pick or candidate.primary_normal > pick.primary_normal
            or (candidate.primary_normal == pick.primary_normal and candidate.tier > pick.tier) then
          pick = candidate
        end
      end
    end
  end
  if pick and not allowed(pick, machine, recipe) then pick = nil end
  counterpart_cache[key] = pick or false
  return pick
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

--- productivity a crafting machine gets on `recipe` (modules, beacons, base effect, research), capped
local function crafting_prod(entity, recipe)
  local effects = entity.effects or {}
  local prod = (effects.productivity or 0) + research_bonus(entity, recipe.name)
  return math.max(0, math.min(prod, recipe.max_prod))
end

-- what a machine waits for when it isn't working: its ingredients, or room for its products
local status = defines.entity_status
local STARVED = {
  [status.item_ingredient_shortage] = true, [status.fluid_ingredient_shortage] = true,
  [status.no_ingredients] = true, [status.no_input_fluid] = true, [status.low_input_fluid] = true,
}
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
  if entity.type == "mining-drill" then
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
  if entity.type == "mining-drill" then
    local capacity = capacity_of(entity)
    if not meter or meter.capacity ~= capacity then
      meter = {capacity = capacity, tick = tick, looks = 0, starved = 0, blocked = 0}
      record.meter = meter
    end
    look(meter, entity, tick)
    if tick - meter.tick >= USE_WINDOW and meter.looks >= 3 then
      if not meter.unpowered then
        -- a drill only ever waits for room for its output
        meter.starved = 0
        close_window(record, (meter.looks - meter.blocked) / meter.looks * capacity, capacity, meter)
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
  local done = (entity.products_finished + entity.bonus_progress) / (1 + prod) + entity.crafting_progress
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

--- returns nil, or {swaps = {{from, to, quality, count}...}, gain = fraction, to_prod = bool}.
--- `record` (optional) supplies what holds the machine back; an unmeasured machine gets no advice.
local function analyse(entity, machine, record)
  if record and not record.measured then return nil end
  local share = record and supply_share(record, entity)
  if share and (share < IDLE or output_held(record)) then return nil end
  local inventory = entity.get_module_inventory()
  if not inventory then return nil end
  local contents = inventory.get_contents()
  if #contents == 0 then return nil end
  catalogue()

  -- group the speed / productivity modules
  local groups, present_best = {}, {}
  for _, stack in pairs(contents) do
    local record_of = modules[stack.name]
    if record_of then
      table.insert(groups, {record = record_of, quality = stack.quality or "normal", count = stack.count})
      local best = present_best[record_of.category]
      if not best or record_of.tier > best.tier
          or (record_of.tier == best.tier and record_of.primary_normal > best.primary_normal) then
        present_best[record_of.category] = record_of
      end
    end
  end
  if #groups == 0 then return nil end

  local recipe, research, max_prod = nil, 0, math.huge
  if entity.type == "mining-drill" then
    research = research_bonus(entity, nil)
  else
    local name = recipe_name_of(entity)
    if not name then return nil end
    recipe = recipe_info(name)
    if not recipe then return nil end
    max_prod = recipe.max_prod
    research = research_bonus(entity, name)
  end

  -- candidate swaps: each group can swap 0..count modules for the counterpart of the other category
  local options = {}
  for _, group in pairs(groups) do
    local to = counterpart(OTHER[group.record.category], group.record, present_best, entity.name, machine, recipe)
    if to then
      local s_from, p_from = effects_of(group.record.name, group.quality)
      local s_to, p_to = effects_of(to.name, group.quality)
      table.insert(options, {group = group, to = to, ds = s_to - s_from, dp = p_to - p_from, x = 0})
    end
  end
  if #options == 0 then return nil end

  -- entity.effects is the machine's total (its modules, beacons, base effect); research comes on top.
  -- The reported speed is clamped at -80%; below that the real total is unknown and is taken as -80%.
  local effects = entity.effects or {}
  local base_speed = effects.speed or 0
  local base_prod = (effects.productivity or 0) + research

  -- a machine held back by its inputs (or its output) can't use more speed: crafts per second are
  -- capped at its supply, plus HEADROOM so that a swap to productivity doesn't make it the bottleneck
  local cap
  if share then cap = (1 + math.max(base_speed, MIN_SPEED)) * share * HEADROOM end

  local function rate(speed, prod)
    if speed < MIN_SPEED then speed = MIN_SPEED end
    if prod < 0 then prod = 0 elseif prod > max_prod then prod = max_prod end
    local crafts = 1 + speed
    if cap and crafts > cap then crafts = cap end
    return crafts * (1 + prod)
  end

  local current = rate(base_speed, base_prod)
  if current <= 0 then return nil end
  local best = current
  -- try every combination (usually a few groups of a few modules each); a tie keeps the
  -- combination found first, the one with the fewest swaps in the first groups
  local n, x, combinations = #options, {}, 1
  for _, option in pairs(options) do combinations = combinations * (option.group.count + 1) end
  if combinations > 4096 then -- huge modded machines: one group at a time
    for _ = 1, 8 do
      local changed = false
      for index, option in pairs(options) do
        for k = 0, option.group.count do
          local s, p = base_speed, base_prod
          for j, other in pairs(options) do
            local count = j == index and k or other.x
            s, p = s + count * other.ds, p + count * other.dp
          end
          local value = rate(s, p)
          if value > best * (1 + 1e-9) then best, option.x, changed = value, k, true end
        end
      end
      if not changed then break end
    end
    n = 0
  end
  local function search(i, s, p)
    if n == 0 then return end
    if i > n then
      local value = rate(s, p)
      if value > best * (1 + 1e-9) then
        best = value
        for j = 1, n do options[j].x = x[j] end
      end
      return
    end
    local option = options[i]
    for k = 0, option.group.count do
      x[i] = k
      search(i + 1, s + k * option.ds, p + k * option.dp)
    end
  end
  search(1, base_speed, base_prod)

  local gain = best / current - 1
  if gain <= 0 then return nil end
  local swaps, net_prod = {}, 0
  local new_speed, new_prod = base_speed, base_prod
  for _, option in pairs(options) do
    new_speed, new_prod = new_speed + option.x * option.ds, new_prod + option.x * option.dp
    if option.x > 0 then
      table.insert(swaps, {from = option.group.record.name, to = option.to.name, quality = option.group.quality, count = option.x})
      net_prod = net_prod + option.x * option.dp
    end
  end
  table.sort(swaps, function(a, b) return a.from .. a.quality < b.from .. b.quality end)
  local function clamp_prod(prod) return math.max(0, math.min(prod, max_prod)) end
  return {
    swaps = swaps, gain = gain, to_prod = net_prod > 0,
    speed = math.max(base_speed, MIN_SPEED), prod = clamp_prod(base_prod),
    new_speed = math.max(new_speed, MIN_SPEED), new_prod = clamp_prod(new_prod),
  }
end

---------------------------------------------------------------- overlay

local function label(result)
  local parts = {}
  for _, swap in pairs(result.swaps) do
    table.insert(parts, string.format("%d× [item=%s,quality=%s]→[item=%s,quality=%s]",
      swap.count, swap.from, swap.quality, swap.to, swap.quality))
  end
  return table.concat(parts, "  ") .. string.format("  +%.0f%%", result.gain * 100)
end

local BADGE_MIN_SCALE = 0.5 -- smallest badge, for 1-tile machines
local WHITE_SQUARE_SCALE = 3.2 -- utility/white_square is 10 px = 10/32 tile at scale 1
local PENDING_COLOR = {r = 0.7, g = 0.7, b = 0.7}

local function pending_proxy(record)
  local proxy = storage.pending[record.unit]
  if proxy and proxy.valid then return proxy end
  storage.pending[record.unit] = nil
  return nil
end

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
local function draw_badge(record, machine, result)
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
    width, color = #result.swaps * 1.45 + 1.4, result.to_prod and TO_PROD_COLOR or TO_SPEED_COLOR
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
  if not result then
    add("draw_text", {text = {"msa.pending"}, target = at(0, 0), color = color, scale = k,
      font = "default-bold", alignment = "center", vertical_alignment = "middle"})
  else
    local x = -half + 0.1
    for _, swap in pairs(result.swaps) do
      add("draw_text", {text = swap.count .. "×", target = at(x + 0.3, 0), color = WHITE, scale = 1.1 * k,
        font = "default-bold", alignment = "center", vertical_alignment = "middle"})
      add("draw_sprite", {sprite = "item/" .. swap.to, target = at(x + 0.95, 0), x_scale = 0.55 * k, y_scale = 0.55 * k, render_layer = "cursor"})
      if swap.quality ~= "normal" then
        add("draw_sprite", {sprite = "quality/" .. swap.quality, target = at(x + 0.75, 0.17), x_scale = 0.25 * k, y_scale = 0.25 * k, render_layer = "cursor"})
      end
      x = x + 1.45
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

local function update(record)
  local entity = record.entity
  local machine = machine_info(entity)
  local sig, result
  if skip_reason(record, machine) then
    sig = nil
  elseif pending_proxy(record) then
    sig = "pending"
  else
    measure(record, entity)
    result = analyse(entity, machine, record)
    if result and result.gain >= cfg.min_gain then sig = label(result) else result = nil end
  end
  local first = record.renders and record.renders[1]
  if sig == record.sig and (sig == nil or (first and first.valid)) then return end
  destroy_renders(record)
  record.sig = sig
  record.to_prod = result ~= nil and result.to_prod
  if sig then draw_badge(record, machine, result) end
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
  if not entity.get_module_inventory() then return nil end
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
  storage.outlines = storage.outlines or {}
  storage.research = storage.research or {}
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
  read_settings()
  rescan()
end)

script.on_load(read_settings)

script.on_configuration_changed(function()
  read_settings()
  reset_caches()
  storage.research = {}
  rescan()
  redraw_all()
end)

script.on_event(defines.events.on_runtime_mod_setting_changed, function(event)
  if event.setting:sub(1, 4) == "msa-" then
    read_settings()
    counterpart_cache = {}
    redraw_all()
  end
end)

local function forget_research() storage.research = {} end
script.on_event(defines.events.on_research_finished, forget_research)
script.on_event(defines.events.on_research_reversed, forget_research)
script.on_event(defines.events.on_technology_effects_reset, forget_research)
script.on_nth_tick(RESEARCH_REFRESH, forget_research)

-- the ignore toggle travels with the machine:
--   blueprints / copy-paste: a tag on the blueprint entity, read back from the ghost's tags when built
--   fast-replace / upgrades:  built where an ignored machine stood that is gone now
--                             (not when that one was mined by hand or by robots in an earlier tick)
--   destroyed:                the rebuild ghost gets the tag
--   cloned:                   copied from the source
local TAG = "msa_ignored"
local IS_MACHINE = {}
for _, type in pairs(TYPES) do IS_MACHINE[type] = true end

--- ignore flag of a machine or a machine ghost
local function flag_of(entity)
  if entity.type == "entity-ghost" then
    local tags = entity.tags
    return tags ~= nil and tags[TAG] == true
  end
  return entity.unit_number ~= nil and storage.ignored[entity.unit_number] == true
end

--- sets the flag and remembers where the machine stands (for replacements)
local function mark_ignored(record, ignored)
  local key = record.spot
  if not key and record.entity.valid then key = spot(record.entity); record.spot = key end
  if ignored then
    storage.ignored[record.unit] = true
    if key then storage.ignored_at[key] = record.unit end
  else
    storage.ignored[record.unit] = nil
    if key and storage.ignored_at[key] == record.unit then storage.ignored_at[key] = nil end
  end
end

local function tag_ghost(ghost, ignored)
  local tags = ghost.tags or {}
  tags[TAG] = ignored and true or nil
  ghost.tags = tags
end

-- built: machines are tracked and checked next tick; beacons re-check what they reach
local built_filters = {{filter = "type", type = "beacon"}}
for _, type in pairs(TYPES) do table.insert(built_filters, {filter = "type", type = type}) end
local function on_built(event)
  local entity = event.entity or event.destination
  if not (entity and entity.valid) then return end
  if entity.type == "beacon" then
    queue_receivers(entity)
    return
  end
  local record = track(entity)
  if not record then return end
  local inherit = event.tags ~= nil and event.tags[TAG] == true
  local source = event.source
  if source and source.valid and flag_of(source) then inherit = true end
  local key = spot(entity)
  local unit = storage.ignored_at[key]
  if unit and unit ~= record.unit then
    local old = storage.records[unit]
    if old and not old.entity.valid then
      if not old.mined or old.mined == game.tick then inherit = true end
    else
      storage.ignored_at[key] = nil -- stale
    end
  end
  if inherit then mark_ignored(record, true) end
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
-- an ignored machine being mined leaves its spot behind for a replacement built this tick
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
  if ghost and ghost.valid and event.unit_number and storage.ignored[event.unit_number] then
    tag_ghost(ghost, true)
  end
end)

--- marks the blueprint entities that come from ignored machines
local function tag_blueprint(target, mapping)
  local tagged = 0
  for index, entity in pairs(mapping) do
    if entity.valid and IS_MACHINE[entity.type] and flag_of(entity) then
      if pcall(target.set_blueprint_entity_tag, index, TAG, true) then tagged = tagged + 1 end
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
  if not next(storage.ignored) then return end
  local mapping = event.mapping
  mapping = mapping and mapping.valid and mapping.get()
  if not mapping or not next(mapping) then return end
  local target = blueprint_target(event, game.get_player(event.player_index))
  if target then tag_blueprint(target, mapping) end
end)

-- modules moved by hand: the machine (or the beacon's receivers) right away
local function on_touched(event)
  local entity = event.entity
  if not (entity and entity.valid) then return end
  if entity.type == "beacon" then queue_receivers(entity) else queue(entity) end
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
local MODULE_INVENTORY = {["mining-drill"] = defines.inventory.mining_drill_modules}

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
      if not used[slot] and stack.valid_for_read and stack.name == swap.from and stack.quality.name == swap.quality then
        used[slot] = true
        left = left - 1
        local position = {inventory = inventory_id, stack = slot - 1, count = 1}
        table.insert(removal_positions, position)
        table.insert(insert_positions, position)
      end
    end
    if #removal_positions > 0 then
      moved = moved + #removal_positions
      table.insert(removals, {id = {name = swap.from, quality = swap.quality}, items = {in_inventory = removal_positions}})
      table.insert(inserts, {id = {name = swap.to, quality = swap.quality}, items = {in_inventory = insert_positions}})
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
  for _, entity in pairs(entities) do
    local record = track(entity)
    if record and not pending_proxy(record) and not skip_reason(record, machine_info(entity)) then
      local result = analyse(entity, machine_info(entity), record)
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
  mark_ignored(record, ignored)
  if ignored then
    local proxy = pending_proxy(record)
    if proxy then
      proxy.destroy()
      storage.pending[record.unit] = nil
    end
  end
  update(record)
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
-- storage.outlines: player index -> {alt = bool, objects = {unit -> render object}}
-- drag: machines with a swap to make (green: to productivity, orange: to speed)
-- alt-drag: machines with a requested swap that would be cancelled (red)
local CANCEL_COLOR = {r = 1, g = 0.4, b = 0.3}

local function outline_color(record, alt)
  if alt then return pending_proxy(record) and CANCEL_COLOR or nil end
  if record.sig == nil or record.sig == "pending" then return nil end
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
  local alt = event.selection_mode == defines.selection_mode.alt_select
    or event.selection_mode == defines.selection_mode.alt_reverse_select
  local mine = storage.outlines[event.player_index]
  if mine and mine.alt ~= alt then
    clear_outlines(event.player_index)
    mine = nil
  end
  if not mine then
    mine = {alt = alt, objects = {}}
    storage.outlines[event.player_index] = mine
  end
  local objects, keep = mine.objects, {}
  for _, entity in pairs(machines_in(event, player)) do
    local record = entity.unit_number and storage.records[entity.unit_number]
    local color = record and outline_color(record, alt)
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

---------------------------------------------------------------- machine window panel

local PANEL = "msa_panel"
local ANCHOR = {
  ["assembling-machine"] = defines.relative_gui_type.assembling_machine_gui,
  ["furnace"] = defines.relative_gui_type.furnace_gui,
  ["mining-drill"] = defines.relative_gui_type.mining_drill_gui,
}

local function percent(value) return string.format("%+.0f%%", value * 100) end

--- swaps the modules the advice names, using the player's own inventory; returns swapped, missing
local function swap_from_inventory(player, entity)
  local record = track(entity)
  if not record or pending_proxy(record) then return 0, 0 end
  local result = analyse(entity, machine_info(entity), record)
  local main = player.get_main_inventory()
  if not (result and main) then return 0, 0 end
  local slots = entity.get_module_inventory()
  local swapped, missing, used = 0, 0, {}
  for _, swap in pairs(result.swaps) do
    local left = swap.count
    for slot = 1, #slots do
      if left == 0 then break end
      local stack = slots[slot]
      if not used[slot] and stack.valid_for_read and stack.name == swap.from and stack.quality.name == swap.quality then
        if main.get_item_count{name = swap.to, quality = swap.quality} == 0 then break end
        main.remove{name = swap.to, quality = swap.quality, count = 1}
        stack.set_stack{name = swap.to, quality = swap.quality, count = 1}
        local old = {name = swap.from, quality = swap.quality, count = 1}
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
  return main and main.get_item_count{name = swap.to, quality = swap.quality} or 0
end

local function panel_state(player, entity)
  local record = track(entity)
  if not record then return nil end
  local skip = skip_reason(record, machine_info(entity))
  local pending = pending_proxy(record) ~= nil
  local result = not skip and not pending and analyse(entity, machine_info(entity), record) or nil
  if result and result.gain < cfg.min_gain then result = nil end
  -- how busy the machine is, shown when it limits the advice
  -- what holds the machine back, shown when it shapes the advice
  local measuring, use = false, nil
  if not skip and not pending then
    if record.measured then
      use = supply_share(record, entity)
      if use and use >= BOTTLENECK then use = nil end
    else
      measuring = capacity_of(entity) ~= nil and (UNPOWERED[entity.status] and "power" or true)
    end
  end
  local parts = {pending and "p" or "-", skip or "-", measuring and tostring(measuring) or "-", use and string.format("%.0f", use * 100) or "-",
    output_held(record) and "o" or "-"}
  if result then
    table.insert(parts, label(result))
    for _, swap in pairs(result.swaps) do table.insert(parts, have_count(player, swap)) end
  end
  return {record = record, pending = pending, result = result, skip = skip, use = use, measuring = measuring,
    output = use ~= nil and output_held(record), sig = table.concat(parts, "|")}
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
  inner.add{type = "checkbox", name = "msa_ignore", caption = {"msa.panel-ignore"}, tooltip = {"msa.panel-ignore-tip"},
    state = state.skip == "ignored"}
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
    local busy = line({state.output and "msa.panel-busy-output" or "msa.panel-busy", string.format("%.0f%%", use * 100)})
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
    line(string.format("%d× [item=%s,quality=%s] → [item=%s,quality=%s]", swap.count, swap.from, swap.quality, swap.to, swap.quality))
    local have_line = line({"msa.panel-have", have, string.format("[item=%s,quality=%s]", swap.to, swap.quality)})
    have_line.style.font_color = have >= swap.count and {r = 0.7, g = 0.7, b = 0.7} or {r = 1, g = 0.5, b = 0.4}
  end
  local gain_line = line({"msa.panel-gain", string.format("+%.1f%%", result.gain * 100)}, "bold_label")
  gain_line.style.font_color = result.to_prod and TO_PROD_COLOR or TO_SPEED_COLOR
  line({"msa.panel-speed", percent(result.speed), percent(result.new_speed)})
  line({"msa.panel-prod", percent(result.prod), percent(result.new_prod)})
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
  if not anchor_gui or not track(entity) then return end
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

-- shift-right-click / shift-left-click (copy settings) also copies the ignore toggle
script.on_event(defines.events.on_entity_settings_pasted, function(event)
  local source, destination = event.source, event.destination
  if not (source and source.valid and destination and destination.valid) then return end
  local source_type = source.type == "entity-ghost" and source.ghost_type or source.type
  if not IS_MACHINE[source_type] then return end
  if destination.type == "entity-ghost" then
    if IS_MACHINE[destination.ghost_type] then tag_ghost(destination, flag_of(source)) end
    return
  end
  if not IS_MACHINE[destination.type] then return end
  local to = track(destination)
  if not to then return end
  set_ignored(to, flag_of(source))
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
  if not (element and element.valid and element.name == "msa_ignore") then return end
  local player = game.get_player(event.player_index)
  local open = player and storage.panels[player.index]
  local entity = open and open.entity
  if not (entity and entity.valid) then return end
  local record = track(entity)
  if not record then return end
  set_ignored(record, element.state)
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
      pending[unit] = nil
      storage.queue[unit] = true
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
  tag_blueprint = function(target, mapping) return tag_blueprint(target, mapping) end,
  -- for tests: what dragging the planner over `area` outlines (alt = alt-drag); returns {unit -> color}
  preview_selection = function(player_index, surface, area, alt)
    show_outlines{item = TOOL, player_index = player_index, surface = surface, area = area,
      selection_mode = alt and defines.selection_mode.alt_select or defines.selection_mode.select}
    local mine = storage.outlines[player_index]
    local out = {}
    for unit, object in pairs(mine and mine.objects or {}) do
      local c = object.color
      out[unit] = (c.g > 0.9 and "green") or (c.b < 0.25 and "orange") or "red"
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
    -- advice: what the badge shows (nil for none)
    return {family = machine.family, skip = skip_reason(record, machine), pending = pending_proxy(record) ~= nil,
      measured = record.measured == true, use = record.measured and supply_share(record, entity) or nil,
      supply = record.supply, capacity = capacity_of(entity), output_held = output_held(record),
      advice = analyse(entity, machine, record)}
  end,
})

script.on_event(defines.events.on_tick, function()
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
      storage.ignored[record.unit] = nil
      if record.spot and storage.ignored_at[record.spot] == record.unit then storage.ignored_at[record.spot] = nil end
      list[i] = list[#list]
      list[#list] = nil
    end
  end
  storage.cursor = i
end)

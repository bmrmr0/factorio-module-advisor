data:extend({
  {
    type = "selection-tool",
    name = "msa-swap-planner",
    icon = "__base__/graphics/icons/productivity-module-3.png",
    icon_size = 64,
    subgroup = "tool",
    order = "c[automated-construction]-z[msa-swap-planner]",
    stack_size = 1,
    flags = {"only-in-cursor", "not-stackable", "spawnable"},
    hidden = true,
    -- the game's own highlighting can only filter by entity type, so the tool selects an area and
    -- the mod outlines just the machines that would get a swap while you drag (pre-selection events)
    send_pre_selection_events = true,
    select = {
      border_color = {r = 0.35, g = 1, b = 0.35},
      cursor_box_type = "entity",
      mode = {"nothing"},
    },
    alt_select = {
      border_color = {r = 1, g = 0.4, b = 0.3},
      cursor_box_type = "not-allowed",
      mode = {"nothing"},
    },
    -- right-drag / shift-right-drag: automatic swaps on / off
    reverse_select = {
      border_color = {r = 0.3, g = 0.6, b = 1},
      cursor_box_type = "entity",
      mode = {"nothing"},
    },
    alt_reverse_select = {
      border_color = {r = 0.6, g = 0.6, b = 0.6},
      cursor_box_type = "not-allowed",
      mode = {"nothing"},
    },
  },
  {
    type = "shortcut",
    name = "msa-swap-planner",
    order = "b[blueprints]-z[msa-swap-planner]",
    action = "spawn-item",
    item_to_spawn = "msa-swap-planner",
    icon = "__base__/graphics/icons/productivity-module-3.png",
    icon_size = 64,
    small_icon = "__base__/graphics/icons/productivity-module-3.png",
    small_icon_size = 64,
  },
})

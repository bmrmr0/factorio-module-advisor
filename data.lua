local TYPES = {"assembling-machine", "furnace", "mining-drill"}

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
    select = {
      border_color = {r = 0.35, g = 1, b = 0.35},
      cursor_box_type = "entity",
      mode = {"same-force", "entity-with-owner"},
      entity_type_filters = TYPES,
    },
    alt_select = {
      border_color = {r = 1, g = 0.4, b = 0.3},
      cursor_box_type = "not-allowed",
      mode = {"same-force", "entity-with-owner"},
      entity_type_filters = TYPES,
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

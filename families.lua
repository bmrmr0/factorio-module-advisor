-- Machine families for the exclude settings. A machine belongs to the first family in this
-- list whose crafting category it has; modded copies (Quality Assurance's AMS machines,
-- recycler 2/3, Rigor Module variants) share their original's categories, so they land in the
-- same family. Category names are compared after dropping a "__mod" suffix and a "-<number>"
-- suffix (recycling-2 -> recycling).
return {
  order = {
    {"recycling", "recycler"},
    {"upcycling", "quality-machine"},
    {"relabeling", "quality-machine"},
    {"calibration", "quality-machine"},
    {"crushing", "crusher"},
    {"cryogenics", "cryogenic-plant"},
    {"fulgoran-cryogenics", "cryogenic-plant"},
    {"electromagnetics", "electromagnetic-plant"},
    {"metallurgy", "foundry"},
    {"organic", "biochamber"},
    {"centrifuging", "centrifuge"},
    {"oil-processing", "oil-refinery"},
    {"chemistry", "chemical-plant"},
    {"smelting", "furnace"},
    {"crafting", "assembler"},
  },
  -- every family has a setting "msa-exclude-<family>"; mining drills (and pumpjacks), labs and beacons by type
  list = {
    "assembler", "chemical-plant", "oil-refinery", "furnace", "foundry", "electromagnetic-plant",
    "cryogenic-plant", "biochamber", "centrifuge", "crusher", "recycler", "quality-machine",
    "mining-drill", "lab", "beacon", "other",
  },
}

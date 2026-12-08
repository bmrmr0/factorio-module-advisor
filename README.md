# Module Swap Advisor

A Factorio 2.1 mod that tells you when swapping modules would make a machine produce more items per second, and lets construction robots do the swaps for you. It compares speed modules with productivity modules, and modules of the same kind with each other (speed module 3 with an overclock module, for example). A lower tier is only suggested where it costs less productivity: speed module 3 in place of an overclock module. Machines and beacons both get advice.

Only modules your force has made are suggested, at the qualities it made them in. When a beacon is removed or research changes the numbers, the advice updates.

## Features

- **Badge on the machine.** Machines that would gain from a swap get a small dark badge along their top edge. It shows how many modules to swap, which module to put in, and the gain in output.
- **Side panel.** Opening a machine shows the exact swap, how many of the needed modules you are carrying, and speed and productivity before and after. Two buttons:
  - **Swap from inventory** does the swap right away with modules from your inventory.
  - **Request robots** asks construction robots to do it.
- **Swap planner** (shortcut bar). Drag it over an area to have robots make every suggested swap. Shift-drag cancels pending requests. It warns when machines are outside every construction robot area, or when the logistic network has too few of the new modules. Right-drag turns on automatic swaps for the machines and beacons in the area, shift-right-drag turns them off.
- **Automatic swaps.** "Request module swaps automatically" in the side panel (off by default) has robots make the advised swap by themselves. To keep modules from moving back and forth, a swap is only requested once the same advice has held for 30 seconds, when it gains at least 5 %, at most once per 10 minutes per machine, and only when the logistic network has the new modules. All three are settings. The toggle travels with the machine like the ignore toggle.
- **Ignore toggle** in the side panel. An ignored machine gets no badge, and the planner skips it. The toggle is kept through:
  - copy-pasting settings (shift-right-click / shift-left-click)
  - Ctrl+C / Ctrl+V, Ctrl+X and blueprints
  - upgrades
  - clones
  - rebuilding a destroyed machine from its ghost
- **Exclude whole machine types** in Mod settings → Map. Examples are recyclers, crushers, quality machines and cryogenic plants. Modded variants such as AMS machines and higher-tier recyclers are grouped with their base type.
- **Beacons.** A beacon gets advice only when every machine it reaches would make more items per second. Productivity modules are only suggested for beacons that accept them (vanilla beacons don't). Rocket silos are checked like other machines; a silo with a finished rocket waiting to launch gets no advice. Labs are checked too; a lab without research to do or without science packs counts as idle. Machines without module slots that still take beacon effects (some modded machines) get no advice of their own, but count when a beacon reaching them is checked. A beacon whose machines are all ignored or excluded is left alone too.
- **Empty slots.** Empty module slots get a "+2× [module]" suggestion when they look forgotten: the machine or beacon has other modules, or most machines within 32 tiles making the same thing have modules. A line left empty on purpose stays quiet. An empty beacon gets the module most beacons around it hold, in the same quality, when more than half of the beacons within 32 tiles have modules. Other fills use the quality of the best module already there, and the panel, planner and inventory button fill the slots like a swap.
- **Wasted productivity modules.** A red "no effect" badge marks productivity modules that do nothing: in a machine whose recipe gets nothing from productivity (an item recycled into itself, module calibration), or in a beacon whose machines all have such recipes. If the machine also has a swap to suggest, the swap badge shows and the warning is only in the side panel.
- **Modules made.** The mod reads your force's production statistics, so any module made in an assembler or by hand counts. Modules sitting in a machine or beacon count too. When you add the mod to an existing save, everything made before counts.

Overclock modules (e.g. from Cerys) count as speed modules.

## How the gain is calculated

Output rate = (1 + speed) × (1 + productivity), where:

- speed is clamped at −80 %, as the game does;
- productivity includes recipe productivity research and is capped at the recipe's maximum.

Extra speed only helps a machine that is busy all the time. The mod watches each machine for a while before giving advice, counting only time at full power (a brownout would make every machine look held back): how many crafts it gets done against what its speed allows, or for mining drills how often their output is blocked, or for labs how often they are researching. A machine busy less than 93 % of the time is held back by its inputs or its output, and the mod remembers how many crafts per second those allow (it counts as busy again from 97 %, so the advice doesn't flicker). That number stays the same when modules are swapped, so advice still holds after you follow it. For such a machine, crafts per second are capped at that supply plus 10 % headroom: it never gets advice to swap to speed, and a swap to productivity never makes it the bottleneck. A new machine, or one whose recipe changed, gets advice after about half a minute. A machine whose output is backed up (even part of the time) gets no advice: more productivity would only let it make the same products from fewer crafts. Almost idle machines get no advice.

Module, beacon and quality effects are read from the game itself, so modded modules work too. Beacons that reach the same machine change one at a time; the swap planner plans machines first, then beacons one by one, each counting the swaps already requested in that drag.

## Settings

| Setting | Default | |
|---|---|---|
| Show only in alt mode | on | |
| Minimum gain to show (%) | 5 | Smaller gains are not shown |
| Seconds per full re-check | 5 | How long one background pass over all machines takes. Higher is lighter on UPS. |
| Speed / Productivity module to suggest | (blank) | The only module of that kind to suggest. Blank picks whichever module you have made raises output most. |
| Compare modules of the same kind | on | Off: only swaps between speed and productivity modules |
| Suggest modules for empty slots | on | Only for slots that look forgotten (see above) |
| Only suggest modules you have made | on | Off: any module whose recipe is unlocked, at any unlocked quality |
| Quality of suggested modules | Same quality | Any quality also suggests modules of other qualities |
| Automatic swaps: minimum gain (%) | 5 | |
| Automatic swaps: seconds the advice must hold | 30 | |
| Automatic swaps: seconds between swaps of one machine | 600 | |
| Exclude … | off | One per machine type, and one for beacons |

## Remote interface

Other mods can call these on `remote.call("module-swap-advisor", …)`:

- `request_swaps(entities)`
- `cancel_swaps(entities)`
- `swap_from_inventory(player, entity)`
- `set_ignored(entity, bool)`
- `set_auto(entity, bool)`
- `describe(entity)`
- `made_modules(force)`

## Building

Zip the repository contents into a folder named `module-swap-advisor_<version>` (the version from `info.json`). Put the zip in your Factorio `mods` folder.

## License

MIT, see [LICENSE](LICENSE). This covers the code only. `thumbnail.png` is made from Factorio icons, which are © Wube Software and used under the Factorio terms for mods. Its text is set in Titillium Web (SIL Open Font License).

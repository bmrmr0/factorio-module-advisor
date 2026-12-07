# Module Swap Advisor

A Factorio 2.1 mod that tells you when swapping speed modules for productivity modules (or the other way round) would make a machine produce more items per second, and lets construction robots do the swaps for you.

Swaps are only suggested between modules of the same tier and quality. When a beacon is removed or research changes the numbers, the advice updates.

## Features

- **Badge on the machine.** Machines that would gain from a swap get a small dark badge along their top edge. It shows how many modules to swap, which module to put in, and the gain in output.
- **Side panel.** Opening a machine shows the exact swap, how many of the needed modules you are carrying, and speed and productivity before and after. Two buttons:
  - **Swap from inventory** does the swap right away with modules from your inventory.
  - **Request robots** asks construction robots to do it.
- **Swap planner** (shortcut bar). Drag it over an area to have robots make every suggested swap. Alt-drag cancels pending requests. It warns when machines are outside every construction robot area, or when the logistic network has too few of the new modules.
- **Ignore toggle** in the side panel. An ignored machine gets no badge, and the planner skips it. The toggle is kept through:
  - copy-pasting settings (shift-right-click / shift-left-click)
  - Ctrl+C / Ctrl+V, Ctrl+X and blueprints
  - upgrades
  - clones
  - rebuilding a destroyed machine from its ghost
- **Exclude whole machine types** in Mod settings → Map. Examples are recyclers, crushers, quality machines and cryogenic plants. Modded variants such as AMS machines and higher-tier recyclers are grouped with their base type.

Overclock modules (e.g. from Cerys) count as speed modules.

## How the gain is calculated

Output rate = (1 + speed) × (1 + productivity), where:

- speed is clamped at −80 %, as the game does;
- productivity includes recipe productivity research and is capped at the recipe's maximum.

Extra speed only helps a machine that is busy all the time. The mod watches each machine for a while before giving advice, counting only time at full power (a brownout would make every machine look held back): how many crafts it gets done against what its speed allows, or for mining drills how often their output is blocked. A machine busy less than 93 % of the time is held back by its inputs or its output, and the mod remembers how many crafts per second those allow (it counts as busy again from 97 %, so the advice doesn't flicker). That number stays the same when modules are swapped, so advice still holds after you follow it. For such a machine, crafts per second are capped at that supply plus 10 % headroom: it never gets advice to swap to speed, and a swap to productivity never makes it the bottleneck. A new machine, or one whose recipe changed, gets advice after about half a minute. A machine whose output is backed up (even part of the time) gets no advice: more productivity would only let it make the same products from fewer crafts. Almost idle machines get no advice.

Module, beacon and quality effects are read from the game itself, so modded modules work too.

## Settings

| Setting | Default | |
|---|---|---|
| Show only in alt mode | on | |
| Minimum gain to show (%) | 1 | Smaller gains are not shown |
| Seconds per full re-check | 5 | How long one background pass over all machines takes. Higher is lighter on UPS. |
| Speed / Productivity module to suggest | (blank) | Internal module name to suggest. Blank picks the best one already in use. |
| Exclude … | off | One per machine type |

## Remote interface

Other mods can call these on `remote.call("module-swap-advisor", …)`:

- `request_swaps(entities)`
- `cancel_swaps(entities)`
- `swap_from_inventory(player, entity)`
- `set_ignored(entity, bool)`
- `describe(entity)`

## Building

Zip the repository contents into a folder named `module-swap-advisor_<version>` (the version from `info.json`). Put the zip in your Factorio `mods` folder.

## License

MIT, see [LICENSE](LICENSE). This covers the code only. `thumbnail.png` is made from Factorio icons, which are © Wube Software and used under the Factorio terms for mods. Its text is set in Titillium Web (SIL Open Font License).

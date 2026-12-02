# Changelog

Newest first. Entries for 1.0.0 and 1.1.0 were written afterwards from the repository's commit history. Dates are commit dates.

## 1.1.1 (2026-12-02)

- Updated for WoW 12.1.7.
- Tales, the story scenarios added in 12.1.7, use the same entrance and difficulty picker as delves. The addon now checks for an active Tale, so the counter stays hidden in them instead of treating them as delves.
- `/mcc` now also shows whether a Tale is active, next to the other detection values.

## 1.1.0 (2026-08-14)

- Fixed Dundun's Favor walk-over pickups not counting in Midnight 12.1: the Midnight **Chunk of Companion Experience** is now recognized. Chunks are also matched by name, so other quality variants count too (English clients only; other languages rely on the item IDs).
- The hidden server-side curiosity tracker now counts any pickup that the loot window and chunk detection missed, so curiosity variants the addon doesn't know yet still count. When the tracker and a loot or chunk message report the same pickup within 3 seconds, it counts once. Before, the tracker only printed a debug warning.
- Added `/mcc scale 0.5-3` to resize the counter. The scale is saved, and `/mcc` shows the current value.
- `/mcc debug` now also logs item names of what you loot, every currency change, currency chat messages and your spell casts inside delves, to help identify new pickup variants.

## 1.0.0 (2026-08-14)

- First release: a small counter showing how many Mislaid Curiosities you have collected in the current delve run. It appears only inside delves.
- The count resets every time you enter a delve. A `/reload` or relog inside the delve keeps it.
- Counts curiosities looted from the loot window, each one only once, even if you close a half-looted curiosity and open it again.
- Counts walk-over pickups with the Dundun's Favor curio, which consume curiosities without a loot window. Chunks of Companion Experience that come out of a loot window, such as from Sturdy Chests, are not counted.
- Drag to move the counter, `/mcc lock` to make it click-through, `/mcc resetpos` to move it back to its default position.
- `/mcc` shows the status and a detection diagnostic, and `/mcc reset` resets the current run.
- `/mcc debug` logs loot sources, item IDs and tracker changes, and warns when the server tracked a pickup that the addon did not count.
- `/mcc currency` (experimental) counts using only the hidden server-side curiosity tracker.

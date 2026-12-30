# Compare Ultra lighting presets on Mac

Quit Alice first. The regular launch is `build/Alice.app/Contents/MacOS/alice --ultra`. For live comparisons, run `tools/alice-look` instead. It uses the same [Ultra preset](mac-looking-glass.md) with live controls and one bounce at Performance quality. It does not change the renderer defaults for ordinary launches. Use `--dry-run` to see the equivalent `open` command.

| Preset | Local color / portrait | What to look for |
| --- | --- | --- |
| `local` (Ultra and launcher default) | 100 / 100 | Map-authored light colors, softer mist near lamps, less sheen on dry stone. Look for reflections on tile and ice. |
| `depth` | 75 / 100 | Stylized cyan and gold lights, broader glow and blue in distant shadows. |
| `classic` | 0 / 0 | Previous Looking Glass treatment and character materials, **not** the original game. |

For an [original comparison](mac-comparison.md), start **instead** with `tools/alice-look --compare --map wchess2`. Original Metal is on the left. The chosen treatment is on the right. Try `hedge2` to compare the original red gate relief with the optional gold seal in `depth`, `garden4` for blue ice or `centipede2` for the cave. Omit `--map` to start normally.

With the game still running, switch the right side (or a single enhanced view) from Terminal:

```sh
tools/alice-look local --live
tools/alice-look classic --live
tools/alice-look depth --live
```

The launcher enables `--control`. Live switching requires one such session; it updates only the color and portrait settings that differ. Give the temporal filters a moment to settle. In the console, use `set r_ptLocalColor 75` to try distant moonlight and `set r_ptLocalColor 100` to restore the default. Neither changes `r_ptPortrait`.

## Visual review

Compare the same camera and tick from the [campaign runs](mac-comparison.md) under `build/campaign-check{,-depth,-local}/shots/`. For staged portraits, run `python3 tools/test-mac-compare.py --app --map wchess2` and inspect `build/compare-app/wchess2-portrait-*.ppm`. Keep these captures private. The automated checks verify settings and renderer behavior, not which look to prefer.

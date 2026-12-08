# RTL / Persian on Ghostty 1.4.0 — status

Branch `rtl-persian`, based on `v1.4.0`. Not pushed.

**App:** `macos/build/ReleaseLocal/Ghostty.app` (ReleaseFast, Xcode 26.2, Zig 0.17.0 via mise).
`/Applications/Ghostty.app` was not touched.

## What was ported, from where

| Commit | Source |
|---|---|
| `font: port RTL/BiDi shaping …` | Squash of all 29 commits of `real0x0a1/feat/rtl-bidi` (author kept). It already carries DiaaEddin's #11079 + itijah v0.2.1 (the #14142 LTR fast path and tashkeel fixes), nagieeb0's per-cell colour fix, and AryanHamedani's font memo + row skip. |
| `config: add bidi option` | New. |
| `font: keep RTL text inside pane borders and joined across style changes` | Border split: idea and border list from LordVersA's `rtl-support` branch (#11079 thread), reimplemented in one line. Mid-word joining: fixes the open bug rachadaccoumeh reported on #11079. |
| `font/coretext: assert the real CoreText lam-alef layout` | Fixes a ported test that had never been run on macOS. |
| `benchmark: add shaper-rows …` (2) | Cherry-picked from AryanHamedani's `benchmark/shaper-rows` (author kept). |
| `font: run non-RTL rows through upstream's run iterator verbatim` | New, for performance. |

## Conflicts and adaptations

- **itijah is vendored** in `pkg/itijah` (v0.2.1, MIT, `src/` only). Its `build.zig` and pinned uucode don't build under Zig 0.17. Zig 0.17 fixes were applied (`.{}` → `.empty`). It is wired as a plain module using Ghostty's singleton `uucode_mod`. `build.zig.zon` is unchanged, and libghostty-vt doesn't import it.
- `uucode_config.zig`: the bidi fields use 1.4.0's string syntax. In `GhosttyZig`/`SharedDeps`, 1.4.0's singleton uucode was kept.
- `run.zig`: the ZWNJ font-coverage skip was merged into 1.4.0's new candidate loop.
- Zig 0.17: `**` → `@splat`, and test `Terminal.init` now takes `testing.io`.

## Fixes beyond the port

- **Pane borders (herdr/tmux/vim, TUI tables):** box-drawing verticals go into UAX #9 as LRM. With the LTR base, each segment then acts as its own paragraph, so RTL text never swaps across `│`.
- **Joining under Claude Code:** inside RTL runs, only bold/italic changes split a run. Colour, inverse, underline, cursor and selection changes no longer split it. Before this, Claude Code's inverse-video cursor broke the word it sat in.

## Config

`bidi = true | false`. The default is `true`. `false` sends every row down upstream's own run iterator and turns off the cursor and mouse mapping and the ZWNJ coverage tweak. No options were renamed or removed.

## Tests

- `zig build test`: **4115 passed, 26 skipped, 0 failed** (macOS, CoreText).
- New tests: border segments, mid-word inverse/colour, cursor inside an RTL word, `bidi=false` giving only LTR runs, and the SIMD quick-reject.
- Manual check: `sh test/rtl/persian.sh` covers ZWNJ, lam-alef, پ چ ژ گ, mixed text, numbers, styles, a box table and a pane border.
  - The app ran it, but **the screenshot came out black**: this terminal has no macOS Screen Recording permission. Visual output is **not verified by eye**.

## Performance

`ghostty-bench +shaper-rows`, 120×80, 500 passes, setup subtracted. Base/RTL runs were interleaved, median of 22 runs.

| input | mode | v1.4.0 | rtl-persian | ratio |
|---|---|---|---|---|
| ASCII source | runs | 16.46 ms | 18.15 ms | 1.10× |
| ASCII source | shape | 145.08 ms | 146.13 ms | 1.007× |
| ASCII + SGR | runs | 28.81 ms | 31.32 ms | 1.09× |
| ASCII + SGR | shape | 614.99 ms | 617.25 ms | 1.004× |
| Persian mix | runs | 82.98 ms | 197.49 ms | 2.38× |
| Persian mix | shape | 3750 ms | 2276 ms | 0.61× |

- Non-RTL rows pay only the `needsBidi` SIMD scan, about 40 ns per row. A control build with no scan measured 1.06×, so part of the 1.10× is noise.
- Once runs are shaped, the difference is under 1%. Before the verbatim-upstream path, it was 1.23× (runs) and 1.02× (shape).

## Known remaining issues

- **No visual verification yet.** Grant Screen Recording to the terminal, or open the app and run `sh test/rtl/persian.sh`.
- **lam-alef on CoreText:** CoreText ignores `rlig=0`, so لا stays one ligature glyph, and alef's cell is empty on the non-joining side. HarfBuzz/Linux splits it into two glyphs.
- **Fallback fonts:** if your font has no Arabic (e.g. JetBrains Mono), glyphs come from a proportional system font, each anchored at its cell. Joins may show small gaps or overlaps. A monospace Arabic-capable font (e.g. Kawkab Mono, Vazir Code) looks best.
- **Bold mid-word** still breaks joining, because it uses a different font face.
- Tab-separated columns can still swap (tabs are stored as blank cells). There is no right-alignment of RTL lines (the LTR paragraph base is intentional).
- Selection/copy and mouse reporting stay in logical order. The IME preedit overlay isn't bidi-mapped.
- **HarfBuzz/Linux not built here:** the ported HarfBuzz tests got the same Zig 0.17 fixes but were never compiled.
- Upstream closed #11079/#15386 (2026-11-29) and plans its own bidi implementation. Expect conflicts when rebasing.

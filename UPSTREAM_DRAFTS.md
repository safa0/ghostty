# Upstream drafts (nothing posted)

Drafts for the `rtl-upstream` branch (5 commits on `origin/main` c459db3f5, ending at d2ad0c1f0).
Nothing has been pushed or opened. Edit everything below in your own words
before you post it: CONTRIBUTING.md asks for the vouch request to be written
without AI, and AI_POLICY.md asks for any AI-assisted discussion text to be
reviewed _and edited_ by you.

Suggested order:

1. Vouch request.
2. The #1442 comment once you are vouched, or alongside it.
3. A PR only if a maintainer asks for one. They closed #11079 and #15386 on
   2026-11-29 and want to plan RTL themselves.

## 1. Vouch Request (outline only, write it yourself)

This is deliberately not ready-to-post text. Points to cover, in a few sentences:

- Who you are, and that you read and write Persian in the terminal every day.
- What you want to change: bidi/RTL rendering. The work follows #1442 and
  builds on #11079 (DiaaEddin) and the forks that came after it.
- That you have a small branch rebased on current main, with numbers for the
  LTR cost. Offer it as input to the maintainers' plan, not as a PR to merge.
- That it was written with Claude Code, and that you have read and can explain
  every change (see section 4).

## 2. Comment on #1442

> Following up on the note that RTL will be planned in the new year: in case
> it helps that plan, I put the pieces from #11079 and the forks that followed
> it into one branch on current main: <LINK>.
>
> **What it does**
>
> - Resolves each row with UAX #9 (itijah, MIT). It is vendored because
>   itijah's build.zig doesn't build on Zig 0.17 yet.
> - The paragraph base is always LTR, so a row with no RTL text is never
>   reordered.
> - Shapes RTL runs right-to-left in CoreText and HarfBuzz. Glyphs are still
>   placed one per cell.
> - Maps the cursor and the mouse between logical and visual columns.
> - Box-drawing verticals (`│` etc.) count as segment breaks, so text never
>   swaps across tmux/vim pane borders.
> - Colour, cursor and selection changes don't split an RTL run, so
>   Arabic-script joining survives them.
> - Adds `bidi = false` to turn all of it off.
>
> **LTR cost.** Rows without RTL characters go through main's run iterator
> unchanged. The only extra work is an 8-wide SIMD scan of the row's cells.
> `ghostty-bench +shaper-rows` against main (120×80, 500 passes, A/B
> interleaved, range of medians over 3 runs on a busy machine):
>
> | input        | runs       | shape      |
> | ------------ | ---------- | ---------- |
> | ASCII source | 0.99–1.10× | 0.98–1.06× |
> | ASCII + SGR  | 1.07–1.11× | 1.00×      |
> | Persian mix  | 2.5×       | 0.59×      |
>
> Persian shapes faster because an RTL word becomes one run instead of
> several. I'd like to re-measure on a quiet machine before anyone relies on
> the ASCII numbers.
>
> **Out of scope:**
>
> - RTL paragraph direction and right-alignment;
> - selection/copy in visual order;
> - mouse reporting to applications (it stays logical);
> - IME preedit;
> - tab-separated columns.
>
> lam-alef stays one ligature on CoreText (it ignores `rlig=0`).
>
> The series has 5 commits: itijah, row layout + shaping, config, cursor/mouse,
> borders/joining. It credits the people whose code it uses. I used Claude Code
> heavily to assemble and port it, and I've reviewed all of it. Happy to split
> out or drop any part, or to just leave it here as a reference.

## 3. PR description (only if a maintainer asks for a PR)

> **Bidi/RTL text rendering (#1442)**
>
> Renders right-to-left scripts (Arabic, Persian, Hebrew) in visual order with
> correct joining. The paragraph base is LTR, so LTR rows are unchanged and
> shell prompts, tmux and vim layouts keep their column positions.
>
> Commits:
>
> 1. `build: vendor itijah for UAX #9` — MIT, v0.2.1 plus a Zig 0.17 fix. Uses
>    Ghostty's uucode, and adds 4 bidi fields to the uucode table.
> 2. `font: bidi row layout and RTL shaping` — per-row UAX #9, RTL runs for
>    CoreText and HarfBuzz, and per-cell logical↔visual mapping in the
>    renderer. Non-RTL rows take main's run iterator unchanged.
> 3. `config: add bidi` — `bidi = false` restores main's behaviour.
> 4. `renderer, surface: map cursor and mouse through the bidi layout`.
> 5. `font: keep RTL text inside pane borders and joined across style
changes`.
>
> Benchmarks (`ghostty-bench +shaper-rows`, vs main, 120×80, 500 passes):
> see the table in #1442.
>
> Tested with `zig build test` on macOS (CoreText). The HarfBuzz path was
> not built on Linux. The manual check is `test/rtl/persian.sh` in the
> rtl-persian branch.
>
> **AI disclosure:** this was written with Claude Code (Anthropic). Claude:
>
> - ported the existing community patches (#11079 and its forks) to current
>   main;
> - wrote the LTR fast path, the config option, the border and joining fixes
>   and their tests;
> - split the series and ran the tests and benchmarks.
>
> I reviewed every change, checked the rendering by hand on macOS, and can
> explain each part (see the code paths below).
>
> Co-authors (in the commit trailers): real0x0a1, DiaaEddin, AryanHamedani,
> nagieeb0, LordVersA.

## 4. What to understand before posting

Paths are in the `rtl-upstream` worktree at its last commit.

1. `src/font/bidi.zig:78` `maybeBidi` and `:112` `needsBidi`. They decide per
   row whether UAX #9 runs at all. Only R, AL, AN and RTL embeddings/isolates
   can reorder under an LTR base. The SIMD pass rejects rows with every
   codepoint below 0x400.
2. `src/font/bidi.zig:227` `resolveRowLayoutScratch`. It turns a row into
   codepoints and calls itijah to get visual runs and the logical↔visual
   maps. Line 253 feeds box-drawing borders in as LRM, so each pane resolves
   on its own.
3. `src/font/shaper/run.zig:101` `next` and `:486` `nextLtr`. `next` returns
   `nextLtr` (main's iterator, unchanged) for identity rows. Otherwise it walks
   the visual runs and sets `TextRun.rtl`.
4. `src/font/shaper/run.zig:176` and `:245`. Inside RTL runs, only a
   font-face change splits a run; selection, colour and cursor changes don't.
   Colours are still painted per cell, so joining survives.
5. `src/font/shaper/coretext.zig:457` and `:483`. RTL runs get an RTL
   typesetter dict and have their glyphs mapped back to cells. CoreText still
   forms lam-alef, so the alef cell stays empty. HarfBuzz instead uses
   `setDirection(.rtl)` (`harfbuzz.zig:180`).
6. `src/renderer/generic.zig:3032`. Per-cell backgrounds, selection and links
   use the logical cell (`lx`) for the visual column being drawn.
   `:2810` puts the cursor at its visual column.
7. `src/Surface.zig:4971` `viewportVisualToLogical`. The mouse position is
   mapped back to a logical cell for selection, links and drag.
8. `src/config/Config.zig:395` `bidi`. When false, every row takes
   `nextLtr`, and the cursor and mouse aren't mapped.

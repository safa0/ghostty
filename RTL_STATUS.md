# RTL / Persian on Ghostty 1.4.0 — status

Branch `rtl-persian`, based on `v1.4.0`. Not pushed.

**App:** `macos/build/ReleaseLocal/Ghostty.app` (ReleaseFast, Xcode 26.2, Zig 0.17.0 via mise).
`/Applications/Ghostty.app` was not touched.

## What was ported, from where

| Commit                                                                    | Source                                                                                                                                                                                                                                              |
| ------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `font: port RTL/BiDi shaping …`                                           | Squash of all 29 commits of `real0x0a1/feat/rtl-bidi` (author kept). It already carries DiaaEddin's #11079 + itijah v0.2.1 (the #14142 LTR fast path and tashkeel fixes), nagieeb0's per-cell colour fix, and AryanHamedani's font memo + row skip. |
| `config: add bidi option`                                                 | New.                                                                                                                                                                                                                                                |
| `font: keep RTL text inside pane borders and joined across style changes` | Border split: idea and border list from LordVersA's `rtl-support` branch (#11079 thread), reimplemented in one line. Mid-word joining: fixes the open bug rachadaccoumeh reported on #11079.                                                        |
| `font/coretext: assert the real CoreText lam-alef layout`                 | Fixes a ported test that had never been run on macOS.                                                                                                                                                                                               |
| `benchmark: add shaper-rows …` (2)                                        | Cherry-picked from AryanHamedani's `benchmark/shaper-rows` (author kept).                                                                                                                                                                           |
| `font: run non-RTL rows through upstream's run iterator verbatim`         | New, for performance.                                                                                                                                                                                                                               |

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
  - The owner checked it by eye on macOS: it passed.

## Performance

`ghostty-bench +shaper-rows`, 120×80, 500 passes, setup subtracted. Base/RTL runs were interleaved, median of 22 runs.

| input        | mode  | v1.4.0    | rtl-persian | ratio  |
| ------------ | ----- | --------- | ----------- | ------ |
| ASCII source | runs  | 16.46 ms  | 18.15 ms    | 1.10×  |
| ASCII source | shape | 145.08 ms | 146.13 ms   | 1.007× |
| ASCII + SGR  | runs  | 28.81 ms  | 31.32 ms    | 1.09×  |
| ASCII + SGR  | shape | 614.99 ms | 617.25 ms   | 1.004× |
| Persian mix  | runs  | 82.98 ms  | 197.49 ms   | 2.38×  |
| Persian mix  | shape | 3750 ms   | 2276 ms     | 0.61×  |

- Non-RTL rows pay only the `needsBidi` SIMD scan, about 40 ns per row. A control build with no scan measured 1.06×, so part of the 1.10× is noise.
- Once runs are shaped, the difference is under 1%. Before the verbatim-upstream path, it was 1.23× (runs) and 1.02× (shape).

## Known remaining issues

- **lam-alef on CoreText:** CoreText ignores `rlig=0`, so لا stays one ligature glyph, and alef's cell is empty on the non-joining side. HarfBuzz/Linux splits it into two glyphs.
- **Fallback fonts:** if your font has no Arabic (e.g. JetBrains Mono), glyphs come from a proportional system font, each anchored at its cell. Joins may show small gaps or overlaps. A monospace Arabic-capable font (e.g. Kawkab Mono, Vazir Code) looks best.
- **Bold mid-word** still breaks joining, because it uses a different font face.
- Tab-separated columns can still swap (tabs are stored as blank cells). There is no right-alignment of RTL lines (the LTR paragraph base is intentional).
- Selection/copy and mouse reporting stay in logical order. The IME preedit overlay isn't bidi-mapped.
- **HarfBuzz/Linux not built here:** the ported HarfBuzz tests got the same Zig 0.17 fixes but were never compiled.
- Upstream closed #11079/#15386 (2026-11-29) and plans its own bidi implementation. Expect conflicts when rebasing.

## Task 2: updates and an upstream branch

### Updating (`scripts/rtl-update.sh`, on this branch only)

Run `scripts/rtl-update.sh` for the latest stable tag, `--main` for origin/main, or `--fast` for the bidi/shape tests only. The full suite takes about 7 min.

- Patches come from `rtl-upstream` once the target contains its base (any release after 2026-12-07), otherwise from `rtl-persian`. They are rebased as `rtl-persian-<tag>` in `../rtl-build`.
- On a conflict it aborts the rebase, lists the files, prints the manual steps, and exits 2.
- The app reports `<version>+rtl.<commits>.<sha>`, in both `ghostty +version` and Info.plist.
- Test run on v1.4.0: no-op rebase (branch `rtl-persian-v1.4.0` = `rtl-persian`), full tests passed (including the Xcode unit tests), and the app reports `Ghostty 1.4.0+rtl.9.6a9996e95` with a valid ad-hoc signature. It took 25 min in a fresh worktree; reruns reuse the zig cache. Path: `../rtl-build/macos/build/ReleaseLocal/Ghostty.app`.

### Upstream branch (`rtl-upstream`, not pushed)

5 commits on `origin/main` c459db3f5:

1. Vendor itijah.
2. Row layout and RTL shaping (with the fast path).
3. The `bidi` config.
4. Cursor/mouse mapping.
5. Border and joining fixes.

Each commit passes `zig fmt --check`, the build (`-Demit-macos-app=false`) and the full `zig build test`. The last commit gets 4417 passed, 28 skipped. Commit 3 had one shard time out; it passed on rerun. typos is clean.

- **itijah is vendored in `vendor/`**, where Ghostty keeps third-party source (glad, nerd-fonts). It is not a `build.zig.zon` URL dependency, because v0.2.1's build.zig and its pinned uucode fail on Zig 0.17. `vendor/itijah/README.md` says to switch once upstream catches up.
- The shaper-rows benchmark is already on main, so there is no benchmark commit.
- Co-authored-by trailers credit real0x0a1, DiaaEddin, AryanHamedani, nagieeb0 and LordVersA.
- vs main (busy machine, 3 runs):
  - ASCII: 0.99–1.10× (runs), 0.98–1.06× (shape)
  - SGR: 1.07–1.11× (runs), 1.00× (shape)
  - Persian: 2.5× (runs), 0.59× (shape)

  Re-measure on a quiet machine before posting.

- Drafts for the vouch request (outline only; CONTRIBUTING wants it in your own voice), the #1442 comment and the PR text are in `UPSTREAM_DRAFTS.md`, with the code paths to understand first.
- Author is the local git identity `t`. Amend with `git rebase -r origin/main --exec 'git commit --amend --no-edit --reset-author'` if needed.

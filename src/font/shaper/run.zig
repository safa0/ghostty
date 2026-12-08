const std = @import("std");
const assert = @import("../../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const font = @import("../main.zig");
const shape = @import("../shape.zig");
const terminal = @import("../../terminal/main.zig");
const itijah = @import("itijah");
const autoHash = std.hash.autoHash;
const Hasher = std.hash.Wyhash;
const VisualRun = itijah.VisualRun;

/// Classify a codepoint by bidi strength.
/// Returns null for neutrals (spaces/punctuation).
fn codepointIsRtl(cp: u32) ?bool {
    return switch (itijah.unicode.bidiClass(@intCast(cp))) {
        .right_to_left, .right_to_left_arabic => true,
        .left_to_right, .european_number, .arabic_number => false,
        else => null,
    };
}

/// A single text run. A text run is only valid for one Shaper instance and
/// until the next run is created. A text run never goes across multiple
/// A single text run. A text run is only valid for one Shaper instance and
/// until the next run is created. A text run never goes across multiple
/// rows in a terminal, so it is guaranteed to always be one line.
pub const TextRun = struct {
    /// A unique hash for this run. This can be used to cache the shaping
    /// results. We don't provide a means to compare actual values if the
    /// hash is the same, so we should continue to improve this hash to
    /// lower the chance of hash collisions if they become a problem. If
    /// there are hash collisions, it would result in rendering issues but
    /// the core data would be correct.
    ///
    /// The hash is position-independent within the row by using relative
    /// cluster positions. This allows identical runs in different positions
    /// to share the same cache entry, improving cache efficiency.
    hash: u64,

    /// The offset in the row where this run started. This is added to the
    /// X position of the final shaped cells to get the absolute position
    /// in the row where they belong.
    offset: u16,

    /// The total number of cells produced by this run.
    cells: u16,

    /// The font grid that built this run.
    grid: *font.SharedGrid,

    /// The font index to use for the glyphs of this run.
    font_index: font.Collection.Index,

    /// Whether this run is RTL according to visual runs from the bidi resolver.
    rtl: bool = false,
};

/// RunIterator is an iterator that yields text runs.
pub const RunIterator = struct {
    hooks: font.Shaper.RunIteratorHook,
    opts: shape.RunOptions,
    i: usize = 0,

    /// The end of the cells to shape. Trailing blank cells are skipped even
    /// with a background color, since the renderer draws backgrounds itself.
    max: usize,

    // Cached row layout derived once per iterator.
    // layout's slices (and visual_runs, which aliases layout.runs) are owned
    // by the shaper's bidi scratch (hooks.bidiScratch()); they are valid
    // until the NEXT resolveRowLayout on the same shaper. Exactly one
    // RunIterator is live per shaper at a time (each iterator is dropped
    // before the next is created), which is what makes this safe.
    layout_ready: bool = false,
    // Only defined when layout_ready and !layout_is_identity.
    layout: font.bidi.Layout = undefined,
    visual_runs: []const VisualRun = &.{},
    // Monotone cursor into visual_runs. `next` queries visual columns in
    // non-decreasing order, so lookups resume from the last matched run
    // instead of rescanning the whole list (O(1) amortized per query).
    run_idx: usize = 0,
    // LTR fast path: when set, the row needs no bidi reordering, so
    // `visualRunAt` synthesizes a single identity run covering the whole row.
    // This avoids both the UAX #9 pass and a self-referential slice into the
    // iterator.
    layout_is_identity: bool = false,

    pub fn init(
        hooks: font.Shaper.RunIteratorHook,
        opts: shape.RunOptions,
    ) RunIterator {
        const cells = opts.cells.items(.raw);
        var max = cells.len;
        // A spacer head is only ever in the last column and has nothing to
        // shape, but isBlank keeps it because isEmpty counts it as content.
        if (max > 0 and cells[max - 1].wide == .spacer_head) max -= 1;
        while (max > 0 and cells[max - 1].isBlank()) max -= 1;
        return .{ .hooks = hooks, .opts = opts, .max = max };
    }

    pub fn next(self: *RunIterator, alloc: Allocator) !?TextRun {
        const slice = &self.opts.cells;
        const cells: []const terminal.page.Cell = slice.items(.raw);
        const graphemes: []const []const u21 = slice.items(.grapheme);
        const styles: []const terminal.Style = slice.items(.style);

        if (!self.layout_ready) try self.resolveRowLayout(alloc, cells);
        if (self.layout_is_identity) return self.nextLtr(alloc);
        if (self.max == 0) return null;

        // We're over at the max.
        if (self.i >= self.max) return null;

        // Invisible cells don't have any glyphs rendered, so we skip them.
        while (self.i < self.max) {
            _ = self.visualRunAt(self.i) orelse break;
            const logical_i = self.logicalFor(self.i);
            if (!(cells[logical_i].hasStyling() and styles[logical_i].flags.invisible)) break;
            self.i += 1;
        }
        if (self.i >= self.max) return null;

        while (self.i < self.max) {
            const bidi_run = self.visualRunAt(self.i) orelse return null;
            const bidi_run_start: usize = @intCast(bidi_run.visual_start);
            const bidi_run_end: usize = bidi_run_start + @as(usize, @intCast(bidi_run.len));
            assert(self.i >= bidi_run_start and self.i < bidi_run_end);

            // Track the font for our current run.
            var current_font: font.Collection.Index = .{};
            var have_font = false;

            const rtl = bidi_run.is_rtl;

            // Memo of per-cell font resolutions, filled by the visual-order
            // boundary scan below and read back by the logical-order content
            // pass, indexed by visual offset (j - self.i).
            const scratch = self.hooks.bidiScratch();
            scratch.font_infos.clearRetainingCapacity();

            // Style is anchored to the first visual cell in this candidate run.
            const start_logical = self.logicalFor(self.i);
            const style: terminal.Style = if (cells[start_logical].hasStyling())
                styles[start_logical]
            else
                .{};
            const run_font_style = fontStyleForStyle(style);

            // Find the run boundary in visual order.
            var j: usize = self.i;
            while (j < bidi_run_end) : (j += 1) {
                const logical_j = self.logicalFor(j);
                const cell: *const terminal.page.Cell = &cells[logical_j];

                // Spacers are skipped before any break checks so a run
                // boundary can never separate a wide head from its tail (they
                // are atomic in the bidi layout — see
                // font.bidi.resolveRowLayoutScratch).
                switch (cell.wide) {
                    .narrow, .wide => {},
                    .spacer_head, .spacer_tail => {
                        // Placeholder keeps font_infos indexed by visual offset; pass 2
                        // skips spacers at the same positions and never reads it.
                        try scratch.font_infos.append(alloc, .{ .idx = current_font });
                        continue;
                    },
                }

                // If we have a selection and we're at a boundary point, then
                // we break the run here. The selection bounds are LOGICAL
                // columns, so we compare them against the logical index of the
                // current visual cell; on a bidi row visual and logical order
                // differ. (A selection that straddles a direction boundary is
                // not logically contiguous; we split at the logical edge, which
                // is correct within a single directional run.)
                // RTL runs don't split here: colours are painted per cell, and
                // a split would break Arabic-script joining.
                if (!rtl) if (self.opts.selection) |bounds| {
                    if (j > self.i) {
                        if (bounds[0] > 0 and logical_j == bounds[0]) break;
                        if (bounds[1] > 0 and logical_j == bounds[1] + 1) break;
                    }
                };

                // If our cell attributes are changing, then we split the run.
                // This prevents a single glyph for ">=" to be rendered with
                // one color when the two components have different styling.
                if (j > self.i) style_change: {
                    const prev_logical = self.logicalFor(j - 1);
                    const prev_cell = cells[prev_logical];

                    // If the prev cell and this cell are both plain
                    // codepoints then we check if they are commonly "bad"
                    // ligatures and split the run if they are.
                    if (prev_cell.content_tag == .codepoint and
                        cell.content_tag == .codepoint)
                    {
                        const prev_cp = prev_cell.codepoint();
                        switch (prev_cp) {
                            // fl, fi
                            'f' => {
                                const cp = cell.codepoint();
                                if (cp == 'l' or cp == 'i') break;
                            },

                            // st
                            's' => {
                                const cp = cell.codepoint();
                                if (cp == 't') break;
                            },

                            else => {},
                        }
                    }

                    // If the style is exactly the change then fast path out.
                    if (prev_cell.style_id == cell.style_id) break :style_change;
                    const cell_style: terminal.Style = if (cell.hasStyling()) styles[logical_j] else .{};

                    // In RTL runs only a font-face change may split the run.
                    // Colour, inverse and decoration changes are painted per
                    // cell by the renderer, and splitting would break
                    // Arabic-script joining mid-word (e.g. Claude Code's
                    // inverse-video cursor; reported on #11079).
                    if (rtl) {
                        if (fontStyleForStyle(cell_style) != run_font_style) break;
                        break :style_change;
                    }

                    // The style is different. We allow differing background
                    // styles but any other change results in a new run.
                    const c1 = comparableStyle(style);
                    const c2 = comparableStyle(cell_style);
                    if (!c1.eql(c2)) break;
                }

                // Determine the presentation format for this glyph.
                const presentation = presentationForCell(cell, graphemes[logical_j]);

                // If our cursor is on this line then we break the run around
                // the cursor. cursor_x is a LOGICAL column, so we isolate the
                // cell whose logical index is cursor_x (start_logical is the
                // logical index of the run's first visual cell). On an LTR row
                // logical == visual, so this reduces to the original checks.
                // RTL runs don't split at the cursor (it would break joining).
                if (!rtl and !cell.hasGrapheme()) {
                    if (self.opts.cursor_x) |cursor_x| {
                        if (start_logical == cursor_x and j == self.i + 1) break;
                        if (start_logical != cursor_x and logical_j == cursor_x) {
                            assert(j > 0);
                            break;
                        }
                    }
                }

                const font_info = try self.resolveFontInfo(
                    alloc,
                    cell,
                    graphemes[logical_j],
                    run_font_style,
                    presentation,
                );

                // Memoize by visual offset (j - self.i) so the logical-order
                // content pass below can reuse the resolution instead of
                // repeating the grid lookup. The selection/style/cursor
                // `break`s all sit BEFORE the resolution above and leave no
                // entry; the font-change `break` below sits AFTER this append,
                // so it can leave one trailing entry past the run end, which
                // pass 2 never reads (it reads only offsets < j - self.i).
                // Spacer cells `continue` above with a placeholder entry to
                // keep the alignment.
                try scratch.font_infos.append(alloc, font_info);

                if (!have_font) {
                    current_font = font_info.idx;
                    have_font = true;
                }

                // If our fonts are not equal, then we're done with our run.
                if (font_info.idx != current_font) {
                    // Neutral-merge is RTL-only: within an RTL run, spaces/punctuation
                    // between Arabic words would otherwise split the run at every
                    // neutral. LTR keeps upstream behavior: any font change splits.
                    const is_neutral_in_current_font = rtl and neutral: {
                        const cp = cell.codepoint();
                        break :neutral cp != 0 and
                            codepointIsRtl(cp) == null and
                            self.opts.grid.hasCodepoint(current_font, cp, presentation);
                    };
                    if (!is_neutral_in_current_font) break;
                }
            }

            // Defensive: ensure forward progress.
            if (j == self.i) {
                self.i += 1;
                continue;
            }

            // A run with only spacer cells can occur in edge cases; skip it.
            if (!have_font) {
                self.i = j;
                continue;
            }

            // The logical extent covered by the visual slice [self.i, j).
            // Derived from the post-processed maps (not per-run arithmetic)
            // so it agrees with the wide-pair fix; within one visual run the
            // covered logical indices are contiguous, so min/max is exact.
            var logical_start: usize = std.math.maxInt(usize);
            var logical_end: usize = 0; // exclusive
            for (self.i..j) |vi| {
                const li = self.logicalFor(vi);
                logical_start = @min(logical_start, li);
                logical_end = @max(logical_end, li + 1);
            }

            // Prepare the shaping backend and build the run contents in LOGICAL
            // order for shaping correctness.
            self.hooks.prepare();
            defer self.hooks.finalize();

            var hasher = Hasher.init(0);
            for (logical_start..logical_end) |logical_j| {
                const visual_idx = self.visualFor(logical_j);
                const cluster: u32 = @intCast(visual_idx - self.i);
                const cell: *const terminal.page.Cell = &cells[logical_j];

                switch (cell.wide) {
                    .narrow, .wide => {},
                    .spacer_head, .spacer_tail => continue,
                }

                const presentation = presentationForCell(cell, graphemes[logical_j]);

                // Read the font resolved by pass 1 (memo indexed by visual
                // offset) instead of repeating the grid lookup.
                const font_info = scratch.font_infos.items[visual_idx - self.i];

                if (font_info.idx != current_font) {
                    // Neutral-merge is RTL-only; see the matching check in
                    // the boundary-finding pass above.
                    const is_neutral_in_current_font = rtl and neutral: {
                        const cp = cell.codepoint();
                        break :neutral cp != 0 and
                            codepointIsRtl(cp) == null and
                            self.opts.grid.hasCodepoint(current_font, cp, presentation);
                    };
                    if (!is_neutral_in_current_font) continue;
                }

                // If we're a fallback character and that fallback is in the
                // current run font, add it directly.
                if (font_info.fallback) |cp| {
                    // Only use fallback glyph if it comes from the run font.
                    if (font_info.idx == current_font) {
                        try self.addCodepoint(&hasher, cp, cluster);
                        continue;
                    }
                }

                // If we're a Kitty unicode placeholder then we add a blank.
                if (cell.codepoint() == terminal.kitty.graphics.unicode.placeholder) {
                    try self.addCodepoint(&hasher, ' ', cluster);
                    continue;
                }

                // Add all the codepoints for our grapheme.
                try self.addCodepoint(
                    &hasher,
                    if (cell.codepoint() == 0) ' ' else cell.codepoint(),
                    cluster,
                );
                if (cell.hasGrapheme()) {
                    for (graphemes[logical_j]) |cp| {
                        // Do not send presentation modifiers.
                        if (cp == 0xFE0E or cp == 0xFE0F) continue;
                        try self.addCodepoint(&hasher, cp, cluster);
                    }
                }
            }

            // Add our length to the hash as an additional mechanism to avoid collisions.
            autoHash(&hasher, j - self.i);
            autoHash(&hasher, current_font);
            autoHash(&hasher, rtl);

            const run_offset = self.i;
            self.i = j;

            return .{
                .hash = hasher.final(),
                .offset = @intCast(run_offset),
                .cells = @intCast(j - run_offset),
                .grid = self.opts.grid,
                .font_index = current_font,
                .rtl = rtl,
            };
        }

        return null;
    }

    fn resolveRowLayout(
        self: *RunIterator,
        alloc: Allocator,
        cells: []const terminal.page.Cell,
    ) !void {
        self.layout_ready = true;

        // Fast path: empty rows and rows with no character that can trigger
        // bidi reordering take the identity path, where visual order equals
        // logical order and `visualRunAt` synthesizes a single identity run.
        // This is the common ASCII/Latin case and skips the UAX #9 pass and
        // its per-row allocation.
        //
        // resolveRowLayoutScratch is the single shared resolver (LTR
        // paragraph base, trimming, fast-path threshold), so the cursor and
        // mouse mappings in font.bidi always agree with what the shaper
        // produces. Its buffers live in the shaper's reusable bidi scratch,
        // so a bidi row costs no per-row allocation in steady state.
        // needsBidi over the untrimmed row is equivalent (trailing blanks
        // can't trigger bidi) and skips the trim scan on the fast path;
        // identity rows go to nextLtr, which trims for itself.
        if (!self.opts.bidi or !font.bidi.needsBidi(cells)) {
            self.layout_is_identity = true;
            return;
        }
        self.layout = (try font.bidi.resolveRowLayoutScratch(
            self.hooks.bidiScratch(),
            alloc,
            cells,
        )) orelse {
            self.layout_is_identity = true;
            return;
        };
        self.visual_runs = self.layout.runs;
    }

    /// The resolved layout for this row, or null on the identity fast path.
    /// Valid while this iterator is live (see the layout lifetime comment on
    /// the fields above).
    pub fn rowLayout(self: *const RunIterator) ?font.bidi.Layout {
        if (!self.layout_ready or self.layout_is_identity) return null;
        return self.layout;
    }

    /// Map a visual column to the logical column it draws, via the
    /// post-processed row layout. Identity on the fast path.
    inline fn logicalFor(self: *const RunIterator, visual_index: usize) usize {
        if (self.layout_is_identity) return visual_index;
        return @intCast(self.layout.v_to_l[visual_index]);
    }

    /// Inverse of `logicalFor`.
    inline fn visualFor(self: *const RunIterator, logical_index: usize) usize {
        if (self.layout_is_identity) return logical_index;
        return @intCast(self.layout.l_to_v[logical_index]);
    }

    /// The visual run covering the given visual column, or null if none. On the
    /// LTR fast path this synthesizes a single identity run spanning the row
    /// rather than storing a slice into the iterator itself.
    fn visualRunAt(self: *RunIterator, visual_index: usize) ?VisualRun {
        if (self.layout_is_identity) {
            if (visual_index >= self.max) return null;
            return .{
                .visual_start = 0,
                .logical_start = 0,
                .len = @intCast(self.max),
                .is_rtl = false,
            };
        }
        const idx = advanceRunIndex(self.visual_runs, self.run_idx, visual_index) orelse return null;
        self.run_idx = idx;
        return self.visual_runs[idx];
    }

    /// Upstream Ghostty 1.4.0's `next`, verbatim. Rows that need no bidi
    /// reordering (no strong RTL, or `bidi = false`) take this path, so they
    /// shape exactly as upstream and pay nothing for the bidi machinery.
    /// The run iterator from before bidi support, unchanged. Rows that need
    /// no reordering (no strong RTL, or `bidi = false`) take this path, so
    /// they shape exactly as before and pay only for the `needsBidi` check.
    fn nextLtr(self: *RunIterator, alloc: Allocator) !?TextRun {
        const slice = &self.opts.cells;
        const cells: []const terminal.page.Cell = slice.items(.raw);
        const graphemes: []const []const u21 = slice.items(.grapheme);
        const styles: []const terminal.Style = slice.items(.style);

        const max = self.max;

        // Invisible cells don't have any glyphs rendered,
        // so we explicitly skip them in the shaping process.
        while (self.i < max and
            (cells[self.i].hasStyling() and
                styles[self.i].flags.invisible)) self.i += 1;

        // We're over at the max
        if (self.i >= max) return null;

        // Track the font for our current run
        var current_font: font.Collection.Index = .{};

        // Allow the hook to prepare
        self.hooks.prepare();

        // Initialize our hash for this run.
        var hasher = Hasher.init(0);

        // Let's get our style that we'll expect for the run.
        const style: terminal.Style = if (cells[self.i].hasStyling()) styles[self.i] else .{};

        // Go through cell by cell and accumulate while we build our run.
        var j: usize = self.i;
        while (j < max) : (j += 1) {
            // Use relative cluster positions (offset from run start) to make
            // the shaping cache position-independent. This ensures that runs
            // with identical content but different starting positions in the
            // row produce the same hash, enabling cache reuse.
            const cluster = j - self.i;
            const cell: *const terminal.page.Cell = &cells[j];

            // If we have a selection and we're at a boundary point, then
            // we break the run here.
            if (self.opts.selection) |bounds| {
                if (j > self.i) {
                    if (bounds[0] > 0 and j == bounds[0]) break;
                    if (bounds[1] > 0 and j == bounds[1] + 1) break;
                }
            }

            // If we're a spacer, then we ignore it
            switch (cell.wide) {
                .narrow, .wide => {},
                .spacer_head, .spacer_tail => continue,
            }

            // If our cell attributes are changing, then we split the run.
            // This prevents a single glyph for ">=" to be rendered with
            // one color when the two components have different styling.
            if (j > self.i) style: {
                const prev_cell = cells[j - 1];

                // If the prev cell and this cell are both plain
                // codepoints then we check if they are commonly "bad"
                // ligatures and spit the run if they are.
                if (prev_cell.content_tag == .codepoint and
                    cell.content_tag == .codepoint)
                {
                    const prev_cp = prev_cell.codepoint();
                    switch (prev_cp) {
                        // fl, fi
                        'f' => {
                            const cp = cell.codepoint();
                            if (cp == 'l' or cp == 'i') break;
                        },

                        // st
                        's' => {
                            const cp = cell.codepoint();
                            if (cp == 't') break;
                        },

                        else => {},
                    }
                }

                // If the style is exactly the change then fast path out.
                if (prev_cell.style_id == cell.style_id) break :style;

                // The style is different. We allow differing background
                // styles but any other change results in a new run.
                const c1 = comparableStyle(style);
                const c2 = comparableStyle(if (cell.hasStyling()) styles[j] else .{});
                if (!c1.eql(c2)) break;
            }

            // Text runs break when font styles change so we need to get
            // the proper style.
            const font_style: font.Style = style: {
                if (style.flags.bold) {
                    if (style.flags.italic) break :style .bold_italic;
                    break :style .bold;
                }

                if (style.flags.italic) break :style .italic;
                break :style .regular;
            };

            // Determine the presentation format for this glyph.
            const presentation: ?font.Presentation = if (cell.hasGrapheme()) p: {
                // We only check the FIRST codepoint because I believe the
                // presentation format must be directly adjacent to the codepoint.
                const cps = graphemes[j];
                assert(cps.len > 0);
                if (cps[0] == 0xFE0E) break :p .text;
                if (cps[0] == 0xFE0F) break :p .emoji;

                // A skin tone modifier implies emoji presentation for its
                // base (UTS #51, section 2.4).
                if (cps[0] >= 0x1F3FB and cps[0] <= 0x1F3FF) break :p .emoji;
                break :p null;
            } else emoji: {
                // If we're not a grapheme, our individual char could be
                // an emoji so we want to check if we expect emoji presentation.
                // The font grid indexForCodepoint we use below will do this
                // automatically.
                break :emoji null;
            };

            // If our cursor is on this line then we break the run around the
            // cursor. This means that any row with a cursor has at least
            // three breaks: before, exactly the cursor, and after.
            //
            // We do not break a cell that is exactly the grapheme. If there
            // are cells following that contain joiners, we allow those to
            // break. This creates an effect where hovering over an emoji
            // such as a skin-tone emoji is fine, but hovering over the
            // joiners will show the joiners allowing you to modify the
            // emoji.
            if (!cell.hasGrapheme()) {
                if (self.opts.cursor_x) |cursor_x| {
                    // Exactly: self.i is the cursor and we iterated once. This
                    // means that we started exactly at the cursor and did at
                    // exactly one iteration. Why exactly one? Because we may
                    // start at our cursor but do many if our cursor is exactly
                    // on an emoji.
                    if (self.i == cursor_x and j == self.i + 1) break;

                    // Before: up to and not including the cursor. This means
                    // that we started before the cursor (self.i < cursor_x)
                    // and j is now at the cursor meaning we haven't yet processed
                    // the cursor.
                    if (self.i < cursor_x and j == cursor_x) {
                        assert(j > 0);
                        break;
                    }

                    // After: after the cursor. We don't need to do anything
                    // special, we just let the run complete.
                }
            }

            // We need to find a font that supports this character. If
            // there are additional zero-width codepoints (to form a single
            // grapheme, i.e. combining characters), we need to find a font
            // that supports all of them.
            const font_info: struct {
                idx: font.Collection.Index,
                fallback: ?u32 = null,
            } = font_info: {
                // If we find a font that supports this entire grapheme
                // then we use that.
                if (try self.indexForCell(
                    alloc,
                    cell,
                    graphemes[j],
                    font_style,
                    presentation,
                )) |idx| break :font_info .{ .idx = idx };

                // Otherwise we need a fallback character. Prefer the
                // official replacement character.
                if (try self.opts.grid.getIndex(
                    alloc,
                    0xFFFD, // replacement char
                    font_style,
                    presentation,
                )) |idx| break :font_info .{ .idx = idx, .fallback = 0xFFFD };

                // Fallback to space
                if (try self.opts.grid.getIndex(
                    alloc,
                    ' ',
                    font_style,
                    presentation,
                )) |idx| break :font_info .{ .idx = idx, .fallback = ' ' };

                // We can't render at all. This is a bug, we should always
                // have a font that can render a space.
                unreachable;
            };

            //log.warn("char={x} info={}", .{ cell.char, font_info });
            if (j == self.i) current_font = font_info.idx;

            // If our fonts are not equal, then we're done with our run.
            if (font_info.idx != current_font) break;

            // If we're a fallback character, add that and continue; we
            // don't want to add the entire grapheme.
            if (font_info.fallback) |cp| {
                try self.addCodepoint(&hasher, cp, @intCast(cluster));
                continue;
            }

            // If we're a Kitty unicode placeholder then we add a blank.
            if (cell.codepoint() == terminal.kitty.graphics.unicode.placeholder) {
                try self.addCodepoint(&hasher, ' ', @intCast(cluster));
                continue;
            }

            // Add all the codepoints for our grapheme
            try self.addCodepoint(
                &hasher,
                if (cell.codepoint() == 0) ' ' else cell.codepoint(),
                @intCast(cluster),
            );
            if (cell.hasGrapheme()) {
                for (graphemes[j]) |cp| {
                    // Do not send presentation modifiers
                    if (cp == 0xFE0E or cp == 0xFE0F) continue;
                    try self.addCodepoint(&hasher, cp, @intCast(cluster));
                }
            }
        }

        // Finalize our buffer
        self.hooks.finalize();

        // Add our length to the hash as an additional mechanism to avoid collisions
        autoHash(&hasher, j - self.i);

        // Add our font index
        autoHash(&hasher, current_font);

        // Move our cursor. Must defer since we use self.i below.
        defer self.i = j;

        return .{
            .hash = hasher.final(),
            .offset = @intCast(self.i),
            .cells = @intCast(j - self.i),
            .grid = self.opts.grid,
            .font_index = current_font,
        };
    }

    fn addCodepoint(self: *RunIterator, hasher: anytype, cp: u32, cluster: u32) !void {
        autoHash(hasher, cp);
        autoHash(hasher, cluster);
        try self.hooks.addCodepoint(cp, cluster);
    }

    /// Find a font index that supports the grapheme for the given cell,
    /// or null if no such font exists.
    ///
    /// This is used to find a font that supports the entire grapheme.
    /// We look for fonts that support each individual codepoint and then
    /// find the common font amongst all candidates.
    ///
    /// Emoji presentation implied by a skin tone modifier is only a
    /// preference: if no font supports it, we search again without one.
    fn indexForCell(
        self: *RunIterator,
        alloc: Allocator,
        cell: *const terminal.Cell,
        graphemes: []const u21,
        style: font.Style,
        presentation: ?font.Presentation,
    ) !?font.Collection.Index {
        if (cell.isEmpty() or
            cell.codepoint() == 0 or
            cell.codepoint() == terminal.kitty.graphics.unicode.placeholder)
        {
            return try self.opts.grid.getIndex(
                alloc,
                ' ',
                style,
                presentation,
            );
        }

        // Get the font index for the primary codepoint.
        const primary_cp: u32 = cell.codepoint();
        const primary = try self.opts.grid.getIndex(
            alloc,
            primary_cp,
            style,
            presentation,
        ) orelse return null;

        // Easy, and common: we aren't a multi-codepoint grapheme, so
        // we just return whatever index for the cell codepoint.
        if (!cell.hasGrapheme()) return primary;

        // Try the primary font followed by the font selected for each
        // additional codepoint until one supports the entire grapheme.
        var search_presentation = presentation;
        var search_primary = primary;
        search: while (true) {
            candidate: for (0..graphemes.len + 1) |i| {
                const idx = if (i == 0) search_primary else idx: {
                    const cp = graphemes[i - 1];

                    // Ignore Emoji ZWJs. Also ZWNJ: common in Persian (e.g.
                    // "می‌کند") but rarely in a font's cmap, so requiring
                    // coverage would drop the grapheme to the replacement
                    // character. It still reaches the shaper for joining.
                    if (cp == 0xFE0E or cp == 0xFE0F or cp == 0x200D) continue :candidate;
                    if (cp == 0x200C and self.opts.bidi) continue :candidate;

                    // We explicitly do not require the additional grapheme components
                    // to support the base presentation, since it is common for emoji
                    // fonts to support the base emoji with emoji presentation but not
                    // certain ZWJ-combined characters like the male and female signs.
                    break :idx try self.opts.grid.getIndex(
                        alloc,
                        cp,
                        style,
                        null,
                    ) orelse return null;
                };

                if (!self.opts.grid.hasCodepoint(idx, primary_cp, search_presentation)) continue;
                for (graphemes) |cp| {
                    // Ignore Emoji ZWJs (and ZWNJ, see above)
                    if (cp == 0xFE0E or cp == 0xFE0F or cp == 0x200D) continue;
                    if (cp == 0x200C and self.opts.bidi) continue;
                    if (!self.opts.grid.hasCodepoint(idx, cp, null)) continue :candidate;
                }
                return idx;
            }

            // Retry a modifier's implied emoji presentation with no
            // preference. This is a loop, not a second call, so that
            // indexForCell stays inlined into next.
            if (search_presentation != .emoji or graphemes[0] == 0xFE0F) return null;
            search_presentation = null;
            search_primary = try self.opts.grid.getIndex(
                alloc,
                primary_cp,
                style,
                null,
            ) orelse return null;
            continue :search;
        }
    }

    const FontInfo = font.bidi.FontInfo;

    /// Resolve which font to use for a cell, falling back to the replacement
    /// character or space if the cell's glyph is unavailable.
    fn resolveFontInfo(
        self: *RunIterator,
        alloc: Allocator,
        cell: *const terminal.Cell,
        graphemes: []const u21,
        style: font.Style,
        presentation: ?font.Presentation,
    ) !FontInfo {
        if (try self.indexForCell(alloc, cell, graphemes, style, presentation)) |idx|
            return .{ .idx = idx };

        // Prefer the official replacement character.
        if (try self.opts.grid.getIndex(alloc, 0xFFFD, style, presentation)) |idx|
            return .{ .idx = idx, .fallback = 0xFFFD };

        // Fallback to space.
        if (try self.opts.grid.getIndex(alloc, ' ', style, presentation)) |idx|
            return .{ .idx = idx, .fallback = ' ' };

        // We can't render at all. This is a bug, we should always
        // have a font that can render a space.
        unreachable;
    }
};

fn fontStyleForStyle(style: terminal.Style) font.Style {
    if (style.flags.bold and style.flags.italic) return .bold_italic;
    if (style.flags.bold) return .bold;
    if (style.flags.italic) return .italic;
    return .regular;
}

fn presentationForCell(cell: *const terminal.page.Cell, grapheme: []const u21) ?font.Presentation {
    if (!cell.hasGrapheme() or grapheme.len == 0) return null;

    // Presentation modifiers apply only when directly adjacent to the base.
    return switch (grapheme[0]) {
        0xFE0E => .text,
        0xFE0F => .emoji,
        else => null,
    };
}

/// Advance from `start` to the run covering `visual_index`, or null when no
/// run covers it. Callers query monotonically non-decreasing indices, so
/// passing the previous answer as `start` makes the total walk O(runs) per
/// row instead of O(runs) per query.
fn advanceRunIndex(
    visual_runs: []const VisualRun,
    start: usize,
    visual_index: usize,
) ?usize {
    var idx = start;
    while (idx < visual_runs.len) : (idx += 1) {
        const end: usize = @intCast(visual_runs[idx].visualEnd());
        if (visual_index < end) {
            const run_start: usize = @intCast(visual_runs[idx].visual_start);
            // Monotone queries can never land before the current run.
            assert(visual_index >= run_start);
            return idx;
        }
    }
    return null;
}

/// Returns a style that when compared must be identical for a run to
/// continue.
fn comparableStyle(style: terminal.Style) terminal.Style {
    var s = style;

    // We allow background colors to differ because we'll just paint the
    // cell background whatever the style is, and wherever the glyph
    // lands on top of it will be the color of the glyph.
    s.bg_color = .none;

    return s;
}

test "run iterator: row erased with background" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .cols = 5, .rows = 3 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("\x1b[48;2;255;0;0m\x1b[2K");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // The hooks and grid are only used once there is something to shape.
    const it: RunIterator = .init(undefined, .{
        .grid = undefined,
        .cells = state.row_data.get(0).cells.slice(),
    });
    try testing.expectEqual(0, it.max);
}

test "run iterator: row erased with background before a spacer head" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t = try terminal.Terminal.init(io, alloc, .{ .cols = 5, .rows = 3 });
    defer t.deinit(alloc);

    // Erase the row with a background, then print a wide character in the
    // last column so it wraps and leaves a spacer head behind.
    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("\x1b[48;2;255;0;0m\x1b[2K\x1b[1;5H橋");

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    const cells = state.row_data.get(0).cells.slice();
    try testing.expectEqual(.spacer_head, cells.items(.raw)[4].wide);

    const it: RunIterator = .init(undefined, .{
        .grid = undefined,
        .cells = cells,
    });
    try testing.expectEqual(0, it.max);
}

test "codepointIsRtl classifies strong, weak, and neutral codepoints" {
    // Strong LTR and European numbers are treated as non-RTL so they don't
    // force a run split away from a preceding LTR run.
    try std.testing.expectEqual(@as(?bool, false), codepointIsRtl('a'));
    try std.testing.expectEqual(@as(?bool, false), codepointIsRtl('5')); // European number
    // Hebrew (R) and Arabic (AL) are strong RTL.
    try std.testing.expectEqual(@as(?bool, true), codepointIsRtl(0x05D0)); // Hebrew alef
    try std.testing.expectEqual(@as(?bool, true), codepointIsRtl(0x0627)); // Arabic alef
    // Neutrals (space/punctuation) are direction-agnostic.
    try std.testing.expectEqual(@as(?bool, null), codepointIsRtl(' '));
    try std.testing.expectEqual(@as(?bool, null), codepointIsRtl('.'));
}

test "advanceRunIndex walks runs monotonically in O(1) amortized" {
    const runs = [_]VisualRun{
        .{ .visual_start = 0, .logical_start = 0, .len = 2, .is_rtl = false },
        .{ .visual_start = 2, .logical_start = 2, .len = 3, .is_rtl = true },
    };
    // Forward walk: each query starts from the previous answer.
    var idx: usize = 0;
    idx = advanceRunIndex(runs[0..], idx, 0).?;
    try std.testing.expectEqual(@as(usize, 0), idx);
    idx = advanceRunIndex(runs[0..], idx, 1).?;
    try std.testing.expectEqual(@as(usize, 0), idx);
    idx = advanceRunIndex(runs[0..], idx, 2).?;
    try std.testing.expectEqual(@as(usize, 1), idx);
    idx = advanceRunIndex(runs[0..], idx, 4).?;
    try std.testing.expectEqual(@as(usize, 1), idx);
    // Past the end: null.
    try std.testing.expect(advanceRunIndex(runs[0..], idx, 5) == null);
    try std.testing.expect(advanceRunIndex(&.{}, 0, 0) == null);
}

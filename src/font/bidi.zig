//! Shared bidi helpers for mapping between a terminal row's logical column
//! order (how cells are stored) and its visual column order (how they are
//! drawn after Unicode Bidirectional Algorithm reordering).
//!
//! The shaper (`shaper/run.zig`) resolves the whole per-row layout on the hot
//! path using a reusable `Scratch`. The cursor renderer and the mouse handler
//! need the same mapping for a single column at a time; each holds its own
//! `Scratch` across frames/events (the renderer per frame, the Surface per
//! mouse event) so neither allocates per call on bidi rows. Event-driven
//! callers use a persistent `Scratch` too; the plain allocating variants are
//! test-only wrappers. All of them MUST use the same trimming, fast-path
//! threshold, and base direction here so the cursor and mouse line up with
//! the glyphs the shaper produced.

const std = @import("std");
const terminal = @import("../terminal/main.zig");
const itijah = @import("itijah");
const font = @import("main.zig");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const log = std.log.scoped(.font_bidi);

/// Whether we already warned about a bidi resolution failure. File-scope
/// (not function-local) so tests can reset and observe it. Atomic because
/// column mapping runs on both the renderer and app threads.
var resolve_failure_warned = std.atomic.Value(bool).init(false);

/// Resolution failures degrade to identity mapping (cursor/mouse land on
/// the logical column). That is deliberate and safe, but silent wrong-cell
/// selection would be undiagnosable — warn once per process.
fn warnResolveFailureOnce() void {
    if (!resolve_failure_warned.swap(true, .monotonic)) {
        log.warn(
            "bidi layout resolution failed; falling back to identity column mapping",
            .{},
        );
    }
}

/// Which font renders a cell, resolved once per cell by the run iterator
/// and memoized here so the logical-order content pass doesn't repeat the
/// grid lookup (each one takes a shared rwlock).
pub const FontInfo = struct {
    idx: font.Collection.Index,
    fallback: ?u32 = null,
};

/// First code point that can participate in bidi reordering (the start of
/// the Hebrew block). Everything below is strongly LTR or neutral with no
/// RTL controls, so this is a cheap quick-reject; codepoints at or above it
/// are then classified precisely by bidi class in `needsBidi`.
pub const threshold: u21 = 0x0590;

/// The code point a cell contributes to bidi resolution. Empty cells map to a
/// space so blank cells resolve as neutral whitespace.
pub fn cellCodepoint(cell: terminal.page.Cell) u21 {
    const cp = cell.codepoint();
    return @intCast(if (cp == 0) ' ' else cp);
}

/// Number of columns to consider for a row: everything up to and including the
/// last non-empty cell. Trailing empty cells are ignored, matching the shaper.
pub fn rowLen(cells: []const terminal.page.Cell) usize {
    for (0..cells.len) |i| {
        const rev_i = cells.len - i - 1;
        if (!cells[rev_i].isEmpty()) return rev_i + 1;
    }
    return 0;
}

/// SIMD quick reject for `needsBidi`: false when every cell's codepoint
/// field is below 0x400 (so below `threshold`). Reads the field regardless of
/// content tag, so a bg-colour cell can only cause a false positive, which
/// the precise loop in `needsBidi` then rejects. This runs on every row of
/// every frame, so it is written to vectorize.
fn maybeBidi(cells: []const terminal.page.Cell) bool {
    comptime assert(@bitSizeOf(terminal.page.Cell) == 64);
    comptime assert(@bitOffsetOf(terminal.page.Cell, "content") == 2);
    comptime assert(0x400 <= threshold);
    const raw: []const u64 = @ptrCast(cells);
    // Codepoint bits 10..20 of the content field (cell bits 12..22).
    const mask: u64 = 0x7FF << 12;
    const N = 8;
    var acc: @Vector(N, u64) = @splat(0);
    var i: usize = 0;
    while (i + N <= raw.len) : (i += N) acc |= @as(@Vector(N, u64), raw[i..][0..N].*);
    var rest: u64 = @reduce(.Or, acc);
    while (i < raw.len) : (i += 1) rest |= raw[i];
    return rest & mask != 0;
}

/// True if any cell in the (already length-trimmed) slice can trigger bidi
/// reordering. When false, the caller can skip the UAX #9 pass entirely.
///
/// Only these classes can produce an odd embedding level (and therefore a
/// non-identity visual order) when the paragraph base is LTR:
///   R / AL      — strong RTL characters (UAX #9 I1 raises strong RTL to the
///                 next odd level)
///   AN          — arabic numbers (I1 raises them, and N1 makes them act as
///                 R when resolving adjacent neutrals)
///   RLE/RLO/RLI — explicit RTL embeddings/overrides/isolates (raise the
///                 level to the next odd value)
///   FSI         — isolate whose direction is resolved from content, which
///                 may be RTL
/// Everything else keeps all levels even under an LTR base — LRE/LRO/LRI
/// raise levels only to even values, PDF/PDI just pop, EN resolves to L via
/// W7 absent RTL context, and neutrals take the surrounding (LTR) direction
/// — so L2 reverses nothing and itijah returns the identity mapping. CJK,
/// emoji, and other >= 0x0590 LTR/neutral scripts stay on the fast path.
pub fn needsBidi(cells: []const terminal.page.Cell) bool {
    if (!maybeBidi(cells)) return false;

    for (cells) |cell| {
        const cp = cellCodepoint(cell);
        if (cp < threshold) continue;
        switch (itijah.unicode.bidiClass(cp)) {
            .right_to_left,
            .right_to_left_arabic,
            .arabic_number,
            .right_to_left_embedding,
            .right_to_left_override,
            .right_to_left_isolate,
            .first_strong_isolate,
            => return true,
            else => {},
        }
    }
    return false;
}

/// Box-drawing verticals that split a row into panes or table columns.
fn isSegmentBorder(cp: u21) bool {
    return switch (cp) {
        0x2502, 0x2503, 0x2506, 0x2507, 0x250A, 0x250B, 0x2551, 0x23B8, 0x23B9 => true,
        else => false,
    };
}

const Direction = enum { logical_to_visual, visual_to_logical };

fn translate(
    alloc: Allocator,
    cells: []const terminal.page.Cell,
    col: u16,
    comptime dir: Direction,
) u16 {
    var scratch: Scratch = .{};
    defer scratch.deinit(alloc);
    return translateScratch(&scratch, alloc, cells, col, dir);
}

/// Map a logical column to the visual column where it is drawn. Used to place
/// the cursor. Degrades to identity (the logical column) on any allocation or
/// resolution failure, so cursor rendering never fails because of bidi.
fn visualForLogical(
    alloc: Allocator,
    cells: []const terminal.page.Cell,
    logical: u16,
) u16 {
    return translate(alloc, cells, logical, .logical_to_visual);
}

/// Map a visual column (e.g. a mouse click position) back to the logical
/// column it corresponds to. Degrades to identity on failure.
fn logicalForVisual(
    alloc: Allocator,
    cells: []const terminal.page.Cell,
    visual: u16,
) u16 {
    return translate(alloc, cells, visual, .visual_to_logical);
}

/// Reusable buffers so callers on a per-frame or per-row path can map columns
/// without allocating on every call. The cursor renderer holds one across
/// frames; the shaper holds one across rows. `alloc` is still used to grow the
/// buffers, but steady-state reuse avoids the churn.
pub const Scratch = struct {
    codepoints: std.ArrayListUnmanaged(u21) = .empty,
    layout: itijah.VisualLayoutScratch = .{},
    font_infos: std.ArrayListUnmanaged(FontInfo) = .empty,
    // Post-processed copies of itijah's index maps. itijah's scratch view
    // exposes them as const slices, but the wide-pair fix in
    // resolveRowLayoutScratch must mutate them, so they are copied here and
    // these copies are what every consumer reads.
    l_to_v: std.ArrayListUnmanaged(u32) = .empty,
    v_to_l: std.ArrayListUnmanaged(u32) = .empty,

    pub fn deinit(self: *Scratch, alloc: Allocator) void {
        self.codepoints.deinit(alloc);
        self.layout.deinit(alloc);
        self.font_infos.deinit(alloc);
        self.l_to_v.deinit(alloc);
        self.v_to_l.deinit(alloc);
    }
};

/// A row's resolved bidi layout: parallel index maps between logical and
/// visual column order, plus the visual runs in visual order. The slices are
/// owned by the `Scratch` the layout was resolved with and remain valid until
/// the next `resolveRowLayoutScratch` call on that scratch.
pub const Layout = struct {
    l_to_v: []const u32,
    v_to_l: []const u32,
    runs: []const itijah.VisualRun,
};

/// Resolve the full bidi layout for a row, or null when the row needs no
/// reordering (identity) — the caller must treat null as visual == logical.
/// The returned slices live in `scratch` and are valid until the next call
/// with the same scratch. Wide (2-cell) characters are atomic: the head is
/// always immediately left of its spacer tail in visual order.
///
/// This is the single place a row's layout is computed: the shaper's run
/// iterator, the cursor renderer, and the mouse mapper all consume these
/// arrays, so they always agree with each other and with any post-processing
/// applied here.
///
/// The layout uses an LTR paragraph base — the "terminal line model". A pure
/// RTL run still reverses so Persian/Arabic reads right-to-left, but
/// left-to-right structure on the same line (line numbers, gutters like
/// `bat`/`less -N`, prompts, table columns) keeps its place instead of being
/// dragged around by the RTL text. Auto-detecting the base per line
/// (auto_ltr) reads pure Persian slightly better but scrambles those mixed
/// lines, so we follow upstream and anchor LTR.
pub fn resolveRowLayoutScratch(
    scratch: *Scratch,
    alloc: Allocator,
    cells: []const terminal.page.Cell,
) !?Layout {
    const len = rowLen(cells);
    if (len == 0 or !needsBidi(cells[0..len])) return null;

    scratch.codepoints.clearRetainingCapacity();
    try scratch.codepoints.ensureTotalCapacity(alloc, len);
    scratch.codepoints.items.len = len;
    for (cells[0..len], 0..) |cell, i| {
        // A spacer tail inherits its head's codepoint so the pair always
        // shares a bidi class (hence embedding level) and stays adjacent
        // through reordering; the post-process below then fixes the
        // intra-pair order.
        //
        // A box-drawing vertical (tmux/vim/herdr pane border, TUI table
        // column) becomes LRM: a strong-L, zero-width mark. Under our LTR
        // base this makes each stretch between borders behave as its own
        // paragraph, so RTL text never swaps across a border. Idea from
        // LordVersA's rtl-support branch (ghostty-org/ghostty#11079).
        const cp = cellCodepoint(cell);
        scratch.codepoints.items[i] = if (cell.wide == .spacer_tail and i > 0)
            scratch.codepoints.items[i - 1]
        else if (isSegmentBorder(cp))
            0x200E
        else
            cp;
    }

    const view = try itijah.resolveVisualLayoutScratch(
        alloc,
        &scratch.layout,
        scratch.codepoints.items,
        .{ .base_dir = .ltr },
    );

    // itijah's scratch view is const; copy the maps into scratch-owned
    // storage the wide-pair fix below can mutate.
    scratch.l_to_v.clearRetainingCapacity();
    try scratch.l_to_v.appendSlice(alloc, view.l_to_v);
    scratch.v_to_l.clearRetainingCapacity();
    try scratch.v_to_l.appendSlice(alloc, view.v_to_l);
    const l_to_v = scratch.l_to_v.items;
    const v_to_l = scratch.v_to_l.items;

    // Wide pairs are atomic on the grid: enforce head-left-of-tail. The
    // pair shares a level (same codepoint class), so reordering keeps the
    // two visually adjacent; an RTL run reverses their order, which we
    // undo here. All consumers read these arrays (never per-run
    // arithmetic), so the fix is visible everywhere at once.
    for (cells[0..len], 0..) |cell, i| {
        if (cell.wide != .wide) continue;
        if (i + 1 >= len) continue;
        if (cells[i + 1].wide != .spacer_tail) continue;
        const vh = l_to_v[i];
        const vt = l_to_v[i + 1];
        // Non-adjacent head/tail means a dependency bug (the shared-codepoint
        // trick above guarantees equal levels); skip the swap so a violated
        // invariant yields wrong order for that pair, not a crash/UB.
        if (!(vh + 1 == vt or vt + 1 == vh)) continue;
        if (vh > vt) {
            l_to_v[i] = vt;
            l_to_v[i + 1] = vh;
            v_to_l[vt] = @intCast(i);
            v_to_l[vh] = @intCast(i + 1);
        }
    }

    return .{ .l_to_v = l_to_v, .v_to_l = v_to_l, .runs = view.runs };
}

fn translateScratch(
    scratch: *Scratch,
    alloc: Allocator,
    cells: []const terminal.page.Cell,
    col: u16,
    comptime dir: Direction,
) u16 {
    const len = rowLen(cells);

    // Columns past the resolved content map to themselves; identity rows
    // (null layout) do too. Degrading to identity on resolution failure means
    // cursor/mouse mapping never fails because of bidi.
    if (col >= len) return col;
    const layout = (resolveRowLayoutScratch(scratch, alloc, cells) catch {
        warnResolveFailureOnce();
        return col;
    }) orelse return col;
    const map = switch (dir) {
        .logical_to_visual => layout.l_to_v,
        .visual_to_logical => layout.v_to_l,
    };
    return @intCast(map[col]);
}

/// Reusable-scratch variant of `visualForLogical` for per-frame callers.
pub fn visualForLogicalScratch(
    scratch: *Scratch,
    alloc: Allocator,
    cells: []const terminal.page.Cell,
    logical: u16,
) u16 {
    return translateScratch(scratch, alloc, cells, logical, .logical_to_visual);
}

/// Reusable-scratch variant of `logicalForVisual` for per-frame callers.
pub fn logicalForVisualScratch(
    scratch: *Scratch,
    alloc: Allocator,
    cells: []const terminal.page.Cell,
    visual: u16,
) u16 {
    return translateScratch(scratch, alloc, cells, visual, .visual_to_logical);
}

const testing = std.testing;
const Cell = terminal.page.Cell;

test "cellCodepoint maps empty cell to space" {
    try testing.expectEqual(@as(u21, ' '), cellCodepoint(Cell.init(0)));
    try testing.expectEqual(@as(u21, 'a'), cellCodepoint(Cell.init('a')));
    try testing.expectEqual(@as(u21, 0x05D0), cellCodepoint(Cell.init(0x05D0)));
}

test "rowLen ignores trailing empty cells" {
    const cells = [_]Cell{ Cell.init('a'), Cell.init('b'), Cell.init(0), Cell.init(0) };
    try testing.expectEqual(@as(usize, 2), rowLen(cells[0..]));

    const blank = [_]Cell{ Cell.init(0), Cell.init(0) };
    try testing.expectEqual(@as(usize, 0), rowLen(blank[0..]));
}

test "needsBidi threshold boundary" {
    // 0x058F is just below the Hebrew block: no reordering possible.
    const below = [_]Cell{ Cell.init('a'), Cell.init(0x058F) };
    try testing.expect(!needsBidi(below[0..]));

    // 0x0590 is the first code point that can participate in bidi. It is
    // unassigned within the Hebrew block, so DerivedBidiClass defaults it
    // to class R (@missing: 0590..05FF; Right_To_Left) and the class check
    // still reports true.
    const at = [_]Cell{ Cell.init('a'), Cell.init(0x0590) };
    try testing.expect(needsBidi(at[0..]));
}

test "needsBidi is false for CJK and emoji rows" {
    // CJK and emoji are above the 0x0590 quick-reject threshold but are
    // strongly LTR-or-neutral: they can never reorder under an LTR base.
    const cjk = [_]Cell{ Cell.init(0x4E2D), Cell.init(0x6587) };
    try testing.expect(!needsBidi(cjk[0..]));
    const emoji = [_]Cell{ Cell.init('a'), Cell.init(0x1F600) };
    try testing.expect(!needsBidi(emoji[0..]));
}

test "needsBidi is true for RTL classes, arabic numbers, and RTL controls" {
    inline for (.{
        0x05D0, // Hebrew alef (R)
        0x0627, // Arabic alef (AL)
        0x0660, // Arabic-Indic digit zero (AN)
        0x202B, // RLE
        0x202E, // RLO
        0x2067, // RLI
        0x2068, // FSI (can resolve RTL from content)
    }) |cp| {
        const cells = [_]Cell{ Cell.init('a'), Cell.init(cp) };
        try testing.expect(needsBidi(cells[0..]));
    }
}

test "LTR row maps to identity" {
    const alloc = testing.allocator;
    const cells = [_]Cell{ Cell.init('h'), Cell.init('i'), Cell.init('!') };
    for (0..3) |k| {
        const c: u16 = @intCast(k);
        try testing.expectEqual(c, visualForLogical(alloc, cells[0..], c));
        try testing.expectEqual(c, logicalForVisual(alloc, cells[0..], c));
    }
}

test "pure RTL row reverses and round-trips" {
    const alloc = testing.allocator;
    // Three Hebrew letters (bidi class R): alef, bet, gimel. Under an LTR
    // paragraph base a pure-RTL run reverses, so logical 0 draws at the
    // rightmost visual column.
    const cells = [_]Cell{ Cell.init(0x05D0), Cell.init(0x05D1), Cell.init(0x05D2) };

    try testing.expectEqual(@as(u16, 2), visualForLogical(alloc, cells[0..], 0));
    try testing.expectEqual(@as(u16, 1), visualForLogical(alloc, cells[0..], 1));
    try testing.expectEqual(@as(u16, 0), visualForLogical(alloc, cells[0..], 2));

    // logicalForVisual is the exact inverse of visualForLogical.
    for (0..3) |k| {
        const c: u16 = @intCast(k);
        try testing.expectEqual(c, logicalForVisual(alloc, cells[0..], visualForLogical(alloc, cells[0..], c)));
    }
}

test "mapping degrades to identity on allocation failure" {
    // The degrade path warns once per process; keep the expected-failure
    // noise out of the test output.
    const saved_log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved_log_level;

    // A reorderable row that cannot allocate must fall back to the input
    // column so cursor/mouse mapping never fails because of bidi.
    const cells = [_]Cell{ Cell.init(0x05D0), Cell.init(0x05D1) };
    try testing.expectEqual(@as(u16, 1), visualForLogical(testing.failing_allocator, cells[0..], 1));
    try testing.expectEqual(@as(u16, 0), logicalForVisual(testing.failing_allocator, cells[0..], 0));
}

test "columns past content map to themselves" {
    const alloc = testing.allocator;
    const cells = [_]Cell{ Cell.init(0x05D0), Cell.init(0x05D1) };
    // Column 5 is past the 2-cell row content: identity, no allocation.
    try testing.expectEqual(@as(u16, 5), visualForLogical(alloc, cells[0..], 5));
}

test "mixed LTR and RTL row: LTR prefix stays, RTL suffix reverses" {
    const alloc = testing.allocator;
    // "AB" (LTR) followed by Hebrew alef, bet (RTL). With an LTR paragraph
    // base the LTR prefix keeps visual columns 0,1 and the RTL run reverses
    // within visual columns 2,3.
    const cells = [_]Cell{
        Cell.init('A'),
        Cell.init('B'),
        Cell.init(0x05D0),
        Cell.init(0x05D1),
    };

    try testing.expectEqual(@as(u16, 0), visualForLogical(alloc, cells[0..], 0));
    try testing.expectEqual(@as(u16, 1), visualForLogical(alloc, cells[0..], 1));

    // The RTL run occupies visual columns {2,3}; the first logical RTL cell
    // (alef) draws to the right of the second (bet).
    const v_alef = visualForLogical(alloc, cells[0..], 2);
    const v_bet = visualForLogical(alloc, cells[0..], 3);
    try testing.expect(v_alef > v_bet);
    try testing.expect((v_alef == 2 or v_alef == 3) and (v_bet == 2 or v_bet == 3));

    // Every column round-trips through the inverse mapping.
    for (0..4) |k| {
        const c: u16 = @intCast(k);
        try testing.expectEqual(c, logicalForVisual(alloc, cells[0..], visualForLogical(alloc, cells[0..], c)));
    }
}

test "European digits alone do not reorder (fast-path threshold safety)" {
    const alloc = testing.allocator;
    // ASCII digits are below the 0x0590 threshold and carry no strong RTL
    // context, so needsBidi is false and the mapping is the identity: this is
    // exactly the assumption the fast path relies on.
    const cells = [_]Cell{ Cell.init('1'), Cell.init('2'), Cell.init('3') };
    try testing.expect(!needsBidi(cells[0..]));
    for (0..3) |k| {
        const c: u16 = @intCast(k);
        try testing.expectEqual(c, visualForLogical(alloc, cells[0..], c));
    }
}

test "European digits after strong RTL participate in reordering" {
    const alloc = testing.allocator;
    // A strong RTL char followed by digits: the row must go through the UAX #9
    // pass (needsBidi true) and the resulting map must be a valid permutation
    // that round-trips. We assert invariants rather than exact positions
    // because number handling under RTL is subtle.
    const cells = [_]Cell{ Cell.init(0x05D0), Cell.init('1'), Cell.init('2') };
    try testing.expect(needsBidi(cells[0..]));

    var seen: [3]bool = @splat(false);
    for (0..3) |k| {
        const c: u16 = @intCast(k);
        const v = visualForLogical(alloc, cells[0..], c);
        try testing.expect(v < 3);
        try testing.expect(!seen[v]); // bijection: no visual column reused
        seen[v] = true;
        try testing.expectEqual(c, logicalForVisual(alloc, cells[0..], v));
    }
}

test "wide char pair stays atomic under RTL reordering" {
    const alloc = testing.allocator;
    var scratch: Scratch = .{};
    defer scratch.deinit(alloc);

    // [alef][wide CJK][spacer_tail][bet] — logical order.
    var cells = [_]Cell{
        Cell.init(0x05D0),
        Cell.init(0x4E2D),
        Cell.init(0),
        Cell.init(0x05D1),
    };
    cells[1].wide = .wide;
    cells[2].wide = .spacer_tail;

    const layout = (try resolveRowLayoutScratch(&scratch, alloc, cells[0..])).?;
    const v_head = layout.l_to_v[1];
    const v_tail = layout.l_to_v[2];
    // Head immediately left of tail, always.
    try testing.expectEqual(v_head + 1, v_tail);
    // Round-trip integrity after the pair fix.
    for (0..4) |i| {
        try testing.expectEqual(@as(u32, @intCast(i)), layout.v_to_l[layout.l_to_v[i]]);
    }
}

test "wide neutral pair reversed by an RTL run is re-pinned head-left" {
    const alloc = testing.allocator;
    var scratch: Scratch = .{};
    defer scratch.deinit(alloc);

    // [alef][fullwidth ！][spacer_tail][bet]. U+FF01 is a neutral (ON), so
    // between two Hebrew letters the whole row resolves RTL and reverses,
    // which flips the pair tail-left-of-head; the post-process must pin the
    // head back immediately left of its tail.
    var cells = [_]Cell{
        Cell.init(0x05D0),
        Cell.init(0xFF01),
        Cell.init(0),
        Cell.init(0x05D1),
    };
    cells[1].wide = .wide;
    cells[2].wide = .spacer_tail;

    const layout = (try resolveRowLayoutScratch(&scratch, alloc, cells[0..])).?;
    // Prove the row actually reversed (this is what exercises the fix).
    try testing.expectEqual(@as(u32, 3), layout.l_to_v[0]);
    const v_head = layout.l_to_v[1];
    const v_tail = layout.l_to_v[2];
    try testing.expectEqual(v_head + 1, v_tail);
    // Round-trip integrity after the pair fix.
    for (0..4) |i| {
        try testing.expectEqual(@as(u32, @intCast(i)), layout.v_to_l[layout.l_to_v[i]]);
    }
}

test "resolveRowLayoutScratch returns null for identity rows" {
    const alloc = testing.allocator;
    var scratch: Scratch = .{};
    defer scratch.deinit(alloc);
    const cells = [_]Cell{ Cell.init('h'), Cell.init('i') };
    try testing.expect((try resolveRowLayoutScratch(&scratch, alloc, cells[0..])) == null);
}

test "resolution failure degrades to identity and sets the warn-once flag" {
    // The degrade path warns (once per process); keep the expected-failure
    // noise out of the test output.
    const saved_log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved_log_level;

    resolve_failure_warned.store(false, .monotonic);

    var scratch: Scratch = .{};
    defer scratch.deinit(testing.failing_allocator);
    const cells = [_]Cell{ Cell.init(0x05D0), Cell.init(0x05D1) };
    try testing.expectEqual(
        @as(u16, 0),
        logicalForVisualScratch(&scratch, testing.failing_allocator, cells[0..], 0),
    );
    try testing.expect(resolve_failure_warned.load(.monotonic));

    // Subsequent failures leave the flag set (warn-once, not warn-always).
    try testing.expectEqual(
        @as(u16, 1),
        logicalForVisualScratch(&scratch, testing.failing_allocator, cells[0..], 1),
    );
    try testing.expect(resolve_failure_warned.load(.monotonic));
}

test "one scratch maps correctly across different rows" {
    // The Surface mouse handler holds one persistent Scratch across motion
    // events; moving between rows must not leak the previous row's layout.
    const alloc = testing.allocator;
    var scratch: Scratch = .{};
    defer scratch.deinit(alloc);

    // Pure RTL row reverses: visual 0 is the last logical column.
    const rtl = [_]Cell{ Cell.init(0x05D0), Cell.init(0x05D1), Cell.init(0x05D2) };
    try testing.expectEqual(@as(u16, 2), logicalForVisualScratch(&scratch, alloc, rtl[0..], 0));

    // An identity row visited right after a bidi row must not reuse the
    // stale layout left in the scratch.
    const ltr = [_]Cell{ Cell.init('h'), Cell.init('i'), Cell.init('!') };
    try testing.expectEqual(@as(u16, 1), logicalForVisualScratch(&scratch, alloc, ltr[0..], 1));

    // A different bidi row re-resolves: "A" keeps visual 0, the RTL suffix
    // (alef, bet) reverses within visual columns {1,2}.
    const mixed = [_]Cell{ Cell.init('A'), Cell.init(0x05D0), Cell.init(0x05D1) };
    try testing.expectEqual(@as(u16, 0), logicalForVisualScratch(&scratch, alloc, mixed[0..], 0));
    try testing.expectEqual(@as(u16, 1), logicalForVisualScratch(&scratch, alloc, mixed[0..], 2));
    try testing.expectEqual(@as(u16, 2), logicalForVisualScratch(&scratch, alloc, mixed[0..], 1));
}

test "scratch helpers agree with allocating helpers" {
    // The scratch variants (cursor renderer, Surface mouse handler) and the
    // allocating convenience variants must map identically, or the cursor
    // and selection desync. Both must also match what the shaper resolves,
    // since all three share this module.
    const alloc = testing.allocator;
    var scratch: Scratch = .{};
    defer scratch.deinit(alloc);

    const cells = [_]Cell{
        Cell.init('A'),
        Cell.init(0x05D0),
        Cell.init(0x05D1),
        Cell.init('B'),
    };

    for (0..4) |k| {
        const c: u16 = @intCast(k);
        try testing.expectEqual(
            visualForLogical(alloc, cells[0..], c),
            visualForLogicalScratch(&scratch, alloc, cells[0..], c),
        );
        try testing.expectEqual(
            logicalForVisual(alloc, cells[0..], c),
            logicalForVisualScratch(&scratch, alloc, cells[0..], c),
        );
    }
}

test "alternating direction row round-trips at width" {
    // The adversarial shape for run lookup and layout resolution: a row
    // alternating direction every TWO cells yields one RTL run per pair
    // (~256 visual runs) and every RTL pair genuinely reverses. The pair
    // width is load-bearing: alternating single cells is an identity trap
    // — each RTL run then has length 1, UAX #9 L2's reversal of it is a
    // no-op, the whole map degenerates to identity, and every assertion
    // below would pass against an identity fallback. Pins (a)
    // resolveRowLayoutScratch integrity at width — l_to_v and v_to_l stay
    // inverse permutations for every column — and (b) the mapping helpers
    // agreeing with the layout arrays. Two separate scratches are
    // required: the layout's slices live in the scratch it was resolved
    // with and are invalidated by the helper's own resolve, so the helper
    // must not share that scratch.
    const alloc = testing.allocator;
    const width = 512;

    // Columns 0,1 = 'a' (strong L); 2,3 = alef (strong R); repeating.
    // Each alef pair reverses within its own two visual columns while the
    // LTR cells hold their positions under the LTR paragraph base.
    var cells: [width]Cell = undefined;
    for (&cells, 0..) |*cell, i| {
        cell.* = Cell.init(if (i % 4 < 2) 'a' else 0x05D0);
    }

    var scratch: Scratch = .{};
    defer scratch.deinit(alloc);
    var scratch2: Scratch = .{};
    defer scratch2.deinit(alloc);

    const layout = (try resolveRowLayoutScratch(&scratch, alloc, cells[0..])).?;

    // The first RTL pair (logical columns 2,3) must actually reverse, in
    // both directions: an identity fallback fails here immediately.
    try testing.expectEqual(@as(u32, 3), layout.l_to_v[2]);
    try testing.expectEqual(@as(u32, 2), layout.l_to_v[3]);
    try testing.expectEqual(@as(u32, 3), layout.v_to_l[2]);
    try testing.expectEqual(@as(u32, 2), layout.v_to_l[3]);

    for (0..width) |i| {
        const v = layout.l_to_v[i];
        try testing.expect(v < width);
        try testing.expectEqual(@as(u32, @intCast(i)), layout.v_to_l[v]);
        try testing.expectEqual(
            @as(u16, @intCast(v)),
            visualForLogicalScratch(&scratch2, alloc, cells[0..], @intCast(i)),
        );
    }
}

test "box-drawing border keeps RTL segments on their own side" {
    const alloc = testing.allocator;
    // [alef][bet][│][gimel][dalet]: each side reverses in place; without the
    // border split the neutral │ would join both sides into one RTL run and
    // swap them across the border.
    const cells = [_]Cell{
        Cell.init(0x05D0),
        Cell.init(0x05D1),
        Cell.init(0x2502),
        Cell.init(0x05D2),
        Cell.init(0x05D3),
    };
    const expected = [_]u16{ 1, 0, 2, 4, 3 };
    for (expected, 0..) |v, l| {
        try testing.expectEqual(v, visualForLogical(alloc, cells[0..], @intCast(l)));
    }
}

test "maybeBidi quick reject" {
    var cells: [19]Cell = @splat(Cell.init('a'));
    try testing.expect(!maybeBidi(cells[0..]));
    try testing.expect(!maybeBidi(cells[0..0]));
    for (0..cells.len) |i| {
        var c = cells;
        c[i] = Cell.init(0x0627);
        try testing.expect(maybeBidi(c[0..]));
        try testing.expect(needsBidi(c[0..]));
    }
    cells[3] = Cell.init(0x03A9); // Greek, below 0x400
    try testing.expect(!maybeBidi(cells[0..]));
}

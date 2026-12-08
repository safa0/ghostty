# itijah

A copy of the `src/` directory of [itijah](https://github.com/DiaaEddin/itijah),
a pure-Zig implementation of the Unicode Bidirectional Algorithm (UAX #9) by
DiaaEddin, used by `src/font/bidi.zig` for right-to-left text.

This is MIT licensed, see `LICENSE` in this directory.

Fetched tag: v0.2.1 (a8a70fc73ea7bcfcffd260e390521c521c1e8490). The
`test/diff_oracle.zig` file is left out (it links FriBidi).

It is vendored rather than listed in `build.zig.zon` because the v0.2.1
package does not build with Zig 0.17: its `build.zig` uses `std.fs.cwd()` and
pins an older uucode whose `build.zig` no longer compiles. The only local
change is `std.ArrayList` fields defaulting to `.empty` instead of `.{}`, as
Zig 0.17 requires. Once itijah publishes a Zig 0.17 release this directory
should be replaced by a normal `build.zig.zon` dependency.

`src/build/SharedDeps.zig` builds `src/lib.zig` as a module and gives it
Ghostty's own `uucode` module, which carries the four bidi fields itijah reads
(see `src/build/uucode_config.zig`).

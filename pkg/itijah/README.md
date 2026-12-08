# itijah (vendored)

Pure-Zig UAX #9 bidi library by DiaaEddin: https://github.com/DiaaEddin/itijah

Vendored from tag v0.2.1 (a8a70fc73ea7bcfcffd260e390521c521c1e8490), `src/` only
(minus test/diff_oracle.zig), unmodified except where noted in git history. Vendored because
v0.2.1's build.zig (and its pinned uucode) do not build under Zig 0.17; the
library sources are wired directly as a module in `src/build/SharedDeps.zig`
and use Ghostty's own uucode module (which carries the bidi fields).

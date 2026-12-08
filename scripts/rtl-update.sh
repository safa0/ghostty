#!/usr/bin/env bash
# Rebuild the RTL/Persian Ghostty fork on the latest upstream release.
#
#   scripts/rtl-update.sh            latest stable tag vX.Y.Z
#   scripts/rtl-update.sh --main     origin/main instead of a tag
#   scripts/rtl-update.sh --fast     only the bidi/shaper tests (full suite
#                                    plus app build takes ~25 min the
#                                    first time on an M-series Mac)
#
# The RTL patches come from `rtl-upstream` when the target already contains
# the commit that branch is based on (any release cut after it), otherwise from
# `rtl-persian`. They are rebased onto the target as `rtl-persian-<label>` in a
# dedicated worktree (<repo>-worktrees/rtl-build), tested, and built as a
# ReleaseFast macOS app whose version reads e.g. `1.5.0+rtl.6.1a2b3c4`.
# Nothing is pushed or installed; the app path is printed at the end.
set -euo pipefail

target_main=false
fast=false
for arg in "$@"; do
  case "$arg" in
    --main) target_main=true ;;
    --fast) fast=true ;;
    -h | --help)
      sed -n '2,15p' "$0"
      exit 0
      ;;
    *)
      echo "unknown argument: $arg" >&2
      exit 64
      ;;
  esac
done

die() {
  echo "rtl-update: $*" >&2
  exit 1
}

# All worktrees share one repository; work from its common dir.
common_dir=$(git rev-parse --path-format=absolute --git-common-dir)
repo=$(dirname "$common_dir")
build_wt="$(dirname "$repo")/$(basename "$repo")-worktrees/rtl-build"
g() { git -C "$repo" "$@"; }

echo "==> Fetching origin"
g fetch --quiet origin --tags

if $target_main; then
  target=origin/main
  label="main-$(g rev-parse --short origin/main)"
else
  target=$(g tag --list 'v*' --sort=-v:refname |
    grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)
  [ -n "$target" ] || die "no stable vX.Y.Z tag found"
  label=$target
fi

# Pick the patch source and the commit its patches start from.
source=""
if g rev-parse --verify --quiet refs/heads/rtl-upstream >/dev/null; then
  up_base=$(g merge-base rtl-upstream origin/main)
  if g merge-base --is-ancestor "$up_base" "$target"; then
    source=rtl-upstream
    old_base=$up_base
  fi
fi
if [ -z "$source" ]; then
  g rev-parse --verify --quiet refs/heads/rtl-persian >/dev/null ||
    die "neither rtl-upstream (usable for $target) nor rtl-persian exists"
  source=rtl-persian
  old_base=$(g describe --tags --abbrev=0 --match 'v[0-9]*' rtl-persian)
fi
branch="rtl-persian-$label"
echo "==> Target $target, patches from $source ($(g rev-list --count "$old_base..$source") commits since $(g rev-parse --short "$old_base")), branch $branch"

# Dedicated build worktree, reused across runs so the zig cache stays warm.
if [ ! -d "$build_wt" ]; then
  g worktree add --quiet --detach "$build_wt" "$source"
fi
cd "$build_wt"
[ -z "$(git status --porcelain --untracked-files=no)" ] ||
  die "$build_wt has uncommitted changes; commit or discard them first"

git checkout --quiet -B "$branch" "$source"
if ! git rebase --quiet --onto "$target" "$old_base"; then
  conflicts=$(git diff --name-only --diff-filter=U)
  git rebase --abort
  cat >&2 <<EOF

rtl-update: rebasing $source onto $target hit conflicts in:
  ${conflicts//$'\n'/$'\n'  }

Nothing was built. Resolve them by hand:
  cd $build_wt
  git checkout -B $branch $source
  git rebase --onto $target $old_base
EOF
  exit 2
fi

zig_version=$(sed -n 's/.*\.minimum_zig_version = "\(.*\)".*/\1/p' build.zig.zon)
[ -n "$zig_version" ] || die "could not read minimum_zig_version from build.zig.zon"
mise install --quiet "zig@$zig_version"
zig() { mise exec "zig@$zig_version" -- zig "$@"; }

if $fast; then
  echo "==> Tests (fast subset: bidi, shape)"
  zig build test -Dtest-filter=bidi
  zig build test -Dtest-filter=shape
else
  echo "==> Tests (full zig build test)"
  zig build test
fi
# zig prints "failed command:" for steps that only wrote warnings; reaching
# this line means every test step passed (set -e stops on a real failure).
echo "==> Tests passed"

# Semver build metadata: base version, number of RTL commits, short sha.
base_version=$(sed -n 's/^ *\.version = "\(.*\)",/\1/p' build.zig.zon | head -n 1)
[ -n "$base_version" ] || die "could not read .version from build.zig.zon"
sha=$(git rev-parse --short HEAD)
version="$base_version+rtl.$(git rev-list --count "$target..HEAD").$sha"

echo "==> Building Ghostty.app $version (ReleaseFast)"
zig build -Doptimize=ReleaseFast -Dversion-string="$version"

app="$build_wt/macos/build/ReleaseLocal/Ghostty.app"
plist="$app/Contents/Info.plist"
[ -d "$app" ] || die "build finished but $app is missing"

# Same keys the release workflow sets, so About/Finder show the version too.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$plist"
/usr/libexec/PlistBuddy -c "Set :GhosttyCommit $sha" "$plist" 2>/dev/null ||
  /usr/libexec/PlistBuddy -c "Add :GhosttyCommit string $sha" "$plist"
# Editing Info.plist invalidates the ad-hoc signature; re-sign it locally.
codesign --force --deep --sign - \
  --preserve-metadata=entitlements,requirements,flags,runtime "$app"

echo
echo "App:     $app"
echo "Version: $("$app/Contents/MacOS/ghostty" +version 2>/dev/null | head -n 1)"
echo "Plist:   $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
echo "Branch:  $branch ($sha), not pushed"

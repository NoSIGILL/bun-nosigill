#!/usr/bin/env bash
# NoSIGILL — Windows x64 cross-build, from the same ubuntu:22.04 container as
# the Linux build. bun's build system supports windows cross-compiles via
# clang --target + an xwin splat of the MSVC CRT/STL + Windows SDK, expected
# at /opt/xwin (scripts/build/config.ts: locateWindowsSysroot).
#
# The prebuilt WebKit tarball (bun-webkit-windows-x64, bundled ICU .libs) is
# used for this first milestone. Its AOT stubs are compiled at upstream's
# floor (POPCNT) — the local-WebKit-for-Windows follow-up closes that gap.
set -euo pipefail

REPO="${GITHUB_WORKSPACE:-$(cd "$(dirname "$0")/.." && pwd)}"
WORK="$REPO/.nosigill"
XWIN_DIR="${XWIN_DIR:-/opt/xwin}"

log() { printf '\n\033[1;35m== nosigill-win: %s ==\033[0m\n' "$*"; }
die() { printf '\033[1;31mwin: %s\033[0m\n' "$*" >&2; exit 1; }
df_h() { df -h "$WORK" | tail -1 | awk '{print "  disk: "$3" used, "$4" free"}'; }

cmd="${1:-build}"
mkdir -p "$WORK"

stage_xwin() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null 2>&1 || true
  apt-get install -y -qq --no-install-recommends nasm file >/dev/null

  if [ -f "$XWIN_DIR/.splatted" ]; then
    log "xwin splat already present (cached)"
    return
  fi
  # a partially-splatted dir (previous cross-device failure) must not be reused
  rm -rf "$XWIN_DIR"
  log "install the xwin tool (downloads MSVC CRT/STL + Windows SDK)"
  if ! command -v xwin >/dev/null 2>&1; then
    local url
    url=$(curl -fsSL https://api.github.com/repos/Jake-Shadle/xwin/releases/latest \
      | grep -oE 'https://[^"]*x86_64-unknown-linux-musl[^"]*\.tar\.gz' | head -1 || true)
    if [ -n "$url" ]; then
      curl -fsSL "$url" | tar xz -C /tmp
      install -m755 "$(find /tmp -maxdepth 2 -type f -name xwin | head -1)" /usr/local/bin/xwin
    else
      cargo install xwin --locked
    fi
  fi
  mkdir -p "$XWIN_DIR"
  # bun's cross-build expects an xwin splat in winsysroot style (the VS/SDK
  # directory layout bun's config.ts locates). Exact flags come from bun's
  # own error hint. xwin's download cache (./.xwin-cache) is CWD-relative
  # and uses rename(2), which fails cross-device — the workspace is a bind
  # mount — so run xwin from /opt (same filesystem as $XWIN_DIR).
  (cd /opt && xwin --accept-license --arch x86_64 \
     --sdk-version 10.0.26100 --crt-version 14.44.17.14 \
     splat --use-winsysroot-style --preserve-ms-arch-notation \
     --include-debug-libs --output "$XWIN_DIR")
  touch "$XWIN_DIR/.splatted"
  df_h
}

stage_build() {
  export PATH="/opt/llvm/bin:$HOME/.cargo/bin:$HOME/.bun/bin:$PATH"
  [ -d "$WORK/bun/.git" ] || die "run the source stage first (ci-build.sh source)"
  rustup target add x86_64-pc-windows-msvc
  export WINDOWS_SYSROOT="$XWIN_DIR"

  export BUN_BUILD_CACHE_DIR="$WORK/build-cache"
  mkdir -p "$BUN_BUILD_CACHE_DIR"
  cd "$WORK/bun"

  local out_dir="build/release-windows-x64"
  log "cross-build bun for windows-x64 (release, prebuilt WebKit, SSE2 floor flags)"
  df_h
  set +e
  bun scripts/build.ts --profile=release --os=windows --arch=x64 \
    --baseline=on --canary=off --webkit=prebuilt --build-dir="$out_dir" \
    -j"${BUILD_JOBS:-4}" 2>&1 | tee "$WORK/build-win.log" | tail -5
  local rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log "windows build failed (exit $rc) — last 150 lines of build-win.log:"
    tail -150 "$WORK/build-win.log" || true
    exit "$rc"
  fi
  df_h
  ls -la "$out_dir" | head -20

  # The windows release profile ships a single exe (bun-profile.exe, the
  # symbol-rich build — no stripped bun.exe twin on windows-cross)
  local bin
  bin=$(find "$out_dir" -maxdepth 1 -type f -name 'bun.exe' | head -1)
  [ -n "$bin" ] || bin=$(find "$out_dir" -maxdepth 1 -type f -name 'bun-profile.exe' | head -1)
  [ -n "$bin" ] || { find build -maxdepth 3 -type f -name '*.exe' | head -20; die "bun exe not found"; }
  # absolute path: the stage step runs from the repo root, not $WORK/bun
  echo "$PWD/$bin" > "$WORK/bun-win-path.txt"
  file "$bin"
  log "built: $bin"
}

stage_stage() {
  local bin
  bin=$(cat "$WORK/bun-win-path.txt")
  mkdir -p "$WORK/out-win"
  # ship as plain bun.exe (upstream's windows zip also calls the binary bun.exe)
  cp "$bin" "$WORK/out-win/bun.exe"
  file "$WORK/out-win/bun.exe" > "$WORK/out-win/binary-info.txt"
  grep -oE 'autobuild-[0-9a-f]+' "$WORK/bun/scripts/build/deps/webkit.ts" | head -1 \
    > "$WORK/out-win/webkit-version.txt" || true
  ls -la "$WORK/out-win"
}

case "$cmd" in
  xwin) stage_xwin ;;
  build) stage_xwin; stage_build ;;
  stage) stage_stage ;;
  *) echo "usage: $0 {xwin|build|stage}" >&2; exit 2 ;;
esac

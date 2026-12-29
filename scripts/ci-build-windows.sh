#!/usr/bin/env bash
# NoSIGILL — Windows x64 cross-build, from the same ubuntu:22.04 container as
# the Linux build. bun's build system supports windows cross-compiles via
# clang --target + an xwin splat of the MSVC CRT/STL + Windows SDK, expected
# at /opt/xwin (scripts/build/config.ts: locateWindowsSysroot).
#
# v2 — LOCAL WebKit at the SSE2 floor (the prebuilt WebKit is compiled at
# upstream's Nehalem floor: its simdutf has no fallback kernel, so bun's
# startup gate aborts on pre-SSE4.2 CPUs, and its JSC/WTF code SIGILLs there).
# What the release really needs is the same recipe as the Linux build: JSC
# compiled from source with -march=x86-64. bun's build compiles a local
# WebKit checkout itself (scripts/build/deps/webkit.ts parses WebKit's
# CMakeLists file lists and compiles them in bun's own graph, with full
# Windows support: /clang: flags, offlineasm --platform=Windows, WIN32
# conditions), so the stages below only provide its inputs:
#
#   webkit  clone oven-sh/WebKit at bun's pinned autobuild tag + the AOT
#           popcnt->SWAR patch (as the Linux build does)
#   icu     ICU for windows-x64 at the SSE2 floor, two-stage cross build
#           (upstream WebKit Dockerfile.windows recipe: host tools, then
#           clang's GNU driver --target=x86_64-pc-windows-msvc producing
#           COFF), staged where bun's build expects to find it. The data
#           table (sicudt.lib) comes from the pinned prebuilt tarball —
#           pure data, no code, floor-independent.
#   build   bun scripts/build.ts --webkit=local (JSC compiled here, SSE2 floor)
set -euo pipefail

REPO="${GITHUB_WORKSPACE:-$(cd "$(dirname "$0")/.." && pwd)}"
WORK="$REPO/.nosigill"
XWIN_DIR="${XWIN_DIR:-/opt/xwin}"
WEBKIT_REPO="https://github.com/oven-sh/WebKit"

log() { printf '\n\033[1;35m== nosigill-win: %s ==\033[0m\n' "$*"; }
die() { printf '\033[1;31mwin: %s\033[0m\n' "$*" >&2; exit 1; }
df_h() { df -h "$WORK" | tail -n 1 | awk '{print "  disk: "$3" used, "$4" free"}'; }

cmd="${1:-build}"
mkdir -p "$WORK"

stage_xwin() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null 2>&1 || true
  apt-get install -y -qq --no-install-recommends nasm file python3-pip ninja-build ruby >/dev/null
  # bun 1.4.4's build graph passes `cmake --fresh` (needs >= 3.24; jammy's
  # apt cmake is 3.22) — install a modern cmake via pip
  pip3 install --quiet --upgrade cmake
  cmake --version | head -1

  # space-free alias for the SDK dir: lld-link /libpath: args split on
  # spaces, and "Windows Kits/10" cannot ride in CMAKE_*_LINKER_FLAGS
  ln -sfn "$XWIN_DIR/Windows Kits/10" "$XWIN_DIR/winkits" 2>/dev/null || true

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
  # flags mirror bun 1.4.4's own error hint exactly: both arches + ATL
  # (1.4.4's sysroot check requires the ATL headers even for x64-only builds)
  rm -f "$XWIN_DIR/.splatted"
  (cd /opt && xwin --accept-license --arch x86_64,aarch64 \
     --sdk-version 10.0.26100 --crt-version 14.44.17.14 --include-atl \
     splat --use-winsysroot-style --preserve-ms-arch-notation \
     --include-debug-libs --output "$XWIN_DIR")
  touch "$XWIN_DIR/.splatted"
  df_h
}

stage_webkit() {
  [ -d "$WORK/bun/.git" ] || die "run the source stage first (ci-build.sh source)"
  local webkit_version aot_asm
  webkit_version=$(grep -oE 'autobuild-[0-9a-f]+' "$WORK/bun/scripts/build/deps/webkit.ts" | head -1 || true)
  if [ -z "$webkit_version" ]; then
    # bun-v1.4.4 bare-sha pin: normalize to the autobuild-* tag spelling
    # (the repo only carries autobuild-* tags)
    local bare_pin
    bare_pin=$(grep -oE '"[0-9a-f]{40}"' "$WORK/bun/scripts/build/deps/webkit.ts" | head -1 | tr -d '"' || true)
    [ -n "$bare_pin" ] || die "could not extract the WebKit pin from webkit.ts"
    webkit_version="autobuild-$bare_pin"
  fi
  [ -n "$webkit_version" ] || die "webkit autobuild version not found in webkit.ts"
  echo "$webkit_version" > "$WORK/webkit-version.txt"

  if [ ! -d "$WORK/webkit/Source/WTF" ]; then
    log "clone WebKit source @ $webkit_version (local build — the prebuilt libraries are compiled at the Nehalem floor)"
    rm -rf "$WORK/webkit"
    git clone --depth 1 --branch "$webkit_version" "$WEBKIT_REPO.git" "$WORK/webkit"
    rm -rf "$WORK/webkit/.git"
  fi
  # NoSIGILL WebKit patch: the AOT LLInt countBits macro takes `popcntq`
  # on x86_64 (SIGILL on SSE2-only CPUs); patch it to the SWAR sequence.
  # The offlineasm parser rejects non-ASCII bytes in .asm files, so the patch
  # must stay ASCII-only.
  aot_asm="$WORK/webkit/Source/JavaScriptCore/llint/LowLevelInterpreterAOT.asm"
  if [ ! -f "$aot_asm" ]; then
    # bun-v1.4.4's WebKit pin predates the AOT LLInt — nothing to patch
    log "WebKit pin has no AOT LLInt (pre-1.5.0 pin) — countBits patch not needed"
  elif grep -q "NoSIGILL (v2):" "$aot_asm" 2>/dev/null; then
    log "WebKit already patched (cached checkout)"
  elif grep -q "popcntq value, value" "$aot_asm" 2>/dev/null; then
    log "apply the NoSIGILL WebKit patch (AOT countBits: SWAR instead of popcnt)"
    patch -d "$WORK/webkit" -p1 --quiet < "$REPO/patches/0002-webkit-aot-swar-countbits.patch"
  else
    die "WebKit checkout holds an unrecognized state — delete the webkit cache"
  fi

  # WebKit's own win-cross support (OptionsMSVC.cmake) checks for a
  # WebKitLibraries/windows sysroot in the OLD xwin splat layout
  # (sdk/include/{um,ucrt}, crt/include, sdk/lib/...). Reuse the /opt/xwin
  # splat via symlinks; include/ and lib/ are lowercased in the new layout.
  local wl="$WORK/webkit/WebKitLibraries/windows"
  local sdk xwin_sdk msvc ver
  # re-run the assembly when the include marker OR the lib layout is missing:
  # attempt-34/35 cached $WORK trees hold sdk/lib/<d> as a symlink straight to
  # the splat x64 dir (arch level collapsed — the -libpath: dirs dead)
  if [ ! -e "$wl/sdk/include/um/windows.h" ] || [ ! -e "$wl/sdk/lib/um/x64/winmm.lib" ]; then
    log "WebKitLibraries/windows: link the xwin splat (old-layout compat)"
    mkdir -p "$wl/sdk/include" "$wl/sdk/lib" "$wl/crt/include" "$wl/crt/lib"
    sdk="$XWIN_DIR/Windows Kits/10"
    # same glob pattern as win_sysroot_paths: include/lib lowercase with the
    # version dir in the middle ("$sdk"/include/*/um), both spellings listed,
    # nullglob instead of ls exit codes
    shopt -s nullglob
    local cand
    for d in um ucrt shared winrt; do
      for cand in "$sdk"/include/*/"$d" "$sdk"/Include/*/"$d"; do
        [ -d "$cand" ] && ln -sfn "$cand" "$wl/sdk/include/$d" && break
      done
    done
    # lib dirs must be REAL arch dirs (sdk/lib/<d>/x64), not symlinks that
    # collapse the arch level (attempt-35): per-file .lib symlinks keep the
    # -libpath: dirs alive and the case variants inside $wl (no /opt/xwin
    # writes). rm -rf first: a cached tree may hold the old collapsed symlink
    # (rm -rf on a symlink removes only the link, never the splat target).
    for d in um ucrt; do
      rm -rf "$wl/sdk/lib/$d"
      mkdir -p "$wl/sdk/lib/$d/x64"
      for cand in "$sdk"/lib/*/"$d"/x64 "$sdk"/Lib/*/"$d"/x64; do
        if [ -d "$cand" ]; then
          ln -sfn "$cand"/*.lib "$wl/sdk/lib/$d/x64/" 2>/dev/null || true
          break
        fi
      done
      [ -e "$wl/sdk/lib/$d/x64/winmm.lib" ] || [ -e "$wl/sdk/lib/$d/x64/ucrt.lib" ] \
        || die "no libs linked into $wl/sdk/lib/$d/x64"
    done
    local msvcs=("$XWIN_DIR"/VC/Tools/MSVC/*/)
    if [ -n "${msvcs[0]:-}" ]; then
      ln -sfn "${msvcs[0]%/}/include" "$wl/crt/include"
      rm -rf "$wl/crt/lib"
      mkdir -p "$wl/crt/lib/x64"
      ln -sfn "${msvcs[0]%/}/lib/x64"/*.lib "$wl/crt/lib/x64/" 2>/dev/null || true
    fi
    shopt -u nullglob
  fi
  # the new-layout splat uses 'windows.h' but OptionsMSVC checks
  # sdk/include/um/windows.h — already linked above; verify the marker
  if [ -e "$wl/sdk/include/um/windows.h" ]; then
    log "WebKitLibraries/windows OK"
  else
    die "WebKitLibraries/windows could not be assembled from the xwin splat"
  fi

  # Windows is case-insensitive, the Linux splat is not: WebKit's link lines
  # ask for 'Winmm.lib', 'DbgHelp.lib' etc. while xwin lays down lowercase.
  # Same fix as WebKit's own check-win-cross-build-deps: symlink case
  # variants INSIDE the arch dirs the -libpath: flags actually point at
  # (sdk/lib/{um,ucrt}/x64, crt/lib/x64) — attempt-34 created them one level
  # too high (next to the x64 symlinks) and DbgHelp.lib still failed.
  local libd f base variant dst arch_dir
  for libd in "$wl/sdk/lib/um" "$wl/sdk/lib/ucrt" "$wl/crt/lib"; do
    for arch_dir in "$libd/x64" "$libd/x86" "$libd/arm64"; do
      [ -d "$arch_dir" ] || continue
      for f in "$arch_dir"/*.lib; do
        [ -f "$f" ] || continue
        base=$(basename "$f" .lib)
        # multi-capital Win32 names the link lines request (the same
        # CAMELCASE_LIBS table as WebKit's check-win-cross-build-deps
        # create_lib_symlinks_for_case_sensitivity): dbghelp → DbgHelp etc.
        # The generic lower/UPPER/Capitalize variants miss the second
        # capital (DbgHelp ≠ Dbghelp — attempt-36 died on it)
        case "$base" in
          dbghelp)       extra="DbgHelp" ;;
          windowscodecs) extra="WindowsCodecs" ;;
          d2d1)          extra="D2d1" ;;
          dwrite)        extra="Dwrite DWrite" ;;
          iphlpapi)      extra="Iphlpapi" ;;
          shlwapi)       extra="Shlwapi" ;;
          *)             extra="" ;;
        esac
        for variant in "$(echo "$base" | tr 'A-Z' 'a-z')" \
                       "$(echo "$base" | tr 'a-z' 'A-Z')" \
                       "$(echo "${base:0:1}" | tr 'a-z' 'A-Z')$(echo "${base:1}" | tr 'A-Z' 'a-z')" \
                       $extra; do
          [ -n "$variant" ] || continue
          [ "$variant" = "$base" ] && continue
          dst="$arch_dir/$variant.lib"
          [ -e "$dst" ] || ln -s "$(basename "$f")" "$dst" 2>/dev/null || true
        done
      done
    done
  done
  log "WebKitLibraries/windows: case-variant lib symlinks created in arch dirs (Winmm/DbgHelp/etc)"

  # clang_rt.builtins-x86_64.lib: OptionsMSVC looks for it next to clang-cl
  # or in WebKitLibraries/windows. The Linux LLVM tarball carries no
  # windows builtins — pull the one file out of the Windows LLVM archive
  # (cached in the xwin dir; ~500MB once, reused across runs).
  local crt_lib="$wl/clang_rt.builtins-x86_64.lib"
  if [ ! -f "$crt_lib" ]; then
    local wllvm="$XWIN_DIR/llvm-win.tar.xz"
    if [ ! -s "$wllvm" ]; then
      log "download the Windows LLVM archive (for clang_rt builtins)"
      curl -sL -m 900 -o "$wllvm" \
        "https://github.com/llvm/llvm-project/releases/download/llvmorg-20.1.0/clang%2bllvm-20.1.0-x86_64-pc-windows-msvc.tar.xz" \
        || true
    fi
    if [ -s "$wllvm" ]; then
      local member
      member=$(tar -tJf "$wllvm" 2>/dev/null | grep -E "clang_rt\.builtins-x86_64\.lib$" | head -1 || true)
      if [ -n "$member" ]; then
        tar -xJf "$wllvm" -O "$member" > "$crt_lib" 2>/dev/null || true
        log "clang_rt.builtins-x86_64.lib extracted from the Windows LLVM archive"
      fi
    fi
  fi
  if [ ! -f "$crt_lib" ]; then
    # clang resource dir layout: <prefix>/lib/clang/<ver>/lib/{windows,x86_64-pc-windows-msvc}/
    # and LLVM 16+ also ships the .a spelling; search all spellings
    found_rt=$(find /opt/llvm /usr/lib/llvm* -name "clang_rt.builtins-x86_64.lib" 2>/dev/null | head -1 || true)
    if [ -z "$found_rt" ]; then
      found_rt=$(find /opt/llvm /usr/lib/llvm* -path "*lib/clang*" -name "clang_rt.builtins*.a" 2>/dev/null | grep -i "windows\|x86_64-pc" | head -1 || true)
      if [ -n "$found_rt" ]; then
        # lld-link needs a .lib-named import/archive: a copy with the .lib
        # extension works (llvm-lib archive format is the same)
        cp -f "$found_rt" "$crt_lib"
        log "clang_rt staged from archive: $found_rt"
        found_rt=""
      fi
    fi
    if [ -n "$found_rt" ]; then
      cp -f "$found_rt" "$crt_lib"
      log "clang_rt.builtins-x86_64.lib staged from $found_rt"
    else
      log "WARN: clang_rt.builtins-x86_64.lib not found — OptionsMSVC may fail"
    fi
  fi
  df_h
}

# Directory layout helpers for the xwin winsysroot-style splat (Visual Studio
# layout: `VC/Tools/MSVC/<ver>`, `Windows Kits/10`, lowercase include/lib —
# see config.ts detectWindowsSysroot). Pure-bash globbing (nullglob): no ls
# exit codes under set -e, and paths with spaces stay quoted.
win_sysroot_paths() { # sets crt_inc ucrt_inc um_inc shared_inc crt_lib ucrt_lib um_lib
  # both cases in the patterns: xwin writes the SDK side title-case (Include/,
  # Lib/), the CRT side lowercase (include/, lib/) — and bash's nocaseglob is
  # unreliable across versions, so spell both out
  shopt -s nullglob
  local sdk="$XWIN_DIR/Windows Kits/10"
  local msvcs=("$XWIN_DIR"/VC/Tools/MSVC/*/)
  local msvc="${msvcs[0]:-}"
  local ucrt_incs=("$sdk"/include/*/ucrt "$sdk"/Include/*/ucrt)
  local um_incs=("$sdk"/include/*/um "$sdk"/Include/*/um)
  local shared_incs=("$sdk"/include/*/shared "$sdk"/Include/*/shared)
  local crt_libs=("$msvc"/lib/x64 "$msvc"/Lib/x64)
  local ucrt_libs=("$sdk"/lib/*/ucrt/x64 "$sdk"/Lib/*/ucrt/x64)
  local um_libs=("$sdk"/lib/*/um/x64 "$sdk"/Lib/*/um/x64)
  shopt -u nullglob
  crt_inc="${msvc:+$msvc/include}"
  ucrt_inc="${ucrt_incs[0]:-}"
  um_inc="${um_incs[0]:-}"
  shared_inc="${shared_incs[0]:-}"
  crt_lib="${crt_libs[0]:-}"
  ucrt_lib="${ucrt_libs[0]:-}"
  um_lib="${um_libs[0]:-}"
  local missing=""
  [ -n "$crt_inc" ] && [ -f "$crt_inc/vcruntime.h" ] || missing="$missing crt_inc"
  [ -n "$ucrt_inc" ] && [ -f "$ucrt_inc/corecrt.h" ] || missing="$missing ucrt_inc"
  [ -n "$um_inc" ] && [ -f "$um_inc/Windows.h" -o -f "$um_inc/windows.h" ] || missing="$missing um_inc"
  [ -n "$crt_lib" ] && [ -f "$crt_lib/libcmt.lib" ] || missing="$missing crt_lib"
  [ -n "$ucrt_lib" ] && [ -f "$ucrt_lib/ucrt.lib" ] || missing="$missing ucrt_lib"
  [ -n "$um_lib" ] && [ -f "$um_lib/kernel32.lib" ] || missing="$missing um_lib"
  if [ -n "$missing" ]; then
    log "xwin splat top-level layout:"
    find "$XWIN_DIR" -maxdepth 3 -type d 2>/dev/null | head -30 || true
    die "xwin dirs not found:$missing"
  fi
  # autoconf and make word-split $CFLAGS / $LIB at whitespace, so no path that
  # ends up in them may contain a space — but the SDK lives in 'Windows Kits'.
  # Route the SDK side through a space-free symlink; the CRT side is clean.
  local sdk2="$XWIN_DIR/sdk10"
  ln -sfn "$sdk" "$sdk2"
  shopt -s nullglob
  local ucrt_incs2=("$sdk2"/Include/*/ucrt "$sdk2"/include/*/ucrt)
  local um_incs2=("$sdk2"/Include/*/um "$sdk2"/include/*/um)
  local shared_incs2=("$sdk2"/Include/*/shared "$sdk2"/include/*/shared)
  local ucrt_libs2=("$sdk2"/Lib/*/ucrt/x64 "$sdk2"/lib/*/ucrt/x64)
  local um_libs2=("$sdk2"/Lib/*/um/x64 "$sdk2"/lib/*/um/x64)
  shopt -u nullglob
  ucrt_inc="${ucrt_incs2[0]:-}"
  um_inc="${um_incs2[0]:-}"
  shared_inc="${shared_incs2[0]:-}"
  ucrt_lib="${ucrt_libs2[0]:-}"
  um_lib="${um_libs2[0]:-}"
  local missing2=""
  [ -d "$ucrt_inc" ] || missing2="$missing2 ucrt_inc"
  [ -d "$um_inc" ] || missing2="$missing2 um_inc"
  [ -d "$ucrt_lib" ] || missing2="$missing2 ucrt_lib"
  [ -d "$um_lib" ] || missing2="$missing2 um_lib"
  if [ -n "$missing2" ]; then
    die "space-free sdk symlink globs empty:$missing2 (sdk2=$sdk2)"
  fi
}

stage_icu_win() {
  export PATH="/opt/llvm/bin:$PATH"
  command -v clang >/dev/null || die "LLVM 23 not found (run the toolchain stage)"
  [ -d "$WORK/webkit/Source/WTF" ] || die "run the webkit stage first"

  # the container has no C++ standard library headers (the Linux job gets
  # them from its glibc sysroot); the ICU host build (tools) needs <memory> etc.
  if ! echo '#include <memory>' | clang++ -E -x c++ - > /dev/null 2>&1; then
    log "install libstdc++ headers for the ICU host build"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq --no-install-recommends libstdc++-12-dev >/dev/null \
      || apt-get install -y -qq --no-install-recommends libstdc++-11-dev >/dev/null
  fi

  local icu_out="$WORK/icu-win"   # cached build output (libs + headers)
  local icu_cached=0
  if [ -f "$icu_out/lib/icuuc.lib" ] && [ -f "$icu_out/lib/icuin.lib" ] && [ -f "$icu_out/lib/sicudt.lib" ]; then
    # the cached sicudt must carry the symbol bun's Rust crate references
    # (icudt79_dat — pkgdata's suffixed icudt79l_dat does NOT satisfy it);
    # a cache saved before the incbin repack lacks it, so don't trust it
    export PATH="/opt/llvm/bin:$PATH"
    if llvm-nm "$icu_out/lib/sicudt.lib" 2>/dev/null | grep -qw "icudt79_dat"; then
      log "ICU (windows, SSE2 floor) already built (cached, sicudt symbol verified)"
      icu_cached=1
    else
      log "cached sicudt.lib lacks icudt79_dat (pre-repack cache) — rebuilding ICU"
      rm -rf "$icu_out"
    fi
  fi
  if [ "$icu_cached" = 0 ]; then
  log "build ICU for windows-x64 at the SSE2 floor (two-stage cross, upstream Dockerfile.windows recipe)"
  local icu_json="$WORK/webkit/icu/source.json"
    [ -f "$icu_json" ] || die "$icu_json not found"
    local version sha256
    version=$(sed -n 's/.*"version": "\(.*\)".*/\1/p' "$icu_json")
    sha256=$(sed -n 's/.*"sha256": "\(.*\)".*/\1/p' "$icu_json")
    [ -n "$version" ] || die "icu version not parsed from source.json"

    local src="$WORK/icu-win-src"
    rm -rf "$src" && mkdir -p "$src"
    local tgz="$src/icu4c-$version-sources.tgz"
    if [ ! -f "$tgz" ]; then
      curl -fsSL --retry 3 -o "$tgz.partial" \
        "https://github.com/unicode-org/icu/releases/download/release-$version/icu4c-$version-sources.tgz" \
        || die "icu $version source download failed"
      echo "$sha256  $tgz.partial" | sha256sum --check --quiet \
        || die "icu source sha256 mismatch (expected $sha256)"
      mv "$tgz.partial" "$tgz"
    fi
    mkdir -p "$src/icu"
    tar -xf "$tgz" -C "$src/icu" --strip-components=1 --no-same-owner \
      || die "icu source extraction failed"

    # the same patches upstream ships the prebuilt with: the weak per-item
    # zstd decompression hook (the prebuilt sicudt.lib data depends on it)
    # and the decnum allocation-failure fix
    patch -p1 -d "$src/icu" < "$WORK/webkit/icu/udata-decompress-hook.patch" \
      || die "udata-decompress-hook patch failed"
    if [ -f "$WORK/webkit/icu/decnum-allocation-failure.patch" ]; then
      patch -p1 -d "$src/icu" < "$WORK/webkit/icu/decnum-allocation-failure.patch" \
        || die "decnum-allocation-failure patch failed"
    fi

    # ICU's configure for non-GNU compilers insists that `link` is MS
    # link.exe; coreutils' link(1) trips the check. Shadow it with lld-link.
    mkdir -p "$src/shim"
    printf '#!/bin/sh\nexec lld-link "$@"\n' > "$src/shim/link"
    chmod +x "$src/shim/link"
    export PATH="$src/shim:/opt/llvm/bin:$PATH"

    # winsysroot layout discovery: canonical VS-layout paths
    local crt_inc ucrt_inc um_inc shared_inc
    local crt_lib ucrt_lib um_lib
    win_sysroot_paths
    log "xwin: crt_inc=$crt_inc ucrt_inc=$ucrt_inc um_inc=$um_inc"

    # stage 1: host build (icupkg/pkgdata/genrb run on the build machine)
    local host="$src/host"
    mkdir -p "$host"
    (cd "$host" \
      && CC=clang CXX=clang++ "$src/icu/source/runConfigureICU" Linux \
           --enable-static --disable-shared --disable-samples --disable-tests --disable-extras \
      && make -j"${BUILD_JOBS:-4}" > "$src/host-make.log" 2>&1) \
      || { tail -n 40 "$src/host-make.log" >&2; die "ICU host build failed"; }
    [ -x "$host/bin/pkgdata" ] || die "ICU host tools missing"

    # stage 2: cross build — clang's GNU driver targeting *-pc-windows-msvc
    # gives autoconf a Unix-style command line while emitting MSVC-ABI COFF
    # objects, at the NoSIGILL SSE2 floor.
    local build="$src/target" IMSVC
    IMSVC="-isystem $crt_inc -isystem $ucrt_inc -isystem $um_inc"
    [ -n "$shared_inc" ] && IMSVC="$IMSVC -isystem $shared_inc"
    mkdir -p "$build"
    (cd "$build" \
      && export LIB="$crt_lib;$ucrt_lib;$um_lib" \
      && export CC=clang CXX=clang++ AR=llvm-ar RANLIB=llvm-ranlib \
      && export CFLAGS="--target=x86_64-pc-windows-msvc $IMSVC -O2 -DU_STATIC_IMPLEMENTATION -D_MT -march=x86-64" \
      && export CXXFLAGS="--target=x86_64-pc-windows-msvc $IMSVC -O2 -DU_STATIC_IMPLEMENTATION -D_MT -march=x86-64" \
      && export LDFLAGS="--target=x86_64-pc-windows-msvc -fuse-ld=lld" \
      && "$src/icu/source/configure" --host=x86_64-w64-mingw32 \
           --with-cross-build="$host" \
           --enable-static --disable-shared --disable-samples --disable-tests \
           --disable-extras --disable-tools --with-data-packaging=static \
           ac_cv_c_compiler_gnu=yes ac_cv_cxx_compiler_gnu=yes \
           > "$src/target-configure.log" 2>&1 \
      && sed -i 's/-std=c++11/-std=c++17/' icudefs.mk \
      && make -j"${BUILD_JOBS:-4}" THREADSCPPFLAGS= THREADSCFLAGS= THREADSCXXFLAGS= \
           > "$src/target-make.log" 2>&1) \
      || { echo "--- target-configure.log (tail) ---" >&2
           tail -n 40 "$src/target-configure.log" >&2 || true
           echo "--- target-make.log (tail) ---" >&2
           tail -n 80 "$src/target-make.log" >&2 || true
           echo "--- error lines ---" >&2
           grep -n -E "error:|Error [0-9]|\\*\\*\\*" "$src/target-configure.log" "$src/target-make.log" 2>/dev/null | head -30 >&2 || true
           die "ICU cross build failed"; }
    [ -f "$build/lib/libsicuuc.a" ] || die "libsicuuc.a not produced"
    [ -f "$build/lib/libsicuin.a" ] || die "libsicuin.a not produced"

    # The data table is pure data (no code, floor-independent). ICU's pkgdata
    # static archive names the data symbol with the library suffix:
    # icudt79l_dat — but bun's src/icu/sys/package.rs expects the stem
    # icudt79_dat, and nothing else provides it (the C++ common lib receives
    # the data via udata_setCommonData; only the Rust crate hard-references
    # the symbol). Upstream sidesteps pkgdata too — WebKit's
    # icu/compress-data.ts re-embeds the package via .incbin. Do the same with
    # OUR cross-built package, ZSTD-COMPRESSED (the udata-decompress-hook
    # patch in the staged ICU build decompresses a zstd-framed blob at
    # runtime; the official npm prebuilt relies on exactly this). The raw
    # framing we shipped before bloated bun.exe's .rdata by ~20 MB, pushing
    # the template past the npm donor's length and breaking the kilo
    # cross-compile transplant. Plus the suffixed alias, harmless if
    # unreferenced.
    local sicudt dat stem
    command -v zstd >/dev/null 2>&1 || { apt-get update -qq >/dev/null 2>&1 || true; apt-get install -y -qq --no-install-recommends zstd >/dev/null; }
    dat=$(find "$build/data" -name 'icudt*.dat' -size +5M 2>/dev/null | head -1 || true)
    if [ -n "$dat" ]; then
      log "packaged ICU data: $dat ($(du -h "$dat" | cut -f1))"
      stem="${dat##*/}"; stem="${stem%.dat}"
      export PATH="/opt/llvm/bin:$PATH"
      command -v clang >/dev/null 2>&1 || die "clang not found for the data object"
      command -v llvm-ar >/dev/null 2>&1 || die "llvm-ar not found for the data archive"
      zstd -q -19 -T0 "$dat" -o "$dat.zst" || die "icudt zstd compression failed"
      log "icudt zstd-compressed: $(du -h "$dat.zst" | cut -f1) (raw $(du -h "$dat" | cut -f1))"
      { echo '.section .rdata'
        echo '.balign 16'
        echo ".global ${stem%l}_dat"
        echo "${stem%l}_dat:"
        echo "${stem}_dat:"
        echo ".incbin \"$dat.zst\""
      } > "$src/icudt.S"
      clang --target=x86_64-pc-windows-msvc -c "$src/icudt.S" -o "$src/icudt79_dat.o" \
        || die "icudt data object assembly failed"
      llvm-ar rcs "$src/sicudt.lib" "$src/icudt79_dat.o" || die "sicudt.lib archive failed"
      sicudt="$src/sicudt.lib"
      log "sicudt.lib assembled from the cross build ($(du -h "$sicudt" | cut -f1))"
    else
      log "packaged ICU data not found — falling back to the prebuilt tarball (400 MB)"
      local webkit_version wk_pre
      webkit_version=$(cat "$WORK/webkit-version.txt")
      wk_pre="$src/prebuilt"
      mkdir -p "$wk_pre"
      curl -fsSL --retry 5 -o "$src/wk-win.tar.gz" \
        "$WEBKIT_REPO/releases/download/$webkit_version/bun-webkit-windows-amd64.tar.gz" \
        || die "prebuilt webkit tarball download failed"
      tar xzf "$src/wk-win.tar.gz" -C "$wk_pre" --wildcards '*/lib/sicudt.lib'
      sicudt=$(find "$wk_pre" -name sicudt.lib | head -1)
      [ -n "$sicudt" ] || die "sicudt.lib not found in the prebuilt tarball"
    fi

    rm -rf "$icu_out"
    mkdir -p "$icu_out/lib" "$icu_out/include"
    cp "$build/lib/libsicuuc.a" "$icu_out/lib/icuuc.lib"
    cp "$build/lib/libsicuin.a" "$icu_out/lib/icuin.lib"
    cp "$sicudt" "$icu_out/lib/sicudt.lib"
    cp -r "$src/icu/source/common/unicode" "$icu_out/include/"
    cp "$src/icu/source/i18n/unicode/"*.h "$icu_out/include/unicode/"
    rm -rf "$src"
    df_h
  fi

  # stage where bun's build expects its ICU (wk.B/icu in deps/webkit.ts):
  # the ICU build graph step sees its outputs already present and skips the
  # pwsh/build-icu.ps1 path (which needs a Windows host). ALWAYS runs — also
  # on the cache-hit path.
  local out_deps="$WORK/bun/build/release-windows-x64/deps/WebKit/icu"
  mkdir -p "$out_deps/lib" "$out_deps/include"
  cp "$icu_out/lib/"*.lib "$out_deps/lib/"
  cp -r "$icu_out/include/unicode" "$out_deps/include/"
  ls -la "$out_deps/lib"
}

stage_build() {
  export PATH="/opt/llvm/bin:$HOME/.cargo/bin:$HOME/.bun/bin:$PATH"
  [ -d "$WORK/bun/.git" ] || die "run the source stage first (ci-build.sh source)"
  [ -d "$WORK/webkit/Source/WTF" ] || die "run the webkit stage first"
  rustup target add x86_64-pc-windows-msvc
  export WINDOWS_SYSROOT="$XWIN_DIR"
  export BUN_WEBKIT_PATH="$WORK/webkit"
  # patch 0005: tells bun's graph the ICU pwsh/msbuild step is a no-op here —
  # the full cross-built ICU is already staged at wk.B/icu below
  export NOSIGILL_ICU_STAGED=1

  export BUN_BUILD_CACHE_DIR="$WORK/build-cache"
  mkdir -p "$BUN_BUILD_CACHE_DIR"
  cd "$WORK/bun"

  # make sure the pre-built ICU is in place before the graph runs
  [ -f "build/release-windows-x64/deps/WebKit/icu/lib/icuuc.lib" ] \
    || die "ICU not staged (run the icu stage first)"

  local out_dir="build/release-windows-x64"
  log "cross-build bun for windows-x64 (release, LOCAL WebKit at the SSE2 floor)"
  df_h
  set +e
  # bun's config stamps the revision from CI env (BUILDKITE_COMMIT ??
  # GITHUB_SHA ?? GIT_SHA) — in our CI GITHUB_SHA is THIS repo's HEAD, so
  # the binary would report our commit (1.4.4+77ac98fe3) instead of the
  # oven-sh/bun pin its ABI is built from. Unset the CI shas and hand the
  # bun checkout's own HEAD (the release tag commit) via GIT_SHA.
  unset BUILDKITE_COMMIT GITHUB_SHA
  export GIT_SHA="$(git -C "$WORK/bun" rev-parse HEAD)"
  bun scripts/build.ts --profile=release --os=windows --arch=x64 \
    --baseline=on --canary=off --webkit=local --build-dir="$out_dir" \
    -j"${BUILD_JOBS:-4}" 2>&1 | tee "$WORK/build-win.log" | tail -n 5
  local rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log "windows build failed (exit $rc) — last 150 lines of build-win.log:"
    tail -n 150 "$WORK/build-win.log" || true
    # post-mortem: the attempt-32 log ended MID-LINE at [1439/3119] with no
    # compiler error — silent death of the writer (tee) points at ENOSPC on
    # the log file or an OOM kill of the driver. Capture both.
    log "post-mortem: disk + memory + build-dir size"
    df -h "$WORK" || true
    grep -E "MemTotal|MemAvailable|SwapTotal|SwapFree" /proc/meminfo || true
    dmesg 2>/dev/null | tail -n 20 || true
    du -sh "$WORK"/bun/build "$WORK"/webkit-build* "$WORK"/*.log 2>/dev/null | sort -rh | head -10 || true
    du -sh "$WORK" 2>/dev/null || true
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
  # prefer the pin recorded at source stage (handles bare-sha pins)
  if [ -s "$WORK/webkit-version.txt" ]; then
    cp "$WORK/webkit-version.txt" "$WORK/out-win/webkit-version.txt"
  else
    grep -oE 'autobuild-[0-9a-f]+' "$WORK/bun/scripts/build/deps/webkit.ts" | head -1 \
      > "$WORK/out-win/webkit-version.txt" || true
  fi
  ls -la "$WORK/out-win"
}

case "$cmd" in
  xwin) stage_xwin ;;
  webkit) stage_webkit ;;
  icu) stage_icu_win ;;
  build) stage_xwin; stage_webkit; stage_icu_win; stage_build ;;
  stage) stage_stage ;;
  *) echo "usage: $0 {xwin|webkit|icu|build|stage}" >&2; exit 2 ;;
esac

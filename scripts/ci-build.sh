#!/usr/bin/env bash
# NoSIGILL — build stage for Bun with the x86-64 (SSE2) instruction floor.
# Runs inside ubuntu:22.04 and links against a glibc 2.31 sysroot assembled
# from the same pins oven-sh's CI images use, so the toolchain and the glibc
# floor match upstream release builds.
#
# Stages (subcommands). All state lives under .nosigill/ so GitHub Actions
# caches and re-runs work:
#   toolchain  LLVM 23.1.1, rustup, bun
#   sysroot    /opt/linux-sysroot-glibc: focal glibc 2.31 debs + gcc-13
#              (libstdc++ headers/libs, as in oven-sh's CI images)
#   source     clone oven-sh/bun at $BUN_REF, apply the NoSIGILL patch, fetch
#              the pinned WebKit source (local WebKit build, see NOTICE.md)
#   icu        static ICU 78.3 (the webkit pin) rebuilt at -march=x86-64 and
#              staged into the glibc sysroot — bun 1.4.4's local webkit
#              cmake auto-detects ICU there; 1.5.0's hardened-icu.sh is gone
#   build      bun scripts/build.ts --profile=release-local
#   scan       static ISA scan with the floored checker
#   stage      collect artifacts into .nosigill/out
set -euo pipefail

REPO="${GITHUB_WORKSPACE:-$(cd "$(dirname "$0")/.." && pwd)}"
WORK="$REPO/.nosigill"
BUN_REF="${BUN_REF:-bun-v1.5.0}"
WEBKIT_REPO="https://github.com/oven-sh/WebKit"
LLVM_VERSION="23.1.1"
export DEBIAN_FRONTEND=noninteractive

log() { printf '\n\033[1;34m== nosigill: %s ==\033[0m\n' "$*"; }
die() { printf '\033[1;31mnosigill: %s\033[0m\n' "$*" >&2; exit 1; }
df_h() { df -h / | tail -n 1; }

stage_toolchain() {
  log "apt dependencies"
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends \
    curl ca-certificates xz-utils git python3 perl patch make pkg-config \
    unzip file binutils ccache gcc libc6-dev python3-pip nasm ninja-build ruby \
    g++ libstdc++-12-dev >/dev/null
  # bun 1.4.4's WebKit cmake probes the compiler with a bare -lstdc++ link
  # (no --sysroot in the try-compile flags): the container itself must
  # provide libstdc++.so or the probe dies with 'unable to find library'
  # bun 1.4.4's build graph passes `cmake --fresh` (needs >= 3.24; jammy's
  # apt cmake is 3.22) — install a modern cmake via pip
  pip3 install --quiet --upgrade cmake
  cmake --version | head -1
  df_h

  log "libicu70 (LLVM's Linux release binaries are linked against it)"
  if ! apt-get install -y -qq --no-install-recommends libicu70 >/dev/null 2>&1; then
    curl -fsSL -o /tmp/libicu70.deb \
      "http://archive.ubuntu.com/ubuntu/pool/main/i/icu/libicu70_70.1-2_amd64.deb"
    dpkg -i /tmp/libicu70.deb || apt-get -f install -y -qq
    rm -f /tmp/libicu70.deb
  fi

  log "LLVM ${LLVM_VERSION}"
  curl -fsSL -o /tmp/llvm.tar.xz \
    "https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM_VERSION}/LLVM-${LLVM_VERSION}-Linux-X64.tar.xz"
  mkdir -p /opt/llvm
  tar xJf /tmp/llvm.tar.xz -C /opt/llvm --strip-components=1
  rm -f /tmp/llvm.tar.xz
  /opt/llvm/bin/clang --version | head -1
  ln -sf /opt/llvm/bin/clang /usr/local/bin/clang
  ln -sf /opt/llvm/bin/clang++ /usr/local/bin/clang++
  ln -sf /opt/llvm/bin/clang /usr/local/bin/clang-23
  ln -sf /opt/llvm/bin/clang++ /usr/local/bin/clang++-23
  ln -sf /opt/llvm/bin/ld.lld /usr/local/bin/ld.lld
  ln -sf /opt/llvm/bin/llvm-ar /usr/local/bin/llvm-ar

  log "rustup (the pinned nightly is installed by the build itself)"
  local rc=1 i
  for i in 1 2 3; do
    if curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs \
      | sh -s -- -y --profile minimal --default-toolchain stable >/dev/null; then
      rc=0
      break
    fi
    rc=$?
    log "rustup install attempt $i failed (exit $rc) — retrying in 10s"
    sleep 10
  done
  [ "$rc" -eq 0 ] || die "rustup install failed after 3 attempts"
  "$HOME/.cargo/bin/rustc" --version

  log "bun (the build scripts are driven by bun)"
  rc=1
  for i in 1 2 3; do
    if curl -fsSL https://bun.sh/install | bash >/dev/null; then
      rc=0
      break
    fi
    rc=$?
    log "bun install attempt $i failed (exit $rc) — retrying in 10s"
    sleep 10
  done
  [ "$rc" -eq 0 ] || die "bun install failed after 3 attempts"
  export PATH="$HOME/.bun/bin:$PATH"
  bun --version
  df_h
}

stage_sysroot() {
  local sysroot=/opt/linux-sysroot-glibc
  if [ -d "$sysroot/usr/include/c++/13" ]; then
    log "glibc 2.31 sysroot already assembled"
    return
  fi
  log "assemble the glibc 2.31 sysroot (focal debs + gcc-13, as oven-sh's CI images)"
  mkdir -p "$sysroot"

  # Exact pins from oven-sh's ci-images spec (scripts/build/ci-images/spec.ts,
  # pins.glibcSysroot). Launchpad keeps every published version as a fallback
  # for when the archive pool has moved on.
  fetch_deb() {
    local file="$1" pool="$2" url
    for url in \
      "http://archive.ubuntu.com/ubuntu/pool/$pool/$file" \
      "https://launchpad.net/ubuntu/+archive/primary/+files/$file"; do
      if curl -fsSL -o /tmp/pkg.deb "$url"; then
        dpkg-deb -x /tmp/pkg.deb "$sysroot"
        rm -f /tmp/pkg.deb
        echo "  $url"
        return 0
      fi
    done
    die "could not download $file"
  }
  fetch_deb libc6_2.31-0ubuntu9.18_amd64.deb main/g/glibc
  fetch_deb libc6-dev_2.31-0ubuntu9.18_amd64.deb main/g/glibc
  fetch_deb linux-libc-dev_5.4.0-216.236_amd64.deb main/l/linux
  fetch_deb libcrypt1_4.4.10-10ubuntu4_amd64.deb main/libx/libxcrypt
  fetch_deb libcrypt-dev_4.4.10-10ubuntu4_amd64.deb main/libx/libxcrypt

  curl -fsSL -o /tmp/gcc13.tar.gz \
    "https://github.com/oven-sh/WebKit/releases/download/gcc-13-focal-debs/gcc-13-focal-amd64.tar.gz"
  mkdir -p /tmp/gcc13
  tar xzf /tmp/gcc13.tar.gz -C /tmp/gcc13
  find /tmp/gcc13 -name '*.deb' | sort | while read -r deb; do
    dpkg-deb -x "$deb" "$sysroot"
    echo "  gcc13: $(basename "$deb")"
  done
  rm -rf /tmp/gcc13 /tmp/gcc13.tar.gz

  # dpkg-deb -x leaves absolute symlinks pointing at the host; keep them
  # inside the sysroot (same fix as oven-sh's image bake).
  find "$sysroot" -type l | while read -r link; do
    local target
    target=$(readlink "$link" || true)
    case "$target" in /*) ln -sfn "$sysroot$target" "$link" ;; esac
  done
  [ -e "$sysroot/lib/x86_64-linux-gnu/libc.so.6" ] || {
    mkdir -p "$sysroot/lib"
    ln -s ../usr/lib/x86_64-linux-gnu "$sysroot/lib/x86_64-linux-gnu"
  }
  [ -e "$sysroot/lib64" ] || ln -s usr/lib/x86_64-linux-gnu "$sysroot/lib64"

  log "sysroot ready (usr/include/c++/): $(ls "$sysroot/usr/include/c++/")"
}

stage_source() {
  # Patch set selection: bun-v1.4.4 carries a backport of the 1.5.0 patch
  # set under patches/1.4.4/ (the 1.5.0 hunks do not apply there — the
  # build scripts drifted; 0003 is folded into the 1.4.4 0001 because the
  # 1.4.4 flags.ts entry had no clang-cl prefix handling to begin with).
  local patchdir="$REPO/patches"
  case "$BUN_REF" in
    bun-v1.4.4*) patchdir="$REPO/patches/1.4.4" ;;
  esac
  log "patch set: $patchdir"
  if [ ! -d "$WORK/bun/.git" ]; then
    log "clone oven-sh/bun @ $BUN_REF"
    git clone --depth 1 --branch "$BUN_REF" https://github.com/oven-sh/bun.git "$WORK/bun"
  fi
  cd "$WORK/bun"
  log "apply the NoSIGILL patches"
  git checkout -- .
  git apply "$patchdir/0001-x86-64-sse2-floor.patch"
  if [ "$patchdir" = "$REPO/patches" ]; then
    git apply "$REPO/patches/0003-clangcl-march-prefix.patch"
  fi
  git apply "$patchdir/0004-webkit-local-windows-cross.patch"
  git apply "$patchdir/0005-webkit-icu-staged-skip.patch"
  if [ "$patchdir" = "$REPO/patches/1.4.4" ]; then
    git apply "$patchdir/0006-libspng-sse2.patch"
    git apply "$patchdir/0007-webkit-deps-no-lto-on-windows.patch"
    git apply "$patchdir/0008-webkit-deps-win-icu-libs-in-link.patch"
  fi
  git log -1 --format='bun %H' | tee "$WORK/bun-commit.txt"

  local webkit_version
  # bun-v1.4.4 pins WebKit as a bare sha; 1.5.0 uses the autobuild-<sha> form.
  # The oven-sh/WebKit repo only carries the autobuild-* tag spelling, so a
  # bare pin is normalized to autobuild-<sha> for the clone below.
  webkit_version=$(grep -oE 'autobuild-[0-9a-f]+' scripts/build/deps/webkit.ts | head -1 || true)
  if [ -z "$webkit_version" ]; then
    local bare_pin
    bare_pin=$(grep -oE '"[0-9a-f]{40}"' scripts/build/deps/webkit.ts | head -1 | tr -d '"' || true)
    [ -n "$bare_pin" ] || die "could not extract the WebKit pin from webkit.ts"
    webkit_version="autobuild-$bare_pin"
  fi
  echo "$webkit_version" | tee "$WORK/webkit-pin.txt" >/dev/null
  echo "$webkit_version" > "$WORK/webkit-version.txt"
  if [ "${NOSIGILL_MODE:-full}" = "fast" ]; then
    log "fast mode: WebKit source not needed (prebuilt WebKit)"
    return
  fi
  log "WebKit source: $webkit_version (local build — the prebuilt libraries are compiled at the Nehalem floor)"
  if [ ! -d "$WORK/webkit/Source/WTF" ]; then
    log "clone WebKit source (the repo is too large for GitHub's archive endpoints)"
    rm -rf "$WORK/webkit"
    git clone --depth 1 --branch "$webkit_version" "$WEBKIT_REPO.git" "$WORK/webkit"
    rm -rf "$WORK/webkit/.git"
  fi
  # NoSIGILL WebKit patch: the AOT LLInt countBits macro takes `popcntq`
  # on x86_64 (fine at upstream's Nehalem floor, SIGILL on SSE2-only CPUs);
  # patch it to the SWAR sequence. The offlineasm parser rejects non-ASCII
  # bytes in .asm files, so the patch (and this file) must stay ASCII-only.
  local aot_asm="$WORK/webkit/Source/JavaScriptCore/llint/LowLevelInterpreterAOT.asm"
  if [ ! -f "$aot_asm" ]; then
    # bun-v1.4.4's WebKit pin predates the AOT LLInt entirely (no
    # LowLevelInterpreterAOT.asm; the classic LLInt has no popcnt) —
    # nothing to patch, the SWAR patch is 1.5.0-webkit-only.
    log "WebKit pin has no AOT LLInt (pre-1.5.0 pin) — countBits patch not needed"
  elif grep -q "NoSIGILL (v2):" "$aot_asm" 2>/dev/null; then
    log "WebKit already patched (cached checkout)"
  elif grep -q "popcntq value, value" "$aot_asm" 2>/dev/null; then
    log "apply the NoSIGILL WebKit patch (AOT countBits: SWAR instead of popcnt)"
    patch -d "$WORK/webkit" -p1 --quiet < "$REPO/patches/0002-webkit-aot-swar-countbits.patch"
  else
    log "WebKit cache holds an unrecognized state — re-cloning from scratch"
    rm -rf "$WORK/webkit"
    git clone --depth 1 --branch "$webkit_version" "$WEBKIT_REPO.git" "$WORK/webkit"
    rm -rf "$WORK/webkit/.git"
    patch -d "$WORK/webkit" -p1 --quiet < "$REPO/patches/0002-webkit-aot-swar-countbits.patch"
  fi
  if [ -f "$aot_asm" ] && LC_ALL=C grep -q '[^ -~]' "$aot_asm"; then
    die "patched LowLevelInterpreterAOT.asm contains non-ASCII bytes"
  fi
  df_h
}

stage_icu() {
  if [ "${NOSIGILL_MODE:-full}" = "fast" ]; then
    log "fast mode: ICU not needed (prebuilt WebKit)"
    return
  fi
  export PATH="/opt/llvm/bin:$HOME/.cargo/bin:$HOME/.bun/bin:$PATH"
  cd "$WORK/bun"
  local out="$WORK/icu-build"
  local root="$WORK/icu-root"
  if [ -f "$root/lib/libicuuc.a" ] && [ -f "$root/lib/libicui18n.a" ] \
     && [ -f "$root/lib/libicudata.a" ]; then
    log "ICU already built"
    return
  fi

  # bun-v1.4.4 has no scripts/build/hardened-icu.sh and its local-WebKit
  # build uses SYSTEM ICU via cmake autodetect (Linux: libicu-dev). For a
  # static standalone binary we build ICU 78.3 (the webkit pin,
  # icu/source.json) from source at -march=x86-64 and stage it into the
  # glibc sysroot prefix: cmake's find_package(ICU) resolves it there, and
  # with no .so present the linker takes the static archives.
  local icu_ver icu_sha
  icu_ver=$(python3 -c "import json;print(json.load(open('$WORK/webkit/icu/source.json'))['version'])")
  icu_sha=$(python3 -c "import json;print(json.load(open('$WORK/webkit/icu/source.json'))['sha256'])")
  log "static ICU $icu_ver at -march=x86-64 (into the glibc sysroot)"
  rm -rf "$out" "$root"
  mkdir -p "$root/lib" "$root/include"
  # webkit's build-icu.ps1 spells both verbatim: release-78.3/icu4c-78.3-sources.tgz
  curl -fsSL -o "$WORK/icu-src.tgz" \
    "https://github.com/unicode-org/icu/releases/download/release-$icu_ver/icu4c-$icu_ver-sources.tgz"
  echo "$icu_sha  $WORK/icu-src.tgz" | sha256sum --check --quiet \
    || die "ICU source checksum mismatch"
  rm -rf "$out/icu" && mkdir -p "$out/icu"
  tar -xzf "$WORK/icu-src.tgz" -C "$out/icu" --strip-components=1
  (cd "$out/icu/source" \
     && ./configure --prefix=/usr --disable-shared --enable-static \
        --disable-tests --disable-samples --disable-icu-config \
        --with-data-packaging=static \
        CC=clang CXX=clang++ AR=llvm-ar RANLIB=llvm-ranlib \
        CFLAGS="-march=x86-64 -O2 --sysroot=/opt/linux-sysroot-glibc" \
        CXXFLAGS="-march=x86-64 -O2 --sysroot=/opt/linux-sysroot-glibc --gcc-install-dir=/opt/linux-sysroot-glibc/usr/lib/gcc/x86_64-linux-gnu/13 --gcc-toolchain=/opt/linux-sysroot-glibc/usr" \
     && make -j"$(nproc)" \
     && make install DESTDIR="$root/icu-stage" \
     > "$WORK/icu-build.log" 2>&1) \
    || { tail -n 40 "$WORK/icu-build.log" 2>/dev/null || tail -n 40 "$out/icu/source/config.log"; die "ICU build failed"; }
  cp "$root"/icu-stage/usr/lib/libicuuc.a "$root"/icu-stage/usr/lib/libicui18n.a "$root"/icu-stage/usr/lib/libicudata.a "$root/lib/"
  # headers into icu-root too (0005c points ICU_INCLUDE_DIR here)
  cp -r "$root"/icu-stage/usr/include/unicode "$root/include/" 2>/dev/null || true
  # stage into the glibc sysroot so cmake's find_package(ICU) resolves it
  mkdir -p /opt/linux-sysroot-glibc/usr/lib /opt/linux-sysroot-glibc/usr/include
  cp "$root"/icu-stage/usr/lib/libicu{uc,i18n,data}.a /opt/linux-sysroot-glibc/usr/lib/
  cp -r "$root"/icu-stage/usr/include/unicode /opt/linux-sysroot-glibc/usr/include/ 2>/dev/null || true
  rm -f /opt/linux-sysroot-glibc/usr/lib/libicuuc.so* /opt/linux-sysroot-glibc/usr/lib/libicui18n.so* /opt/linux-sysroot-glibc/usr/lib/libicudata.so* 2>/dev/null || true
  ls -la "$root/lib"
}

stage_build() {
  export PATH="/opt/llvm/bin:$HOME/.cargo/bin:$HOME/.bun/bin:$PATH"
  if [ "${NOSIGILL_MODE:-full}" != "fast" ]; then
    export BUN_WEBKIT_PATH="$WORK/webkit"
    export BUN_ICU_ROOT="$WORK/icu-root"
  fi
  # bun's build keeps ccache (and cargo caches) inside this machine-shared dir
  export BUN_BUILD_CACHE_DIR="$WORK/build-cache"
  mkdir -p "$BUN_BUILD_CACHE_DIR"

  cd "$WORK/bun"
  # NoSIGILL overlay allowlist (entries reviewed as runtime-gated), on top of
  # bun's own allowlist-x64.txt
  cat "$REPO/allowlist/allowlist-nosigill-x64.txt" \
    >> scripts/verify-baseline-static/allowlist-x64.txt || true

  local profile="release-local" out_dir="build/release-local"
  local webkit_flag=(--webkit=local)
  if [ "${NOSIGILL_MODE:-full}" = "fast" ]; then
    profile="debug-no-asan"
    out_dir="build/fast"
    webkit_flag=(--webkit=prebuilt)
  fi

  log "build bun (profile=$profile, x86-64 SSE2 floor)"
  df_h
  set +e
  # bun's config stamps the revision from CI env (BUILDKITE_COMMIT ??
  # GITHUB_SHA ?? GIT_SHA) — in our CI GITHUB_SHA is THIS repo's HEAD, so
  # the binary would report our commit (1.4.4+77ac98fe3) instead of the
  # oven-sh/bun pin its ABI is built from. Unset the CI shas and hand the
  # bun checkout's own HEAD (the release tag commit) via GIT_SHA.
  unset BUILDKITE_COMMIT GITHUB_SHA
  export GIT_SHA="$(git -C "$WORK/bun" rev-parse HEAD)"
  bun scripts/build.ts --profile="$profile" --baseline=on --canary=off \
    --build-dir="$out_dir" "${webkit_flag[@]}" \
    -j"${BUILD_JOBS:-4}" 2>&1 | tee "$WORK/build.log" | tail -n 5
  local rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log "build failed (exit $rc) — last 150 lines of build.log:"
    tail -n 150 "$WORK/build.log" || true
    exit "$rc"
  fi
  df_h
  ls -la "$out_dir" | head -20

  local bin prof
  bin=$(find "$out_dir" -maxdepth 1 -type f -perm -u+x \( -name bun -o -name bun-debug \) | head -1)
  [ -n "$bin" ] || { find build -maxdepth 3 -type f | head -20; die "bun binary not found"; }
  prof=$(find "$out_dir" -maxdepth 1 -type f -perm -u+x -name 'bun*profile*' | head -1)
  echo "$bin" > "$WORK/bun-path.txt"
  [ -n "$prof" ] && echo "$prof" > "$WORK/bun-profile-path.txt"
  log "built: $bin${prof:+ (unstripped twin: $prof)}"
  "$bin" --version
}

stage_scan() {
  if [ "${NOSIGILL_MODE:-full}" = "fast" ]; then
    log "fast mode: static scan skipped (prebuilt WebKit is compiled at the Nehalem floor)"
    return
  fi
  cd "$WORK/bun"
  # The release `bun` is --strip-all'ed (no symtab): scan its unstripped twin
  # `bun-profile` — same code, same build-id, symbols for the allowlist.
  local bin
  bin=$(cat "$WORK/bun-profile-path.txt" 2>/dev/null || cat "$WORK/bun-path.txt")

  log "static ISA scan — floor: x86-64 (SSE2) + CMPXCHG16B"
  scripts/verify-baseline-static/target/release/verify-baseline-static \
    --binary "$bin" \
    --allowlist scripts/verify-baseline-static/allowlist-x64.txt \
    2>&1 | tee "$WORK/static-scan.log"
}

stage_stage() {
  export PATH="/opt/llvm/bin:$HOME/.cargo/bin:$HOME/.bun/bin:$PATH"
  cd "$WORK/bun"
  log "build the floored static checker (scripts/verify-baseline-static)"
  cargo build --release --manifest-path scripts/verify-baseline-static/Cargo.toml \
    > "$WORK/checker-build.log" 2>&1 \
    || { tail -n 30 "$WORK/checker-build.log"; die "checker build failed"; }

  cd "$WORK"
  mkdir -p out
  local bin
  bin=$(cat bun-path.txt)
  cp "bun/$bin" out/bun
  chmod +x out/bun
  if [ -f bun-profile-path.txt ]; then
    cp "bun/$(cat bun-profile-path.txt)" out/bun-profile
    chmod +x out/bun-profile
  fi
  cp bun/scripts/verify-baseline-static/target/release/verify-baseline-static out/
  [ -f static-scan.log ] && cp static-scan.log out/ || true
  cp bun-commit.txt webkit-version.txt out/
  objdump -T out/bun | grep -oE 'GLIBC_2\.[0-9]+' | sort -uV | tail -n 1 > out/glibc-floor.txt
  objdump -T out/bun | grep -oE 'GLIBC_2\.[0-9]+' | sort -uV > out/glibc-symbols.txt
  file out/bun > out/binary-info.txt
  ls -la out/
}

main() {
  mkdir -p "$WORK"
  local stage="${1:-all}"
  case "$stage" in
    toolchain) stage_toolchain ;;
    sysroot) stage_sysroot ;;
    source) stage_source ;;
    icu) stage_icu ;;
    build) stage_build ;;
    scan) stage_scan ;;
    stage) stage_stage ;;
    all)
      stage_toolchain
      stage_sysroot
      stage_source
      stage_icu
      stage_build
      stage_scan
      stage_stage
      ;;
    *) die "unknown stage: $stage (expected toolchain|sysroot|source|icu|build|scan|stage|all)" ;;
  esac
}
main "$@"

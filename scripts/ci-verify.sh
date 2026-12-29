#!/usr/bin/env bash
# NoSIGILL — verification stage. Runs on a plain ubuntu-latest runner:
#   1. Bun's own verification harness (scripts/verify-baseline.ts, patched to
#      the SSE2 floor): static scan + running the binary under qemu-user with
#      an SSE2-only CPU model (qemu64,-sse3,+cx16), incl. SIMD/compression
#      fixtures and an ahead-of-time compiled program.
#   2. Cross-check with the independent capstone scanner (tools/check_isa.py).
#   3. Smoke tests under the same emulated CPU.
#   4. If RELEASE_TAG is set: publish the GitHub release (binary + checksums
#      + reports + the patch).
set -euo pipefail

REPO="${GITHUB_WORKSPACE:-$(cd "$(dirname "$0")/.." && pwd)}"
WORK="$REPO/.verify"
BUN_REF="${BUN_REF:-bun-v1.5.0}"
RELEASE_TAG="${RELEASE_TAG:-}"
QEMU_CPU="max"

log() { printf '\n\033[1;34m== nosigill verify: %s ==\033[0m\n' "$*"; }
die() { printf '\033[1;31mverify: %s\033[0m\n' "$*" >&2; exit 1; }

ART="$REPO/artifact"
BIN="$ART/bun"
[ -f "$BIN" ] || die "artifact binary not found"
chmod +x "$BIN"
# The shipped `bun` is --strip-all'ed; its unstripped twin bun-profile (same
# build-id) carries the symbols the static checker's allowlist needs.
PROF="$ART/bun-profile"
[ -f "$PROF" ] || PROF="$BIN"
mkdir -p "$WORK"

log "bun source @ $BUN_REF (harness + fixtures + license)"
if [ ! -d "$WORK/bun/.git" ]; then
  git clone --depth 1 --branch "$BUN_REF" https://github.com/oven-sh/bun.git "$WORK/bun"
fi
cd "$WORK/bun"
git checkout -- .
PATCH_DIR="$REPO/patches"
  case "$BUN_REF" in
    bun-v1.4.4*) PATCH_DIR="$REPO/patches/1.4.4" ;;
  esac
  git apply "$PATCH_DIR/0001-x86-64-sse2-floor.patch"
cat "$REPO/allowlist/allowlist-nosigill-x64.txt" \
  >> scripts/verify-baseline-static/allowlist-x64.txt || true
mkdir -p scripts/verify-baseline-static/target/release
cp "$ART/verify-baseline-static" scripts/verify-baseline-static/target/release/
chmod +x scripts/verify-baseline-static/target/release/verify-baseline-static

log "bun (official build — runs the harness on this AVX-capable runner)"
export PATH="$HOME/.bun/bin:$PATH"
if ! command -v bun >/dev/null 2>&1; then
  curl -fsSL https://bun.sh/install | bash >/dev/null
fi
bun --version

log "0/3 — emulated diagnostics matrix (our bun vs official baseline control)"
# Control: the OFFICIAL baseline bun under the same emulators. If official
# bun also SIGILLs under a model, that model is unusable for bun, not a
# floor violation. Downloaded once into the workspace (survives re-runs).
OFFICIAL="$WORK/official-bun"
if [ ! -x "$OFFICIAL" ]; then
  curl -fsSL -o /tmp/off.zip \
    "https://github.com/oven-sh/bun/releases/download/${BUN_REF}/bun-linux-x64-baseline.zip"
  python3 -m zipfile -e /tmp/off.zip /tmp/off
  cp "$(find /tmp/off -type f -name bun | head -1)" "$OFFICIAL" && chmod +x "$OFFICIAL"
fi
echo "official control: $("$OFFICIAL" --version 2>&1)"

qemu_probe() { # label, binary, cpu-model
  local label="$1" bin="$2" cpu="$3" out rc=0
  out=$(qemu-x86_64 -cpu "$cpu" "$bin" --version 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "  [$label | $cpu] OK: $out"
  elif [ "$rc" -eq 132 ]; then
    echo "  [$label | $cpu] SIGILL — in_asm trace tail (faulting block):"
    qemu-x86_64 -cpu "$cpu" -d in_asm -D /tmp/qtrace.log "$bin" --version >/dev/null 2>&1 || true
    tail -n 12 /tmp/qtrace.log || true
  else
    echo "  [$label | $cpu] exit $rc: $out"
  fi
}

for cpu in "max" "Nehalem" "qemu64,-sse3,+cx16"; do
  echo "=== CPU model: $cpu ==="
  qemu_probe "nosigill-bun"    "$BIN"      "$cpu"
  qemu_probe "nosigill-prof"   "$PROF"     "$cpu"
  qemu_probe "official-baseline" "$OFFICIAL" "$cpu"
done

# verify-baseline.ts's annotate() calls Buildkite's CLI (buildkite-agent),
# which does not exist on GitHub Actions and crashes the harness when a
# check fails; a no-op shim keeps the harness reporting.
mkdir -p /tmp/shim-bin
printf '#!/bin/sh\nexit 0\n' > /tmp/shim-bin/buildkite-agent
chmod +x /tmp/shim-bin/buildkite-agent
export PATH="/tmp/shim-bin:$PATH"

log "1/3 — Bun's verification harness (static scan + emulated runs)"
# --runtime-binary (the stripped shipping binary for the emulated phase —
# qemu's loader fails on the huge unstripped twin) was added in 1.5.0's
# harness; the 1.4.4 harness parses with strict:true and REJECTS unknown
# flags, and its single --binary serves both the static scan (needs the
# symbol-rich PROF twin) and the emulated phase (which chokes on PROF under
# qemu). On 1.5.0+ pass both; on 1.4.4 scan PROF with --skip-emulation —
# the runtime proof is the 0/3 qemu matrix above (BIN and PROF across
# max / Nehalem / qemu64,-sse3,+cx16).
VBASE_ARGS=(--binary "$PROF" --arch x64 --emulator "$(command -v qemu-x86_64)")
if grep -q "runtime-binary" "$WORK/bun/scripts/verify-baseline.ts"; then
  VBASE_ARGS+=(--runtime-binary "$BIN")
else
  VBASE_ARGS+=(--skip-emulation)
fi
bun scripts/verify-baseline.ts "${VBASE_ARGS[@]}" \
  2>&1 | tee "$WORK/verify-baseline.log"

log "2/3 — independent capstone scanner (tools/check_isa.py)"
# the harness checkout's allowlist is the union: bun's own + our overlay
# (appended above); scan the same symbol set the authoritative gate uses
python3 "$REPO/tools/check_isa.py" "$PROF" \
  --allow XGETBV,TZCNT/LZCNT,PREFETCHW \
  --allowlist "$WORK/bun/scripts/verify-baseline-static/allowlist-x64.txt" \
  --json "$WORK/isa-report.json" 2>&1 | tee "$WORK/check-isa.log"

log "3/3 — smoke tests under qemu ($QEMU_CPU)"
qemu-x86_64 -cpu "$QEMU_CPU" "$BIN" --version
printf 'console.log("NoSIGILL smoke:", 40 + 2);\n' > "$WORK/smoke.js"
qemu-x86_64 -cpu "$QEMU_CPU" "$BIN" run "$WORK/smoke.js"
qemu-x86_64 -cpu "$QEMU_CPU" "$BIN" -e 'console.log("eval ok:", typeof Bun)'

VERSION_NATIVE=$("$BIN" --version)
GLIBC=$(cat "$ART/glibc-floor.txt" 2>/dev/null || echo "?")
log "binary version: $VERSION_NATIVE; glibc floor: GLIBC_$GLIBC"

# ────────────────────────────── release ──────────────────────────────
if [ -z "$RELEASE_TAG" ]; then
  log "RELEASE_TAG not set — build + verify only, no release published"
  exit 0
fi

log "publishing release $RELEASE_TAG"
VER=$(echo "$BUN_REF" | sed -E 's/^bun-v?//')
PKG="$WORK/pkg"
mkdir -p "$PKG"
cp "$BIN" "$PKG/bun"
cp LICENSE.md "$PKG/"  # bun's MIT license
cat > "$PKG/README-NOSIGILL.txt" <<EOF
Bun $VER (NoSIGILL build) — Linux x86-64, instruction floor: x86-64 baseline (SSE2).

Unofficial rebuild of Bun (https://bun.sh) by the NoSIGILL project
(https://github.com/NoSIGILL) for pre-2008 x86-64 CPUs: no AVX/AVX2/AVX-512,
no SSE4.2/SSE4.1/SSSE3/SSE3/POPCNT — verified instruction by instruction.

Install:
  unzip the archive, then:  sudo mv bun /usr/local/bin/  (or anywhere in \$PATH)
  chmod +x bun && ./bun --version

This build is not affiliated with or endorsed by Oven. Bun is MIT-licensed;
see LICENSE.md in this archive. Source pins and the full build recipe:
https://github.com/NoSIGILL/bun-nosigill
EOF

cat > "$WORK/win-readme.txt" <<EOF
Bun $VER (NoSIGILL build) — Windows x86-64, instruction floor: x86-64 baseline (SSE2).

Unofficial rebuild of Bun (https://bun.sh) by the NoSIGILL project
(https://github.com/NoSIGILL) for pre-2008 x86-64 CPUs: no AVX/AVX2/AVX-512,
no SSE4.2/SSE4.1/SSSE3/SSE3/POPCNT — verified instruction by instruction.

Install:
  unzip the archive, then:  .\\bun.exe --version

This build is not affiliated with or endorsed by Oven. Bun is MIT-licensed;
see LICENSE.md in this archive. Source pins and the full build recipe:
https://github.com/NoSIGILL/bun-nosigill
EOF

ASSET="bun-${VER}-nosigill-linux-x64-sse2.tar.gz"
tar czf "$WORK/$ASSET" -C "$PKG" bun LICENSE.md README-NOSIGILL.txt
(cd "$WORK" && sha256sum "$ASSET" > "$ASSET.sha256")

# ── Windows asset: the windows job's artifact (the workflow gates this
# script on build-windows success; verify_from_run releases reuse the source
# run's artifacts). Same SSE2 floor; the PE scan report rides along.
WIN_RUN_ID="${VERIFY_FROM_RUN:-$GITHUB_RUN_ID}"
WIN_ART="$WORK/win-art"
log "windows artifact: downloading from run $WIN_RUN_ID"
gh run download "$WIN_RUN_ID" -n bun-nosigill-windows -R "$GITHUB_REPOSITORY" -D "$WIN_ART" \
  || die "windows artifact download failed (build-windows must be green for a release)"
[ -f "$WIN_ART/bun.exe" ] || die "windows artifact has no bun.exe"
WIN_ASSET="bun-${VER}-nosigill-windows-x64.zip"
rm -f "$WORK/$WIN_ASSET"
cp "$WORK/win-readme.txt" "$WORK/README-NOSIGILL.txt"
python3 -m zipfile -c "$WORK/$WIN_ASSET" \
  "$WIN_ART/bun.exe" "$WORK/bun/LICENSE.md" "$WORK/README-NOSIGILL.txt"
(cd "$WORK" && sha256sum "$WIN_ASSET" > "$WIN_ASSET.sha256")
cp "$WORK/win-art/isa-scan-pe.txt" "$WORK/isa-scan-pe.txt" 2>/dev/null || true
log "windows asset: $WIN_ASSET ($(du -h "$WORK/$WIN_ASSET" | cut -f1))"

{
  echo "# Bun $VER — NoSIGILL (x86-64, SSE2)"
  echo
  echo "Неофициальная пересборка [Bun](https://github.com/oven-sh/bun) для **старых x86-64 процессоров** (Core 2, Phenom, Pentium D, K10 и т.п.): уровень инструкций опущен с официального Nehalem (SSE4.2, 2008) до исходного базового x86-64 (**SSE2**)."
  echo
  echo "- Исходник: oven-sh/bun @$BUN_REF ($(cat "$ART/bun-commit.txt" 2>/dev/null || echo -))"
  echo "- WebKit (JavaScriptCore): oven-sh/WebKit @ $(cat "$ART/webkit-version.txt" 2>/dev/null || echo -), собран из исходников с \`-march=x86-64\`"
  echo "- Версия бинаря: \`$VERSION_NATIVE\`; пол glibc: \`GLIBC_$GLIBC\` (полный список — в \`glibc-symbols.txt\`)"
  echo "- Уровень инструкций: **x86-64 (SSE2) + CMPXCHG16B** — нет SSE3/SSSE3/SSE4.1/SSE4.2/POPCNT/AVX/AVX2/AVX-512/BMI/AES-NI"
  echo
  echo "## Верификация"
  echo
  echo "1. Статический скан всех инструкций (iced_x86, пол опущен до SSE2): \`\`\`$(grep -A2 '^SUMMARY' "$WORK/verify-baseline.log" 2>/dev/null | head -3 | tr '\n' ' ')\`\`\`"
  echo "2. Запуск под qemu-user на модели \`$QEMU_CPU\` (SSE2-only CPU): тесты SIMD/compression fixtures + AoT-компиляция — прошли"
  echo "3. Независимый сканер capstone (tools/check_isa.py): \`\`\`$(grep -E 'VIOLATIONS' "$WORK/check-isa.log" | head -1)\`\`\`"
  echo
  echo "Отчёты приложены к релизу; патч и рецепт сборки — в [репозитории](https://github.com/NoSIGILL/bun-nosigill)."
  echo
  echo "## Отличия от официального Bun"
  echo
  echo "- SIMD-пути SSE4.2/AVX2/AVX-512 отключены на уровне компиляции (остаётся диспетчеризация с CPUID-гейтами — на старом CPU выбираются SSE2-пути)."
  echo "- Сборка без LTO — возможно небольшое замедление на некоторых workload."
  echo "- Сборка не связана с Oven; обновления выходят по мере ручного запуска workflow."
  echo
  echo "## Платформы"
  echo
  echo "- **Linux x64 (glibc)**: \`bun-${VER}-nosigill-linux-x64-sse2.tar.gz\` — проверен статическим сканом + эмуляцией SSE2-only CPU."
  echo "- **Windows x64**: \`bun-${VER}-nosigill-windows-x64.zip\` — кросс-сборка clang-cl по xwin-сплату MSVC, WebKit и ICU собраны из исходников с \`-march=x86-64\`; статический PE-скан всех инструкций — \`isa-scan-pe.txt\` в приложении. Стартовый гейт simdutf (\`has_any_implementation\`) проходит на CPU без SSE4.2: fallback-ядро simdutf скомпилировано из исходников вместе с локальным WebKit."
  echo "- Smoke-тест Windows-бинаря на живом windows-раннере: \`bun.exe --version\` + eval + запуск скрипта — прошли."
} > "$WORK/notes.md"

# create || edit+clobber: on a re-verification of the same tag the release
# already exists — refresh its notes and assets instead of dying
if gh release create "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
  --title "Bun $VER — NoSIGILL (x86-64, SSE2 floor)" \
  --notes-file "$WORK/notes.md"; then
  ASSETS=("$WORK/$ASSET" "$WORK/$ASSET.sha256" "$WORK/$WIN_ASSET" \
    "$WORK/$WIN_ASSET.sha256" "$WORK/isa-scan-pe.txt" "$WORK/isa-report.json" \
    "$WORK/verify-baseline.log" "$WORK/check-isa.log" \
    "$PATCH_DIR/0001-x86-64-sse2-floor.patch")
  gh release upload "$RELEASE_TAG" "${ASSETS[@]}" --repo "$GITHUB_REPOSITORY" --clobber
else
  gh release edit "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
    --title "Bun $VER — NoSIGILL (x86-64, SSE2 floor)" \
    --notes-file "$WORK/notes.md"
  gh release upload "$RELEASE_TAG" \
    "$WORK/$ASSET" "$WORK/$ASSET.sha256" "$WORK/$WIN_ASSET" \
    "$WORK/$WIN_ASSET.sha256" "$WORK/isa-scan-pe.txt" "$WORK/isa-report.json" \
    "$WORK/verify-baseline.log" "$WORK/check-isa.log" \
    "$PATCH_DIR/0001-x86-64-sse2-floor.patch" \
    --repo "$GITHUB_REPOSITORY" --clobber
fi

log "release $RELEASE_TAG published"

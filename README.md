# bun-nosigill

[![build](https://github.com/NoSIGILL/bun-nosigill/actions/workflows/build.yml/badge.svg)](https://github.com/NoSIGILL/bun-nosigill/actions/workflows/build.yml)

**Неофициальные сборки [Bun](https://github.com/oven-sh/bun) для старых x86-64 процессоров — без AVX/AVX2/SSE4.2/SSE4.1/SSSE3/SSE3/POPCNT.**

Часть проекта [NoSIGILL](https://github.com/NoSIGILL): пересборка современного софта под «пол» инструкций исходного x86-64 (**SSE2**), чтобы он запускался на старых ПК и серверах.

> ⚠️ Проект не связан с Oven/Bun. Это сторонняя пересборка по MIT-лицензии; все вопросы о ней — сюда, а не в апстрим.

## Зачем

Все официальные x64-сборки Bun (включая `linux-x64-baseline`) собираются с уровнем **Nehalem (SSE4.2, 2008)**: это флаг `-march=nehalem` в [scripts/build/flags.ts](https://github.com/oven-sh/bun/blob/main/scripts/build/flags.ts), и на нём же собран пребилт WebKit/JavaScriptCore. На процессорах ниже (Core 2, Phenom II, Athlon 64 X2, Pentium D, K8/K10…) официальный Bun падает с `SIGILL` — см. [oven-sh/bun#356](https://github.com/oven-sh/bun/issues/356), [oven-sh/bun#9111](https://github.com/oven-sh/bun/issues/9111), [oven-sh/bun#13837](https://github.com/oven-sh/bun/issues/13837).

Эта пересборка опускает уровень до **исходного x86-64 (SSE2 + CMPXCHG16B)** — минимального для любой 64-бит x86-машины. Работает на: Pentium D/P4 (64-bit), Core 2 (все), AMD K8/K10, Phenom, Athlon 64, первых Atom, любых более новых CPU.

## Что именно делается

Сборка полностью воспроизводима из публичных источников одним workflow (кнопкой, см. ниже). Никаких бинарников в git — готовые файлы публикуются только в [Releases](../../releases) и только через GitHub Actions.

1. **Патчи** меняют минимально необходимое:
   - [`patches/0001-x86-64-sse2-floor.patch`](patches/0001-x86-64-sse2-floor.patch) — в исходниках Bun: `-march=nehalem` → `-march=x86-64` (транслируется и в `-Ctarget-cpu=x86-64` для Rust-части); пол статического проверщика Bun (`verify-baseline-static`) опускается до SSE2; эмуляционная проверка — на модели `qemu64,-sse3,+cx16` (CPU только с SSE2);
   - [`patches/0002-webkit-aot-swar-countbits.patch`](patches/0002-webkit-aot-swar-countbits.patch) — в пиннутых исходниках WebKit: макрос `countBits` AOT-LLInt использует `popcntq` безусловно (это есть и в официальных «baseline» сборках — реальный источник SIGILL на CPU без POPCNT, например Core 2); заменён на SWAR-последовательность из того же макроса.
2. **WebKit/JavaScriptCore собирается из исходников** (пин `autobuild-*` берётся из `WEBKIT_VERSION` собираемого тега Bun) — пребилт-библиотеки Oven скомпилированы под nehalem и не годятся. Профиль сборки: `release-local` (LTO выключен).
3. **ICU** пересобирается статически с `-march=x86-64` (скриптом `hardened-icu.sh` из исходников Bun, версия ICU — из пина WebKit). Из пребилта берётся только `libicudata.a` — это чистые данные Unicode без кода.
4. Тулчейн и glibc — как у релизной CI апстрима: **LLVM 23.1.1** и линковка против **sysroot glibc 2.31 + gcc-13** (`/opt/linux-sysroot-glibc`, собирается в CI из тех же пинов, что сборочные образы Oven), контейнер **ubuntu:22.04**. Итоговый пол glibc измеряется по символам бинаря и публикуется в релизе.
5. **Верификация перед релизом** (три независимых проверки, любая непройденная валит job):
   - статический скан каждой инструкции бинаря против пола SSE2 (iced_x86-сканер Bun с опущенным полом, атрибуция по символам + allowlist с «потолками» фич; поверх allowlist'а Bun — наш [`allowlist-nosigill-x64.txt`](allowlist/allowlist-nosigill-x64.txt), где каждая запись — runtime-gated семейство, проверенное по исходникам);
   - запуск под `qemu-x86_64 -cpu qemu64,-sse3,+cx16` (эмуляция CPU без SSE3+): SIMD/compression-фикстуры Bun и AoT-скомпилированная программа;
   - независимый capstone-сканер [`tools/check_isa.py`](tools/check_isa.py).

Политика allowlist: символ с инструкциями выше пола допускается только если он за CPUID-гейтом (рантайм-диспетчеризация), с обязательной записью в [`allowlist/allowlist-nosigill-x64.txt`](allowlist/allowlist-nosigill-x64.txt) и указанием гейта. «Голых» инструкций выше SSE2 в скомпилированном коде быть не должно — компилятор получает `-march=x86-64`.

## Скачать

Готовые сборки — на вкладке [Releases](../../releases). Файл: `bun-<версия>-nosigill-linux-x64-sse2.tar.gz` (внутри — `bun`, `LICENSE.md`, README). Фактический пол glibc и sha256 публикуются в каждом релизе (измеряется по символам бинаря).

## Запустить сборку самому

Actions → **build** → *Run workflow*:

- `bun_ref` — тег/ветка oven-sh/bun (по умолчанию `bun-v1.5.0`);
- `release_tag` — тег релиза для публикации (например `bun-v1.5.0-nosigill.1`); пусто — только собрать и проверить (артефакт останется в run).

Сборка занимает ~2–4 часа на стандартном раннере (компиляция JSC + Bun). Релиз создаётся только если прошли все три проверки.

## Отличия от официального Bun

- SIMD-пути SSE4.2/AVX2/AVX-512 отключены на этапе компиляции везде, где они были безусловными; рантайм-диспетчеризация с CPUID-гейтами сохранена — на старом CPU выбираются SSE2-пути, на новом AVX2-пути (это то же поведение, что у апстрима).
- Сборка без LTO (профиль `release-local`) — возможно небольшое замедление на части workload.
- Пол glibc измеряется и публикуется в релизе (может отличаться от официального `GLIBC_2.17` — сверяйте с вашим дистрибутивом).
- Только Linux x64 (glibc). musl/Alpine и другие платформы — не сейчас.

## Структура репозитория

```
patches/0001-x86-64-sse2-floor.patch     — правка исходников Bun (пол SSE2)
patches/0002-webkit-aot-swar-countbits.patch — правка WebKit (POPCNT → SWAR в AOT LLInt)
tools/check_isa.py                       — независимый ISA-сканер (capstone)
allowlist/allowlist-nosigill-x64.txt     — оверлей allowlist (runtime-gated семейства)
scripts/ci-build.sh                      — этапы сборки (контейнер ubuntu:22.04 + sysroot glibc 2.31)
scripts/ci-verify.sh                      — верификация + публикация релиза
.github/workflows/build.yml              — workflow: build → verify → release (режимы full / fast)
```

## Лицензии

Bun — MIT; WebKit/JavaScriptCore — LGPL-2.1+/BSD-2-Clause (собирается из исходников с публичными пинами, объектные файлы воспроизводимы workflow); ICU — ICU License. Подробности и пины каждого компонента — в [NOTICE.md](NOTICE.md). Материалы этого репозитория — MIT ([LICENSE](LICENSE)).

#!/usr/bin/env python3
"""
check_isa.py — NoSIGILL x86-64 ISA floor checker.

Scans an ELF x86-64 executable for instructions that require CPU features
beyond the NoSIGILL floor: x86-64 baseline (MMX/SSE/SSE2) + CMPXCHG16B.
That is exactly what clang -march=x86-64 may emit; anything newer
(SSE3/SSSE3/SSE4.1/SSE4.2/POPCNT/AVX/AVX2/AVX-512/BMI*/AES/PCLMUL/SHA/...)
is reported, attributed to the containing ELF symbol.

Independent second opinion next to Bun's own scripts/verify-baseline-static
(iced_x86 based); feature names follow the same taxonomy for easy
cross-reading. Sections are scanned in parallel chunks, each aligned to
symbol boundaries.

Usage:
  python3 check_isa.py BINARY [--allow F1,F2] [--max-shown N] [--json F] [--jobs N]
Exit codes: 0 = clean, 1 = violations, 2 = tool error.
"""

import argparse
import bisect
import json
import multiprocessing
import sys
from collections import defaultdict

try:
    from capstone import Cs, CS_ARCH_X86, CS_MODE_64
    from elftools.elf.elffile import ELFFile
except ImportError as e:  # pragma: no cover
    sys.stderr.write(f"missing dependency: {e}\n  pip install capstone pyelftools\n")
    sys.exit(2)

# mnemonic → CPU feature it requires (everything past the SSE2 floor)
FEATURES = {
    "SSE3": {"addsubpd", "addsubps", "haddpd", "haddps", "hsubpd", "hsubps",
             "movddup", "movshdup", "movsldup", "lddqu", "monitor", "mwait"},
    "SSSE3": {"pshufb", "phaddw", "phaddd", "phaddsw", "phsubw", "phsubd",
              "phsubsw", "pabsb", "pabsw", "pabsd", "pmaddubsw", "pmulhrsw",
              "palignr", "psignb", "psignw", "psignd"},
    "SSE4.1": {"blendpd", "blendps", "blendvpd", "blendvps", "dppd", "dpps",
               "extractps", "insertps", "movntdqa", "mpsadbw", "packusdw",
               "pblendvb", "pblendw", "pcmpeqq", "pextrb", "pextrd", "pextrq",
               "pinsrb", "pinsrd", "pinsrq", "pmaxsb", "pmaxsd", "pmaxud",
               "pmaxuw", "pminsb", "pminsd", "pminud", "pminuw",
               "pmovsxbw", "pmovsxbd", "pmovsxbq", "pmovsxwd", "pmovsxwq",
               "pmovsxdq", "pmovzxbw", "pmovzxbd", "pmovzxbq", "pmovzxwd",
               "pmovzxwq", "pmovzxdq", "pmuldq", "pmulld", "ptest",
               "roundpd", "roundps", "roundsd", "roundss"},
    "SSE4.2": {"crc32", "pcmpestri", "pcmpestrm", "pcmpistri", "pcmpistrm",
               "pcmpgtq", "popcnt"},
    "AES-NI": {"aesenc", "aesenclast", "aesdec", "aesdeclast", "aesimc",
               "aeskeygenassist"},
    "PCLMULQDQ": {"pclmulqdq"},
    "SHA": {"sha1rnds4", "sha1nexte", "sha1msg1", "sha1msg2", "sha256rnds2",
            "sha256msg1", "sha256msg2"},
    "MOVBE": {"movbe"},
    "RDTSCP": {"rdtscp"},
    "PREFETCHW": {"prefetchw"},
    "XSAVE-family": {"xsave", "xsaveopt", "xsavec", "xsaves", "xrstor",
                     "xrstors", "xsetbv"},
    # XGETBV is how AVX-detection code asks the OS about YMM state; every
    # correct CPUID gate calls it. Reported separately so it can be
    # allow-listed deliberately (Bun's checker whitelists it too).
    "XGETBV": {"xgetbv"},
    # tzcnt/lzcnt are REP-prefixed bsf/bsr: on CPUs without BMI1/LZCNT the
    # prefix is ignored and they execute as bsf/bsr (no SIGILL). LLVM emits
    # them deliberately for cttz/ctlz with undef-zero semantics. Reported
    # separately so they can be allow-listed (--allow TZCNT/LZCNT).
    "TZCNT/LZCNT": {"tzcnt", "lzcnt"},
    "BMI1": {"andn", "bextr", "blsi", "blsmsk", "blsr"},
    "BMI2": {"pdep", "pext", "mulx", "rorx", "sarx", "shlx", "shrx", "bzhi"},
    "TSX": {"xtest", "xbegin", "xabort", "xend"},
}

# Mnemonics that start with 'v' but are NOT VEX-encoded.
V_EXCEPTIONS = {"verr", "verw"}

GPR64 = ({f"r{n}" for n in range(8, 16)}
         | {"rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp"})

MNEMONIC_TO_FEATURE = {}
for _feat, _mnems in FEATURES.items():
    for _m in _mnems:
        MNEMONIC_TO_FEATURE.setdefault(_m, _feat)


def classify(mnemonic, first_operand):
    """Feature required by this instruction, or None if floor-safe."""
    if mnemonic in V_EXCEPTIONS:
        return None
    if mnemonic.startswith("v"):
        # Every VEX/EVEX-encoded mnemonic starts with 'v' (vmovdqa, vpaddd,
        # vzeroupper, vfmadd…). All of them need at least AVX to decode.
        return "AVX/AVX2/AVX-512"
    feat = MNEMONIC_TO_FEATURE.get(mnemonic)
    if feat is not None:
        return feat
    # pextrw exists in SSE2 (r32 dest); the r64/mem forms are SSE4.1.
    if mnemonic == "pextrw" and first_operand:
        dest = first_operand.strip()
        if dest.startswith(("qword ptr", "word ptr")):
            return "SSE4.1"
        if dest.split("[")[0].strip() in GPR64:
            return "SSE4.1"
    return None


def load_symbols(elf):
    """Sorted (addr, end, name) table from .symtab, falling back to .dynsym."""
    for section_name in (".symtab", ".dynsym"):
        try:
            symtab = elf.get_section_by_name(section_name)
            if symtab is None or not hasattr(symtab, "iter_symbols"):
                continue
            raw = []
            for s in symtab.iter_symbols():
                if s["st_info"]["type"] not in ("STT_FUNC", "STT_NOTYPE"):
                    continue
                if s["st_shndx"] == "SHN_UNDEF" or not s.name:
                    continue
                raw.append((s["st_value"], s["st_size"], s.name))
            if not raw:
                continue
            raw.sort(key=lambda t: (t[0], -t[1]))
            # Aliases (zero-size STT_NOTYPE like ipint_*_validate or
            # __-prefixed BoringSSL twins) share the address of the real
            # sized function; keep the sized entry so attribution (and the
            # allowlist) sees the canonical name.
            sized = {a for a, sz, n in raw if sz > 0}
            raw = [t for t in raw if t[1] > 0 or t[0] not in sized]
            syms, starts = [], []
            for i, (addr, size, name) in enumerate(raw):
                if size == 0:
                    nxt = raw[i + 1][0] if i + 1 < len(raw) else 1 << 62
                    size = max(nxt - addr, 1)
                syms.append((addr, addr + size, name))
                starts.append(addr)
            return syms, starts
        except Exception:
            continue
    return [], []


# ───────────────────────── parallel scan ─────────────────────────
# Section data and symbol tables live in module globals so that the forked
# worker processes inherit them without pickling 100+ MB payloads.

SECTIONS = []  # {data, addr, syms, starts}
ALLOW = frozenset()
BATCH = 1 << 20  # inner decode window within a chunk (slicing bound)


def _scan_chunk(job):
    """Scan one [lo, hi) byte range of SECTIONS[job[0]] and return counts."""
    idx, lo, hi = job
    sec = SECTIONS[idx]
    data, sec_addr = sec["data"], sec["addr"]
    starts_all = sec["starts"]

    # symbols strictly inside the chunk, for straddle resync + attribution
    a0 = sec_addr + lo
    a1 = sec_addr + hi
    i = bisect.bisect_right(starts_all, a0)
    inner = []
    while i < len(starts_all) and starts_all[i] < a1:
        inner.append(starts_all[i])
        i += 1
    inner_starts = inner

    syms = sec["syms"]
    sym_starts = starts_all

    def symbol_for(addr):
        j = bisect.bisect_right(sym_starts, addr)
        if j == 0:
            return None
        a, end, name = syms[j - 1]
        return name if a <= addr < end else None

    md = Cs(CS_ARCH_X86, CS_MODE_64)
    allow = ALLOW
    hits = defaultdict(lambda: defaultdict(int))
    notes = defaultdict(lambda: defaultdict(int))
    total = 0

    pos = lo
    while pos < hi:
        base = pos
        top = min(hi, base + BATCH)
        window = data[base:top]
        w = 0
        while w < len(window):
            if len(window) - w < 16 and top < hi:
                break  # too close to the window edge: continue in next window
            stop = w
            for addr, size, mnem, opstr in md.disasm_lite(
                    window[w:], sec_addr + base + w):
                end = addr + size
                j = bisect.bisect_right(inner_starts, addr)
                if j < len(inner_starts) and inner_starts[j] < end:
                    # an instruction straddling a symbol start is mis-decoded
                    # data: resync decoding at the symbol
                    stop = inner_starts[j] - sec_addr - base
                    break
                stop = end - sec_addr - base
                total += 1
                feat = classify(mnem, opstr.split(",")[0] if opstr else "")
                if feat is not None:
                    sym = symbol_for(addr) or f"<no-symbol@{addr:#x}>"
                    (notes if feat in allow else hits)[feat][sym] += 1
            if stop > w:
                w = stop
                continue
            # capstone stopped on an undecodable byte: single-shot decode
            # (disasm_lite returns a generator — materialize it)
            one = list(md.disasm_lite(window[w:w + 16],
                                      sec_addr + base + w, count=1))
            if one:
                addr, size, mnem, opstr = one[0]
                total += 1
                feat = classify(mnem, opstr.split(",")[0] if opstr else "")
                if feat is not None:
                    sym = symbol_for(addr) or f"<no-symbol@{addr:#x}>"
                    (notes if feat in allow else hits)[feat][sym] += 1
                w += size
            else:
                w += 1
        pos = base + w
    # plain dicts: defaultdict's lambda factory is not picklable
    return (total,
            {feat: dict(bysym) for feat, bysym in hits.items()},
            {feat: dict(bysym) for feat, bysym in notes.items()})


def make_jobs(chunk_target=6 << 20):
    """Chunk every executable section at ~chunk_target bytes, snapped to the
    next symbol start so chunks never split an instruction."""
    jobs = []
    for idx, sec in enumerate(SECTIONS):
        n = len(sec["data"])
        starts = sec["starts"]
        lo = 0
        while lo < n:
            target = sec["addr"] + lo + chunk_target
            j = bisect.bisect_left(starts, target)
            hi = starts[j] - sec["addr"] if j < len(starts) else n
            if hi <= lo or hi - lo < 1 << 16:  # tiny tail: fold in
                hi = n
            jobs.append((idx, lo, hi))
            lo = hi
    return jobs


def scan(binary, allow, allowlist, max_shown, jobs_n):
    with open(binary, "rb") as fh:
        elf = ELFFile(fh)
        if elf.header["e_machine"] != "EM_X86_64":
            sys.stderr.write("not an x86-64 ELF\n")
            return None, 2
        for section in elf.iter_sections():
            if not (section["sh_flags"] & 0x4) or not (section["sh_flags"] & 0x2):
                continue  # need SHF_EXECINSTR + SHF_ALLOC
            data = section.data()
            if not data:
                continue
            syms, starts = load_symbols(elf)
            SECTIONS.append({
                "data": data,
                "addr": section["sh_addr"],
                "syms": syms,
                "starts": starts,
            })

    global ALLOW
    ALLOW = frozenset(allow)
    jobs = make_jobs()
    total = 0
    hits = defaultdict(lambda: defaultdict(int))
    notes = defaultdict(lambda: defaultdict(int))
    if not jobs:
        return _report(binary, SECTIONS, 0, {}, {}, max_shown), 0

    workers = min(jobs_n or multiprocessing.cpu_count(), len(jobs), 16)
    if workers <= 1:
        results = list(map(_scan_chunk, jobs))
    else:
        with multiprocessing.Pool(workers) as pool:
            # collect inside the with: __exit__ terminates the pool
            results = list(pool.imap_unordered(_scan_chunk, jobs, chunksize=1))

    for t, h, n in results:
        total += t
        for feat, bysym in h.items():
            for sym, c in bysym.items():
                hits[feat][sym] += c
        for feat, bysym in n.items():
            for sym, c in bysym.items():
                notes[feat][sym] += c

    # NoSIGILL: allowlisted symbols (runtime-gated code paths, reviewed in
    # the overlay) move from violations to notes. ICF folds identical
    # functions (e.g. simdutf's convert_valid_* onto convert_*): the ELF
    # keeps every name pointing at the same bytes. If ANY folded twin is
    # allowlisted, the whole group is.
    if allowlist:
        by_name, twins = {}, defaultdict(list)
        for sec in SECTIONS:
            for addr, end, name in sec["syms"]:
                by_name[name] = (addr, end)
                twins[(addr, end)].append(name)
        for feat in list(hits):
            for sym in list(hits[feat]):
                rng = by_name.get(sym)
                group = twins.get(rng, [sym]) if rng else [sym]
                if any(n in allowlist for n in group):
                    notes[feat][sym] += hits[feat].pop(sym)
            if not hits[feat]:
                del hits[feat]  # empty feature buckets must not count as violations

    return _report(binary, SECTIONS, total, hits, notes, max_shown), \
        (1 if hits else 0)


def _report(binary, sections, total, hits, notes, max_shown):
    n_syms = sum(len(s["syms"]) for s in sections)
    return {
        "binary": binary,
        "floor": "x86-64 (SSE2) + CMPXCHG16B",
        "instructions_decoded": total,
        "symbols": n_syms,
        "violations": {
            feat: {"instructions": sum(c.values()), "symbols": len(c),
                   "top": sorted(c.items(), key=lambda kv: -kv[1])[:max_shown]}
            for feat, c in hits.items()},
        "notes": {
            feat: {"instructions": sum(c.values()), "symbols": len(c),
                   "top": sorted(c.items(), key=lambda kv: -kv[1])[:max_shown]}
            for feat, c in notes.items()},
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("binary")
    ap.add_argument("--allow", default="",
                    help="comma-separated features to report as notes, not violations")
    ap.add_argument("--allowlist", default="",
                    help="file of allowlisted symbol names (one per line, '#' comments); "
                         "their findings are reported as notes, not violations")
    ap.add_argument("--max-shown", type=int, default=40)
    ap.add_argument("--json", help="write the full report to this file")
    ap.add_argument("--jobs", type=int, default=0,
                    help="worker processes (default: all cores)")
    args = ap.parse_args()
    allow = {f.strip() for f in args.allow.split(",") if f.strip()}
    allowlist = set()
    if args.allowlist:
        with open(args.allowlist) as fh:
            for line in fh:
                line = line.split("#", 1)[0].strip()
                if line:
                    allowlist.add(line.split()[0])

    report, code = scan(args.binary, allow, allowlist, args.max_shown, args.jobs)
    if report is None:
        return code
    v_total = sum(v["instructions"] for v in report["violations"].values())
    n_total = sum(v["instructions"] for v in report["notes"].values())
    print(f"scanned {args.binary}: {report['instructions_decoded']} instructions, "
          f"{report['symbols']} symbols")
    print(f"floor: {report['floor']}")
    if report["violations"]:
        print(f"\nVIOLATIONS: {v_total} instructions in "
              f"{sum(v['symbols'] for v in report['violations'].values())} symbols")
        for feat, v in sorted(report["violations"].items()):
            print(f"  {feat:14} {v['instructions']:6} insns / {v['symbols']:4} symbols")
            for sym, count in v["top"][:10]:
                print(f"      {count:6}  {sym}")
            if len(v["top"]) > 10:
                print(f"      ... {len(v['top']) - 10} more symbols")
    else:
        print("\nVIOLATIONS: none")
    if report["notes"]:
        print(f"\nNOTES (allow-listed features): {n_total} instructions")
        for feat, v in sorted(report["notes"].items()):
            print(f"  {feat:14} {v['instructions']:6} insns / {v['symbols']:4} symbols")
    sys.stdout.flush()
    if args.json:
        with open(args.json, "w") as out:
            json.dump(report, out, indent=1)
    return code


if __name__ == "__main__":
    multiprocessing.set_start_method("fork", force=True)
    sys.exit(main())

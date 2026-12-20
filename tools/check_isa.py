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
cross-reading.

Usage:
  python3 check_isa.py BINARY [--allow F1,F2] [--max-shown N] [--json F]
Exit codes: 0 = clean, 1 = violations, 2 = tool error.
"""

import argparse
import bisect
import json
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
    "BMI1": {"andn", "bextr", "blsi", "blsmsk", "blsr", "tzcnt", "lzcnt"},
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


def classify(mnemonic: str, first_operand: str):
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


def scan(binary, allow, max_shown):
    with open(binary, "rb") as fh:
        elf = ELFFile(fh)
        if elf.header["e_machine"] != "EM_X86_64":
            sys.stderr.write("not an x86-64 ELF\n")
            return None, 2
        syms, starts = load_symbols(elf)
        md = Cs(CS_ARCH_X86, CS_MODE_64)

        def symbol_for(addr):
            i = bisect.bisect_right(starts, addr)
            if i == 0:
                return None
            a, end, name = syms[i - 1]
            return name if a <= addr < end else None

        hits = defaultdict(lambda: defaultdict(int))
        notes = defaultdict(lambda: defaultdict(int))
        total = 0

        for section in elf.iter_sections():
            if not (section["sh_flags"] & 0x4) or not (section["sh_flags"] & 0x2):
                continue  # need SHF_EXECINSTR + SHF_ALLOC
            data = section.data()
            if not data:
                continue
            sec_addr = section["sh_addr"]
            start_set = sorted(a for a in starts
                               if sec_addr < a < sec_addr + len(data))

            def handle(off, size, mnem, opstr):
                """One decoded instruction; returns (resume_offset, ok)."""
                nonlocal total
                end = off + size
                i = bisect.bisect_right(start_set, sec_addr + off)
                if i < len(start_set) and start_set[i] - sec_addr < end:
                    # An instruction straddling a symbol start is mis-decoded
                    # data: resync decoding at the symbol start.
                    return start_set[i] - sec_addr, False
                total += 1
                feat = classify(mnem, opstr.split(",")[0] if opstr else "")
                if feat:
                    sym = symbol_for(sec_addr + off) or f"<no-symbol@{sec_addr + off:#x}>"
                    (notes if feat in allow else hits)[feat][sym] += 1
                return end, True

            # Scan in fixed-size windows: capstone's generator stops at the
            # first undecodable byte, and re-slicing a whole 90 MB .text per
            # skipped byte is quadratic. Windows keep slicing cost flat.
            batch = 1 << 22  # 4 MiB
            n = len(data)
            pos = 0
            while pos < n:
                base = pos
                window = data[base:base + batch]
                w = 0
                while w < len(window):
                    if len(window) - w < 16:
                        break  # too close to the window edge: next window
                    stop = w
                    for addr, size, mnem, opstr in md.disasm_lite(
                            window[w:], sec_addr + base + w):
                        stop, ok = handle(addr - sec_addr, size, mnem, opstr)
                        if not ok:
                            break
                    if stop > w:
                        w = stop
                        continue
                    # capstone stopped on an undecodable byte: single-shot
                    # decode (tiny slice), else step over the byte
                    one = md.disasm_lite(window[w:w + 16],
                                         sec_addr + base + w, count=1)
                    w += one[0][1] if one else 1
                pos = base + w

    report = {
        "binary": binary,
        "floor": "x86-64 (SSE2) + CMPXCHG16B",
        "instructions_decoded": total,
        "symbols": len(syms),
        "violations": {
            feat: {"instructions": sum(c.values()), "symbols": len(c),
                   "top": sorted(c.items(), key=lambda kv: -kv[1])[:max_shown]}
            for feat, c in hits.items()},
        "notes": {
            feat: {"instructions": sum(c.values()), "symbols": len(c),
                   "top": sorted(c.items(), key=lambda kv: -kv[1])[:max_shown]}
            for feat, c in notes.items()},
    }
    return report, (1 if report["violations"] else 0)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("binary")
    ap.add_argument("--allow", default="",
                    help="comma-separated features to report as notes, not violations")
    ap.add_argument("--max-shown", type=int, default=40)
    ap.add_argument("--json", help="write the full report to this file")
    args = ap.parse_args()
    allow = {f.strip() for f in args.allow.split(",") if f.strip()}

    report, code = scan(args.binary, allow, args.max_shown)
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
    if args.json:
        with open(args.json, "w") as out:
            json.dump(report, out, indent=1)
    return code


if __name__ == "__main__":
    sys.exit(main())

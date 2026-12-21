#!/usr/bin/env python3
"""NoSIGILL — informational ISA scan of a PE32+ bun.exe (windows-x64 build).

Counts post-SSE2 instructions per extension family across every code section.
Unlike tools/check_isa.py (the ELF gate with the dispatch-guarded allowlist),
this is diagnostics: runtime-dispatched SIMD kernels (highway, simdutf target
attributes) legitimately contain SSE4.2+/AVX, so the raw counts are expected
to be non-zero even on a floor-clean build. Compare against the previous
release / the official baseline to spot a floor regression (a whole-floored
build drops by an order of magnitude).
"""
import collections
import sys

import pefile  # pip install pefile capstone
from capstone import Cs, CS_ARCH_X86, CS_MODE_64


def classify(mn):
    if mn in ("lddqu", "addsubpd", "addsubps", "haddpd", "haddps", "hsubpd", "hsubps",
              "movddup", "movshdup", "movsldup"):
        return "SSE3"
    if (mn in ("pabsb", "pabsd", "pabsw", "palignr", "pshufb", "phaddd", "phaddsw",
               "phaddw", "phsubd", "phsubsw", "phsubw", "pmaddubsw", "pmulhrsw",
               "pshufhw", "pshuflw", "psignb", "psignd", "psignw", "roundpd", "roundps",
               "roundsd", "roundss", "blendpd", "blendps", "blendvpd", "blendvps",
               "dppd", "dpps", "extractps", "insertps", "movntdqa", "mpsadbw",
               "packusdw", "pblendvb", "pblendw", "pcmpeqq", "ptest", "punpckhqdq",
               "punpcklqdq")
            or mn.startswith("phadd") or mn.startswith("phsub")):
        return "SSSE3/SSE4.1"
    if mn in ("crc32", "pcmpestri", "pcmpestrm", "pcmpistri", "pcmpistrm", "pcmpgtq"):
        return "SSE4.2"
    if mn.startswith("popcnt"):
        return "POPCNT"
    if mn.startswith("vfmadd") or mn.startswith("vfmsub") or mn.startswith("vfnm"):
        return "FMA"
    if mn in ("aesdec", "aesdeclast", "aesenc", "aesenclast", "aesimc",
              "aeskeygenassist", "pclmulqdq"):
        return "AES/PCLMUL"
    if mn in ("lzcnt", "tzcnt", "andn", "bextr", "blsi", "blsmsk", "blsr",
              "bzhi", "mulx", "pdep", "pext", "rorx", "sarx", "shlx", "shrx"):
        return "BMI/LZCNT"
    if mn.startswith("sha") or mn.startswith("gf2p8"):
        return "SHA/GFNI"
    if mn.startswith("v"):
        # crude AVX catch for the remaining v-prefixed packed ops
        # (vmovdqa, vpbroadcastb, vpxor, vpunpck*, vpshuf*, vpermps, ...)
        return "AVX+"
    return None


def main(path):
    pe = pefile.PE(path, fast_load=True)
    print(f"== {path} ==")
    md = Cs(CS_ARCH_X86, CS_MODE_64)
    ext_counts = collections.Counter()
    first = {}
    total = 0
    CHUNK = 8 << 20
    for sec in pe.sections:
        name = sec.Name.rstrip(b"\0").decode(errors="replace")
        if not (sec.Characteristics & 0x20):  # IMAGE_SCN_CNT_CODE
            continue
        va, size = sec.VirtualAddress, sec.Misc_VirtualSize
        for off in range(0, size, CHUNK):
            data = sec.get_data(va + off, min(CHUNK + 64, size - off))
            for insn in md.disasm(data, va + off):
                total += 1
                ext = classify(insn.mnemonic)
                if ext:
                    ext_counts[ext] += 1
                    first.setdefault(ext, f"{insn.mnemonic} {insn.op_str} @ .{name}+{hex(insn.address)}")
            del data
    print(f"total instructions scanned: {total}")
    if not ext_counts:
        print("CLEAN: no post-SSE2 instructions found")
        return
    for ext in sorted(ext_counts, key=lambda e: -ext_counts[e]):
        print(f"{ext:14} insns={ext_counts[ext]:8d}  e.g. {first[ext]}")


if __name__ == "__main__":
    main(sys.argv[1])

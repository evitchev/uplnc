# PPC64LE Backend — Implementation Plan

Status: steps 1–2 done and committed (916598d on branch `ppc64-backend`);
probes 1a/1b done (section 5); cg-dispatch done (codegen.e dispatch branch +
regnames + dwpromreg + langc.e register fix, see section 3 REVISED); steps
4–6 DONE (full cd_write_ppc64 emitter, langdrv.pl toolchain branch, hello
world + getchar + negative-number smoke tests pass under qemu-ppc64le-static;
calc.e runs correctly after the frame-model fixes in section 8). The
expected.txt suite passes 117/117 under qemu-ppc64le-static; sections 9–10
pin the fixes that got it there (wide-literal pool load, bctrl for ICALL, the
CD_CALLPAD opcode, ori for @l, FBOOL zero-compare, srdi for DIVCONST). Step 7
is DONE (run_tests.sh section [10b] + bench.sh ppc64le target); steps 8–10
pending (fixpoint target, full suite, CI).
This document is the single source of truth for the ppc64le backend work. Every
anchor point below is pinned by file and line number so the next session can
write code without re-reading the tree.

## 1. Current state

Done and verified intact via `git diff`:

- `src/codegen.he`: `ARCH_PPC64 5` constant; starget field comments updated.
- `src/langc.e`:
  - `-march=ppc64le` option in `parseopt()` (sets `archsel=ARCH_PPC64`).
  - `inittgt_ppc64()` at lines 3593–3612: wordsize 8, stackslot 16, nargreg 8,
    nsavereg 3, directop 1, nlocalreg 3 (REVISED session 12 — was 4),
    nnonleafreg 2, csrsave 0.
  - `inittarget()` dispatches to it (line ~3486).
  - FP-arg path guard in `ct_FUNC()` (~line 5070) excludes `ARCH_PPC64` — FP
    args travel as raw bits in the integer arg registers (variadic convention).
- `src/codegen.e` (session 12, uncommitted at time of writing):
  - `cd_write()` dispatch: `else if(target.arch==ARCH_PPC64)cd_write_ppc64(this);`
    before the i386 fallback (~line 823).
  - `regnames` init: `ARCH_PPC64` branch in `icodegen()` — r3/r4 acc+operand,
    r8/r9/r10 saves, r5/r6/r7 leaf promotes, r29/r30 non-leaf promotes.
  - `dwpromreg()`: RG_N0+i -> 29+i, RG_L0+i -> 5+i.
  - NOTE: `cd_write_ppc64()` itself does not exist yet — the tree will not
    link until the emitter (next step) lands. The dispatch branch is staged
    together with the emitter commit.

Not yet touched: `src/langdrv.pl`, test/CI scripts.

## 2. Verified ABI facts (from ~60 hand-asm probes under qemu-ppc64le 8.2.2)

Full detail in `~/.hermes/cache/scratch/ppc64-abi-verified.md` (scratch is
pruned after 24h — the essentials are restated here):

- Register names: bare numbers for GPRs (`addi 3, 0, 5`). FP registers accept
  both `f1` and bare `1`. No `--64` flag needed. `.machine` optional.
- `li` immediate range: 16-bit signed only. Larger values need `lis`+`ori`
  (or the 4-instruction absolute sequence below).
- `r0` as a source register reads as literal zero; never use it as a dest in
  generated code.
- 64-bit absolute address (static non-PIC), verified working (p19.s):
      addis  reg, 0, sym@highest
      addi   reg, reg, sym@higher
      sldi   reg, reg, 16
      addi   reg, reg, sym@h
      sldi   reg, reg, 16
      addi   reg, reg, sym@l
  (addis with r0 base acts as li for @highest; only @highest/@higher/@h/@l
  are valid modifiers). `.LF` labels work with these modifiers in `.rodata`
  (verified in ldt2.s). Labels used with absolute addressing must NOT have a
  leading dot beyond the standard `.L` prefix convention the compiler uses;
  `.L`-prefixed labels can confuse relaxation/relocation (rtp2.s).
- Prologue (r31 = r1 frame model, tocT.s verified — see section 3 for the
  TOC-pair requirement and the exact sequence):
      mflr  0
      std   0, 16(1)
      std   31, -8(1)
      stdu  1, -FRAME(1)
      mr    31, 1
- Epilogue (verified as a unit, tocT.s — exact order matters, see section 3):
      addi  1, 31, FRAME
      ld    0, 16(1)
      mtlr  0
      ld    31, -8(1)
      blr
  The r31 save slot is written before `stdu`, so it lives relative to the OLD
  r1; the epilogue restores r1 first, then reads both slots from the entry r1.
- Integer args r3–r10 (8), return r3. FP args f1–f13, FP return f1.
- Varargs: r11 = overflow save-area pointer (caller side); GCC saves the
  variadic tail to positive offsets from r1 (verified va1.s/va3.s).
- Callee-saved GPRs: r14–r31. Caller-saved: r0, r6–r13. FP callee-saved:
  f14–f31.
- `fdiv` (not `fdivd`) for double-precision division.
- `div`/`divd`: REVISED (session 12, gcc -S + run-verified): `divd RT,RA,RB`
  writes the QUOTIENT to RT only — there is NO hardware remainder register.
  gcc computes the remainder as `divd rT,RA,RB; mulld rT,rT,RB; subf rRem,rT,RA`.
  The old "quotient lands in r11, remainder in r9" claim was wrong; r9 is free.
  CD_DIV2REGS = `divd 3,4,3` (left=r4/RG_D, right=r3/RG_A -> r3 = r4/r3).
  CD_MOD2REGS = `divd 11,4,3; mulld 11,11,3; subf 3,11,4` (r11 = scratch;
  r3 = r4 - (r4/r3)*r3 = left % right). REVISED session 13: the operand order
  is left=r2nd=r4, right=acc=r3 (confirmed by x86_64/arm64/mips emitters and
  run-verified under qemu) — the earlier `divd 3,3,4` had left/right swapped.
  Unsigned: `divdu` with the same shapes (also run-verified).
- Hand-asm `main` calling `bl printf` failed silently in early probes — but
  session 8 RESOLVED this: the cause was a missing/mis-anchored TOC pair (or
  `mflr 12` breaking the relaxation), NOT a fundamental PLT/iplt problem. With
  the TOC pair anchored at the function label (section 3), tocT.s calls printf
  fine under qemu. So the backend's TOC setup is exactly the fix; compiler .s
  output will call libc correctly. Do NOT re-probe the printf issue.

## 3. Register allocation (decided)

| role                    | register | notes                                   |
|-------------------------|----------|-----------------------------------------|
| accumulator (RG_A)      | r3       | dead at marshal/call points (IR guarantee, same as arm64 x0) |
| 2nd operand (RG_D)      | r4       |                                         |
| regspill saves (RG_B/C/E)| r8/r9/r10 | caller-saved, so csrsave=0 works; clear of r11/r12 scratch and r13 (TLS) |
| leaf promotes (RG_L0..L2)| r5..r7   | dead arg regs, caller-saved, no save/restore in a leaf. Only THREE: the free caller-saved pool is r5..r10 and the saves take r8..r10 (arm64 precedent: unused promotions = static cost, no win) |
| non-leaf saves (RG_N0/N1)| r29/r30  | r31 is the frame pointer, unused for promotion |
| address/immediate scratch| r11      | like MIPS $12                           |
| second scratch          | r12      | like MIPS $13; free after prologue      |
| TOC pointer             | r2       | set by the prologue TOC pair (section 3) |
| stack pointer           | r1       |                                         |
| frame pointer           | r31      | = r1 after `stdu`; locals at negative offsets |
| literal zero (source)   | r0       | never written                           |

FP registers: accumulator f1 (also the ELFv2 double return register, so
`return d` needs no move), 2nd operand f2, scratch f3, float widen/narrow
scratch f4. Mirrors the MIPS $f0/$f2/$f4 split.

DWARF register numbers for `dwpromreg()`: RG_N0+i -> 29+i (r29/r30),
RG_L0+i -> 5+i (r5..r7). All below 32, so the one-byte DW_OP_reg0+n form works.

### REVISED (session 12): register-class audit caught two ABI violations

The original table assigned RG_B/C/E = r26/r27/r28 and RG_L0..L3 = r21..r24.
Both are CALLEE-saved (ELFv2: r14-r31), but:
- codegen.e leaf promotion does NO save/restore for RG_L (verified: RG_L appears
  only in regnames/dwpromreg, never in STKENTER/LEAVE), and codegen.he's
  contract says RG_L must be caller-saved ("no save/restore needed").
- csrsave=0 means RG_B/C/E are treated as caller-saved (no SAVECSR/RESTCSR).
Using callee-saved registers in either role clobbers the caller's copies —
an ABI violation. gcc -S probes (freereg.c, csrtest.c) confirmed gcc treats
r21-r30 as callee-saved.

Correct allocation (mirrors the MIPS model — RG_L = dead arg regs):
- Free caller-saved pool: r5..r10 (six registers; r3/r4 are RG_A/RG_D,
  r11/r12 scratch, r13 TLS/glibc, r0 literal zero).
- RG_B/C/E = r8/r9/r10 (saves), RG_L0..L2 = r5/r6/r7 (leaf promotes).
  3+4 = 7 > 6, so nlocalreg drops to 3 (langc.e inittgt_ppc64 updated).
- RG_N0/N1 = r29/r30 unchanged (callee-saved, saved by STKENTER/LEAVE).
- r9 IS free: the old "remainder lands in r9" claim was wrong (see below).

### Key decision (REVISED after probes): TOC setup IS in the prologue

The earlier "no TOC setup" decision was wrong. Scratch-note session 8 verified
(tocT.s, FULL WIN under qemu): the working prologue emits gcc's TOC pair FIRST,
anchored at the function label (offset 0):

    funcname:
        addis 2,12,.TOC.-funcname@ha     # MUST be first, anchor at offset 0
        addi  2,2,.TOC.-funcname@l
        mflr  0
        std   0,16(1)
        std   31,-8(1)
        stdu  1,-FRAME(1)
        mr    31,1

The linker relaxes the pair into an absolute `lis/addi` of .TOC. exactly when
the anchor is at function offset 0 with base r12 — so r2 is correct regardless
of the runtime value of r12, and libc calls (printf) work. NEVER emit
`mflr 12` (breaks the relaxation; verified segfault). gcc anchors at a local
`.LCFn` label; using the function symbol works identically (tocT proof).

Consequence for cd_write: the function label must be emitted immediately
before the CD_STKENTER code, and the TOC pair references it. dofunc already
emits `name:` before zenter()/STKENTER (langc.e ~line 2030), so the label is
available — cd_write_ppc64 needs the current function name to build
`.TOC.-<name>@ha/@l`. Check how cd_write_mips/arm64 access the function name
at STKENTER time (likely a global or the scode arg) and mirror it.

Epilogue (verified, exact order):

    addi  1,31,FRAME
    ld    0,16(1)
    mtlr  0
    ld    31,-8(1)
    blr

## 4. codegen.e changes (TODO items 3+4)

Anchor points:

- `cd_write()` dispatch, lines 817–821: add
  `else if(target.arch==ARCH_PPC64)cd_write_ppc64(this);` before the i386
  fallback.
- `dwpromreg()`, lines 727–748: add the ppc64 mappings above.
- `regnames` init in `icodegen()`, after the MIPS branch (line ~4011):
  add the ARCH_PPC64 branch per the table above.
- New helpers + `cd_write_ppc64()` inserted after `cd_write_mips()` (which
  ends at line 2416) — mirror its structure exactly.

Helpers to write (mirroring the MIPS helpers at lines 2132–2202):

- `ppc64arg(i)`: "r3"+i for i=0..7 (error past 8).
- `addimm_ppc64(dst,src,val)`: `addi` when val fits 16-bit signed, else
  `li r12, val` + `add`.
- `gaddr_ppc64(reg,name,off)`: the 4-instruction absolute sequence, then
  `addimm_ppc64` for off.
- `framemem_ppc64(op,reg,off)`: `op reg, off(r31)` when off fits 16-bit,
  else compute the address in r11 first.
- `ptrmem_ppc64(op,reg,base,off)`: same pattern with a base register.
- `ppc64u2f(src,dst)`: unsigned 64-bit -> double (mirror `mipsu2f`: if the
  top bit is set, shift logical right 1, or the low bit back, convert, then
  double the result).

Opcode lowering plan for `cd_write_ppc64()` (all CD_* from codegen.he):

- CD_ZCALL: `bl name`. CD_ICALL: `ld r11, arg(sp); mtctr r11; bctrl`
  (bctrl NOT bctr — see section 9b).
- CD_SPILLARGS: store r3+i -> prom_shift-(i+1)*8 (r31-relative).
- CD_SARGINT: store arg register -> slot. CD_MARSHAL: load stack slots ->
  r3+i at i*stackslot offsets.
- Arithmetic: `add`/`addi`, `sub`, `and`, `or`, `xor`, `mulld` (CD_MUL2REGS —
  UPLNC int is 64-bit), `divd` (quotient -> RT; NO hardware remainder — gcc
  computes r = a - (a/b)*b via `mulld`+`subf`, verified -O1/-O2 + run under
  qemu); unsigned div/mod via `divdu` (qemu 8.2.2 defaults to power10 — verify
  at build time, else fall back to the shift-subtract algorithm).
- Shifts: variable count in r2nd -> `sldd`/`srad`/`srdd`; constant ->
  `sldi`/`srai`/`sradi`-family as appropriate.
- Compares — probe 1a RESOLVED, use isel (NOT mfocrf):
  `li r11,<0|1>; li r12,<1|0>; cmpd 0, r2nd, r3; isel r3, r12, r11, BO` with
  BO: lt=0, gt=1, eq=2; unsigned uses `cmpld` (eq is sign-agnostic: cmpd);
  negated forms swap the li values (rT=0, rC=1), same BO. LNOT = eq-shape
  inverted. See section 1a for the exact gcc-verified shapes.
- CD_BNOT: `not r3, r3`. CD_NEG: `neg r3, r3`.
- CD_BYTECONV: `sldi 56` + `sradi 56` (signed) or `sldi`+`sradi`... signed
  uses arithmetic rotate-in for sign extension; unsigned uses `sradi`->`srdi`
  (confirm mnemonic at write time: `sradi` is rotate, the arithmetic right
  shift is `srad`).
- CD_STKENTER (the critical one): the section-3 prologue — TOC pair anchored
  at the function label FIRST (needs the current function name at STKENTER
  time; dofunc emits `name:` right before, mirror how MIPS/arm64 get it),
  then mflr/std/std/stdu/mr. FRAME = 16 + prom_shift reservation +
  prom_nreg*8 (+16 for the FP temp slot if F2I needs one — decide at write
  time), rounded to 16, minimum 48. Then save r29+i at prom_shift+i*8 with
  CFI offset rules, mirroring the MIPS/arm64 CFI shape (def_cfa_offset,
  offset rules, def_cfa_register 31).
- CD_STKLEAVE: restore r29+i, then the verified epilogue, CFI
  remember_state/restore_state/def_cfa like MIPS.
- CD_PUSH/CD_POP: 16-byte slots (`stdu r1,-16(r1); std r3,0(r1)` /
  `ld r4,0(r1); addi r1,r1,16`) — stackslot=16 keeps sp aligned like arm64.
- CD_MODSTK: round magnitude to 16 (arm64 pattern), `addi r1,r1,k`.
- Loads/stores: 64-bit `ld`/`std`; CD_LDB signed byte = `lb`+`extsb`
  (2 insns); CD_LDBU/CD_LDLBU/CD_LBRBU = `lbz`; CD_STOB/CD_STLB = `stb`;
  CD_STOW/CD_STLW = `std`.
- CD_LAB/CD_JUMP/CD_TESTJUMP/CD_TESTNEJUMP: `printlab`; `b lab`;
  `cmpdi r3,0; beq/bne lab`.
- CD_LDN: full 64-bit immediate via the lis/oris/oris/ori sequence (or
  `li`+`oris`+`ori` when it fits — keep it simple: always 4 insns, or
  2 when 16-bit). CD_LDNW: absolute-address `.LF<arg>` (the .quad pool
  entry) then `ld`.
- CD_LDLIT: absolute `stlab` label sequence + `addimm_ppc64` for the offset.
- CD_LDA: `gaddr_ppc64`. CD_LEA: `addimm_ppc64 reg, r31, arg`.
- CD_RET: `blr` + cfi restore_state. CD_MOVAD: `mr r4, r3`. CD_MOVR:
  `mr dst, src`. CD_IGNORE: nothing. CD_INCREG/CD_DECREG: `addi`.
- CD_MULREG: k==0 -> `li r3,0`; power of 2 -> `sldi`; else `li r11,k`+`mulld`.
- CD_DIVCONST: power of 2 -> `srdi` (NOT `srad` — gas reads the register
  form; see 10d); else `li r11,k` + `divd r3,r3,r11`
  (quotient goes straight to RT=r3; no move needed — REVISED session 12).
- FP ops: FP operand order is left=f2, right=f1, result f1 (matches the FP
  compare convention and MIPS). FADD/FMUL are commutative -> `fadd/fmul f1,
  f2, f1`. FSUB is reversed-operand (fsub FRT,FRA,FRB = FRB-FRA) so for
  left-right -> `fsub f1, f1, f2` (f1 = f2 - f1). FDIV is NOT reversed ->
  `fdiv f1, f2, f1` (f1 = f2 / f1). FNEG -> `fneg f1,f1`.
  FINC/FDEC -> `faddi/fsubi f1, f1, 1.0`.
  F2I -> probe 1b: `fctidz f0, f1; mfvsrd r3, f0` (trunc toward zero).
  I2F/I2F1 -> probe 1b: `mtvsrd f1, r3; fcfid f1, f1`. U2F/U2F1 ->
  `mtvsrd f1, r3; fcfidu f1, f1` (hardware unsigned convert — no ppc64u2f
  shift dance needed; keep ppc64u2f only if the IR's U2F semantics differ).
  FLDLIT -> absolute-address `.LF<arg>` into r11 then `lfd f1, 0(r11)`.
  FLDLOC/FSTLOC/FLDLOCS/FSTLOCS -> r31-relative `lfd/stfd` (doubles),
  `lfs/stfs` + `frsp` (double->float) / plain reinterpret (float->double,
  probe 1b: f2d is a no-op) per the target type of each opcode.
  FLDGLB/FSTGLB/FLDGLBS/FSTGLBS -> `gaddr_ppc64` then the same.
  FPUSH/FPOP -> 16-byte slots with `stfd/lfd` (or `stfs/lfs` for the single
  variants — check which opcodes carry singles). FLBR/FLBRS/FSTBR2/FSTBR2S ->
  through the pointer in r3/r4.
  FCMP -> probe 1a: `fcmpu 0, f2, f1; mfcr r11, 128; rlwinm r11, r11, N, 1`
  (N: lt=1, gt=2, eq=3; fne = xori 1 after eq-shape; fle/fge pre-or with
  `cror 2,0,2` / `cror 2,1,2`). Match the existing FCMP contract: result
  0/1 in the int accumulator. FBOOL -> compare against 0.0.
- The `(code>=CD_FLDLIT)&&(code<=CD_FSTBR2S)` unused-range error and the
  final unknown-opcode error, mirroring MIPS.

## 5. Probes — DONE (both, results below)

### 1a. Compare lowering — RESOLVED: use cmpd/cmpld + isel, NOT mfocrf

GCC (cross-gcc 13, -O2) does not use mfocrf for integer compares at all:

    lt:   li 9,0; li 10,1; cmpd 0,3,4;  isel 3,10,9,0
    gt:   li 9,0; li 10,1; cmpd 0,3,4;  isel 3,10,9,1
    eq:   li 9,0; li 10,1; cmpd 0,3,4;  isel 3,10,9,2
    le:   li 9,1;             cmpd 0,3,4; isel 3,0,9,1   (0 if GT else 1)
    ge:   li 9,1;             cmpd 0,3,4; isel 3,0,9,0   (0 if LT else 1)
    ne:   li 9,1;             cmpd 0,3,4; isel 3,0,9,2   (0 if EQ else 1)
    ult:  li 9,0; li 10,1; cmpld 0,3,4; isel 3,10,9,0    (unsigned: cmpld)
    ugt:  li 9,0; li 10,1; cmpld 0,3,4; isel 3,10,9,1
    ueq:  li 9,0; li 10,1; cmpd 0,3,4;  isel 3,10,9,2    (eq: cmpd is fine)

isel BO field: 0=LT, 1=GT, 2=EQ, tested against cr0 (the field written by
`cmpd 0,...`). rA = (cond true) ? rT : rC. Negated forms keep li 9,1 as rC and
swap which register is rT (0) — one universal shape per condition:

    setcc(cond):  li r11, <0 or 1>; li r12, <1 or 0>; cmpd/cmpld 0, r2nd, r3;
                  isel r3, r12, r11, BO     -- BO: lt=0, gt=1, eq=2
                  (negated: rT=0, rC=1, same BO)

FP compares (fcmpu 0,1,2 then extract cr0 bit):

    fcmpu 0,f2,f1; mfcr r11,128; rlwinm r11,r11,N,1   -- N: lt=1, gt=2, eq=3
    fne:  ...rlwinm r11,r11,3,1; xori r11,r11,1
    fle:  cror 2,0,2  (or GT-bit into LT-bit); then eq-shape (rlwinm ...,3,1)
    fge:  cror 2,1,2  (or LT-bit into GT-bit); then eq-shape

Note the FP idiom uses mfcr+rlwinm (not mfocrf) — mfcr 128 pulls cr0's four
bits into the low byte region, rlwinm N,1 picks the field bit. Both were
verified under qemu-ppc64le 8.2.2 (mask6/mask4 probes + gcc -S cross-check).

### 1b. Conversions — RESOLVED: VSX sequences, all verified running under qemu

    i2d  (int64 -> double, signed):   mtvsrd f1,r3;  fcfid  f1,f1
    i2du (uint64 -> double):          mtvsrd f1,r3;  fcfidu f1,f1
    d2i  (double -> int64, trunc):    fctidz f0,f1; mfvsrd r3,f0
    d2f  (double -> float):           frsp f1,f1
    f2d  (float -> double):           no instruction — bit pattern already valid

Verified at runtime (conv binary): i2d(1234567890123) exact, d2i(3.99)=3,
d2i(-3.99)=-3 (trunc toward zero), i2du(2^64-1)=2^64, d2f/f2d round-trip ok.

IMPORTANT: these are VSX instructions (POWER7+). qemu-ppc64le default cpu
supports them; the CI job and any real hardware target must be power7 or
newer. No fallback needed for the smoke test.

Float-path note: langc.e rejects float parameters and float returns at the
frontend ("use double"); floats are held as doubles internally. The d2f/f2d
matters only for float-typed locals/globals (4-byte lfs/stfs + frsp) and
`.float` pool literals.

## 6. Remaining steps after codegen.e

- langdrv.pl (TODO 5): DONE — ppc64le branch: cross cc
  powerpc64le-linux-gnu-gcc, `-static` for cross builds (qemu-ppc64le-static
  has no dynamic loader), `-no-pie` for native.
- Build stage-0 and smoke-test (TODO 6): DONE — hello world, getchar,
  negative-number putd, and calc.e all run correctly under qemu-ppc64le-static.
- transpiler/tests/run_tests.sh (TODO 7): DONE — section [10b] mirrors the
  mips64 section: expected.txt run-correctness (cross gcc -static or native,
  QEMU_PPC64 overrides the runner like QEMU_MIPS), driver selection, the
  grep/sort/calc examples, and gatebenches. ppc64le was also added to the
  wide-pointer arch loop, the DRVARCH/TUIHOST host cases, and both cross
  xspec loops (shim ABI, text buffer). bench/bench.sh learned the ppc64le
  target (ALL_TARGETS, arg parsing, CC + qemu detection, native-arch match);
  all 5 kernels pass. Verified: section [10b] = 134 ok, 0 fail (full-suite
  run; an earlier standalone note of 123 was stale).
- transpiler/fixpoint.sh (TODO 8): DONE — ppc64le case added (cross
  powerpc64le-linux-gnu-gcc -static, QEMU_PPC64 runner override). With the
  callpad fix (section 11) the self-host reaches the fixpoint: stage-2 ==
  stage-3 byte-for-byte for all 5 units.
- Full suite + fixpoint on ppc64le (TODO 9): DONE — after the callpad 32->96
  fix, run_tests.sh is 1056 passed / 0 failed (section [10b] = 134 ok /
  0 fail), bench.sh ppc64le = 5/5 kernels checked, and ./fixpoint.sh ppc64le
  reaches the fixpoint. No fallout to fix.
- CI (TODO 10): add a ppc64le job to .github/workflows/ci.yml pinned to
  ubuntu-24.04 like the riscv64/mips64 jobs; update docs.

## 7. Discipline

The register allocation, opcode-by-opcode lowering, and frame model are all
decided above. Step 4 is transcription, not investigation. Do not re-read
RETARGET.md, RETARGET-PHASE2.md, BOOTSTRAP.md, run_tests.sh, or codegen.he
beyond the pinned line ranges. Do not re-probe the hand-asm printf issue —
its root cause is understood and irrelevant to compiler output.

## 8. Frame model and the ELFv2 LR slot (fixes, run-verified)

Two frame-related bugs were found and fixed while smoke-testing calc.e; both
are pinned here so the fixpoint/CI work does not regress them.

### 8a. STKENTER/STKLEAVE: fp-anchored model (codegen.e, CD_STKENTER/LEAVE)

All five backends share one frame model: the frame pointer is set to the
entry-sp save area, and the frontend's negative frame offsets (locals, spilled
args) hang below it; CD_MODSTK then grows sp below the locals. The first ppc64
STKENTER deviated — it set r31 to the bottom of a pre-combined save+RG_N
frame, so every local landed below sp and callees clobbered them. The fix
matches arm64/riscv/mips exactly:

    mflr 0; std 0,16(1); std 31,-8(1)      # LR above entry sp, r31 below
    stdu 1,-16(1); mr 31,1                 # r31 = entry-sp save area
    addi 1,1,prom_shift                    # (prom_shift < 0: RG_N save area)
    std r29+i, prom_shift+i*8(31)          # promoted-reg saves

STKLEAVE restores the promoted regs, then `addi 1,31,16` (sp = entry sp from
OUR r31 — must happen before r31 is overwritten), then `ld 0,16(1)` / `mtlr 0`
/ `ld 31,-8(1)` from the entry-r1 slots.

### 8b. The ELFv2 LR slot: call dip (langc.e callpad())

> Update (section 11): the dip was later raised from 32 to 96 bytes. The LR slot
> only needs 32, but a VARIADIC callee's Parameter Save Area spans
> [bl_sp+32, bl_sp+96), so 32 left fprintf's r7/r8/r9 spills landing on the
> caller's live slots. callpad() now returns 96 for ppc64. The text below
> describes the original 32-byte LR-slot fix.

ELFv2 saves the callee's LR 16 bytes ABOVE the entry sp — at
[bl_sp+16, bl_sp+24). Our frame packs locals down to sp, so that slot lands on
the two locals nearest sp: in calc.e readline, getchar's LR clobbered `over`
and ferror's clobbered `nul` (read back as garbage — the classic
non-deterministic corruption). gcc avoids this by carrying a dead gap at the
bottom of every caller frame (verified in gcc -O0/-O2 output: locals start at
r31+40, the LR slot falls in the gap).

The fix is `callpad()` in langc.e: every ppc64 call dips sp by 32 bytes before
the argument pushes, so the callee's LR lands in the dead dip area. 32 is a
multiple of 16 (sp stays aligned), and the dip + pushes are released by the
single `Zsp=modstk(savezsp)` after the call, so bookkeeping stays symmetric.
The other four backends keep the plain 16-alignment pad (callpad returns the
old formula for them — their prologues save fp/ra below sp, so they have no
LR-slot problem). All 7 pad sites (direct call, FP-marshal call, method call
x2, ICALL) go through callpad().

Run-verified: calc.e on ppc64le matches x86_64 output exactly on
3+4 / 10*5 / 100/3 / 2.5+1.5 / -7+2 / 1+2*3 / (1+2)*3; full suite 920/0.

## 9. Wide literals and indirect calls (fixes, run-verified)

Two more codegen bugs surfaced once the emitter ran the full expected.txt
suite and the examples; both are pinned here.

### 9a. CD_LDNW: pool load, not `li` (codegen.e, CD_LDNW)

The frontend routes every literal that does not fit a signed 32-bit value
through `addwide()` into a `.LF<n>: .quad <value>` pool entry and emits
CD_LDNW with `arg` = the pool index (langc.e `ct_ATOM`, the `dl==8 &&
buf[2]>'7'` / `>7 digits` / `addwide` paths). The first ppc64 lowering
emitted `li r3, <text>` — gas `li` takes only a 16-bit signed immediate, so
initarr/initinfer/cint/llong_fp/llong_lit/compound_ll all failed to assemble.

Fix (mirrors CD_FLDLIT): address the pool entry with the absolute-address
sequence, then one load:

    gaddr_lab_ppc64("11", this->arg)     # r11 = &.LF<arg>
    ld r3, 0(r11)

Unaligned pool access is safe on ppc64 (inittgt_elf sets strictalign=0; the
.double pool entries of calc.e already proved it). Verified: all six programs
now exit 42, expected.txt suite 117/117.

### 9b. CD_ICALL: `bctrl`, not `bctr` (codegen.e, CD_ICALL)

`bctr` branches to CTR WITHOUT setting LR. The callee's prologue `mflr 0`
then saves the CALLER's stale LR (the caller's own return address), so the
callee's `blr` lands in the caller's caller. gcc emits `bctrl` for indirect
calls for exactly this reason (verified against cross-gcc -O0 -S).

The bug was latent in the expected.txt suite because the fnptr tests
`return f(k);` accidentally produced the right exit code: the callee returned
into __libc_start_call_main with r3 = the callee's result, which exit() then
used as main's status. Anything that continued after the ICALL (sort.e's
merge loop, `return f(3,4)+2`) segfaulted or hung.

Fix: `mtctr 11; bctrl`. Verified: icall/ic2/ic3 probes return correct
values; examples/sort.e -f matches x86_64 output; full suite 920/0 and
expected.txt 117/117 on ppc64le.

## 10. The peephole, the address sequence, FBOOL, DIVCONST (fixes, run-verified)

Four bugs the bench suite and the last two expected.txt holdouts exposed;
all fixed, all pinned here so they do not regress.

### 10a. CD_CALLPAD: the MODSTK coalescer ate the ELFv2 LR dip

The peephole's rule C merges adjacent CD_MODSTK pairs (+32 then −32 = 0,
eliminated). A call's post-call restore sits immediately before the next
call's pre-call dip, so two consecutive calls had their dips coalesced away
and every callee's `std 0,16(1)` landed on the caller's live frame (matmul
bench: a second matmul() call corrupted the caller's global a[0]).

Fix: new opcode CD_CALLPAD = 161 (codegen.he). `ccallpadstk(k)` (codegen.e)
emits it; the ppc64 lowering treats `(CD_MODSTK)||(CD_CALLPAD)` identically,
but rule C only ever matches CD_MODSTK, so the dip survives. langc.e's
`modstkpad(newsp)` wrapper picks the opcode per arch (ppc64 -> CD_CALLPAD,
others keep plain CD_MODSTK — their pads are alignment-only and merging is
harmless); all 10 callpad sites rewired from `modstk()` to `modstkpad()`.

A value-based guard (sentinel offsets in modstkphys) was tried first and is
wrong: markers cancel for the dangerous pair but break legitimate merges.

### 10b. Absolute addressing: `ori`, not `addi`, for the final @l step

The 6-instruction absolute-address sequence (section 2) ended with
`addi reg, reg, sym@l` — addi SIGN-extends its 16-bit immediate, so any
symbol whose @l half is >= 0x8000 had its address built 0x10000 low (matmul:
a[] at 0x1016f360 was constructed as 0x1015f360, overlapping c[]; only
surfaced at N=120 because smaller runs never touched the bad pages).

Fix: `ori` (zero-extends) in all three gaddr helpers — gaddr_ppc64,
gaddr_lab_ppc64, gaddr_lit_ppc64. Exact once the upper 48 bits are in place;
the >2GB case cannot link a static executable anyway (relocation overflow).
Note gas 2.42 silently downgrades @highest/@higher to the same ADDR16_HI
relocation as @h — harmless here, the linker resolves each instruction in
context. `la` is not accepted by this gas; do not reach for it.

### 10c. CD_FBOOL: compare against 0.0, extract the EQ bit

The first lowering emitted `fcmpu 0, 1, 1` — comparing f1 to itself, which
always reports "equal", so every FP truthiness test read as false (fp_bool.e
lost its !z branch; rc 22 instead of 42).

Fix (codegen.e, CD_FBOOL):

    li 11, 0; mtvsrd 0, 11      # f0 = +0.0 (raw bits of integer 0)
    fcmpu 0, 1, 0               # value vs 0.0
    mfcr 11, 128                # cr0 into bits 28-31
    rlwinm 11, 11, 3, 1         # EQ bit is raw bit 29 -> rotate 3
    xori 3, 11, 1               # invert EQ into "value != 0.0"

Bit-exact under qemu: the EQ bit of cr0 from mfocrf-128 is raw bit 29
(rlwinm SH=3); SH=2 would grab the GT/NE bit instead. f0 is conversion
scratch and safe here.

### 10d. CD_DIVCONST: `srdi`, not `srad`, for power-of-two constants

xdivconst_ppc64 emitted `srad 3, 3, <l>` for division by 2^l — gas reads
`srad rD, rA, <number>` as the REGISTER form and shifts by r3's OWN value
(self-referential: ptrarith's `q - p` scaled by element size 8 became
40 >> 40 = 0). The immediate form is `srdi` (and `sldi` for left shifts,
which xmulreg_ppc64 already used).

Fix: `srdi 3, 3, <l>`. Variable-count shifts (CD_SHL/CD_ASR/CD_SHR) keep
the register forms `sld`/`srad`/`srd` — those are correct as emitted.
Verified: ptrarith exits 42; expected.txt 117/117.

## 11. ppc64le langc1 SIGSEGV on s2/langc.pp — RESOLVED: variadic fprintf clobbers the caller's Parameter Save Area

### Reproduction
Run from `transpiler/build/ppc64le/` (NOT from s2/ — `../../langc1` there
resolves to the x86 stage-0 binary and dies silently under ppc64 qemu):

    qemu-ppc64le-static ./langc1 -march=ppc64le < s2/langc.pp

rc=139 (SIGSEGV). stdout truncated at ~28KB, ending mid-dump at `#:var cursret`.
Binary `transpiler/build/ppc64le/langc1` was rebuilt Dec 26 23:22, AFTER the
uncommitted codegen.e r29/r30 save/restore fix (23:15) — the fix is present
(expressi prologue emits `std r29,-16(r31); std r30,-8(r31)` at 0x10ee0020).

### Crash site (guest core, or live gdb stub)
Two ways to read the ppc64 guest state. `coredumpctl`'s dumps are of the qemu
process itself (host x86-64) — but qemu-user ALSO writes its OWN guest core,
with ppc64 registers and memory, when the core size limit is nonzero. The
limit is 0 by default, so raise it in the same command:

    cd transpiler/build/ppc64le
    (ulimit -c unlimited; qemu-ppc64le-static ./langc1 -march=ppc64le < s2/langc.pp)

That writes `qemu_langc1_<date>-<time>_<pid>.core` in the current directory.
Open it with:

    gdb-multiarch -q -batch -ex 'file ./langc1' -ex 'core-file <the .core>' \
        -ex 'info registers pc r1 r29' -ex 'bt 3'

A core only matches the exact binary that produced it — the old cores in
transpiler/ predate the Dec 26 23:22 rebuild, so make a fresh one after every
rebuild. Alternatively attach live: `qemu-ppc64le-static -g 1234 ./langc1 ... &`
then `gdb-multiarch -ex 'target remote :1234'`.

Verified on the fresh core: pc=0x122d64c0 (__vfprintf_internal+32),
r1=0x100000001130, r29=0x123f0c40 (a VALID enode — r29 is NOT clobbered; see
"Root cause (CONFIRMED)" below), backtrace `__vfprintf_internal <- fprintf <- pretree`.

`Backtrace stopped: previous frame inner to this frame (corrupt stack?)` is
EXPECTED with our generated code and is not stack corruption: our argument
pushes (`stdu r1,-16(r1); std r3,0(r1)`) overwrite the ELFv2 back-chain word
at 0(r1), so gdb cannot unwind. Walk the saved-r31 chain by hand instead
(saved r31 at r31+8 each frame).

Crash in `__vfprintf_internal+32` (`stdu r1,-320(r1)`), called from `fprintf`
<- `pretree`. r1 sits ~224 bytes above the stack bottom; the [stack] mapping
is 0x100000001000-0x100000801000 (8MB) with a PROT_NONE guard below. The
stdu write lands under the guard -> SIGSEGV. This is stack exhaustion, not a
null deref.

### Mechanism
Stack holds 74,797 pretree frames, all returning to pretree+216 — the recursive
`pretree(node->l)` call (langc.e:3662). Frame size 112 bytes. The saved-r31
chain is intact (saved r31 at r31+8 = caller r31 = r31+112 each frame), so the
recursion is genuine, not stack corruption.

Every frame has node=0x123e79bf and ofil=0x123e8820. These are NOT literal-pool
addresses and r29 was NOT clobbered (abicheck: no violation; the fresh guest
core shows r29=0x123f0c40, a valid enode). 0x123e79bf/0x123e8820 are heap
addresses (above `_end` = 0x123e1200) — they are the old r8/r7 register values
that a variadic `fprintf` spilled into the caller's Parameter Save Area, landing
on pretree's own node/ofil spill slots. So `node` became the stale r8 value
0x123e79be (one word off the 0x...bf seen here because the slot dump reads the
adjacent doubleword), and pretree recursed on that garbage pointer forever.
node->l = *(0x123e79bf) reads heap garbage, never terminating.

The outermost recursive pretree is called from expressi (0x10ee0000) at
0x10ee0334: `pretree(node, stdout)` where the promoted local `node` lives in
r29. r29 stays a valid enode throughout (expressi's prologue saves/restores it);
the corruption is in pretree's OWN frame, not in r29 or in the argument.

### Root cause (CONFIRMED)
`callpad()` in langc.e returned 32 for ppc64 — enough for the ELFv2 link-register
slot at [bl_sp+16, bl_sp+24), but NOT enough for a variadic callee's Parameter
Save Area. Under ELFv2 a variadic callee (fprintf, printf, ...) may spill r3-r10
into the caller's Parameter Save Area at [bl_sp+32, bl_sp+96): a 32-byte header
plus at least 8 doublewords ("Parameter Save Area ... shall be at least 8
doublewords", ELFv2-ABI). pretree's `fprintf(ofil, fmt)` call reserved only
32 + 2*16 = 64 bytes, so fprintf's spills of r7/r8/r9 at 64(r1)..95(r1) landed
on pretree's own ofil / node / saved-r29 slots. `node` became the stale r8 value
and pretree recursed on it forever — the 74,797 identical frames. The earlier
"r29 clobbered" and "literal-pool pointer" hypotheses were both wrong; the
r29/r30 save fix in codegen.e is correct and stays (the ABI requires it), but it
was never the cause. x86 stage-0 is unaffected: SysV x86-64 varargs do not use a
caller-provided save area.

### Proof
1. abicheck.py over expressi: "no violation in 4 checked returns from calls
   inside expressi" — no callee clobbers r1 or r14-r31; r29 reaches pretree
   unchanged. SIGSEGV still in __vfprintf_internal.
2. Fresh guest core (ulimit -c unlimited): pc=__vfprintf_internal+32,
   r29=0x123f0c40 (valid enode), bt `__vfprintf_internal <- fprintf <- pretree`.
3. Breakpoints on pretree's fprintf call (0x10b100a0) and return (0x10b100a4),
   BEFORE the fix:
       BEFORE: node slot=0x123f0c40  ofil slot=0x123c02f0  r29save=0x123f0c40
               r7=0x123e8820  r8=0x123e79be  r9=0
       AFTER:  node slot=0x123e79be  ofil slot=0x123e8820  r29save=0
   The slots are overwritten by exactly the old r7/r8/r9 values.

### Fix (run-verified)
`callpad()` returns 96 for ppc64 (32-byte header + 8-doubleword Parameter Save
Area), so nothing live sits in [bl_sp, bl_sp+96) at any call. 96 is a multiple
of 16, so sp stays aligned; the existing single `Zsp=modstk(savezsp)` after the
call still releases the dip and the pushed args, so bookkeeping stays symmetric.
After rebuild, the same breakpoints show AFTER == BEFORE (slots survive fprintf),
`qemu-ppc64le-static ./langc1 -march=ppc64le < s2/langc.pp` exits 0 with full
output (0 errors, 317 functions), and `./fixpoint.sh ppc64le` reaches the
fixpoint (stage-2 == stage-3 byte-for-byte).

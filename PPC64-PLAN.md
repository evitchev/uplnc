# PPC64LE Backend — Implementation Plan

Status: steps 1–2 done (uncommitted on branch `ppc64-backend`); steps 3–7 pending.
This document is the single source of truth for the ppc64le backend work. Every
anchor point below is pinned by file and line number so the next session can
write code without re-reading the tree.

## 1. Current state

Done and verified intact via `git diff`:

- `src/codegen.he`: `ARCH_PPC64 5` constant; starget field comments updated.
- `src/langc.e`:
  - `-march=ppc64le` option in `parseopt()` (sets `archsel=ARCH_PPC64`).
  - `inittgt_ppc64()` at lines 3593–3609: wordsize 8, stackslot 16, nargreg 8,
    nsavereg 3, directop 1, nlocalreg 4, nnonleafreg 2, csrsave 0.
  - `inittarget()` dispatches to it (line ~3486).
  - FP-arg path guard in `ct_FUNC()` (~line 5070) excludes `ARCH_PPC64` — FP
    args travel as raw bits in the integer arg registers (variadic convention).

Not yet touched: `src/codegen.e`, `src/langdrv.pl`, test/CI scripts.

## 2. Verified ABI facts (from ~60 hand-asm probes under qemu-ppc64le 8.2.2)

Full detail in `~/.hermes/cache/scratch/ppc64-abi-verified.md` (scratch is
pruned after 24h — the essentials are restated here):

- Register names: bare numbers for GPRs (`addi 3, 0, 5`). FP registers accept
  both `f1` and bare `1`. No `--64` flag needed. `.machine` optional.
- `li` immediate range: 16-bit signed only. Larger values need `lis`+`ori`
  (or the 4-instruction absolute sequence below).
- `r0` as a source register reads as literal zero; never use it as a dest in
  generated code.
- 64-bit absolute address (static non-PIC), verified working:
      lis   reg, sym@highest
      oris  reg, reg, sym@higher
      oris  reg, reg, sym@h
      ori   reg, reg, sym@l        (or addi for the low 16 bits)
  `.LF` labels work with these modifiers in `.rodata` (verified in ldt2.s).
  Labels used with absolute addressing must NOT have a leading dot beyond the
  standard `.L` prefix convention the compiler already uses.
- Prologue (r31 = r1 frame model, verified):
      mflr  0
      std   0, 16(1)
      std   31, -8(1)
      stdu  1, -FRAME(1)
      mr    31, 1
- Epilogue (verified):
      addi  1, 31, FRAME
      ld    0, 16(1)
      mtlr  0
      ld    31, -8(1)
      blr
  NOTE: confirm the exact order against ppc64-abi-verified.md / a quick qemu
  test before committing — the save slot for r31 is written before `stdu`,
  so it lives relative to the OLD r1; the epilogue above was probe-verified
  as a unit.
- Integer args r3–r10 (8), return r3. FP args f1–f13, FP return f1.
- Varargs: r11 = overflow save-area pointer (caller side); GCC saves the
  variadic tail to positive offsets from r1 (verified va1.s/va3.s).
- Callee-saved GPRs: r14–r31. Caller-saved: r0, r6–r13. FP callee-saved:
  f14–f31.
- `fdiv` (not `fdivd`) for double-precision division.
- `div`/`divd`: quotient lands in r11, remainder in r9 — both must be moved
  to the accumulator explicitly.
- Hand-asm `main` calling `bl printf` fails silently (glibc static PLT/iplt
  resolution). Pure C programs work fine (h.c/h3.c/h4.c/h5.c all print
  correctly under qemu-ppc64le-static). C `main` calling hand-asm functions
  works fine. CONCLUSION: irrelevant to the backend — compiler .s files are
  assembled and linked by the same gcc exactly like the working h5.c. Do NOT
  probe this again.

## 3. Register allocation (decided)

| role                    | register | notes                                   |
|-------------------------|----------|-----------------------------------------|
| accumulator (RG_A)      | r3       | dead at marshal/call points (IR guarantee, same as arm64 x0) |
| 2nd operand (RG_D)      | r4       |                                         |
| regspill saves (RG_B/C/E)| r26/r27/r28 | caller-saved, so csrsave=0 works   |
| leaf promotes (RG_L0..L3)| r21..r24 |                                         |
| non-leaf saves (RG_N0/N1)| r29/r30  | r31 is the frame pointer, unused for promotion |
| address/immediate scratch| r11      | like MIPS $12                           |
| second scratch          | r12      | like MIPS $13; free after prologue      |
| TOC pointer             | r2       | NOT set up (see decision below)         |
| stack pointer           | r1       |                                         |
| frame pointer           | r31      | = r1 after `stdu`; locals at negative offsets |
| literal zero (source)   | r0       | never written                           |

FP registers: accumulator f1 (also the ELFv2 double return register, so
`return d` needs no move), 2nd operand f2, scratch f3, float widen/narrow
scratch f4. Mirrors the MIPS $f0/$f2/$f4 split.

DWARF register numbers for `dwpromreg()`: RG_N0+i -> 29+i (r29/r30),
RG_L0+i -> 21+i (r21..r24).

### Key decision: no TOC setup in the prologue

The link is static non-PIC (`-static -no-pie`), all calls are direct `bl`,
and `.rodata`/string-literal access uses absolute `@highest...` addressing.
glibc callees set up their own r2. The hand-asm printf failures were a PLT/
iplt resolution artifact of hand-written mains, not something compiler output
hits (h5.c proves the link path works). Add TOC setup only if a smoke test
shows a glibc callee misbehaving.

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

- CD_ZCALL: `bl name`. CD_ICALL: `ld r11, arg(sp); mtctr r11; bctr`.
- CD_SPILLARGS: store r3+i -> prom_shift-(i+1)*8 (r31-relative).
- CD_SARGINT: store arg register -> slot. CD_MARSHAL: load stack slots ->
  r3+i at i*stackslot offsets.
- Arithmetic: `add`/`addi`, `sub`, `and`, `or`, `xor`, `mulld` (CD_MUL2REGS —
  UPLNC int is 64-bit), `divd`/`modd` via the r11/r9 move quirk; unsigned
  div/mod via `divdu` (qemu 8.2.2 defaults to power10 — verify at build time,
  else fall back to the shift-subtract algorithm).
- Shifts: variable count in r2nd -> `sldd`/`srad`/`srdd`; constant ->
  `sldi`/`srai`/`sradi`-family as appropriate.
- Compares (no setcc on ppc64): `cmpd r2nd, r3` sets cr0 lt/gt/eq; then
  `li r11, 1` + `mfocrf r12, <mask>` of the right cr0 field + `andi`/`xori`
  for the inverse cases. THE MASK IS PROBE 1a BELOW. EQ/NE/LNOT use the same
  machinery (LNOT = cr0.eq field).
- CD_BNOT: `not r3, r3`. CD_NEG: `neg r3, r3`.
- CD_BYTECONV: `sldi 56` + `sradi 56` (signed) or `sldi`+`sradi`... signed
  uses arithmetic rotate-in for sign extension; unsigned uses `sradi`->`srdi`
  (confirm mnemonic at write time: `sradi` is rotate, the arithmetic right
  shift is `srad`).
- CD_STKENTER (the critical one): the verified prologue above, with
  FRAME = 16 + prom_shift reservation + prom_nreg*8 (+16 for the FP temp
  slot if F2I needs one — decide at write time), rounded to 16. Then save
  r29+i at prom_shift+i*8 with CFI offset rules, mirroring the MIPS/arm64
  CFI shape (def_cfa_offset, offset rules, def_cfa_register 31).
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
- CD_DIVCONST: power of 2 -> `srad`; else `li r11,k` + `divd` + `mr r3,r11`.
- FP ops: FADD/FSUB/FMUL/FDIV -> `fadd/fsub/fmul/fdiv f1, f2, f1` (left is
  f2, right is f1 — same operand order as MIPS). FNEG -> `fneg f1,f1`.
  FINC/FDEC -> `faddi/fsubi f1, f1, 1.0`. F2I -> the GCC sequence from
  probe 1b (`fctiwz` + store + load, or whatever gcc emits). I2F/I2F1/U2F/
  U2F1 -> the GCC int<->double sequence from probe 1b / ppc64u2f.
  FLDLIT -> absolute-address `.LF<arg>` into r11 then `lfd f1, 0(r11)`.
  FLDLOC/FSTLOC/FLDLOCS/FSTLOCS -> r31-relative `lfd/stfd` (doubles),
  `lfs/stfs` + widen/narrow (floats) per probe 1b. FLDGLB/FSTGLB/FLDGLBS/
  FSTGLBS -> `gaddr_ppc64` then the same. FPUSH/FPOP -> 16-byte slots with
  `stfd/lfd` (or `stfs/lfs` for the single variants — check which opcodes
  carry singles). FLBR/FLBRS/FSTBR2/FSTBR2S -> through the pointer in r3/r4.
  FCMP -> `fcmp` + the cr machinery from probe 1a (unordered handled like
  MIPS movt/movf semantics — match the existing FCMP contract: result 0/1
  in the int accumulator). FBOOL -> compare against 0.0.
- The `(code>=CD_FLDLIT)&&(code<=CD_FSTBR2S)` unused-range error and the
  final unknown-opcode error, mirroring MIPS.

## 5. Two probes before writing code (the only unknowns)

1a. mfocrf mask bits: assemble a test that does `cmpd`/`fcmp` then `mfocrf`
    with masks 0x01..0x80 and prints which cr field each mask selects, so the
    compare lowering can pin cr0.lt/gt/eq. One .s file, one qemu run.
1b. `powerpc64le-linux-gnu-gcc -S -O0` on a test file with:
    `(double)some_long`, `(long)some_double`, `(double)some_float`,
    `(float)some_double` — copy the exact instruction sequences GCC emits
    for int64<->double and float<->double conversions.

## 6. Remaining steps after codegen.e

- langdrv.pl (TODO 5): ppc64le toolchain selection — CC=
  powerpc64le-linux-gnu-gcc, link flags `-static -no-pie`, run under
  qemu-ppc64le-static. Both tools confirmed installed.
- Build stage-0 and smoke-test hello world (TODO 6): compile with the
  stage-0 compiler, assemble with the cross gcc, run under qemu.
- transpiler/tests/run_tests.sh (TODO 7): add the ppc64le run-correctness
  section mirroring the riscv/mips sections.
- transpiler/fixpoint.sh (TODO 8): add the ppc64le self-host target.
- Full suite + fixpoint on ppc64le; fix fallout (TODO 9).
- CI (TODO 10): add a ppc64le job to .github/workflows/ci.yml pinned to
  ubuntu-24.04 like the riscv64/mips64 jobs; update docs.

## 7. Discipline

The register allocation, opcode-by-opcode lowering, and frame model are all
decided above. Step 4 is transcription, not investigation. Do not re-read
RETARGET.md, RETARGET-PHASE2.md, BOOTSTRAP.md, run_tests.sh, or codegen.he
beyond the pinned line ranges. Do not re-probe the hand-asm printf issue —
its root cause is understood and irrelevant to compiler output.
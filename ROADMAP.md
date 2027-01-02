# UPLNC roadmap

Where the project is and where it could go — from a bootstrapped historical
compiler toward a language usable for real projects. This is a direction
document, not a commitment; items are roughly ordered but independent where
noted.

Status legend: ✅ done · 🟡 in progress · ⏳ planned · 💭 idea

Deep dives: bootstrap → [`BOOTSTRAP.md`](BOOTSTRAP.md); the planned IDE →
[`IDE.md`](IDE.md); multi-target / multi-host
→ [`RETARGET.md`](RETARGET.md).

---

## M0 — Bootstrap & reproducibility ✅

The compiler is recovered, builds, and is provably self-hosting.

- ✅ Extract the original sources from the arXiv paper (`src/`)
- ✅ `uplnc2c` UPLNC→C transpiler (stage-0 seed)
- ✅ `langc` self-compiles all its own units (0 errors)
- ✅ Self-host **fixpoint** verified (stage-2 ≡ stage-3 assembly), gated in CI
- ✅ Return-type inference (runs correctly on 64-bit hosts)

## M1 — Host portability ✅

Run the compiler on non-x86 CPUs. Cheap, thanks to the portable C seed.

- ✅ `-fsigned-char` in the build (match i386 `char` semantics everywhere)
- ✅ CI job building + testing on **arm64** — the `test-arm64` job runs on a
  native `ubuntu-24.04-arm` runner: builds stage-0 on arm64, runs the suite, and
  the native `fixpoint.sh arm64` (confirmed, not assumed)
- ✅ Verified on **riscv64** — the `fixpoint-riscv64` CI job cross-builds and runs
  the compiler under QEMU (the item's "native runner or QEMU" — QEMU)
- ✅ Host assumptions audited — LP64-vs-ILP32 is proven host-independent by the
  WORDSIZE split + the cross-compile CI job (x86_64 host emits i386), and the
  code's endianness assumptions were shaken out by the big-endian mips64 *target*
  (it surfaced and fixed the char-param spill + data-alignment bugs)
- 💭 Big-endian *host* support (s390x) — only if anyone needs it; distinct from
  the big-endian mips64 *target* above (this is running langc *on* a BE host)

## M2 — Retargetable backend (the seam) ✅

Make output target a pluggable choice instead of hard-wired i386. See
[`RETARGET.md`](RETARGET.md) Part A. *(Merged to `main`; the seam has since
carried five more backends — arm64/riscv64/mips64/ppc64le in M3, plus FP in
M4.)*

- ✅ Phase 0: i386 coupling audit ([`RETARGET-AUDIT.md`](RETARGET-AUDIT.md))
- ✅ Invariance oracle: `transpiler/invariance.sh` (diff emitted `.s`; no `-m32`)
- ✅ Phase 1: **target descriptor + backend seam** (data), i386-only, every step
  proven byte-identical — label prefix, symbol prefix, assembler directives,
  target word size all routed through `struct starget`
- ✅ `WORDSIZE` split: target sizing reads `target.wordsize`; host sizing uses
  the host `sizeof` — they never cross, so no separate `HOST_WORDSIZE` is needed.
  Proven host-independent in CI (the *cross-compile* job): a native x86_64 langc
  (8-byte host word) cross-emits i386 (4-byte target word) that self-hosts, and
  its i386 output is byte-identical to the i386-host compiler's (stage-1 ==
  stage-2)
- ✅ Phase 2: backend interface + x86_64 — design: [`RETARGET-PHASE2.md`](RETARGET-PHASE2.md)
  - ✅ 2a: arch-id dispatch; `cd_write` split into `cd_write_i386` + x86_64 stub
    (descriptor moved to `codegen.he`; byte-identical i386 output)
  - ✅ 2b: x86_64 backend
    - ✅ `-march=x86_64` flag; `inittarget_x86_64` (wordsize 8); per-arch `regnames`
    - ✅ `cd_write_x86_64` straight-line opcodes — arithmetic, compares,
      loads/stores, loops, pointers, arrays, structs run **natively (no -m32)**
    - ✅ 2b-iii: **uniform System V calling convention** (Path A) — *every* call
      (UPLNC and libc alike) follows the platform ABI: caller marshals args to
      `rdi…r9` with 16-byte stack alignment (computed from `Zsp`) + `%al=0`;
      callee spills the arg registers to negative param slots. Functions,
      recursion, methods, and **libc** (`printf`/`putchar`/`strlen`) all run
      natively. Args 1-6 in registers, 7+ on the stack (mixed param frame).
      Output is non-PIC → link `-no-pie`.
    - 18 golden programs in `transpiler/tests/progs/`
  - ✅ 2c: **native x86_64 self-host fixpoint** — `langc -march=x86_64` compiles
    its own source to native x86_64 (`gcc -no-pie`, **no -m32**); stage-2 ≡
    stage-3, byte-identical (even stage-1 ≡ stage-2). `fixpoint.sh x86_64`; CI
    gate. One x86_64-specific subtlety fixed: sign-extend `%eax`→`%rax` after
    `getchar`/`fgetc` only (their `int` result is compared), never after
    pointer-returning calls.
- ✅ `-march=` target selection flag
- ✅ **The compiler self-hosts on both i386 (`-m32`) and x86_64 (native).**

## M3 — Real targets ✅

- ✅ **x86_64** backend (SysV ABI; 16-byte alignment; varargs `%al`) —
  self-hosts natively, removing the `-m32` dependency.
- ✅ **ARM64** (AArch64) backend — `cd_write_arm64`: `x0` accumulator, `x1` 2nd
  operand, `x9` scratch, `x29`/`x30`/`sp` frame; load/store architecture
  (`ldr`/`str`, `cmp`+`cset`, `adrp`+`add :lo12:` for globals), AAPCS64 calls
  (`bl`/`ret`, args `x0–x5`). The operand stack pushes **16-byte slots** so `sp`
  stays 16-aligned (a new `target.stackslot`, ==wordsize elsewhere). Developed as
  a cross-compiler (validated under qemu-user; native on arm64 CI). Integer/
  pointer only — **FP errors cleanly for now**. **Self-host fixpoint reached**
  (stage-2 ≡ stage-3), so UPLNC now self-hosts on three ISAs (i386, x86_64, arm64)
- ✅ ARM64 **floating point** — `d0` FP accumulator, `d1` 2nd operand;
  `fadd`/`fsub`/`fmul`/`fdiv`, `fcvtzs`/`scvtf` conversions, `ldr`/`str d0` (and
  `s0`+`fcvt` for the 4-byte `float`), AAPCS64 FP calling convention (args in
  `d0–d7`, return in `d0`, **no vector-count register** unlike x86_64's `%al`).
  All 30 FP golden progs run on arm64 (full parity); the fixpoint is unaffected
  (the compiler uses no FP). FP doubles push 16-byte slots like integers
- ✅ **RISC-V (RV64)** backend — `cd_write_riscv`: `a0` accumulator, `a1` 2nd
  operand, `t0`/`t1` scratch, `s0`/`sp`/`ra` frame. **No condition flags** →
  comparisons synthesise 0/1 with `slt`/`sltu`/`seqz`/`snez`/`xori`, and
  `beqz`/`bnez` for test-and-branch; `li` assembles any immediate (so loadimm
  needs no chunking); `div`/`rem` native; globals via `la`; `call`/`ret`. Reuses
  the x86_64 calling convention (`stackslot=8`, 8-byte pushes — RISC-V doesn't
  fault on a misaligned `sp` like AArch64, so the pad-to-16-at-calls logic
  suffices). Integer/pointer only — **FP errors cleanly for now**. **Self-host
  fixpoint reached**: UPLNC now self-hosts on four ISAs (i386, x86_64, arm64,
  riscv64). Validated under qemu-user; CI cross-builds + runs it under qemu
- ✅ Per-target **fixpoint in CI** — x86_64 native, i386 `-m32`, arm64 native,
  riscv64 + mips64 + ppc64le under qemu
- ✅ RISC-V **floating point** (D extension) — `fa0` accumulator, `fa1` 2nd
  operand; `fadd.d`/`fsub.d`/`fmul.d`/`fdiv.d`, `fcvt.l.d`(rtz)/`fcvt.d.l`
  conversions, `fld`/`fsd` (and `flw`+`fcvt.d.s` for the 4-byte `float`). The
  twist: RISC-V passes **variadic FP args in *integer* registers** (what
  `printf` reads), and UPLNC can't see variadic-ness at the call site, so it
  passes *all* FP args as raw bits in `a0–a7` — which means they reuse the
  integer marshaling and the double return stays in `fa0`. This also needed the
  arg-register count to become a target field (`nargreg`: 6 elsewhere, **8** on
  riscv, since FP+int share the registers). All 30 FP progs run on riscv64 (full
  parity); all four fixpoints byte-identical
- ✅ **MIPS64 (N64)** backend — `cd_write_mips`: `$2` accumulator, `$3` 2nd
  operand, `$12`/`$13` scratch, `$fp`/`$sp`/`$ra` frame; **big-endian**, the
  first non-little-endian target (so it also guards endianness assumptions).
  LP64 with `d`-prefixed 64-bit ops (`daddu`/`dsubu`/`dmul`/`ddiv`/`drem`,
  `dsllv`/`dsrav`/`dsrlv`); **no condition flags** → `slt`/`sltu`/`sltiu`/`xori`
  synthesise 0/1 and `beqz`/`bnez` branch; globals via `dla` (full 64-bit
  absolute, non-PIC) and `ld`/`sd`/`lb`/`sb`. Three MIPS-isms, each found by a
  crash the smaller targets never hit: (1) calls go **through `$t9`** (`dla
  $25,f; jalr $25`) because glibc's PIC functions recompute `$gp` from `$t9` — a
  plain `jal` leaves it garbage and e.g. `malloc` then crashes; (2) linking is
  non-PIC with **`-G 0`** (`-mno-abicalls -fno-pic -G 0`) — without `-G 0` gas
  routes small globals through a 16-bit `$gp` window we never set up, which the
  big compiler's globals overflow on a newer linker; (3) **strict alignment** —
  MIPS faults (`SIGBUS`) on an unaligned `ld`/`sd`, but the data layout used the
  i386 4-byte rounding, so 8-byte fields/locals/globals landed 4-aligned. A
  `target.strictalign` flag lays all data out at word alignment on mips (the
  little-endian targets tolerate the misalignment and stay byte-identical). The
  big-endian char-param spill also needed a `target.bigendian` offset shift.
  Reuses the riscv-style calling convention (`stackslot=8`,
  `nargreg=8` for `$a0–$a7`). **Self-host fixpoint reached**: UPLNC now
  self-hosts on five ISAs (i386, x86_64, arm64, riscv64, mips64), and the
  big-endian one is byte-clean too. The growing per-backend mnemonic set also
  pushed `codegen.e` past the 8 KB string-literal pool, so `STSIZE` grew to 16 KB
- ✅ MIPS64 **floating point** (hard-float, N64) — `$f0` accumulator (also the
  double return reg), `$f2` 2nd operand, `$f4` widen/narrow scratch;
  `add.d`/`sub.d`/`mul.d`/`div.d`, `trunc.l.d`+`dmfc1` (double→int),
  `dmtc1`+`cvt.d.l` (int→double), `cvt.d.s`/`cvt.s.d` for the 4-byte `float`,
  `ldc1`/`sdc1` (and `lwc1`/`swc1` + convert). Like riscv, N64 passes variadic
  FP args in *integer* registers, so MIPS reuses the integer marshaling (all FP
  args as bits in `$a0–$a7`); the double return stays in `$f0`. The `.double`
  literal pool gets word-aligned on the strict target so `ldc1` doesn't fault.
  All 30 FP golden progs run on mips64 — full FP parity across all five ISAs,
  validated under a strict (CI-matching qemu 8.2) emulator
- ✅ **Globals aligned on every target** (2026-12). The targets that tolerate
  misalignment had kept i386's 4-byte `.comm` alignment, as described in the
  mips64 entry above.
  - *What was misaligned:* every uninitialized 8-byte global on x86_64, arm64
    and riscv64 (`.comm name,8,4`), and every double and long long on i386.
  - *Why it mattered:* riscv hardware may trap to emulate a misaligned load.
    LeakSanitizer looks for pointers only at aligned addresses, so in the IDE
    it reported every heap block a global pointed to as leaked.
  - *The fix:* a `.comm` now asks for the word size, and for 8 for a 64-bit
    scalar or an array of them (`commalign`). A char still asks for 1.
  - *What changed:* only `.comm` lines. That is 264 globals in the tree on
    each 64-bit target, 4 on i386, and none on mips64.
  - *Test:* the new `global_align` golden test, built by the old compiler,
    fails on all four targets that changed.

- ✅ **Struct fields naturally aligned on every target** (2027-01). `dostruct`
  laid each field out in 4-byte steps off mips, so a pointer after a char
  member sat at offset 4 on x86_64. Fields now sit on their own type's
  boundary via `typealign()` — char 1, float 4, int/pointer the word, double
  and long long 8 (on i386 too), a nested struct its largest field's — and a
  struct's size is rounded up to that largest alignment. Local slots use the
  same alignment (only i386's 4-byte `slotup` could otherwise put a double
  or struct local 4-off), and `commalign()` now delegates to `typealign()`,
  so an uninitialized struct global asks for its struct's alignment.
  - *What changed:* only struct offsets/sizes and the `.comm` alignment of
    float and struct globals. 30 of 1584 corpus configurations (132 programs
    x 6 targets x with/without `-g`) differ, and every differing line carries
    a changed offset or size.
  - *Test:* the new `struct_align` golden test, built by the old compiler,
    fails on every runnable target.
  - **Follow-up (same day, from an external review):** three defects in the
    first version. `ct_structasgn` and `copystructp` still copied word by
    word, so a struct field at an odd offset faulted on strict-alignment
    mips64: `ct_structasgn` now word-copies only when both operands are
    word-aligned at that offset (`idalign`), and `copystructp` copies byte
    by byte since the callee cannot know its sret pointer's alignment.
    Local allocation rounded the size, not the resulting offset, so a double
    after a 2-byte struct still landed 4-off on i386: `allocslot` now picks
    the slot so `Zsp-k` is a multiple of the type's alignment, computed per
    declarator name. And `struct S{S value;};` recursed forever in
    `typealign`: `dostruct` now rejects by-value self-containment (pointer
    self-reference stays legal).
  - *Tests:* `local_align`, `packed_copy`, `packed_return` (golden, 42 on
    every runnable target) and a `[4b]` rejection check for self-containing
    structs. The i386 alignment and mips64 byte-copy fixes are verified by
    assembly inspection -- this host has no 32-bit libc and its qemu-mips64
    (4.2.1) masks unaligned faults.
- ✅ **Functions 16-byte aligned on arm64 and riscv64, not 64 KiB** (2026-12).
  The shared ELF setup aligned every function, and every initialized global,
  with `.align 16`. x86's GAS counts that in bytes, but on arm64 and riscv
  (as on ppc) `.align n` means 2^n. Each function was therefore padded to a
  64 KiB boundary. `target.dir_align` is now `.balign 16`, which counts bytes
  on every GAS target; mips64 keeps its own `.align 3`.
  - *Size:* the compiler's own binary shrinks from 36.2 MB to 0.93 MB on
    arm64, and from 36.1 MB to 0.75 MB on riscv64.
  - *x86:* the i386 and x86_64 objects of every tracked unit are
    byte-identical.
- ✅ **PPC64LE (POWER8+, ELFv2)** backend — `cd_write_ppc64`: `r3` accumulator,
  `r4` 2nd operand, `r11`/`r12` scratch, `r31`/`sp` frame, per-function TOC in
  `r2` (`.LCF<n>` anchor + `addis`/`addi` with `@ha`/`@l`). **Little-endian**
  LP64 (`wordsize` 8). **No condition flags** → `cmpd`/`cmpld` + `isel` builds
  0/1 results (r11/r12 preloaded), `cmpdi` + `beq`/`bne` for test-and-branch.
  The operand stack pushes **16-byte slots** so `sp` stays 16-aligned at every
  call boundary (an ELFv2 requirement, like arm64). Arguments in `r3`–`r10`
  (`nargreg=8`); FP args travel as raw bits in these integer registers — the
  variadic convention, what `printf` reads — exactly like riscv/mips, so no FP
  calling convention of their own was needed and every FP golden prog runs
  (full parity). Direct calls are `bl` + a linker
  `nop` (the TOC-restore slot IFUNC PLT stubs need — glibc's `strncpy` et al.
  clobber `r2` even in a static link); indirect calls go `mtctr`/`bctrl` (`bctr`
  does not set LR). Two ELFv2-isms, each found by a crash the smaller targets
  never hit: (1) a call site must reserve a **96-byte** parameter save area — a
  variadic callee (`fprintf`) spills `r7`–`r10` into the *caller's* frame at
  `32(r1)..95(r1)`, and a 32-byte pad let those spills clobber the caller's
  saved `r29`/`r30` and locals (`callpad()` now returns 96 for ppc64; the new
  `CD_CALLPAD` opcode — lowers like `CD_MODSTK` but peephole rule C never
  merges it — only keeps the pads from being coalesced away); (2) `r29`/`r30`
  are callee-saved under ELFv2, where the other targets treat them as
  promotion-only, so non-leaf prologues save/restore them. A third guard is
  redundant but kept: an `extsw` after `getchar`/`getc`/`fgetc` — the ABI's
  "Return Values" section already requires the callee to sign-extend an `int`
  return in `r3` ("sign extended or zero extended to 64 bits where necessary"),
  and glibc's `getchar` complies (`extsw r3,r29` before every `blr`). Wide
  literals load from a `.quad` pool (gas `li` takes only a 16-bit immediate);
  leaf promotion uses the dead arg regs `r5`–`r7`, non-leaf `r29`/`r30`, and
  the regspill saves `r8`–`r10`. **Self-host fixpoint reached**
  (`fixpoint.sh ppc64le`, stage-2 ≡ stage-3 byte-for-byte on all five units,
  under qemu-user; CI `fixpoint-ppc64le` job): UPLNC now self-hosts on **six**
  ISAs (i386, x86_64, arm64, riscv64, mips64, ppc64le). All 129 corpus progs
  run on ppc64le (`[10b]`: 134 ok / 0 fail), the five bench kernels are
  checksum-gated, and the full suite is 1056/0. Plan + progress:
  [`PPC64-PLAN.md`](PPC64-PLAN.md)
- 💭 More targets (s390x/big-endian-host, WASM) only if anyone needs them

## M4 — Floating-point arithmetic ✅

Currently integer-only (`int`/`char`). FP is cross-cutting. Design + slice
breakdown: [`FLOAT.md`](FLOAT.md). **x86_64/SSE2 first, then i386 x87**;
the compiler stays integer-only so the self-host bootstrap is unaffected; float
literals are emitted as `.double <text>` so the assembler computes the IEEE bits
(no float math in the compiler).

- ✅ Design ([`FLOAT.md`](FLOAT.md)) — `%xmm0` FP accumulator, type-routed codegen,
  the slice plan
- ✅ Slice 1: `double` literals + `T_DOUBLE` + `double`→`int` at return
  (`return 42.0;`/`255.9`/`4.2e1` → exit 42/255/42). Literals lex to text and
  emit `.double`; load `movsd .LF<n>(%rip),%xmm0`; `cvttsd2si` at return.
  Both self-host fixpoints still hold; i386 emits a clean "float not supported"
- ✅ Slice 2: `var double:x;` locals (`movsd` load/store), `+ - * /` via the
  xmm push/pop pattern (`fpush`/`fpop`/`addsd`/`subsd`/`mulsd`/`divsd`). Both
  fixpoints hold; mixed int/double errors cleanly (that's slice 3)
- ✅ Slice 3: int↔double conversions / mixed arithmetic — `cvtsi2sd` promotes an
  int operand in mixed `+ - * /` (either side); assignment converts the RHS to
  the target type (`x=5` int→double, `i=1.5` double→int). Both fixpoints hold
- ✅ Slice 4: FP calling convention
  - ✅ 4a: **caller** passes double args in `%xmm0–7` (separate from the integer
    `%rdi–r9` sequence) with `%al` = #vector regs for varargs — enables
    `printf("%f", x)`. Caller counts FP args via `cttype` (a pure, total type
    oracle), 16-byte-aligns, pushes by type, marshals in source order
    (`CD_MARGINT`/`CD_MARGFP`). Both fixpoints byte-identical (the compiler's own
    double-free source is unaffected); 3 `fparg_*` golden tests
  - ✅ 4b: **callee** double params + double return — prologue spills register
    params by SysV class (`CD_SARGFP` from `%xmm`, `CD_SARGINT` from `%rdi…`),
    leaving the all-integer `CD_SPILLARGS` path byte-identical. New optional
    `func f(x:double):double` return-type annotation (default `int`) disambiguates
    a double return from a truncated-to-int literal; `cttype` learns a call's type
    so double-returning calls used as args route through `%xmm`. UPLNC functions
    now take *and* return doubles; 4 `fpparam*`/`fpret*` golden tests; both
    fixpoints byte-identical
- ✅ Slice 5: globals + 4-byte `float`. Global doubles already worked (slice-2
  global opcodes). New `float` (`T_FLOAT`) is a 4-byte *storage* type widened to
  double on load (`cvtss2sd`) and narrowed on store (`cvtsd2ss`+`movss`); since it
  decays to a double in registers, arithmetic/conversions/calls reuse the double
  paths (an `isfp()` helper covers the few spots). Scalar locals + globals only;
  float params/returns are rejected cleanly (single-precision ABI deferred).
  5 golden tests; both fixpoints byte-identical
- ✅ FP arrays + pointer deref (follow-up to slice 5): reading/writing a double or
  float through a pointer or array element now loads into `%xmm0`
  (`movsd`/`cvtss2sd`) and stores from it (`movsd`/`cvtsd2ss`+`movss`) — the
  `loadbyre`/`store` `L_SP` paths gained FP branches. Unlocks `[N]double`/`[N]float`
  arrays and `*double`/`*float`; 5 golden tests; fixpoints byte-identical
- ✅ Slice 6: i386 x87 — floating point on the 32-bit target via the x87 FPU
  stack. `st(0)` is the accumulator (loads push, stores pop; operands spill to
  the integer stack via `FPUSH`/`FPOP`). `faddp`/`fsubp`/`fmulp`/`fdivp` give
  `left OP right` (GAS reverses `fsub`/`fdiv` vs Intel — verified empirically);
  `double→int` is the control-word truncation dance, `float` is `flds`/`fstps`.
  `run_tests.sh` gained an i386 `-m32` run-correctness section (the i386 backend
  is now *run*, not just fixpoint-checked) — all FP progs match x86_64; both
  fixpoints byte-identical.
- ✅ i386 FP calling convention (follow-up to slice 6): doubles cross i386 cdecl
  calls — the caller pushes a `double` arg as 8 bytes on the stack (`fpush` pops
  `st(0)`), and doubles return in `st(0)` (the callee side already worked from
  slice 4b). Enables `printf("%f")` and double params/returns on i386; the seven
  `fparg_*`/`fpparam*`/`fpret*` progs now run on i386 too (127 tests pass). `float`
  params/returns and FP *method* args remain rejected cleanly. Both fixpoints
  byte-identical
- ✅ FP in boolean/relational/unary contexts (audit follow-up): M4 wired FP
  *values* (arithmetic, load/store, return, args) but every boolean/unary path
  still operated on the integer accumulator — a silent wrong result on all five
  backends. Now `< > <= >= == !=`, `if`/`while`/`for` and `?:` truthiness,
  `! && ||`, unary `-`, `++`/`--`, and the mixed-type `?:` result class all
  consult `isfp()`: new `CD_FCMP`/`FBOOL`/`FNEG`/`FINC`/`FDEC` (+ i386-only
  `FDUP` so the popping x87 store keeps the value) and an `fcompare()` mirror of
  `fparith()`. Non-FP paths are byte-identical, so all five fixpoints hold;
  `fp_cmp`/`fp_bool`/`fp_neg`/`fp_incdec`/`fp_ternary` golden tests
- ✅ NaN- and unsigned-complete (follow-up): FP is now IEEE- and sign-correct.
  Unordered comparisons match C — `!=` is true on NaN, the ordered compares are
  false, and a NaN is truthy — via `setp`/`setnp` masks (x86), a `vc` (ordered)
  mask on arm64 `<`/`<=`, and ordered mips predicates (`feq/flt/fle` on RISC-V
  were already NaN-safe). An unsigned value with the high bit set promotes to its
  large positive double, not signed −1: new `CD_U2F`/`U2F1` routed by `fpconv()`
  (`ucvtf` on arm64, `fcvt.d.lu` on RISC-V, the shift-and-double trick on x86_64,
  `fildll` of a zero-extended word on i386, the same trick on mips). Nested `?:`
  type propagation fixed in `cttype`. `fp_ternary_nested`/`fp_nan`/`fp_uint`
  golden tests on all five backends; fixpoints byte-identical
- ✅ x87 stack balance and `float` `++`/`--` (2026-11, found while adding
  compound assignment). On i386 every FP value takes one of the eight x87
  slots, but an FP `++`/`--` statement kept a copy nobody popped (eight in a
  loop overflowed the stack), a discarded FP value (a `double`-returning call
  statement, a comma's left side) was never popped, and an FP assignment used
  as a value (`x = (d = 1.5)`) had already been popped by its store.
  Expression statements and `for` clauses now go through `expdiscard`, which
  marks the expression `novalue`: an assignment-like node there keeps no copy
  (`fpkeep`), and any other FP result is popped (new i386-only `CD_FDROP`),
  while an assignment whose value is used keeps one (`FDUP`). On every
  backend, `++`/`--` on a `float` stored the double it had loaded (8 bytes
  into a 4-byte slot), and a `float` assignment's value kept the type `float`
  although it is held as a double, so `(f = 1.5) + 1.0` miscomputed; both now
  store at the declared width and type the value `double` (`fpdecay`). In the
  corpus only i386 FP `++`/`--` statements change (the copy and its
  correction go); every other unit is byte-identical on all five targets, and
  all five fixpoints reach. `fp_discard` golden test on all five backends
- ✅ 64-bit integers (`long long`) — done; see the dedicated section below

## M4B — 64-bit integers (`long long`) ✅

A guaranteed-64-bit integer type — `long long` / `unsigned long long`
(`T_LLONG`/`T_ULLONG`, both 8 bytes). On x86_64/arm64/riscv/mips `int` is already
64-bit (`target.wordsize`==8), so `long long` reuses the word codegen there; on
i386 (32-bit word) it is a genuine 64-bit type built from `%edx:%eax` register
pairs. Every 64-bit-specific i386 path is gated behind
`ll32(t)` = `target.arch==ARCH_I386 && is64(t)`, and the i386-only `CD_*64`
opcodes are lowered only in `cd_write_i386`, so the four 64-bit backends stay
byte-identical and all five self-host fixpoints reach at every step.

- ✅ Slice 1 — **the four 64-bit backends.** `T_LLONG`/`T_ULLONG` parsed by
  `gettypen` (`long long`, `unsigned long long`; `long`/`unsigned long` alias the
  word int/uint). `is64()`/`isunsigned()` thread through `issigned`, `uresult`
  (propagates 64-bit-ness and unsignedness), `gettsize`, and the word load/store
  gates. On the 64-bit targets `long long` behaves exactly like `int`; i386
  rejected cleanly at this stage. Bumping `F_TYPE` only shifts the compiler's own
  struct type-numbers in debug comments (machine code unchanged), so the fixpoints
  stay byte-identical. (PR #63)
- ✅ i386 slice 2a — **foundations.** 64-bit value in `%edx:%eax`; a binary op's
  left operand stays 8 bytes on the stack and is read with carry/borrow (no scarce
  second register pair). Load/store, load-immediate, add/sub/neg, all six compares
  (signed + unsigned, via `sub`/`sbb` + ZF-free `setcc`; `>`/`<=` swapped;
  `==`/`!=` branch-based), int↔ll conversion, and mixed-width (`ll op int`).
  Multiply/divide/shift still rejected cleanly. (PR #64)
- ✅ i386 slice 2b — **multiply.** Low 64 bits of `A*B` via three 32-bit
  multiplies (`a_lo*b_lo` full 64-bit + the cross terms folded into the high
  word); one `mull` routine serves both signed and unsigned. (PR #65)
- ✅ i386 slice 2c — **divide/modulo** via the libgcc helpers
  (`__divdi3`/`__udivdi3`/`__moddi3`/`__umoddi3`) — what gcc itself emits for i386
  (32-bit x86 has no 64-bit divide). The toolchain links libgcc and the compiler
  never divides 64-bit, so the fixpoints are unaffected; `llong.e` (`* / %`) now
  runs on i386 too. (PR #66)
- ✅ i386 slice 2d — **shifts.** `shld`/`shrd` for the cross-word bits, `testb
  $32` for the count≥32 case; `long long` gets arithmetic right-shift,
  `unsigned long long` logical. Completes every 64-bit *integer* op on i386. (PR #67)
- ✅ i386 slice 2e — **`long long`↔`double`** via x87 (`fildll`/`fistpll`, which
  load/store 64-bit integers directly), plus mixed `ll`/`double` arithmetic (a
  64-bit left operand is pushed 8 bytes and loaded with `fildll` from the stack;
  `wide64` excludes the FP case so mixed ops go through the x87 path). (PR #68)
- ✅ i386 slice 2f — **8-byte function args/returns.** A `long long` argument is
  pushed as 8 bytes across the cdecl boundary (the callee already laid out 8-byte
  param slots) and returned in `%edx:%eax`; a returned `long long` needs the
  `: long long` return annotation (same convention as `: double`). This makes
  `long long` fully first-class on i386, so the harness's i386 "not supported"
  skip is retired and every `long long` test runs on all five backends. (PR #69)
- ✅ i386 `unsigned long long` >= 2^63 → `double` — the last edge, now correct. A
  signed `fildll` reads such a value as `v - 2^64`, so `ull2f`/`ull2f1` add `2^64`
  back when the top bit is set (the exact double `0x43F0000000000000`, pushed as
  bytes so no data-section constant is needed; x87's 80-bit registers make the
  correction exact — no double rounding). i386 now matches the 64-bit backends'
  `u2f`, so `long long` ↔ `double` is fully correct on every backend.
  (`llong_u2f` golden test)
- ✅ i386 remaining edges (PR #72) — bitwise `| ^ &` (word-wise on the 8-byte
  stack operand), truthiness in every boolean context (`if`/`while`/`for`/`do`,
  `&& || !`, `?:` — `testjump64`/`lnot64` OR both halves, so a value with only
  the *high* word set is truthy), `++`/`--` with carry (`adcl`/`sbbl`),
  pointer/array indirection (`*p`, `p[i]` — `LBRW64` loads via `%ecx`; `STOW264`
  reads the pointer from the stack since `%edx` holds the value's high word), and
  return conversions via a unified `convto(dst,src)` helper (also used by
  assign/init/ternary). Extending the `cttype` oracle to propagate 64-bit-ness
  through binary/bitwise/shift/unary/ternary shapes also fixed a latent
  mixed-width stack bug (`int + (ll*ll)` pushed 4 bytes where the 64-bit op
  popped 8). Five golden tests (`llong_bitwise`/`bool`/`ternary`/`indirect`/`ret`);
  all five fixpoints byte-identical.
- ✅ **Wide (64-bit) integer literals** — `x = 10000000000;` used to silently
  truncate to 32 bits on *every* backend: the lexer accumulated into the
  compiler's own int, which is 32-bit in the stage-0 seed (C `int`) and on an
  i386 host. Following the float-literal precedent, a literal that does not fit
  a signed 32-bit int is now kept as *text* (`L_WNUM`, sharing the float pool)
  and the assembler computes the 64-bit value — so it works whatever the
  compiler's own host width: `movabsq $<text>` (x86_64), `ldr =<text>` (arm64),
  `li` (riscv), `dli` (mips), and on i386 a `.LF<i>: .quad <text>` pool entry
  loaded as two words into `%edx:%eax` (typed `long long`). Decimal and hex
  (`0x…`), negatives, and a "too large" diagnostic past 2^63-1 / 16 hex digits;
  8-digit high-bit hex (`0xffffffff`) is now 4294967295 on every target and
  stage — the old accumulate path made it -1 in a 32-bit build but positive in
  a self-hosted 64-bit build (a stage divergence, unified). Wide literals fold
  like floats (i.e. not at all), so the deferred `1<<33` fold-width note is now
  only about *folded expressions*, not literals. lpp1's macro pool grew
  3000→6000 (the compiler's own headers filled it). `llong_lit` golden test on
  all five backends; all five fixpoints byte-identical.

## M5 — Optimization 🟡

The codegen is a naive stack machine (push/pop around every operation). Biggest
wins first:

- 🟡 **Peephole** pass over `scode` (`peephole()` in `codegen.e`, run from
  `cg_print` before lowering, so it is target-neutral and both backends + both
  fixpoints benefit). Two rules so far:
  - **A/D — push/pop elision + load retarget.** A binary op whose right operand
    is a single accumulator-only load (`CD_LD*`/`CD_LEA`) doesn't need the stack.
    If the *left* operand (just before the `PUSH`) is also a pure load, retarget
    it straight into the 2nd register (set its `reg` field to `RG_D`, honoured by
    every backend via `regnames[reg]`) and drop the `PUSH`/`POP` outright —
    `load X ; PUSH ; load Y ; POP` → `load X→2nd ; load Y`. Otherwise keep the
    left operand with a `MOVAD` copy. The retarget folded **870** load+copy
    sequences (`MOVAD`s 1687 → 817) into single direct loads across the four
    backends' shared IR.
  - **B — dead-code elimination.** Code after an unconditional `RET`/`JUMP` is
    unreachable until the next label — dropped (e.g. the epilogue after a
    trailing `return`).
  - All four self-host fixpoints (x86_64, i386, arm64, riscv64) stay byte-for-byte
    self-reproducing — the optimizer changes output, so the fixpoint + the 235
    run-correctness tests are the gate. (A tried-and-dropped *modstk-coalescing*
    rule was reverted: arm64 rounds each `CD_MODSTK` up to 16 for `sp` alignment,
    so summing args then rounding ≠ rounding each — it broke arm64 self-hosting.)
- ✅ Further peepholes (measurement-driven, using the new `bench/` suite; on
  the benchmarks + `langc.e` corpus the x86_64 output had 779 adjacent
  sp-adjustment pairs, 62 same-slot store/load pairs, and 64 x86-only mov
  pairs before these landed):
  - ✅ **modstk coalescer, alignment-safe** — adjacent `CD_MODSTK` ops merge
    (and cancelling pairs vanish) only when the target's *physical* lowering
    is distributive over the pair: `modstkphys()` models arm64's
    round-magnitude-to-16 (`target.stackslot`), so `phys(a)+phys(b) ==
    phys(a+b)` is the exact safety condition — the earlier sum-then-round
    coalescer broke arm64 self-hosting precisely because that identity fails
    for non-16-multiples. Only the net sp change is observable between
    adjacent ops (nothing that emits code sits between; `.loc`/marker ops are
    hopped via `noemit()`, which also keeps `-g` output equality). Adjacent
    sp-pair sites: 779 → 55 on the corpus.
  - ✅ **store-load forwarding** (the practical face of redundant-`mov`
    elimination at the IR level) — `STLW off; LDLW off` keeps its value in
    the accumulator: an accumulator reload is dropped, a rule-A-retargeted
    reload becomes a register copy (`CD_MOVR`) instead of a memory read.
    Same-slot pairs: 62 → 14 (the rest are non-adjacent). The remaining mov
    pairs are an x86-lowering artifact (`SUB2REGS` leaves its result in both
    registers), not an IR redundancy — left for a per-backend pass if ever
    warranted.
  - Net effect: `langc.e` self-compile shrinks 40,551 → 39,590 x86_64
    instructions (−2.4%); every benchmark on every backend got smaller (e.g.
    `mandel` i386 251→242, arm64 211→202). All five fixpoints re-reached;
    706→711 tests green. `run_tests.sh` `[13]` also unit-tests the IR rewrites
    (including a deliberately unsafe arm64 `-8/-8` pair that must stay split)
    and pins the generated assembly shape for coalescing across debug markers
    and same-slot store/load forwarding, so silently disabling or over-applying
    either rule is a regression; the complete suite is now 716 tests.
- ✅ **Constant folding** in the expression tree (`foldtree()` in `langc.e`, run
  on each expression after parsing, before codegen — target-neutral, so all four
  backends emit less code). Collapses a constant *integer* subtree to one `L_NUM`
  literal: `+ - * / % & | ^ << >>`, the comparisons/`&& ||` (→ 0/1), and unary
  `- ~ !`. Never folds float literals (the compiler does no float math) or
  division/remainder by zero. Folds in the host's 64-bit int (exact for the
  64-bit targets; matches i386 for the small constants that occur). All four
  self-host fixpoints stay byte-for-byte; a `const_fold` golden test + 239
  run-correctness checks pass
- 🟡 Light **register allocation** — use the register file instead of spilling
  every temporary to the stack. `regspill()` in `codegen.e` is a target-neutral
  peephole (after the A/D rule): a binary op with a *complex* right operand
  normally spills its left operand to the **memory** operand stack (`PUSH`/`POP`)
  across the right's evaluation; instead it holds it in a free register. Built in
  slices:
  - ✅ **Spill to a register, not memory.** The `PUSH`/`POP` pair becomes a move
    into a free save register, restricted to **call-free spans**: the save
    registers are caller-saved on arm64/riscv/mips, so a `CD_ZCALL` in the span
    reverts that save to memory — and that same invariant means they never need
    prologue save/restore even where they are callee-saved (x86_64 `%rbx`).
  - ✅ **Per-backend save registers** (`target.nsavereg` = how many are free, a
    `savereg()` mapping picks the *i*-th by nesting depth), each chosen clear of
    that backend's scratch so a held save survives every op in its span — three
    deep: `%rbx`/`%r12`/`%r13` (x86_64), `%ebx`/`%esi`/`%edi` (i386 — *not*
    `%ecx`, which shifts/div clobber), `x2`/`x3`/`x4` (arm64), `t1`/`t2`/`t3`
    (riscv), `$14`/`$15`/`$24` (mips). Works on all **five** ISAs.
  - ✅ **Operate directly on the save register** (`target.directop` + an `r2nd()`
    helper in the op lowerings): the op reads its 2nd operand straight from the
    save register, so the spill→`RG_D` move is dropped — 562 of 612 register-held
    spills on x86_64/arm64 (the rest feed a pointer store and keep the move).
  - ✅ **Three-deep nesting.** Saves up to two levels deep stay in registers
    (the third register, `RG_E`); deeper spills still go to memory, but those are
    rare (only 16 depth-2 spills in the whole compiler, so a 4th register would
    add little).
  - ✅ **Promote locals to registers (leaf functions).** A non-address-taken
    word-size scalar local in a function that makes no call lives in a free
    caller-saved register for its whole lifetime instead of the frame — no
    save/restore needed (no call to clobber it, and the caller doesn't expect a
    caller-saved register preserved). The front-end marks candidates (`CD_LOCAL`);
    `promote_locals()` keeps the ones never address-taken (no `CD_LEA` at that
    offset) and rewrites their `CD_LDLW`/`CD_STLW` to register moves. Two regs
    (`RG_L0`/`RG_L1`): `%r10`/`%r11` (x86_64), `x11`/`x12` (arm64), `t4`/`t5`
    (riscv); i386/mips have none free (`nlocalreg=0`, a no-op there). −48 of the
    compiler's own frame loads/stores on x86_64.
    - ✅ **Widened to four leaf registers** (2026-07, bench-driven): `%r8`/`%r9`
      (x86_64), `x13`/`x14` (arm64), `t6`+`a7` (riscv) — and **mips64 gains its
      first leaf promotion** via `$8..$11`. The new registers are dead incoming
      argument registers, which is safe precisely in a leaf: it makes no calls,
      and parameters are only ever read from their entry-spill slots. Audited
      free of every op lowering and each backend's ICALL scratch. Measured:
      `matmul`'s frame references drop 41→31, eliminating all seven frame
      accesses from each hot k-loop iteration (~365 million fewer per binary
      execution at the benchmark's current settings); static size is
      unchanged (promotion converts memory operands to register operands 1:1);
      wall time on the x86_64 host is flat within a ±3% noise floor that was
      *calibrated by timing byte-identical binaries* (mandel/fib "measured"
      +3.2%/+2.1% with unchanged code — the honest bar every claimed win here
      must clear).
    - ✅ **Non-leaf N registers deliberately kept at two** after measuring: the
      3rd/4th callee-saved promotions (`x21`/`x22`, `s3`/`s4`, `$18`/`$19` are
      wired into the register file, `dwfnsave`, and the save machinery, but
      `nnonleafreg` stays 2) added +2 static save/restore instructions per
      barely-profitable promotion with no timing win above the noise floor —
      promotion's static effect is 1:1 conversion plus pure save/restore
      overhead, so only dynamic traffic can justify it, and nothing measurable
      did. Raising the count later is a one-line change per target.
    - ✅ **Parameter promotion (leaf, loop-gated)** (2026-07): a parameter with
      a use inside a *loop* is promoted like a local. Real loop-header labels
      are explicitly marked in the CD stream, so backward switch-dispatch
      branches do not qualify. `CD_PARAM` markers sit after the prologue's
      argument spills, and a promoted parameter's marker becomes its entry load
      (slot → register), which keeps the dead-argument-register reuse safe:
      every incoming value is in memory before any promotion register is
      written. Locals are assigned first so a parameter never displaces a hot
      loop local. Measurement drove every gate: static-count-only promotion
      regressed the self-compile ~+1% (short branchy leaves like `issigned`
      promoted straight-line uses whose spilled slots read back at
      store-forwarding speed — the entry load repaid nothing), so straight-line
      uses do not qualify; non-leaf parameters stay in memory entirely (the
      compiler's recursive tree-walkers exit early far more often than static
      counts suggest, and the save+load costs every call what the long path
      only sometimes repays). Result: a subtractive-gcd hot-param loop runs
      **−39%** on native x86_64; the self-compile executes −1.7% dynamic
      instructions (qemu-measured — native wall deltas for this binary pair
      sit inside the ±1.5–3% code-layout noise floor the bench work
      established); the six changed compiler functions are exactly its string
      workhorses (`strcp`/`strid`/`streq`/`strlen1`/`sleblen`/`numgt`).
      Promoted parameters keep exact body debug info: their formal-parameter
      DIEs carry the register location plus `DW_AT_start_scope` at the
      post-prologue load boundary (part-3 machinery, `promid`-keyed).
  - ✅ **Promote locals in non-leaf functions.** The same safety analysis now
    assigns up to two locals to free callee-saved registers: `%r14`/`%r15`
    (x86_64), `x19`/`x20` (arm64), `s1`/`s2` (riscv), and `$16`/`$17` (mips).
    The late pass reserves one ABI-aligned save area, shifts every negative
    frame-relative IR reference below it, and emits save/restore code around
    every return. i386 remains a no-op because regspill already occupies its
    available callee-saved registers. Recursive and address-taken-local tests
    run on all five targets, and assembly checks pin each promoted register
    class. **Profitability follow-up:** after dead-code elimination, the pass
    counts each candidate's surviving loads/stores and charges one entry save
    plus one restore per surviving return. It ranks candidates by that net
    benefit, independent of declaration order, and leaves break-even or losing
    locals in memory; the zero-save-cost leaf path is unchanged. On the current
    compiler's x86_64 self-output this cuts non-leaf preservation instructions
    from 1,143 to 725 while retaining 1,978 of 2,080 promoted accesses: net
    avoided frame-memory operations rise from 937 to 1,253, and output shrinks
    by 523 assembly lines (10,752 bytes).
  - Result so far: ~12% of operand-stack spills avoid memory, and both leaf and
    non-leaf scalar locals can avoid frame traffic; all five self-host fixpoints
    stay byte-identical.
- 💭 A cleaner optimizer IR (basic blocks; later SSA) if warranted

## M6 — Toward real-world usability ⏳

What turns a teaching compiler into something you'd build a project with:

- 🟡 **Diagnostics**: line-numbered errors ✅ — every langc error now reports
  `<file>:<line>:` (plus the offending line and a caret, which existed), correct
  **across `#include` boundaries**: lpp1 emits classic `# <n> "<file>"` line
  markers at the start of the input, on entering an include, and on returning
  from one; langc's `insline` swallows the markers and resyncs `cline` and a new
  `cfile` from them (input without markers falls back to plain `line N:`).
  lpp1's own errors also carry `<file>:<line>`. The markers are invisible to
  the emitted assembly (not echoed), so clean compiles are unchanged and all
  five fixpoints reach; two harness checks pin the location accuracy inside an
  include and after the resync. **Part 2 — error recovery + warnings ✅**:
  - *Location fidelity fix*: lpp1 collapses a K-line `/* comment */` (or an
    escaped-newline literal) into one output line, drifting every later
    location by K−1 — 312 lines across langc.e. `process()` now emits a resync
    marker whenever `prep()` consumed continuation lines. Found by the new
    unused-variable warnings pointing 97 lines off inside the compiler itself.
  - *Panic-mode recovery*: after any error inside a statement, `compound`
    resyncs at the next `;`/`}` (`syncstmt`), so one mistake yields one
    message — and the parser always makes progress: an unrecognized token or a
    broken local declaration used to **hang** langc (two live loops fixed); a
    broken declarator list now reports exactly one error and bails. Follow-up:
    recovery tracks whether the failed statement already consumed its boundary,
    so it does not discard the next statement; `switch`'s separate statement
    loop uses the same recovery instead of relying on the 30-error cap.
  - *Error flood cap*: 30 errors → "too many errors, giving up", exit 1 — a
    backstop against pathological input and any future recovery loop.
  - *Warnings*: `warning()` mirrors error locations but never fails the
    compile (exit stays 0; the `N warning(s)` summary appears only when
    nonzero, so warning-free compiles stay byte-identical). Two v1 warnings:
    **unused variable** (body locals never referenced; parameters and hidden
    temps exempt; located at the declaration file and line) and **no-effect
    comparison statement** (`x == 5;` — the `==`-vs-`=` typo). Dogfooding them found and
    removed nine dead variables in the compiler's own source; self-compile is
    warning-free. Six harness checks pin recovery, the cap, and both warnings.
  - ✅ *Undeclared identifiers* (2026-10): a name with no visible declaration
    still compiles to the address of an external symbol of that name, but any
    use other than a direct call is now warned, once per name. The verdict
    waits for the end of the unit (`chkundecl`), so a function used as a value
    before its definition stays quiet; a global or enum constant used before
    its declaration, whose earlier use took its address rather than its value,
    gets "used before its declaration". Calls to undeclared functions stay
    quiet (old-style external calls). Motivated by block scoping: a block local
    used after its block that shares a libc name (`time`) linked and ran with no
    diagnostic at all. The whole tree surfaces no new warnings, and only
    `langc.e`'s own output changes.
  Still open: columns in the caret line are byte-offsets (good enough)
- 🟡 A small **standard library** — v0 started, grown from the M7 dogfooding
  needs: `lib/fmt.e` provides `putf(fmt,...)`, a mini printf (`%d %u %x %c %s
  %f %%`, space/zero width padding, `.N` precision for `%f`) built on the new
  varargs (`vastart()`) with only libc `putchar` underneath, plus the
  `putd`/`putu`/`putx`/`putstr`/`putfpad` building blocks. Callers include
  declarations from `fmt.he`; `fmt.e` is compiled and linked once, so
  multi-file programs do not get duplicate definitions. Quoted lpp1 includes
  now resolve relative to the including file rather than its working directory.
  - ✅ **FP varargs → `%f`** — a `double` argument to a *known-variadic*
    function travels as raw bits through the integer argument slots (the
    riscv/mips convention, now applied on x86_64/arm64 too by routing such
    calls down the integer marshal; `fpush` + `CD_MARGINT` already had the
    right semantics, so no new opcodes). The callee's ordinary va-area spill
    captures the bits and `putf` recovers them with a `*double` onto the slot
    — one word slot on the 64-bit targets, two 4-byte slots on i386 (`%f`
    advances the cursor by `8/sizeof(int)`). `%f` prints sign, word-range
    integer part, and half-up-rounded fraction (default 6 digits, `%.Nf`),
    plus `nan`/`inf`; the extended `fmtdemo` contract is byte-identical on
    all five backends (x87 i386 and big-endian mips64 included), and
    `tests/progs/vararg_fp.e` exercises the raw slot mechanism everywhere.
    Precision parsing saturates at 18 without integer overflow, `putfpad`
    defensively clamps direct callers, and signed zero prints with its minus;
    a timeout-bounded `fmtdemo` regression pins both formatting edges.
    External C variadic interop (`printf("%f",…)`) is unchanged and remains
    target-dependent — `putf` is the portable answer.
  - ✅ **`%e` and `%g`** (dogfood-driven by calc's hand-rolled e-notation,
    which it replaces): `%e` prints printf-style scientific notation (half-up
    mantissa rounding with carry renormalization — 9.996 at `%.2e` is
    `1.00e+01`, never `10.00e+00` — and a two-digit-minimum exponent);
    `%g` implements significant-digit semantics with the printf form choice
    (`%e` when the exponent is < -4 or ≥ the precision) and trailing-zero
    stripping. Both verified byte-for-byte against C printf on ~30 cases
    (signed zero, inf/nan, denormals, 3-digit exponents, widths/zero-pad
    included) and byte-identical across all five backends. Follow-up: decimal
    digits now come from a bounded exact binary64 conversion, avoiding the
    high-precision drift of the original repeated normalization. The
    extended `fmtdemo` contract pins `sci:`/`gen:` lines; `calc`'s big-value
    branch is now one `putf("%e", …)` call, which also fixed its latent
    unrenormalized-carry wart.
  - v0 limits documented in the header: `%f`'s integer part is word-range;
    64-bit *integer* varargs are still rejected on i386; `nargreg`-capped
    calls on register targets. The output contract is pinned byte-for-byte by
    `examples/fmtdemo.e` in `run_tests.sh` `[11]`
- ✅ **Debug info** (minimal, source-level) so `gdb` works — `langc -g` (and
  `langdrv.pl -g`) emits GNU-as `.file`/`.loc` directives at statement
  boundaries through a new pass-neutral `CD_LOC` opcode, and the assembler
  builds the DWARF `.debug_line` table from them; `gdb` can then set
  breakpoints by `file:line`, stop with source display, and step line-by-line
  (backtraces already work via frame pointers). One shared lowering serves all
  five backends (identical directive syntax); per-file numbering follows
  `lpp1`'s line markers across `#include`. `-g` provably never changes the
  generated instructions — `run_tests.sh` `[12]` strip-diffs the assembly on
  every backend, checks statement-accurate line numbers, and (host) verifies a
  real gdb `file:line` breakpoint; the compiler compiles its own sources with
  `-g` cleanly under ASan/UBSan/LSan.
  - ✅ **Part 2: CFI unwind + variable/type DIEs** — `gdb` is now fully
    usable. CFI: every backend annotates its own prologue/epilogue
    (`.cfi_def_cfa*`/`.cfi_offset`, callee-saved CSR/promotion saves included);
    mid-function epilogues are bracketed with `remember_state`/`restore_state`
    because the CFI table is address-ordered; directives go to the strippable
    `.debug_frame` rather than `.eh_frame`, keeping the compiler-generated
    unwind table out of loaded segments. Linker-generated allocated metadata,
    such as a GNU build ID, may still differ between debug and non-debug links.
    DIEs: hand-written DWARF 4 in `.debug_abbrev`/`.debug_info` via label
    arithmetic (endian-safe — verified on big-endian mips64). One DIE per
    `typtab` entry gives full types: base types, pointers, arrays with counts,
    and structs **with members**, so `print p`, `p.x + p.y`, `info locals`,
    and `ptype` all work; params and memory-resident locals get
    `DW_OP_fbreg` locations (post-promotion-shift offsets), including explicit
    parameter tags for stack-passed arguments; variadic functions retain their
    `...`. Register-promoted locals honestly report `<optimized out>`, globals
    use relocatable `DW_OP_addr` locations (including global-only units), and
    block-scoped locals are harvested at scope exit (`ssymtabcut`) so they
    appear too. The CU's
    `stmt_list` uses the label-in-`.debug_line` idiom, so multi-unit `-g`
    links resolve each unit's line table (verified: two-unit program, both
    CUs correct, cross-unit `bt` shows parameter values). The fuzz harness
    now runs langc with `-g`, so the debug emitters face malformed input in
    CI too; the strip-diff `[12]` equality gate covers the new output on all
    five backends. Remaining ideas: lexical-block scoping for shadowed block
    locals, and location lists for promoted locals
  - ✅ **Part 3: register locations for promoted locals + `comp_dir`** —
    promoted locals are no longer `<optimized out>`: the promotion pass
    records each promoted offset's register, and `dbgvar` emits a one-byte
    `DW_OP_reg0+n` exprloc (`dwpromreg` maps every RG_L/RG_N slot to its
    DWARF number on all four promoting backends; i386 promotes nothing). No
    location lists needed: promotion assigns one register for the whole
    function body; parameter DIEs begin at a post-prologue scope label, after
    their frame/register locations become valid. Part 2's `.cfi_offset` on the
    non-leaf saves already lets the debugger recover an outer frame's promoted
    values even when the inner frame reuses the same callee-saved registers (gdb-verified:
    `frame 1; print acc` reads the save slot, not the live register). The CU
    also gains `DW_AT_comp_dir` (compile-time `getcwd`), so relative-path
    builds resolve their sources from any debugger working directory.
    Remaining idea: lexical-block scoping for shadowed block locals
- ✅ ternary `?:` operator (was parsed but "to be implemented"; now codegen'd
  via `ct_COND`, dogfooded in the compiler's own source)
- 🟡 Language gaps:
  - ✅ `enum { NAME [= constexpr], ... };` — named integer constants, values
    running from 0 or a last-set value, with constant-expression values
    (including prior enum constants). Parsed by `doenum()`; a reference folds to
    an `L_NUM` literal in `primary()`, so enum constants work anywhere an int
    does, including array dimensions. The compiler uses none, so the self-host
    fixpoints stay byte-identical
  - ✅ `switch(expr){ case C: … break; … default: … }` — full C semantics
    including fall-through, stacked cases, `default` anywhere, and `break`.
    `doswitch()` evaluates the value once into a temp frame slot, then a
    dispatch-first layout compares it against each constant-expression case label
    (enum constants work as labels) and jumps to the matching body. `break` uses
    the existing loop queue (so it exits only the switch); `continue` targets the
    enclosing loop. Target-neutral (reuses the ordinary `==`/jump IR), so all five
    backends and the byte-identical fixpoints come for free
  - ✅ Pointer/char **return types are type-correct at the call site** —
    `ct_FUNC` now propagates the callee's declared return type to the call
    expression (matching `cttype`, which already did), so `*f()`, `f()[i]`,
    `f()+n` and `f()->m` work on a call result. Previously every non-`double`
    return collapsed to `int`. The compiler declares no return types, so the
    fixpoints are byte-identical
  - ✅ Whole-struct **assignment** `s1 = s2` (M6 2a) — `ct_structasgn` copies a
    struct by value between named struct variables (and struct sub-fields, any
    nesting) word-by-word via the existing `getmem`/`store` at incrementing
    offsets, so no new opcode and every backend gets it. Through-pointer struct
    operands error cleanly (not yet supported). The compiler uses no struct
    assignment, so the fixpoints stay byte-identical. This is the copy foundation
    for struct return.
  - ✅ struct **return by value** (M6 2b) — a `:Struct` function takes a hidden
    sret pointer as its *last* parameter (so it slots in after the explicit params
    and lands in the last argument register); `doreturn` copies the result through
    it (`copystructp`). At the call site `s = f(...)` routes the call's sret to
    `&s` (no temporary, no second copy), via a `g_sretp` hand-off into `ct_FUNC`,
    which pushes `&s` first so it maps to that last parameter. Reuses the ordinary
    argument marshaling, so all five backends work. Capture is by direct
    assignment (`s = f()`, incl. sub-fields and nested struct-returning functions);
    the returned value must be a named struct (not `return *p`), and on the
    register targets the explicit args must leave a free register for the sret
    pointer (i386 has no such limit). Other uses (`f().m`, struct-by-value args,
    FP args alongside, `return f()`) error cleanly rather than miscompiling. The
    compiler returns no structs, so the fixpoints stay byte-identical
  - ✅ `unsigned` int (M6) — a new `T_UINT` base type (`var unsigned:x`).
    `issigned()` is false for it, so comparisons already route to the unsigned
    variants; `>>` uses a logical shift (the `CD_SHR` opcode was lowered on every
    backend but never emitted); arithmetic propagates unsignedness (`uresult`) so
    nested expressions stay unsigned. Unsigned `/` and `%` use new `CD_UDIV2REGS`
    / `CD_UMOD2REGS` opcodes lowered per backend (`divq`+zeroed `rdx`, `udiv`,
    `divu`/`remu`, `ddivu`/`dremu`), mirroring the signed division. Adding the
    base type bumped `F_TYPE`, shifting the compiler's own struct type-numbers,
    so the self-host output differs from the pre-`unsigned` `main` only in
    vestigial `typptr=` debug comments (the machine code is unchanged); every
    later change, including the div/mod opcodes, is byte-identical again. The
    compiler uses no unsigned, so all five fixpoints reach.
  - 🟡 `const` + variable initializers (M6). Local initializers landed:
    `var TYPE:name = expr;` emits a direct store at the declaration point (UPLNC
    had no initializer syntax before this). `const` (a `cnst` flag on `ssym`,
    added at the struct's end so only `sizeof` moves) is enforced in `ct_ASSIGN`
    and `++`/`--` for a by-name `L_ID` target -- so a `const` local is initialized
    once and then immutable, while a write *through* a const pointer (`*p = x`,
    `L_POI`) is still allowed. The compiler declares no `const`, so all five
    fixpoints reach (the self-output differs from the prior `main` only in a few
    `calloc(sizeof(ssym...))` size constants).
  - ✅ **Global variable initializers + usable global `const`** —
    `var TYPE:name = constexpr;` at file scope lays the value down statically:
    `dumpglbs` emits the variable into `.data` instead of `.comm` — or into
    **`.rodata` when it is `const`**, so a stray write through a pointer faults
    instead of corrupting silently (the compile-time `cnst` check already covered
    by-name writes). The initializer must fold to a constant leaf: an integer
    (`GI_VAL`, emitted `.byte`/`.long`/`.quad` by type), a wide 64-bit literal
    (`GI_WIDE`, `.quad <text>` — the assembler computes it), or a float literal
    (`GI_FLT`, `.double`/`.float <text>`); a unary minus on a float literal is
    folded textually (foldtree never folds FP). Same last-declarator rule as
    locals; extern+initializer, non-constant expressions, wide-on-32-bit-int and
    float/int mismatches all diagnose cleanly. The kind lives in a new
    `ssym.ginit` field (value/pool-index in `sym.offset`), so like the `cnst`
    field only the `calloc` size constants move — all five fixpoints reach.
    `globinit` golden test on all five backends.
  - ✅ **Name-first initializers** — `var name:TYPE = expr;` now takes an
    initializer too (locals and globals), closing the asymmetry with the
    type-first form: after `gettypen()` the parser accepts `=` where it used to
    demand `;`, and the existing shared init machinery (runtime store for
    locals, constant `.data`/`.rodata` emission for globals, last-declarator
    rule, `const` enforcement) does the rest. `init_namefirst` golden test on
    all five backends.
  - ✅ **Array and string initializers** — `var [N]T:a = {e1, e2, ...};` and
    `var [N]char:s = "text";` (both declaration forms). Globals lay elements
    down statically via a new `gainit` element table (`GI_ARR`; `GI_STR` for
    the byte copy of a string), reusing the scalar constant classifier per
    element — including string-literal elements for `*char` tables
    (`GI_SLIT`: `.quad .L<stlab>+off` pool addresses, also usable on scalar
    pointer globals) — with the unlisted tail `.zero`-filled and `const`
    tables in `.rodata`. Byte elements emit `.byte` (endian-safe, verified on
    big-endian mips64); `char` values are range-checked. Locals store the
    listed elements (each any expression, via the existing `getmem`/`store`
    offset machinery) or the string's bytes + NUL at the declaration point;
    unlisted local elements deliberately stay uninitialized — the documented
    rule is "a local initializer costs exactly the stores it writes". Nested
    arrays and structs still reject cleanly; every misuse has its own
    diagnostic (pinned in `[4b]`). Golden `initarr.e` on all five backends;
    the compiler itself uses no aggregate initializers, so all five
    fixpoints stay byte-identical.
  - ✅ **`[]` dimension inference** — `var []T:a = {e1,e2,...};` and
    `var []char:s = "text";` take the dimension *from* the initializer
    (element count, or a string's bytes plus its NUL), in both declaration
    forms. `gettypen` accepts `[]` only as the outermost constructor of a
    declaration carrying an initializer (the flag is cleared on entry, so
    every recursive element/pointee parse rejects it) and returns a
    provisional `[1]T`; the declaration rebuilds the type through a new
    `getarrty` (the array analogue of `getptrty`) once the elements are
    counted. Globals just patch the symbol's type before `dumpglbs` runs.
    Locals cannot: their frame slot is sized before the initializer is
    seen, so an inferred local parses its element expressions into held
    trees first, then allocates (`addlocnow`) and emits the stores in
    source order — the parse/emit split `hier1`/`treetocode` already
    provided. Every misuse (no initializer, several declarators, empty
    list, nested/pointer/parameter/field/`sizeof` position) has its own
    diagnostic, each pinned by compiling it *alone* so no other form's
    recovery can mask it. Golden `initinfer.e` on all five backends
    (neighbour objects stand guard, so a wrong dimension corrupts them);
    gdb reports `int [3]` and prints exactly three elements. The compiler
    uses no inferred dimensions, so all five fixpoints stay byte-identical.
    Follow-up (review): the provisional type must never escape into a
    *decision*. Three places did. A prior declaration was compared against
    the provisional `[1]` (accepting `extern [1]int` + `{1,2,3}`, rejecting
    the matching `extern [3]int`), so the comparison now happens after the
    dimension is known; and the inferred local was created only after its
    initializer, leaving it out of scope inside it (a self-reference bound
    an outer name of the same spelling, diverging from the fixed-size form)
    and dating its diagnostics at the initializer's closing line. The symbol
    is now created *before* the initializer with the provisional type and a
    placeholder offset — parsing emits no code, so `fixlocslot` can give it
    the real type and offset before the first store — which restores the
    declaration-scope rule and the declaration line together.
  - ✅ **Function pointers** — a bare function name (or `&f`) is now a value:
    its address, loaded like a global's (`CD_LDA`). Any expression can be
    *called*: variables, parameters (callbacks — `apply(f,x){return f(x);}`),
    dispatch-table elements (`tab[i](x)`); the postfix-`(` grammar already
    parsed these, so the work was `ct_FUNC`'s indirect branch + one `CD_ICALL`
    opcode. The callee address is evaluated first and pushed as the deepest
    stack slot — *below* the args, so the existing marshal offsets are unchanged
    — then `CD_ICALL` loads it into a per-backend scratch register and calls
    through it: `call *%r11` (x86_64, `%al`=0), `call *%ecx` (i386 cdecl),
    `blr x9` (arm64), `jalr t0` (riscv), and `jalr $25` on mips — which is
    exactly the `$t9` PIC convention that target already requires for direct
    calls. Indirect calls take int/pointer args and return int;
    FP args, more than `nargreg` args, and double returns through a pointer
    error cleanly. `fnptr`/`fnptr_nest` golden tests (calls through variables,
    `&f`, callbacks, composition `f(g(x))`, dispatch tables) on all five
    backends; all five fixpoints byte-identical. Follow-up (PR #79): the two
    span-based optimizer passes only knew `CD_ZCALL` as a call boundary —
    `promote_locals` kept a local in a caller-saved register across an indirect
    call (clobbered by the callee), and `regspill` register-held the callee-
    address PUSH (no matching POP), mispairing it with a later operand POP so
    the indirect call jumped through garbage (SIGSEGV). Both passes now treat
    `CD_ICALL` like `CD_ZCALL`; `fnptr_promote`/`fnptr_spill` regression tests.
    Follow-up (2026-12): a bare function name used as a value kept the
    function's *return* type, so wherever that type changes the code the
    address went wrong -- a `double` function's address was converted from
    a double (`h=dd;` stored garbage, and a call through `h` crashed),
    passed down the FP argument path, and compared as a double, on all five
    targets; on i386 a `long long` function's name compared as a 64-bit
    pair. `rvalue()` and `cttype()` now type the bare name as an `int`, as
    `&f` already gave the plain address. No tracked unit changes on any
    target, with or without `-g`; the `fnptr_types` golden test checks
    every return type stored, passed, compared, tested and chosen by `?:`,
    and fails on every backend without the fix.
  - ✅ **Variadic functions** — `func f(a:int,...)` can now be *defined*, not
    just called: `vastart()` in the body yields a `*int` to the first variadic
    argument, and the varargs are word-size values at `p[0]`, `p[1]`, ....
    The caller needs no special convention — UPLNC's marshal is position-based
    and already matches the variadic ABI everywhere (riscv/mips pass everything
    variadic-style, x86_64 sets `%al`, i386 is cdecl) — so the whole feature is
    callee-side: the prologue spills the *remaining* argument registers just
    below the named params in reverse register order, making the tail
    contiguous and upward-walkable (`CD_SARGINT`, newly lowered on riscv/mips
    too); on i386 the caller's cdecl stack already *is* the va area
    (`vastart() = fp+8+argstk`, no prologue cost). Works with zero named
    params (`func f(...)`), non-leaf variadic functions, pointer varargs, and
    forward declarations. Errors cleanly: `vastart()` outside a variadic
    function, params after `...`, FP named params, and ≥`nargreg` named params
    on the register targets (the tail must be all-register to be contiguous;
    variadic *calls* are likewise capped there). Follow-up: function symbols now
    remember `isva`/`nfixed`, so direct calls to known UPLNC variadic functions
    reject spilled register-target varargs and FP varargs on x86_64/arm64
    cleanly instead of reading the wrong frame/register area. `varargs` golden
    test plus diagnostics on all five backends; all five fixpoints byte-identical.
  - ✅ **`const` parameters + `unsigned char`** — the last two small gaps.
    `func f(const a:int)` marks the parameter's symbol `cnst`, so the existing
    enforcement rejects assignment and `++`/`--` in the body (both declaration
    forms). `unsigned char` (`T_UCHAR`) is byte storage **zero-extended on
    load** — new `CD_LDBU`/`CD_LDLBU`/`CD_LBRBU` opcodes lowered on all five
    backends (`movzbq`/`movzbl`, `ldrb`, `lbu`) beside the sign-extending
    char forms; stores share the byte-store path. Like C, it *promotes to a
    signed word* (values 0..255), so `issigned()` includes it and compares/
    shifts/division use the signed forms — `u > s` with `s:char = 200` is
    200 > −56, not an unsigned surprise. One genuine big-endian catch: a
    byte-typed initialized global must emit `.byte`, not `.quad` — on mips the
    value would land at the wrong end of the symbol (little-endian targets
    passed by luck). `uchar` golden test + const-param harness checks on all
    five backends; all five fixpoints reach (the `F_TYPE` bump only shifts
    debug-comment type numbers, per precedent). Follow-up (PR #83): byte
    conversions previously happened only at store+reload, but function
    *returns* and assignment-*expression* values hand the value over in the
    accumulator — `return 300` from a `:unsigned char` function yielded 300,
    and `(u=300)==44` was false. `convto` now emits a `CD_BYTECONV`
    (sign/zero-extend the low byte, per the destination's signedness) for
    byte-typed destinations, lowered on all five backends; it layers after the
    fp/ll conversions, so `double → char` returns narrow correctly too.
    `byte_ret` golden test.
  - ✅ **Struct-return follow-ups** — an *uncaptured* struct-returning call now
    materializes its result into a hidden frame temporary and the call
    expression becomes that temp: an ordinary named struct lvalue. So `f().m`
    (and nested `f().sub.m`), `s = f().sub`, **`return f()`** (chained struct
    returns), a struct call as an *argument*, and a discarded `f();` all work
    through the existing struct machinery; `s = f()` keeps its direct-sret fast
    path (no temp, no copy). Key subtlety: the temps are **pre-allocated at
    statement level** (`prestemps` walks the expression tree after `foldtree`,
    stashing each temp on its `OP_FUNC` node) — allocating mid-expression would
    move `sp` under a pushed operand and the later pop would grab the temp
    (found by a two-calls-in-one-expression stress test). Temps release at
    block exit, so loops reuse the slot (million-iteration test, no frame
    leak). Struct *values* in argument position decay to a pointer to the
    temp — like C arrays — so callees take `*Struct` params (`p->m`); true
    struct-by-value *parameters* remain unsupported (the callee-side copy
    convention is a separate piece). `struct_use`/`struct_temp` golden tests
    on all five backends; all five fixpoints byte-identical.
  - 💭 **True struct-by-value parameters** — assessed 2026-07; *deliberately
    deferred*, and since the review of PR #86 the syntax is **rejected** rather
    than accepted-and-miscompiled: `dofunc` errors on struct (and array)
    parameters — previously `func f(p:pair)` compiled, laid the param out by
    value, and read garbage against the caller's decayed pointer (found by the
    other agent's review; two harness rejection checks pin it). Not needed for
    expressiveness: `var t:S; t = s; g(&t);` already expresses a copy, the
    compiler's own source never wants it, and none of the libc calls this
    project uses takes a struct by value. It would buy aliasing safety (today a
    named struct passed as an argument gives the callee a live reference —
    `p->` writes mutate the caller's struct, which surprises C-trained readers,
    while a call-result argument mutates only its discarded temp). If/when real
    programs keep wanting it (the M7 dogfooding is the forcing function), build
    the **callee-side-copy design**: keep the wire format a pointer exactly as
    today, and have a struct-typed (or `byval`-marked, avoiding any silent
    semantics change) parameter allocate a frame-local copy filled by a
    `copystructp`-style prologue copy, its symbol bound to the copy — zero ABI
    change, zero caller-side knowledge (so it composes with indirect calls and
    declaration-order freedom automatically). The work centers on `dofunc`
    (param slot handling, local allocation, symbol rebinding, the copy) plus
    tests — modest, but not a one-liner; and it always copies through memory,
    which C ABIs avoid for small structs (registers), so the cost is
    C-*like*, not identical. Do **not** build the C-style
    caller-side SysV classification ABI (per-eightbyte register classing):
    it breaks the one-word-per-position marshal, needs per-target work,
    collides with single-pass compilation (a call before the declaration
    would silently miscompile — the varargs PR #81 hazard class with worse
    failure modes), is unsolvable for indirect calls (function pointers carry
    no signature), and multiplies against varargs/sret/FP-args/methods — all
    for interop UPLNC does not need. Revisit only if C-ABI struct interop with
    external libraries becomes a goal, as its own milestone.
  - ✅ **Plain `{ }` blocks are name scopes** (2026-10; found by the IDE's
    slice 1a, which had to declare loop variables once per function). A nested
    block now closes its locals at the closing brace exactly as a control-flow
    body already did: `doblock()` saves the symbol-table front and `Zsp`, runs
    `compound()`, then restores the stack and `ssymtabcut`s. Sibling blocks
    reuse names (with any type) and frame slots, inner blocks see enclosing
    names, and `break`/`continue`/`return` leave a block with locals correctly.
    The function body's own braces stay open, because `dofunc` reads its
    locals afterwards for warnings and DWARF; `dofunc` marks that statement
    (`g_fnbody`) rather than relying on brace depth, since a body need not be
    braced (`func f() switch(n){...}` parses its braces in `doswitch`, so blocks
    in its cases sat at depth 0 and were missed). Shadowing an enclosing
    local remains a `local multidef` error; a name used after its block falls
    back to an external symbol, like any undeclared name (now warned at
    compile time; see *Undeclared identifiers* under M6 diagnostics). The
    unused-variable warning moved into `warnunused()` and
    also runs when a scope closes, so block locals are warned — including
    control-flow-body locals, which were never checked before; the whole tree
    surfaced no new warnings. Only `langc.e`'s own output changes (its new
    functions, and plain blocks such as `primary`'s that now release their
    slots): every other unit and corpus program emits byte-identical assembly
    on all five targets, with and without `-g`, and all five fixpoints reach.
    `block_scope` golden test on all five backends, plus harness checks for
    shadowing, use after the block, and block-local warnings.
  - ✅ **Identifiers up to 63 characters** (2026-10; was 15, the first limit
    IDE.md expected to hurt at 10k+ lines). `NAMESIZE` 16 → 64 in
    `tlangc.he`, and lpp1 gets the same `NAMESIZE`/`NAMEMAX` in place of its
    hard-coded `[16]`/`15`, so every kind of name (locals, parameters,
    globals, functions, macros, enum constants, struct types, fields) and the
    `Struct.method` mangle may use 63 characters; a 64th is still diagnosed
    ("identifier too long", "method name too long"). Every name buffer already
    went through `NAMESIZE`, so the change is two headers; the compiler's own
    symbol, type, field and expression-node records grow accordingly, which
    changes only the toolchain's own assembly (`langc.e`, `grph.e`, `lpp1.e`:
    struct offsets and sizes): every other unit and corpus program is
    byte-identical on all five targets, and all five fixpoints reach.
    `long_names` golden test on all five backends (both 63-character limits,
    names sharing 15 or 62 leading characters); harness checks pin the 63/64
    boundary in lpp1 and langc and the mangle limit.
  - ✅ **Compound assignment** (2026-11): `+= -= *= /= %= &= |= ^= <<= >>=`,
    right-associative at `=`'s precedence. `a op= b` parses to
    `OP_CASSIGN(a, (@ op b))`, where the `L_CUR` leaf `@` stands for `a`'s
    value: `ct_CASSIGN` evaluates `a` once (pushing its address first when it
    is reached through a pointer, as `++` does), loads the value, and then
    generates the ordinary binary operator, so pointer scaling, floating,
    unsigned and 64-bit rules are exactly those of `a = a op b`; the result is
    converted and stored as by `=`. The binary-operator levels below
    assignment stop at a compound operator rather than take its first
    character (`asgnlen`). The target must be a scalar lvalue, and a `const`
    one gets `=`'s errors. The stage-0 transpiler already mapped these
    operators onto C's; only langc lacked them. Nothing in the tree used
    them, so only `langc.e`'s own output changes, and all five fixpoints
    reach. `compound_assign`/`compound_fp`/`compound_ll` golden tests on all
    five backends (every operator; locals, globals, elements, fields, through
    a pointer and in a method; the target evaluated once; the expression's
    value; `char`, `unsigned`, `float`, `long long` and int-with-`double`
    targets), and a harness check for the target errors. The x87 and `float`
    fixes under M4 came out of this work.
  - ✅ **1023-byte source lines and a growing macro table** (2026-10). The
    158-byte line had become the tighter bound on long names (two 63-character
    names and little else). lpp1's line and output buffers and langc's
    `linesize` go to 1024 (`LINEMAX` 1023 bytes before the newline; a longer
    line is still diagnosed). langc on raw input (no lpp1) used to split an
    over-long line silently, so its tail parsed as a bogus next line ("missing
    ';'"); it now reports "input line too long" once, on that line. lpp1's
    macro table, a fixed 299 entries in a 6000-byte pool that the compiler's
    own headers had filled to 275, now grows on demand, each name and body its
    own allocation. `uplncfmt` warns at the new limit. Only the toolchain's
    own assembly changes (`langc.e`, `lpp1.e`); every other unit and corpus
    program is byte-identical on all five targets, and all five fixpoints
    reach. Harness checks pin the 1023/1024 boundary in lpp1 and in raw langc,
    and a generated program with 600 macros, a 1023-byte `#define`, and a
    1023-byte line runs natively.
  - ⏳ **Conditional preprocessing** — `#ifdef`, `#ifndef`, `#else` and
    `#endif` in lpp1, with C's meaning, for two uses. *Header guards*: a
    header cannot be included twice today, because its macros are expanded
    inside its own second `#define`s (`#define MR_RESULT 1` arrives as
    `#define 1 1`, "wrong macro name"), so a unit that includes `gdb.he`
    must not also include `mi.he`, which `gdb.he` includes. *Per-target
    code*: this also needs a predefined name for each target, which lpp1
    does not have (it could come from the driver's `-march`). Today lpp1
    passes the four directives through, and langc rejects each as a wrong
    top-level declaration. Stage 0 is the harder part (found in review).
    The transpiler hands directives to C's preprocessor unchanged, but
    parses and infers types from everything around them first, both
    branches included. So an inactive branch can change the translation:
    with `USEINT` defined, an `#ifdef USEINT` branch whose `f` returns an
    integer and an `#else` branch whose `f` returns a pointer still give
    `void * f()`. A directive inside a `struct` is a syntax error. Stage 0
    translates only `src/`, so the plan must pick one of three: the
    transpiler selects the active branches before it parses; it learns to
    parse and infer around conditionals; or `src/` keeps to a subset it is
    shown to handle (possibly none).
  - ⏳ **`static` for file-private names** — internal linkage for top-level
    functions and variables. Every top-level name is global today, so units
    keep apart by prefixes: five IDE units each have a private
    string-length helper, under five names (`strlen2`, `mnstrlen`, `bmlen`,
    `gdlen`, `milen`). `static` is a syntax error today ("wrong
    declaration- top level"). A `static` function or initialized variable
    needs only to lose its `.globl` and its DWARF `DW_AT_external`. An
    uninitialized variable is another matter (found in review): it is a
    common symbol (`.comm`), global without any `.globl`, so two units that
    each declare `var int:a;` share one `a` today. A `static` one needs
    `.local` before its `.comm`, which on x86_64 gave two units an `a`
    each, or a `.bss` slot of its own. C's other `static`, a local that
    keeps its value between calls, is a separate question.
  - ⏳ **Typed indirect calls** — an indirect call returns `int` and takes
    only integer and pointer arguments (LANGUAGE.md §9.2). A pointer result
    works once stored in a pointer variable (`p=f(0);`) but not in place
    (`f(0)[0]` is "need a pointer"), and a `double` can be neither passed
    nor returned. A function address lives in an `int`, so the call site
    has no type to go by: the design question is how a program says what
    it calls (a typed function-pointer declaration, or a type written at
    the call). The IDE's case is in IDE.md §6: handler tables whose
    handlers return pointers. A bug found while writing this entry, a bare
    function name typed as what the function returns, is fixed (see
    Function pointers above).
- ✅ A written **language specification v0** — [`LANGUAGE.md`](LANGUAGE.md)
  defines the current preprocessor and lexical rules, prefix type grammar,
  target data models, declarations, functions and methods, control flow,
  expression precedence, conversions, structure semantics, separate
  compilation, undefined behavior, implementation limits, and unsupported C
  constructs. It is derived from `langc`/`lpp1` plus the tested corpus rather
  than treating the historical paper or bootstrap subset as the current
  contract; a canonical fixture compiles on all five targets and runs as
  expected on x86_64.
- 🟡 Tooling: **real compiler driver ✅** — `langdrv.pl` now provides a quiet,
  target-aware CLI with `-march`, `-o`, `-S`, `-c`, and `-v`; accepts multiple
  `.e`/`.s`/`.o` inputs; uses collision-free temporary intermediates; preserves
  frontend and linker failures; handles paths with spaces without a shell; and
  selects the established assembler/linker and ABI flags for all five targets.
  Tool paths are discoverable relative to the repository and overridable by
  flags or environment. The test suite builds examples through the driver and
  pins separate compilation, multi-file linking, quiet/verbose behavior, error
  propagation, and path safety. A **source formatter** (`examples/uplncfmt.e`)
  now exists — see the M7 examples below. Still open: editor support (the
  planned Turbo-style IDE, [`IDE.md`](IDE.md))
  - 🟡 **A Turbo-style IDE in UPLNC** — assessed 2026-07, feasible now;
    design plan in [`IDE.md`](IDE.md). Full-screen Borland-style text UI
    (ANSI cells, pull-down menus, F-keys), editing + building UPLNC and
    other languages, with integrated debugging by driving `gdb --interpreter=mi`
    over the DWARF that `-g` emits (PRs #101–#114). A narrow C portability shim
    handles exact terminal restoration, C-width descriptor arrays/event polling,
    and the dedicated inferior PTY. This would be the largest UPLNC program yet
    and the ultimate M7 dogfood; the constraints it will hit (int-only
    indirect-call returns; the 15-char identifier limit, since raised to 63)
    are recorded there as expected findings — the per-unit string pool wall
    was removed preemptively (litq grows on demand).
    - ✅ **Step 1, the platform + screen/input slice** (`ide/`, 2026-07):
      `tshim.c` keeps every C struct and bare C `int` on the C side of the
      boundary (intptr_t everywhere); `tui.e` provides raw mode with exact
      restore, the key decoder (CSI, CSI-number-~, SS3, lone ESC), and a
      diff-rendering cell compositor (DEC line-drawing boxes, PC attributes,
      one batched write per flush); `tuidemo.e` demonstrates and is the PTY
      test vehicle. `langdrv.pl` now takes `.c` units, compiled by the
      target's cc with the target's default code model — found the hard way:
      mips64's asm-compat flags (`-mno-abicalls -fno-pic`) break C TLS, so
      the shim's first errno access faulted until C units stopped inheriting
      them; the i386 cc probe now demands real 32-bit system headers when a
      C unit is present. `[14]` gates the shim ABI on every target with a
      toolchain (pipe round-trip through full-width slots; a failing call's
      -1 arrives sign-extended) and PTY-pins exact termios restore, the
      byte-exact 24x80 transcript (`tests/tui_transcript.expected`), every
      decoder form, and SIGWINCH-driven redraw at the new size.
    - ✅ **Phase 1 slice 1a: the text buffer + editor window** (`ide/buf.e`,
      `ide/ed.e`, 2026-08). The buffer is an `sbuf` **struct with methods**
      (the design's own claim about why the language is ready, now used in
      anger): a growable line array, each line a NUL-terminated string with
      its own capacity; insert/delete character, split/join line, insert/
      delete line, load/save. Bounds checks make every out-of-range index a
      no-op, so cursor arithmetic can never corrupt text. The editor adds the
      Turbo-blue frame, motion, scrolling, and F2/F10 over the phase-1
      compositor, which gained `tuicurs` for the caret — hidden by default,
      so the pinned transcript is untouched. `[15]` proves the buffer on
      **all five backends** (`buftest.e` returns the number of the step that
      failed) and drives the editor on a pseudo-terminal for edit/save,
      backspace-join, scrolling, and the final-newline rule. The PTY harness
      moved out of a heredoc into `tests/ptyrun.py`, joined by
      `tests/screen.py`, which replays the escape stream into a screen model:
      editor assertions read the *rendered screen*, because the compositor
      emits only changed cells and grepping the raw stream reports phantom
      failures after a scroll.
      Follow-up: buffer loads now commit only after the complete read and close
      succeed, while saves use a flushed same-directory temporary plus atomic
      rename, preserving existing mode bits and symlinks. Forced read/write
      failures prove the prior buffer/file survives. The editor rejects an
      existing path it cannot load and makes dirty F10 exits modal (F2 Save,
      F10 Discard, Esc Cancel); EOF attempts the same atomic save before exit.
    - ✅ **Phase 1 slice 1b: menus, dialogs, search, blocks, and F9 build
      with error jump** (`ide/menu.e`, `ide/build.e`, 2026-10), which
      completes phase 1's list. Turbo's menu bar and pull-downs (File, Edit,
      Search, Compile) open on F10 or Alt+letter; F10 is no longer quit, so
      Alt-X is the quit key everywhere, including the dirty-exit prompt.
      Dialogs: a one-line input with Turbo's preselected default, and a
      message box. File Open (a modified buffer asks Yes/No/Cancel first)
      and Save as; Find, Search again (Ctrl-L), Go to line; Shift+arrow
      selection with Cut/Copy/Paste/Clear on Shift-Del/Ctrl-Ins/Shift-Ins/
      Ctrl-Del and on the Edit menu. F9 saves and runs `perl langdrv.pl
      -march=<host> -o <exe> <file>` through a new shim call, `tsh_run`
      (fork/exec/waitpid; stdin /dev/null, stdout+stderr captured through
      one pipe, so the child never sees the raw-mode terminal), lists the
      output in a message pane, and lands on the first `<file>:<line>:`
      location -- at langc's caret column when the echoed line still
      matches, and in the `#include`d file when the error is there. Alt-F8/
      Alt-F7 step through the errors. The key decoder learned xterm's
      Shift/Alt/Ctrl modifier parameter. `shimtest.e` now also proves
      `tsh_run` (output, exit status, a killed child, an unrunnable program,
      truncation) and `tsh_machine` on every backend with a toolchain;
      `[15]` drives menus, dialogs, selection, search, Open/Save as, and
      real builds on a pseudo-terminal, asserting on open menus and dialogs
      through a new snapshot mark in `ptyrun.py`/`screen.py`.
    - ✅ **Phase 1 slice 1c: undo, Replace, projects, Run** (2026-11).
      **Undo/redo** is in the buffer: each text-changing primitive logs
      itself before acting, so no command can bypass it; the editor marks
      where a step ends (one command, or a run of typing, Backspaces, or
      Dels), and undoing back to the saved text leaves the buffer clean.
      Alt-Backspace undoes, Redo is on the Edit menu; `buftest.e` proves both
      on all five backends. **Replace** stops at each match with a status-
      line question (Y / N / All / Esc), is one undo step as a whole, and is
      what Ctrl-L repeats after it. **Projects** are Turbo C 2.0's text .PRJ:
      one unit per line, relative to the project file, all built by F9 into
      the program named after it; `ed app.prj` or Project/Open project sets
      one, and an error in an unopened unit opens it (a review fix: a
      project build that cannot start no longer leaves the last program's
      name freed, which the next build freed again). `ide/ed.prj` lets the
      IDE rebuild itself, which `[15]` proves. **Run** (Ctrl-F9) builds, then
      hands the program the terminal itself and takes it back, reporting the
      exit code or signal; Alt-F5 shows the user screen it wrote, and
      Run/Arguments sets its arguments. The shim's new `tsh_spawn` ignores
      SIGINT/SIGQUIT while waiting, as `system()` does, so Ctrl-C stops the
      program, not the IDE; `tsh_rawon` keeps the first saved termios, so a
      program cannot change what the IDE restores at exit. Tests: `shimtest`
      covers `tsh_spawn` on every backend; `[15]` reads a program's output
      off the user screen (`screen.py --alt`), passes quoted arguments, and
      stops a spinning program with a real Ctrl-C (`ptyrun.py ctty`). Not
      yet: case-insensitive search; a key for Redo; incremental project
      builds (IDE.md §7.1).
    - ✅ **Phase 2 slice 2a: the gdb/MI parser and a gdb session**
      (2026-11), the debugger's plumbing below its UI. `mi.e` parses gdb's
      machine-interface records into tuples and lists walked by dotted
      path, and turns anything else into a plain-text record; `gdb.e` runs
      gdb on two pipes through the shim's new `tsh_child` and keeps one
      session -- tokened commands, an arrival-ordered record queue, waiting
      for a result or a `*stopped` -- with the debugged program on its own
      pseudo-terminal (`tsh_openpty`). Tests (`[16]`): the parser and the
      session's line assembly and queue on all five backends without gdb,
      and a real breakpoint-run-step-exit session where gdb is installed,
      which CI's two test jobs now do (so `[12]`'s debugger checks run
      there too). Every child the shim starts now gets SIGPIPE's default
      back. Every wait runs against a monotonic clock (`tsh_clock`; a
      review found the first version counting records, not time).
    - ✅ **Phase 2 slice 2b: the debugger in the editor** (2026-12).
      Ctrl-F8 sets a breakpoint, its line red; F7, F8 and F4 trace into,
      step over and run to the cursor, Ctrl-F9 runs or continues, and
      Ctrl-F2 resets. The first of them builds (every build now carries
      `-g`), starts gdb with every breakpoint, and starts the program. The
      line it stops at is lit, in whichever file, which opens; stepping off
      the end of main ends the program. The program's own terminal is the
      Output pane, and keys go to it while it runs (Ctrl-C breaks in).
      `debug.e` holds the session; the shim's new `tsh_pollv` lets the
      editor wait on the keyboard, gdb and the program at once; and
      breakpoints and the execution line are buffer marks that move with
      the text. An edit since the build asks "Source modified, rebuild?".
      With no breakpoint set Ctrl-F9 runs as before, and without gdb the
      debugger keys say why. Tests: marks in `buftest` on all five
      backends, `tsh_pollv` in `shimtest`, and seven pseudo-terminal
      sessions in `[16]`, read through `screen.py --bg`. Found on the way:
      off the strict targets `langc` aligns 8-byte globals to 4 bytes
      (`.comm x,8,4`), which hides every pointer they hold from
      LeakSanitizer (IDE.md §7, slice 2b's findings). Next: slice 2c, the
      watch and call-stack windows; IDE.md §7.1 lists all the IDE's
      outstanding work.
- 💭 Module/namespace system; package layout
- ✅ Robustness: the original compiler can loop or corrupt memory on malformed
  input — add limits / graceful errors. Fixed so far: non-constant array
  dimensions route through `constexpr()` instead of spinning; overlong numeric
  literals, method names and identifiers now diagnose instead of overflowing
  or silently truncating, and the string and float literal pools, which first
  diagnosed when full, now grow on demand; `lpp1` now
  returns nonzero on preprocessing errors and guards overlong source lines; the
  statement parser recovers at `;`/`}` instead of looping on unrecognized
  tokens or broken declarations (two hangs fixed), and an error-flood cap (30)
  backstops anything that still spins while emitting errors.
  - ✅ A **deliberate sanitizer + fuzzing pass** (`transpiler/sanitize.sh`,
    `transpiler/fuzz/`): builds ASan+UBSan-instrumented `lpp1`/`langc` and runs
    a deterministic, seeded mutation fuzzer over a seed corpus (plus every
    `tests/progs` program) into both tools; a CI job (`sanitize-fuzz`) runs it
    on every push. The pass found and fixed seven real defects the happy-path
    suite never caught (it does not run under sanitizers). Five are on
    error-recovery paths: a signed-overflow while scanning wide integer literals
    (`number`); folding an out-of-range shift count (`foldtree`); an
    uninitialised result `elval` that let a garbage type index `typtab` out of
    bounds after a codegen error (`treetocode` — the general fix, since every
    `ct_` handler shares that lval); a null-child walk on a binary operator
    missing its right operand (`ct_LOR`/`ct_LAND`); and a write through an unset
    symbol pointer when a global initializer had no valid name (`doginit`). Two
    are memory leaks on *well-formed* programs: a name-list head node never
    freed by its owner (`snamelist.done`), and each block scope's per-symbol
    name list dropped on scope exit (`ssymtabcut`). Minimised repros live in
    `fuzz/corpus/recovery-crashes.e`; ~240k mutated cases run clean under
    ASan+UBSan, and the leak-detecting CI configuration is clean too. Review
    follow-up completed the fold fix with checked 32-bit add/subtract/multiply,
    divide/remainder, negation, and left shift; fixed `INT_MIN` assembly-text
    emission; and made LeakSanitizer/runtime failures unambiguously fail the
    harness. `fold_overflow.e` runs the target-width behavior on all five
    backends and is also a sanitizer seed.
  - ✅ **A method slot lost when the field table grew** (2026-12). Each
    struct member takes an entry in the compiler's field table, which starts
    with room for 50 and grows inside `afield()`. A data member's link to
    the next member was already stored only once `afield()` had returned.
    A method slot's went straight into `fieldtab[ttop].next`, an address
    computed before the call, so when that call grew the table the link
    landed in the freed copy. The slot was lost, and every call to it failed
    with "no such method". This hit a slot that was not its struct's first
    member and happened to be the unit's 50th struct member (or 100th, and
    so on). The slot's link is now stored after the call too. The
    `method_slot_grow` golden test, built by the old compiler, fails on all
    five targets.
  - ✅ **Compiler cleanup** (2026-12). The float and wide literal pool,
    which held 200 entries and 4000 bytes per unit, now grows on demand.
    `typget()` grew the type table whenever it was past its *first* 50
    entries, not when it was full, so each new function type past that
    point reallocated it; it now checks the capacity like the other growth
    sites. Forty functions nothing called (the pre-IR i386 emitters
    `_zpush`...`_zcall`, the parser variants `hcomma1`, `h1lor` and
    `h1land`, `findsym`, `ssymtabfindsym` and `gggg`) and the unreachable
    i386 code after the first `return` in `ct_ADDR()` and `modstk()` are
    gone. No tracked unit's code changes on any target. These three came
    from an outside review, [`GEMINI-REVIEW.md`](GEMINI-REVIEW.md), which
    also lists its ideas that are not on this roadmap yet.

## M7 — Proof it's real 🟡

- 🟡 Port a few non-trivial programs; build a small self-contained utility in UPLNC
  - ✅ `examples/wc.e` — a faithful `wc` (lines/words/chars from stdin) written
    in UPLNC. Exercises `getchar`/EOF, a whitespace state machine, and `printf`
  - ✅ `examples/cat.e` — `cat` taking file arguments (`main(argc,argv)`,
    `fopen`/`fgetc`/`fclose`, `stderr`, exit status; `-`/no-args read stdin)
  - ✅ `examples/fmtdemo.e` — exercises every `lib/fmt.e` format feature and
    prints the library's fixed output contract (diffed byte-for-byte in `[11]`)
  - ✅ `examples/hexdump.e` — an `od`-lite (offset + 16 hex bytes + ASCII
    column) built on `lib/fmt.e`: dogfoods **varargs** (`putf`), `%08x`/`%02x`
    padding, byte handling and array-decay argument passing, in one real
    utility
  - ✅ `examples/grep.e` + `grep_match.e/.he` — the first substantial
    **multi-file utility** built by the real driver. Supports multiple files,
    stdin, `-n`/`-i`/`-v`, conventional 0/1/2 statuses, and a documented regex
    subset (literal/`.`/`^`/`$`/`*`/escaping). Pattern/line limits diagnose
    instead of truncating, and a work budget bounds pathological backtracking.
  - ✅ `examples/sort.e` + `sort_lines.e/.he` + `sort_order.e/.he` — a
    three-unit stable text sort and the first utility to own a substantial
    dynamic data set. The input unit grows both line buffers and a heap array of
    owned line pointers (with complete teardown and explicit limits of 1 MiB
    per line and 262,144 lines); the ordering unit implements bottom-up stable
    mergesort and invokes a comparator callback passed across object boundaries.
    The CLI supports multiple files/stdin, `-f` ASCII folding, `-r`, `-u`,
    combined options, and `--`; it reports conventional status 2 on input,
    output, allocation, limit, or embedded-NUL errors. Differential tests use
    `LC_ALL=C sort` as the oracle, including stable folded ordering, uniqueness,
    dynamic growth, unsigned non-ASCII bytes, and unterminated final lines.
  - ✅ `examples/calc.e` — a tiny **expression interpreter** (langc in
    miniature: scanner → recursive-descent parser → heap AST → evaluator), the
    first utility built on a **tree of heap-allocated struct nodes walked by
    methods** (`node.done()` frees subtrees, `node.count()` sizes them for
    `-n`), on mutually recursive parse functions with declared pointer
    returns, and on the new `%f` (division by zero prints IEEE `inf`/`nan`).
    Precedence/parens/unary minus, `a`–`z` double variables with assignment,
    column-accurate errors, statuses 0/1/2, an overlong-line guard — and an
    output contract designed to be **byte-identical on all five backends**
    (integer fast path bounded to the smallest target word; e-notation above
    it, since `%f`'s integer part is word-bounded). Pinned session transcript
    + per-backend FP checks in `run_tests.sh` `[11]`.
    A review follow-up made infinity detection exact, admitted the signed-word
    maximum to integer output, and added explicit embedded-NUL and stream-read
    error handling with focused regressions.
  - ✅ `examples/uplncfmt.e` — the canonical **source formatter** (the tooling
    item's other half), and a dogfood with a **verification unlike any other
    example**: because `lpp1` discards exactly the whitespace it rearranges, a
    correct formatting must compile to *byte-identical instructions*. It
    reindents to two spaces per brace depth (braces counted only outside
    strings, char literals, and comments — a single scan tracks that state),
    strips trailing whitespace, pins `#`/`%%` directives to column zero, leaves
    multi-line-comment interiors verbatim, and warns (exit 1) rather than
    emitting a line past `lpp1`'s line limit (`LINEMAX`, 1023 bytes since
    2026-10; 158 before). It is idempotent; reads
    stdin or files; `-w` rewrites atomically. **Proof:** formatting all ~140
    `.e`/`.he` sources yields identical machine code (differences appear only
    in langc's `#:` source-echo comments, discarded at assembly), and a
    compiler *built from the fully reformatted `src/`* produces byte-identical
    output on all five backends. The replacement preserves mode bits and
    symlink identity. `run_tests.sh` `[11]` pins reindentation,
    idempotence, string/comment brace safety, the overlong-line warning,
    error statuses, and the semantic-preservation sweep over the examples,
    library, and the compiler's own units.
    - ✅ **Adopted as the project's format gate** (2026-07): `-l` check mode
      lists the files whose formatting would change (implemented as a
      comparator sink behind the single output primitive, against a pristine
      input copy — byte equality *is* the canonicality test) and exits 1;
      the whole tree was reformatted once (`-w` over every tracked
      `.e`/`.he`; 14 files changed, whitespace only — verified by rebuilding
      and byte-comparing the stage-0 compiler's output before/after), and a
      `[11]` gate test runs `-l` over `git ls-files '*.e' '*.he'` on every
      suite run, so both CI test jobs enforce canonical formatting from now
      on. Byte-exact input fixtures (`fuzz/corpus/`, `tests/pp_input.e`) are
      excluded on principle.
  - All build with the stage-0 tools; wc/cat/grep/sort/calc run on all **five**
    backends (grep's matcher and sort's three units are separately linked per
    target), while fmtdemo/hexdump print byte-identical output on all five.
    Native grep/sort tests compare supported behavior with the system tools and
    pin options, file/error statuses, escaping, resource limits, dynamic
    storage, and text edge cases; gated by `run_tests.sh` `[11]`
  - ⏳ More / larger programs to keep surfacing real language and usability gaps
    — calc's findings: it is the first dogfood program that surfaced **no
    compiler bug**; the two pinches were both *design limits* it had to route
    around — methods returned `int` only (**since fixed: typed method
    returns**, see the language-gaps entry below — `calc`'s `eval()` is now
    the double-returning method it wanted to be), and `%f`'s word-bounded
    integer part (**since fixed**: `lib/fmt.e` now has `%e`, and calc uses
    it — see the stdlib entry)
  - ✅ **Typed method returns + FP method arguments** (M6, dogfood-driven by
    calc): a method slot carries the return type — `func area:double;` or the
    original type-first `func double area;` (a latent piece of the 2003
    grammar, now specified and tested) — defaulting to `int`. The slot is the
    authoritative declaration: call sites read their result type from it (so
    calls before the definition are correctly typed), definitions may repeat
    it via `: type` but must match, and calling an undeclared method is now a
    compile-time error instead of a link failure. Method calls follow the
    function argument conventions per target — doubles in FP registers on
    x86_64/arm64 (positional int/FP classification with the receiver as the
    first integer arg), raw bits in integer registers on riscv/mips, 8-byte
    stack pushes (doubles *and* long long, a fixed pre-existing gap) on i386.
    `cttype` types method calls, so enclosing expressions promote correctly.
    Struct returns, `float` returns, and variadic methods stay cleanly
    rejected. Golden `method_typed.e` runs on all five backends; conflict /
    struct-return / unknown-method diagnostics are pinned; all five
    fixpoints stay byte-identical (the compiler declares no typed methods).
- ✅ A test/benchmark suite of UPLNC programs with expected output —
  `transpiler/bench/`: five self-checking kernels (`sieve`, recursive `fib`,
  `matmul`, `strops` byte churning, `mandel` double FP), each printing and
  verifying a checksum that is deliberately word-size- and
  endianness-independent (and, for `mandel`, IEEE-double-exact — x87 i386
  agrees empirically). `bench/bench.sh` reports per-target instruction counts
  (deterministic, toolchain-free), best-of-N native wall times, and an explicit
  `checked`/`assembled`/`static` status. It probes the same compiler families as
  the driver, uses QEMU when direct execution is unavailable (including i386),
  and supports `--target` plus `--require-run` for strict automation. The
  per-backend sections of `run_tests.sh` invoke that strict mode whenever their
  toolchain is present, so all five kernels are checksum-gated on each of the
  five CI backends rather than only on the x86_64 host. This is what made the
  peephole work above measurement-driven.
- ✅ Re-host: a `langc` that runs natively on arm64 *and* targets arm64,
  fixpoint-clean — achieved via the M3 arm64 backend + the host-portability CI.
  The `test-arm64` job (native `ubuntu-24.04-arm` runner) builds stage-0 with the
  host `gcc` (a native arm64 binary) and runs `./fixpoint.sh arm64`, which on an
  `aarch64` host links with the native `gcc` (no qemu): the langc-produced
  `langc1`/`langc2` run natively and reproduce their own arm64 assembly
  byte-for-byte. Gated every CI run

---

### Suggested order

`M1` (cheap, in flight) → `M2` seam → `M3` x86_64 (drops `-m32`) → then parallel
tracks: more targets/hosts, `M4` floating point, `M5` optimization, with `M6`
usability work threaded throughout. The self-host **fixpoint** remains the
non-negotiable acceptance gate at every step.

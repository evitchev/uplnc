# Outside review: Google Gemini, December 2026

In December 2026 the author showed this repository to Google Gemini. Gemini
reviewed the code, then answered nine questions about where UPLNC could go.
This file records what it said, what was checked against the code, and how
each part affects the project.

Gemini's answers are summarized here, not copied: they run to about 80 KB,
and they lean on outside citations that nobody has checked (see
[§4](#4-what-is-wrong-or-unchecked)). The questions are quoted as they were
asked. Its code claims were checked against main at `35e4c4f`.

## 1. In short

- **Code review.** Gemini made five specific claims about the code. Three
  were real (a wasteful check, dead code and a fixed-size pool), and PR #16
  deals with all three. One was already known, and one is simply accurate.
  Acting on the review also turned up a bug Gemini had missed, which
  rejected valid code; PR #16 fixes that as well.
- **Next steps.** Its top three language items are already planned in
  ROADMAP: `static`, conditional preprocessing and typed indirect calls.
- **New ideas.** About eight of its suggestions are not in ROADMAP yet. The
  cheapest is making the driver default to the host's architecture instead
  of i386 ([§5.3](#53-new-ideas-not-in-roadmap)).
- **The speculative answers** (space missions, frontier AI, superintelligence,
  von Neumann probes, nanotechnology) change nothing in the code or the plans.
  They rest on one real property, a small self-hosting compiler with five
  targets and fixpoint checks, and they repeat the same list of gaps.
- **Accuracy.** Its byte sizes are exact, but it gets two line counts and the
  opcode count wrong, and none of its outside citations have been checked.

## 2. The code review

| Gemini's claim | Checked | Outcome |
| :--- | :--- | :--- |
| `typget()` compares with the constant `NUMTYP`, not the capacity `numtyp` | Real. Only memory was wasted: past 50 types, each new function type reallocated the type table 50 entries larger. Output was unaffected. | Fixed in PR #16. |
| Dead code: the rest of `ct_ADDR()` after its first `return`, the old i386 code after `modstk()`'s `return`, `gggg()`, the `_zret`…`_zcall` emitters, and `hcomma1`/`h1lor`/`h1land` | Real. `gggg()` also wrote a stray `#:fieldtab[ttop].next=209` comment into every `.s` file that defined a struct. | Removed in PR #16 (40 functions, 442 lines), along with `findsym` and `ssymtabfindsym`, which it did not list. No generated instruction changes. |
| The float and wide literal pool is fixed at 4000 bytes and 200 entries | Real, but it was a documented limit (LANGUAGE.md's limits table), not an overflow: 202 `double` literals stopped with "too many float literals". | The pool grows on demand since PR #16. |
| Struct fields are padded to 4 bytes off MIPS | Already known, and recorded in ROADMAP (M3) as the follow-up to PR #14. | Still open. |
| `uplnc2c.py` parses only the original subset, so `src/` must keep to it | Accurate: this is the constraint `BOOTSTRAP.md` describes, and the hard part of the conditional-preprocessing entry in ROADMAP. | No change. |

**Found while acting on it.** The temporary that sat beside the `gggg()` call
existed for a reason. When a struct's field table grew while a member was
being added, a link written straight into the table landed in the freed old
copy. Data members were protected from this; method slots were not. A method
slot that was the unit's 50th struct member (or 100th, and so on) was lost,
and valid code failed with "no such method". This bug predates the review.
PR #16 fixes it in a commit of its own, with the `method_slot_grow` golden
test, which fails on all five targets with the old compiler.

Gemini's summary of the architecture (the stage-0 seed and fixpoints, the
`starget`/`scode` seam, literals handed to the assembler, measured
optimizations, the IDE as dogfooding) matches the repository's own documents
in substance; its figures are corrected in [§4](#4-what-is-wrong-or-unchecked).

## 3. The nine questions

Each entry gives the question, the gist of Gemini's answer, and what it means
for the project.

### 3.1 "How can UPLNC become a widely used and useful language?"

**Gemini:** first remove the practical blockers:
- interoperability with C, through fixed-width integer types and a
  C-compatible struct layout;
- multi-file ergonomics: `static`, `#ifdef`, incremental builds;
- typed indirect calls;
- one native `uplnc` command that defaults to the host architecture, with
  prebuilt releases.

Then own a niche, such as an auditable, bootstrappable multi-target
toolchain, with the Turbo-style IDE as its showcase. Finally, grow a small
library, write a 15-minute guide, and promise a stable v1.0.

**For the project:** `static`, conditional preprocessing and typed indirect
calls are already ⏳ in ROADMAP M6, with the same IDE motivations it cites (the
five private string-length helpers; `gdb.he` and `mi.he`). New ideas: the
host-default driver, fixed-width types, a C layout mode, packaging, a guide
and a stability contract.

### 3.2 "Will building an IDE for UPLNC similar to VisualStudio, PyCharm, the Borland Pascal/C++ for Windows IDE, or Eclipse (or another popular IDE) help for the usefulness, usability and the adoption of UPLNC?"

**Gemini:** no to a large GUI IDE, which even well-funded languages do not
build. To reach users in the editors they already have, write a language
server and a syntax grammar. Finish the existing TUI IDE as the zero-setup
showcase. Debugging in other editors can go through gdb, using the DWARF that
`-g` already emits.

**For the project:** this agrees with [`IDE.md`](IDE.md)'s direction. The
language server is new: ROADMAP's "editor support" names only the TUI IDE. A
server would need langc to report symbols and diagnostics in a
machine-readable form, which it does not do today.

### 3.3 "In the era of AI agentic coding replacing manual coding, how can UPLNC be relevant and compete with AI agentic coding, or co-exist with AI agentic coding, or have symbiosis with AI agentic coding (having mutual beneficial effects)?"

**Gemini:** the two can co-exist. The whole specification and compiler fit in
a model's context, builds are fast, and the checks are deterministic
(fixpoints, sanitizers, the formatter). Agents are tripped up in two ways:
- habits from C, such as `//` comments, `void`, `static`, and a 32-bit `int`;
- loose checks: no prototype-based argument checking, untyped indirect calls,
  and undeclared names that become external symbols.

It proposes three remedies:
- a short sheet of how UPLNC differs from C;
- a single command that runs every check;
- stricter errors.

**For the project:** the undeclared-name hazard is real. ROADMAP's
*Undeclared identifiers* entry exists because a block local used outside its
block, under a libc name (`time`), linked and ran without a word. Two of its
asks are new:
- prototype-based argument type checking (LANGUAGE.md §7 says it is not
  done);
- an option that turns the undeclared-identifier warning into an error.

A divergences sheet would serve human C programmers as much as agents;
LANGUAGE.md §15 already has the list it would draw on.

### 3.4 "How can UPLNC be applied in designing an OS kernel?"

**Gemini:** UPLNC is already freestanding: no runtime, and with `-g` its
unwind tables go to `.debug_frame` (confirmed: `langc` emits
`.cfi_sections .debug_frame`). Four gaps should sit behind a small assembly
layer:
- no inline assembly;
- no `volatile`;
- no 16-bit or 32-bit integers on 64-bit targets, and no packed structs;
- no atomics or memory barriers.

It sketches an `arch/`, `mm/`, `kern/` layout, and asks for driver support
for `-nostdlib` and a linker script.

**For the project:** README confirms the kernel origin (the 2004 project was
"language + tools + OS kernel + utilities"). The `volatile` point is a real
hazard. Store-load forwarding and register promotion (M5) mean a loop that
polls a device register through a plain pointer can be miscompiled, so such
access must go through assembly routines. New ideas: freestanding flags in
the driver, and fixed-width types (as in §3.1).

### 3.5 "How can UPLNC be applied in a space mission?"

**Gemini:** a small, auditable compiler suits flight-software assurance, with
inspectable timing and riscv64 as the industry's direction. It suggests
system-controller and command-handling firmware, and ground simulation on
x86_64 before cross-compiling. The gaps are the same as in §3.4, plus
stricter checks.

**For the project:** no change. The answer also drew on the author's
interests from outside this repository; that part is left out here.

### 3.6 "How can UPLNC be applied in training/building more and more capable frontier AIs, thus furthering the AI frontier?"

**Gemini:** UPLNC could serve research in four ways:
- a benchmark that models are unlikely to have memorized, because the
  language is niche and differs from C;
- a cheap, hard-to-game verifier for reinforcement learning: five targets
  that must agree, sanitizers, and fixpoints;
- a sandbox for self-improvement loops, such as an optimizer that changes
  `codegen.e`, is scored by `bench/`, and is gated by `fixpoint.sh`;
- a small trusted base that can be audited.

It warns that the scripts doing the scoring must sit outside what the agent
can write to.

**For the project:** these are research uses of UPLNC, not roadmap items. The
part that applies today is the discipline this repository already follows: a
compiler change is trusted because of the gates (the suite, five fixpoints,
the sanitizer pass, and the old-versus-new snapshot), not because of who or
what wrote it. The answer also mentioned the author's own hardware; that is
left out here.

### 3.7 "How can UPLNC be applied in building RSI (Recursively Self Improving) ASI (Artificial Super Intelligence)?"

**Gemini:** no language yields superintelligence. What UPLNC offers is a small
substrate that can be verified, through:
- *diverse double-compiling* (Wheeler, 2005): build the same compiler source
  with independent C compilers and hosts, and compare the results;
- an IR small enough, at 151 opcodes, to give a machine-checked semantics in
  Lean or Rocq;
- inspection from outside a running program, through gdb/MI.

It repeats the list of gaps, and it is clear that compiler proofs say nothing
about an AI's goals.

**For the project:** one cheap idea is new, a compiler-diversity check in CI.
Hosts are already diverse: the fixpoint runs natively on x86_64 and arm64,
and under QEMU on the other targets (M1). Every stage-0 build uses gcc,
though. Building stage 0 with clang as well, and requiring identical output,
would add compiler diversity. Formal semantics is long-term research, not a
plan. The answer also names an ISA design and a language-construct idea that
are not in this repository; they do not describe UPLNC.

### 3.8 "How can UPLNC be applied in building a von Neumann probe?"

**Gemini:** the hard problems are physical. UPLNC could be the probe's small
"software genome". It says the core compiler sources are 372,412 bytes, which
is exact for main at `35e4c4f`. The fixpoints would check each rebuilt copy,
and the backends could be retargeted to simpler processors. The real gap is a
cold start. Bootstrapping needs Python 3 for `uplnc2c.py`, a C compiler for
stage 0, and Perl for `langdrv.pl`. It suggests a binary seed chain in the
style of *live-bootstrap* and *stage0-posix*, and a native driver.

**For the project:** the cold-start description is accurate. A bootstrap with
no Python and no Perl would be large, and it is an idea only. Replacing the
Perl driver overlaps §3.1.

### 3.9 "How can UPLNC be applied in building self-repairing robots using nanotechnology, e.g. atomically-precise molecular machines (ribosome-class nanobots, emergent swarm intelligence)?"

**Gemini:** a compiled binary cannot run on a molecular machine. It suggests
three uses:
- a backend that lowers a pointer-free scalar subset of UPLNC to chemical
  reaction networks (after CRN++);
- tiny controllers for swarm agents;
- real-time firmware for scanning-probe instruments.

It repeats the size figures and the gaps.

**For the project:** no change. A chemical backend is a curiosity outside the
project's scope.

## 4. What is wrong or unchecked

**Wrong in Gemini's description of the repository**

| Gemini's figure | Actual |
| :--- | :--- |
| `uplnc2c.py` is about 450 lines | 1,200 lines (its 41.7 KB is right) |
| The compiler is about 7,000 lines | 11,501 lines on `35e4c4f` (`langc.e` 7,445, `codegen.e` 4,056); 11,075 after PR #16 |
| About 160 `CD_` opcodes (several answers) | 151; the §3.9 answer has it right |

Its byte sizes are right: `langc.e` 204,673 on `35e4c4f`, `codegen.e` 134,942,
`LANGUAGE.md` 37,795, and the core sources 372,412. So are the 63-character
identifier limit, the 1023-byte line limit and the ~240k fuzzed cases.

**Not checked.** The answers are dotted with `[cite: N]` markers, which point
to Gemini's own source list; that list was not included. Its outside
citations have not been checked. Some are works known from before 2026,
though their details as Gemini gives them were not checked:
- Wheeler's diverse double-compiling;
- the Löbian obstacle;
- the 1980 NASA study *Advanced Automation for Space Missions*;
- CRN++;
- live-bootstrap and stage0-posix;
- the Darwin Gödel Machine and AI CUDA Engineer reports of 2025.

Many others are dated 2026 and could not be confirmed at all:
- OpenAI dropping SWE-bench Verified;
- CangjieBench;
- CertiRocq;
- VessaCC;
- the late-2026 arXiv numbers;
- the dated hardware and nanotechnology results.

Treat all of them as leads to look up, not as facts.

## 5. What this means for the project

### 5.1 Done

PR #16 fixes the method-slot bug and the three code findings: `typget()`,
the literal pool and the dead code. All five fixpoints hold, and the
old-versus-new snapshot shows no generated instruction changing.

### 5.2 Already planned, now with outside support

- `static` for file-private names (ROADMAP M6, ⏳).
- Conditional preprocessing, and how stage 0 copes with it (M6, ⏳).
- Typed indirect calls (M6, ⏳).
- Natural struct-field alignment off MIPS (M3, open after PR #14).
- IDE slice 2c, the watch and call-stack windows ([`IDE.md`](IDE.md) §7.1).

### 5.3 New ideas not in ROADMAP

These are candidates, not commitments, roughly cheapest first:

1. **Driver defaults to the host's architecture.** `langdrv.pl` starts from
   `i386`, and README tells x86_64 users to pass `-march=x86_64`. The tree's
   own callers (the suite, `bench.sh`, the IDE) already pass `-march`, so the
   change would mainly help people building by hand.
2. **Stricter checks.**
   - An option that makes the undeclared-identifier warning an error.
   - Prototype-based checking of argument types, beyond today's argument
     counts.
3. **A page for C programmers** that lists how UPLNC differs from C, drawn
   from LANGUAGE.md §15. It would help coding agents too.
4. **Compiler diversity in CI.** Build stage 0 with clang as well as gcc, and
   require identical output.
5. **Freestanding builds.**
   - Driver passthrough for `-nostdlib` and a linker script.
   - A short note on doing device access, atomics and barriers in assembly
     routines, since `volatile` and inline assembly are unsupported.
6. **Fixed-width integer types**, and a C-compatible struct layout. These are
   language changes; the layout joins the field-alignment item above.
7. **A language server and a syntax grammar**, so other editors can use
   UPLNC alongside the TUI IDE.
8. **Packaging and stability.**
   - A native driver binary and prebuilt releases.
   - A v1.0 stability promise for the language.
   - In the long run, a cold-start bootstrap without Python or Perl.

### 5.4 Out of scope

The answers on space missions, frontier AI, superintelligence, von Neumann
probes and nanotechnology change nothing in the code or the plans. What they
add is a reason the existing gates matter: a change is trusted because it
passes them, and whatever makes the change must not be able to alter them.

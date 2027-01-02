#!/usr/bin/env bash
# Smoke + functional tests for the uplnc2c transpiler.
set -uo pipefail
cd "$(dirname "$0")/.."

TDIR=$(pwd)              # absolute transpiler dir (for tools)
SRC=../src
SRCDIR=$(cd "$SRC" && pwd)
DRIVER="$SRCDIR/langdrv.pl"
fail=0
pass=0
ok()   { echo "  ok   - $1"; pass=$((pass+1)); }
bad()  { echo "  FAIL - $1"; fail=$((fail+1)); }
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/uplnc-tests.XXXXXX")
trap 'rm -rf "$TMPD"' EXIT

buildgrep() { # $1 = target, $2 = output binary
    perl "$DRIVER" "-march=$1" -o "$2" \
        ../examples/grep.e ../examples/grep_match.e ../lib/fmt.e
}

buildsort() { # $1 = target, $2 = output binary
    perl "$DRIVER" "-march=$1" -o "$2" \
        ../examples/sort.e ../examples/sort_lines.e ../examples/sort_order.e
}

buildcalc() { # $1 = target, $2 = output binary
    perl "$DRIVER" "-march=$1" -o "$2" ../examples/calc.e ../lib/fmt.e
}

# one FP-heavy calc line per backend: %f formatting and IEEE inf must agree
# with the pinned host transcript byte-for-byte on every target
checkcalc() { # $1 = target label, $2 = binary, $3 = runner prefix (may be "")
    local got want rc
    got=$(printf 'x = 2.5\n3*(x-0.5)-1\n0.1+0.2\n1/0\n' | $3 "$2")
    rc=$?
    want=$(printf '2.500000\n5\n0.300000\ninf\n')
    [ "$rc" = 0 ] && [ "$got" = "$want" ] \
        && ok "$1 calc evaluates FP identically" \
        || bad "$1 calc FP evaluation"
}

gatebenches() { # $1 = target whose toolchain/runner was proven above
    local arch="$1" log="$TMPD/uplnc_bench_$1.log"
    if bash bench/bench.sh --target "$arch" --no-time --require-run >"$log" 2>&1; then
        ok "$arch benchmark kernels compile, run, and self-check"
    else
        bad "$arch benchmark kernels"
        tail -8 "$log" | sed 's/^/         /'
    fi
}

# Functions and initialized data ask for 16 bytes. On arm64 and riscv
# ".align n" means 2^n, so ".align 16" once padded each function to 64 KiB.
# $3 is the initarr.e assembly the golden-program loop left behind.
gatealign() { # $1 = target, $2 = its gcc command, $3 = initarr.e assembly
    local obj="$TMPD/uplnc_$1_align.o" al=""
    if $2 -c "$3" -o "$obj" 2>/dev/null; then
        al=$(readelf -SW "$obj" | awk '{for(i=1;i<NF;i++)
            if($i==".text"||$i==".data")printf "%s=%s ",$i,$NF}')
    fi
    if [ "$al" = ".text=16 .data=16 " ]; then
        ok "$1 aligns functions and data to 16 bytes"
    else
        bad "$1 section alignment (${al:-no object})"
    fi
}

echo "[1] transpile every UPLNC source without error"
for f in tlangc.he codegen.he lpp1.e codegen.e langc.e autodyn.e grph.e; do
    if python3 uplnc2c.py "$SRC/$f" -I "$SRC/tlangc.he" -I "$SRC/codegen.he" \
            >/dev/null 2>"$TMPD/uplnc2c.err"; then
        ok "transpile $f"
    else
        bad "transpile $f -> $(tail -1 "$TMPD/uplnc2c.err")"
    fi
done

echo "[2] build the stage-0 tools"
if ./build.sh >"$TMPD/uplnc_build.log" 2>&1; then
    ok "build.sh"
else
    bad "build.sh (see $TMPD/uplnc_build.log)"
fi

echo "[2b] compiler driver handles build modes and multi-file programs"
case "$(uname -m)" in
    x86_64)  DRVARCH=x86_64 ;;
    i?86)    DRVARCH=i386 ;;
    aarch64) DRVARCH=arm64 ;;
    riscv64) DRVARCH=riscv64 ;;
    mips64)  DRVARCH=mips64 ;;
    ppc64le) DRVARCH=ppc64le ;;
    *)       DRVARCH=x86_64 ;;
esac
# Build for the HOST's own target. Every test that LINKS or RUNS a binary must
# go through this: the suite also runs on a native arm64 runner, where an
# -march=x86_64 build cannot be linked, let alone executed. Only compile-only
# "$LANGC" invocations that inspect diagnostics or emitted assembly text may
# name a fixed target, because those are host-independent by construction.
hostbuild() {
    hb_out=$1; shift
    perl "$DRIVER" "-march=$DRVARCH" -o "$hb_out" "$@"
}
DRVSPACE="$TMPD/uplnc driver space"
mkdir -p "$DRVSPACE"
printf 'func main(){return 42;}\n' > "$DRVSPACE/hello world.e"
if (cd "$DRVSPACE" && perl "$DRIVER" "-march=$DRVARCH" -o "hello world" "hello world.e" \
        >driver.out 2>driver.err); then
    "$DRVSPACE/hello world"; rc=$?
    [ "$rc" = 42 ] && ok "driver links a source whose path contains spaces" \
                       || bad "driver linked program exits $rc, want 42"
    if [ ! -s "$DRVSPACE/driver.out" ] && ! grep -q '^+ ' "$DRVSPACE/driver.err"; then
        ok "driver is quiet by default"
    else
        bad "driver is quiet by default"
    fi
else
    bad "driver links a source whose path contains spaces"
fi

if (cd "$DRVSPACE" && perl "$DRIVER" "-march=$DRVARCH" -S -o "hello world.s" "hello world.e" \
        >driver_S.out 2>driver_S.err) && grep -q '^main:' "$DRVSPACE/hello world.s"; then
    ok "driver -S emits assembly"
else
    bad "driver -S emits assembly"
fi
if (cd "$DRVSPACE" && perl "$DRIVER" "-march=$DRVARCH" -c -o "hello world.o" "hello world.s" \
        >driver_c.out 2>driver_c.err) && [ -s "$DRVSPACE/hello world.o" ]; then
    ok "driver -c assembles to an object"
else
    bad "driver -c assembles to an object"
fi
if (cd "$DRVSPACE" && perl "$DRIVER" "-march=$DRVARCH" -o relink "hello world.o" \
        >driver_obj.out 2>driver_obj.err); then
    "$DRVSPACE/relink"; rc=$?
    [ "$rc" = 42 ] && ok "driver links an existing object" \
                       || bad "driver object link exits $rc, want 42"
else
    bad "driver links an existing object"
fi

if perl "$DRIVER" "-march=$DRVARCH" -o "$DRVSPACE/fmtdemo" \
        ../examples/fmtdemo.e ../lib/fmt.e >"$DRVSPACE/multi.out" 2>"$DRVSPACE/multi.err" \
        && timeout 5 "$DRVSPACE/fmtdemo" >"$DRVSPACE/fmtdemo.out" \
        && grep -q '^int: 42 -7 0$' "$DRVSPACE/fmtdemo.out"; then
    ok "driver compiles and links multiple UPLNC sources"
else
    bad "driver compiles and links multiple UPLNC sources"
fi

printf '#include <stdint.h>\nintptr_t canswer(void){return 42;}\n' \
    > "$DRVSPACE/helper unit.C"
printf 'func canswer();\nfunc main(){return canswer();}\n' \
    > "$DRVSPACE/c caller.e"
if (cd "$DRVSPACE" && perl "$DRIVER" "-march=$DRVARCH" -o "c caller" \
        "c caller.e" "helper unit.C" >driver_C.out 2>driver_C.err) \
        && "$DRVSPACE/c caller"; [ $? = 42 ]; then
    ok "driver compiles accepted uppercase .C inputs as C"
else
    bad "driver uppercase .C language selection"
fi
if (cd "$DRVSPACE" && perl "$DRIVER" "-march=$DRVARCH" -c -o "helper unit.o" \
        "helper unit.C" >driver_Cc.out 2>driver_Cc.err \
        && perl "$DRIVER" "-march=$DRVARCH" -o "c object caller" \
            "c caller.e" "helper unit.o" >driver_Co.out 2>driver_Co.err) \
        && "$DRVSPACE/c object caller"; [ $? = 42 ]; then
    ok "driver -c compiles accepted uppercase .C inputs as C"
else
    bad "driver -c uppercase .C language selection"
fi

printf 'func main(){return (1 + ;}\n' > "$DRVSPACE/bad.e"
printf 'preserve-existing-output\n' > "$DRVSPACE/bad.s"
if perl "$DRIVER" "-march=$DRVARCH" -S -o "$DRVSPACE/bad.s" "$DRVSPACE/bad.e" \
        >"$DRVSPACE/bad.out" 2>"$DRVSPACE/bad.err"; then
    bad "driver propagates compiler failure"
elif grep -q "compiling .*bad.e.* failed" "$DRVSPACE/bad.err"; then
    ok "driver propagates compiler failure"
else
    bad "driver compiler failure diagnostic"
fi
if grep -qx 'preserve-existing-output' "$DRVSPACE/bad.s"; then
    ok "driver preserves an existing output after failure"
else
    bad "driver preserves an existing output after failure"
fi

if perl "$DRIVER" "-march=$DRVARCH" -c -o "$DRVSPACE/both.o" \
        "$DRVSPACE/hello world.e" "$DRVSPACE/bad.e" \
        >"$DRVSPACE/invalid.out" 2>"$DRVSPACE/invalid.err"; then
    bad "driver rejects one -o output for multiple -c inputs"
elif grep -q 'requires exactly one input' "$DRVSPACE/invalid.err"; then
    ok "driver rejects one -o output for multiple -c inputs"
else
    bad "driver multiple-input -o diagnostic"
fi

if (cd "$DRVSPACE" && perl "$DRIVER" -v "-march=$DRVARCH" -S -o verbose.s "hello world.e" \
        >verbose.out 2>verbose.err) \
        && grep -q '^+ .*lpp1' "$DRVSPACE/verbose.err" \
        && grep -q "^+ .*langc.*-march=$DRVARCH" "$DRVSPACE/verbose.err"; then
    ok "driver -v reports the frontend commands"
else
    bad "driver -v reports the frontend commands"
fi

echo "[3] lpp1 preprocessor behaves correctly"
LPP=build/lpp1
if [ -x "$LPP" ]; then
    out=$("$LPP" tests/pp_input.e 2>/dev/null)
    echo "$out" | grep -q 'int hello\[3\];'        && ok "macro substitution (GREETING/N)" || bad "macro substitution"
    echo "$out" | grep -q 'literal #define stays'  && ok "string literals preserved"        || bad "string literals"
    echo "$out" | grep -vq 'a comment'             && ok "comments stripped"                 || bad "comments stripped"

    # identifiers hold up to 63 characters (NAMEMAX); a 64th is diagnosed
    id63=$(printf '%063d' 0 | tr 0 a)
    printf '#define %s 1\n' "${id63}b" > "$TMPD/uplnc_pp_longid.e"
    if "$LPP" "$TMPD/uplnc_pp_longid.e" > "$TMPD/uplnc_pp_longid.out" 2>"$TMPD/uplnc_pp_longid.err"; then
        bad "lpp1 long identifier exits nonzero"
    elif grep -q 'identifier too long' "$TMPD/uplnc_pp_longid.err"; then
        ok "lpp1 long identifier diagnosed"
    else
        bad "lpp1 long identifier diagnostic"
    fi
    printf '#define %s 17\nreturn %s;\n' "$id63" "$id63" > "$TMPD/uplnc_pp_maxid.e"
    "$LPP" "$TMPD/uplnc_pp_maxid.e" 2>/dev/null | grep -qx 'return 17;' \
        && ok "lpp1 substitutes a 63-character macro name" \
        || bad "lpp1 63-character macro name"

    # a physical line holds 1023 bytes (LINEMAX); a 1024th is diagnosed
    longline=$(printf '%01024d' 0 | tr 0 ';')
    printf '%s\n' "$longline" > "$TMPD/uplnc_pp_longline.e"
    if "$LPP" "$TMPD/uplnc_pp_longline.e" > "$TMPD/uplnc_pp_longline.out" 2>"$TMPD/uplnc_pp_longline.err"; then
        bad "lpp1 long line exits nonzero"
    elif grep -q 'input line too long' "$TMPD/uplnc_pp_longline.err"; then
        ok "lpp1 long line diagnosed"
    else
        bad "lpp1 long line diagnostic"
    fi

    # Quoted includes resolve relative to the including file, independently of cwd.
    RELINC="$TMPD/uplnc_relinc/abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz"
    mkdir -p "$RELINC"
    printf '#define RELVALUE 42\n' > "$RELINC/value.he"
    printf '#include "value.he"\nfunc main(){return RELVALUE;}\n' > "$RELINC/main.e"
    if "$LPP" "$RELINC/main.e" > "$TMPD/uplnc_relinc.out" 2>"$TMPD/uplnc_relinc.err" \
            && grep -q 'return 42' "$TMPD/uplnc_relinc.out"; then
        ok "lpp1 quoted include is relative to the including file"
    else
        bad "lpp1 relative quoted include"
    fi
    printf '#include "missing.he"\n' > "$RELINC/missing_main.e"
    if "$LPP" "$RELINC/missing_main.e" > /dev/null 2>"$TMPD/uplnc_relmissing.err"; then
        bad "lpp1 missing relative include exits nonzero"
    elif grep -Fq "$RELINC/missing_main.e:1:" "$TMPD/uplnc_relmissing.err"; then
        ok "lpp1 missing include is attributed to the including file"
    else
        bad "lpp1 missing include location"
    fi
else
    bad "lpp1 not built"
fi

echo "[4] langc compiles a program to i386 assembly"
LANGC=build/langc
if [ -x "$LANGC" ] && [ -x "$LPP" ]; then
    # a+2 with a variable (constant folding would collapse a literal 40+2 to 42)
    printf 'func main()\n{\n  var int:a;\n  var int:x;\n  a=40;\n  x=a+2;\n  return x;\n}\n' > "$TMPD/uplnc_t1.e"
    asm=$("$LPP" "$TMPD/uplnc_t1.e" 2>/dev/null | "$LANGC" 2>/dev/null)
    echo "$asm" | grep -q '^main:'           && ok "emits a 'main:' label"        || bad "emits 'main:'"
    echo "$asm" | grep -q 'addl %edx, %eax'  && ok "compiles a+2 to add"          || bad "compiles a+2"
    echo "$asm" | grep -qE '(^|[^0-9])0 error\(s\)'       && ok "reports 0 errors"             || bad "reports 0 errors"
else
    bad "langc not built"
fi

echo "[4b] langc rejects malformed input without crashing"
if [ -x "$LANGC" ] && [ -x "$LPP" ]; then
    printf 'func main(){ return (1 + ; }\n' > "$TMPD/uplnc_bad_syntax.e"
    if "$LPP" "$TMPD/uplnc_bad_syntax.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_bad_syntax.s" 2>"$TMPD/uplnc_bad_syntax.err"; then
        bad "bad syntax exits nonzero"
    elif grep -q 'Error:wrong expression' "$TMPD/uplnc_bad_syntax.s"; then
        ok "bad syntax exits nonzero"
    else
        bad "bad syntax diagnostic"
    fi

    # A structure may not contain itself by value (that would recurse
    # forever in layout); a self-reference through a pointer stays legal.
    printf 'struct S{S value;};\nfunc main(){return 42;}\n' > "$TMPD/uplnc_self_field.e"
    if "$LPP" "$TMPD/uplnc_self_field.e" 2>/dev/null \
            | timeout 10 "$LANGC" -march=x86_64 > "$TMPD/uplnc_self_field.s" 2>"$TMPD/uplnc_self_field.err"; then
        bad "self-containing struct exits nonzero"
    elif grep -q 'contains itself' "$TMPD/uplnc_self_field.err"; then
        ok "self-containing struct rejected without a crash"
    else
        bad "self-containing struct diagnostic"
    fi

    printf 'func main(){var == 1;}\n' > "$TMPD/uplnc_bad_local_init.e"
    if "$LPP" "$TMPD/uplnc_bad_local_init.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_bad_local_init.s" 2>"$TMPD/uplnc_bad_local_init.err"; then
        bad "nameless local initializer exits nonzero"
    elif grep -q 'expected name of variable' "$TMPD/uplnc_bad_local_init.err"; then
        ok "nameless local initializer rejected without a store"
    else
        bad "nameless local initializer diagnostic"
    fi

    # array/string initializer diagnostics: every malformed form is rejected
    # with its own message and without a crash
    cat > "$TMPD/uplnc_bad_arrinit.e" <<'BADEOF'
var [2]int:a = {1,2,3};
var [3]char:s = "abc";
var [2]int:b = {1.5,2};
var [2]int:c = "ab";
var [2]*char:d = {1.5};
var [2][2]int:e = {1};
struct pt{int x;};
var q:pt = {1};
func main()
{
  var [2]int:l = {1,2,3};
  var [2]char:t = "xy";
  return 0;
}
BADEOF
    if "$LPP" "$TMPD/uplnc_bad_arrinit.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > /dev/null 2>"$TMPD/uplnc_bad_arrinit.err"; then
        bad "malformed array initializers exit nonzero"
    elif grep -q 'too many initializer elements' "$TMPD/uplnc_bad_arrinit.err" \
            && grep -q 'string initializer does not fit' "$TMPD/uplnc_bad_arrinit.err" \
            && grep -q 'a float initializer on an integer global' "$TMPD/uplnc_bad_arrinit.err" \
            && grep -q 'a string initializes a char array' "$TMPD/uplnc_bad_arrinit.err" \
            && grep -q 'a pointer initializer needs an integer or a string literal' "$TMPD/uplnc_bad_arrinit.err" \
            && grep -q 'nested array and struct initializers are not supported' "$TMPD/uplnc_bad_arrinit.err" \
            && grep -q 'structs cannot be initialized yet' "$TMPD/uplnc_bad_arrinit.err"; then
        ok "array initializer misuse is diagnosed per form"
    else
        bad "array initializer diagnostics"
    fi

    # `[]` inference: every misuse is diagnosed with its own message and
    # without a crash. `[]` is legal only as the outermost constructor of a
    # declaration that carries an initializer. Each case is compiled on its
    # own, so one form's error recovery cannot mask another's diagnostic.
    infer_bad_ok=1
    while IFS='|' read -r label want src; do
        [ -z "$label" ] && continue
        printf '%b\n' "$src" > "$TMPD/uplnc_bad_infer.e"
        if "$LPP" "$TMPD/uplnc_bad_infer.e" 2>/dev/null \
                | "$LANGC" -march=x86_64 > /dev/null 2>"$TMPD/uplnc_bad_infer.err"; then
            echo "         $label: compiled without an error"
            infer_bad_ok=0
        elif ! grep -q "$want" "$TMPD/uplnc_bad_infer.err"; then
            echo "         $label: wanted '$want', got $(grep -o 'Error:.*' "$TMPD/uplnc_bad_infer.err" | head -1)"
            infer_bad_ok=0
        fi
    done <<'INFEREOF'
global no initializer|needs an initializer to infer|var []int:a;\nfunc main(){return 0;}
local no initializer|needs an initializer to infer|func main(){var []int:a;return 0;}
several declarators|needs a single declarator|var []int:a,b = {1,2};\nfunc main(){return 0;}
nested array|allowed only on a declaration|var [2][]int:a = {1};\nfunc main(){return 0;}
pointer to inferred|allowed only on a declaration|var *[]int:a = {1};\nfunc main(){return 0;}
struct field|allowed only on a declaration|struct s{[]int x;};\nfunc main(){return 0;}
parameter|allowed only on a declaration|func f(a:[]int){return 0;}\nfunc main(){return 0;}
sizeof|allowed only on a declaration|func main(){return sizeof([]int);}
global empty list|an empty initializer list|var []int:a = {};\nfunc main(){return 0;}
local empty list|an empty initializer list|func main(){var []int:a = {};return 0;}
scalar initializer|needs { } or a string literal|var []int:a = 5;\nfunc main(){return 0;}
extern dimension mismatch|conflicting types|var extern [1]int:a;\nvar []int:a = {1,2,3};\nfunc main(){return 0;}
INFEREOF
    # ... and the inverse: a prior declaration that matches the INFERRED
    # dimension must be accepted (it is compared against [3], never against
    # the provisional [1] the type parser hands out).
    printf 'var extern [3]int:a;\nvar []int:a = {1,2,3};\nfunc main(){return 0;}\n' \
        > "$TMPD/uplnc_infer_extern.e"
    if "$LPP" "$TMPD/uplnc_infer_extern.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > /dev/null 2>"$TMPD/uplnc_infer_extern.err"; then
        ok "[] matches a prior declaration of the inferred dimension"
    else
        bad "[] extern compatibility: $(grep -o 'Error:.*' "$TMPD/uplnc_infer_extern.err" | head -1)"
    fi

    # An inferred local is visible inside its own initializer, like every
    # other local (LANGUAGE.md 6.1): a self-reference must NOT silently bind
    # an outer name of the same spelling. Both forms must agree.
    printf 'var [1]int:a = {40};\nfunc main(){var []int:a = {2,a[0]};return a[1];}\n' \
        > "$TMPD/uplnc_infer_scope.e"
    printf 'var [1]int:a = {40};\nfunc main(){var [2]int:a = {2,a[0]};return a[1];}\n' \
        > "$TMPD/uplnc_infer_scope_fixed.e"
    # built for the HOST's own target: this suite also runs on a native arm64
    # runner, where an -march=x86_64 binary cannot be linked or run
    if perl "$DRIVER" "-march=$DRVARCH" -o "$TMPD/uplnc_infer_scope" \
            "$TMPD/uplnc_infer_scope.e" >/dev/null 2>&1 \
            && perl "$DRIVER" "-march=$DRVARCH" -o "$TMPD/uplnc_infer_scope_fixed" \
            "$TMPD/uplnc_infer_scope_fixed.e" >/dev/null 2>&1; then
        "$TMPD/uplnc_infer_scope"; scope_inf=$?
        "$TMPD/uplnc_infer_scope_fixed"; scope_fix=$?
        [ "$scope_inf" = "$scope_fix" ] \
            && ok "an inferred local is in scope inside its own initializer" \
            || bad "[] scope: inferred gave $scope_inf, fixed-size gave $scope_fix"
    else
        bad "[] initializer scope test build"
    fi

    # A multiline inferred declaration is dated at its declaration line, not
    # at the initializer's closing brace.
    printf 'func main()\n{\n  var []int:un = {\n    1,\n    2\n  };\n  return 0;\n}\n' \
        > "$TMPD/uplnc_infer_line.e"
    "$LPP" "$TMPD/uplnc_infer_line.e" 2>/dev/null \
        | "$LANGC" -march=x86_64 > /dev/null 2>"$TMPD/uplnc_infer_line.err"
    if grep -q ':3: Warning:unused variable' "$TMPD/uplnc_infer_line.err"; then
        ok "[] diagnostics cite the declaration line"
    else
        bad "[] declaration line: $(grep -o '[0-9]*: Warning:.*' "$TMPD/uplnc_infer_line.err" | head -1)"
    fi
    [ "$infer_bad_ok" = 1 ] \
        && ok "[] inference misuse is diagnosed per form" \
        || bad "[] inference diagnostics"

    # the inferred dimension is the real one: exactly the listed elements, no
    # zero-filled tail, and a string takes its bytes plus the NUL
    printf 'var []int:t3 = {7,8,9};\nvar []char:s3 = "ab";\nfunc main(){return 0;}\n' \
        > "$TMPD/uplnc_infer_lay.e"
    "$LPP" "$TMPD/uplnc_infer_lay.e" 2>/dev/null \
        | "$LANGC" -march=x86_64 > "$TMPD/uplnc_infer_lay.s" 2>/dev/null
    if [ "$(awk '/^t3:/{f=1;next} /^s3:/{f=0} f&&/\.quad/{n++} END{print n+0}' \
                "$TMPD/uplnc_infer_lay.s")" = 3 ] \
            && [ "$(awk '/^s3:/{f=1;next} /\.text/{f=0} f&&/\.byte/{n++} END{print n+0}' \
                "$TMPD/uplnc_infer_lay.s")" = 3 ] \
            && ! grep -q '\.zero' "$TMPD/uplnc_infer_lay.s"; then
        ok "[] lays down exactly the initializer's elements"
    else
        bad "[] inferred global layout"
    fi

    # layout: a const *char table lands in .rodata with pool addresses, a
    # mutable global array in .data with a zero-filled tail
    printf 'var const [2]*char:tt = {"a","b"};\nvar [4]int:zz = {7};\nfunc main(){return 0;}\n' \
        > "$TMPD/uplnc_arrinit_lay.e"
    "$LPP" "$TMPD/uplnc_arrinit_lay.e" 2>/dev/null \
        | "$LANGC" -march=x86_64 > "$TMPD/uplnc_arrinit_lay.s" 2>/dev/null
    if awk '/rodata/{ro=1} /^tt:/{intt=ro} intt&&/\.quad \.L[0-9]+\+/{seen=1} /^zz:/{intt=0}
            END{exit !seen}' "$TMPD/uplnc_arrinit_lay.s" \
            && grep -A3 '^zz:' "$TMPD/uplnc_arrinit_lay.s" | grep -q '\.zero 24'; then
        ok "const tables land in .rodata; mutable tails are zero-filled"
    else
        bad "array initializer layout"
    fi

    # A wide literal is a target-word int on 64-bit targets and may initialize
    # pointers there. The same source must be rejected for a 32-bit pointer.
    cat > "$TMPD/uplnc_wide_ptr_init.e" <<'WIDEPTR'
var *int:wp = 4294967296;
var [1]*int:wpa = {4294967296};
func main(){return 0;}
WIDEPTR
    wide_ptr_ok=1
    for arch in x86_64 arm64 riscv64 mips64 ppc64le; do
        if ! "$LPP" "$TMPD/uplnc_wide_ptr_init.e" 2>/dev/null \
                | "$LANGC" "-march=$arch" > "$TMPD/uplnc_wide_ptr_$arch.s" 2>/dev/null \
                || ! grep -A1 '^wp:' "$TMPD/uplnc_wide_ptr_$arch.s" | grep -q '\.quad 4294967296' \
                || ! grep -A1 '^wpa:' "$TMPD/uplnc_wide_ptr_$arch.s" | grep -q '\.quad 4294967296'; then
            wide_ptr_ok=0
            break
        fi
    done
    [ "$wide_ptr_ok" = 1 ] \
        && ok "wide pointer initializers compile on 64-bit targets" \
        || bad "wide pointer initializers on 64-bit targets"

    if "$LPP" "$TMPD/uplnc_wide_ptr_init.e" 2>/dev/null \
            | "$LANGC" -march=i386 > /dev/null 2>"$TMPD/uplnc_wide_ptr_i386.err"; then
        bad "wide pointer initializers reject on i386"
    elif grep -q 'pointer initializer does not fit the target word' \
            "$TMPD/uplnc_wide_ptr_i386.err"; then
        ok "wide pointer initializers reject on i386"
    else
        bad "wide pointer initializer i386 diagnostic"
    fi

    printf 'var [1]char:a = {4294967296};\nfunc main(){return 0;}\n' \
        > "$TMPD/uplnc_wide_byte_init.e"
    if "$LPP" "$TMPD/uplnc_wide_byte_init.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_wide_byte_init.s" \
                2>"$TMPD/uplnc_wide_byte_init.err"; then
        bad "wide byte initializer rejects before assembly"
    elif grep -q 'initializer does not fit a char' "$TMPD/uplnc_wide_byte_init.err" \
            && ! grep -q '\.byte 4294967296' "$TMPD/uplnc_wide_byte_init.s"; then
        ok "wide byte initializer rejects before assembly"
    else
        bad "wide byte initializer diagnostic"
    fi

    cat > "$TMPD/uplnc_empty_arrinit.e" <<'EMPTYINIT'
var [1]int:g = {};
func main()
{
  var [1]int:l = {};
  return 0;
}
EMPTYINIT
    if "$LPP" "$TMPD/uplnc_empty_arrinit.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > /dev/null 2>"$TMPD/uplnc_empty_arrinit.err"; then
        bad "empty array initializer lists reject cleanly"
    elif [ "$(grep -c 'an empty initializer list' "$TMPD/uplnc_empty_arrinit.err")" = 2 ] \
            && ! grep -qE "wrong expression|missing ';'" "$TMPD/uplnc_empty_arrinit.err"; then
        ok "empty array initializer lists reject cleanly"
    else
        bad "empty array initializer list diagnostics"
    fi

    printf "func main(){ return 'unterminated; }\n" > "$TMPD/uplnc_bad_char.e"
    timeout 5 "$LANGC" -march=x86_64 > "$TMPD/uplnc_bad_char.s" 2>"$TMPD/uplnc_bad_char.err" \
        < "$TMPD/uplnc_bad_char.e"
    rc=$?
    if [ "$rc" = 124 ]; then
        bad "unterminated char literal does not hang"
    elif [ "$rc" = 0 ]; then
        bad "unterminated char literal exits nonzero"
    elif grep -q 'unterminated char const' "$TMPD/uplnc_bad_char.s"; then
        ok "unterminated char literal diagnosed"
    else
        bad "unterminated char literal diagnostic"
    fi

    printf 'func main(){ if(1){\n' > "$TMPD/uplnc_missing_brace.e"
    if "$LANGC" -march=x86_64 > "$TMPD/uplnc_missing_brace.s" 2>"$TMPD/uplnc_missing_brace.err" \
            < "$TMPD/uplnc_missing_brace.e"; then
        bad "missing nested brace exits nonzero"
    elif grep -q "missing '}'" "$TMPD/uplnc_missing_brace.s"; then
        ok "missing nested brace diagnosed"
    else
        bad "missing nested brace diagnostic"
    fi

    longnum=$(printf '%0200d' 0 | tr 0 1)
    printf 'func main(){ return %s; }\n' "$longnum" > "$TMPD/uplnc_long_numeric.e"
    if "$LPP" "$TMPD/uplnc_long_numeric.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_long_numeric.s" 2>"$TMPD/uplnc_long_numeric.err"; then
        bad "long numeric literal exits nonzero"
    elif grep -q 'numeric literal too long' "$TMPD/uplnc_long_numeric.s"; then
        ok "long numeric literal diagnosed"
    else
        bad "long numeric literal diagnostic"
    fi

    # The float and wide literal pool grows as needed. It once held 200
    # entries and 4000 bytes; these 300 literals take 12 KB, and each must
    # come out once, in order, with its own text and kind.
    longfrac=$(printf '%042d' 0 | tr 0 2)
    {
        printf 'func main(){\n  var double:d;\n  var long long:w;\n'
        for i in $(seq 100 399); do
            if [ $((i % 3)) = 0 ]; then printf '  w=99999999999%d;\n' "$i"
            else printf '  d=%d.%s;\n' "$i" "$longfrac"; fi
        done
        printf '  return 0;\n}\n'
    } > "$TMPD/uplnc_float_pool.e"
    for i in $(seq 100 399); do
        if [ $((i % 3)) = 0 ]; then echo ".quad 99999999999$i"
        else echo ".double $i.$longfrac"; fi
    done > "$TMPD/uplnc_float_pool.want"
    if "$LPP" "$TMPD/uplnc_float_pool.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_float_pool.s" 2>"$TMPD/uplnc_float_pool.err" \
        && sed -n 's/^[[:space:]]*\(\.double .*\|\.quad .*\)$/\1/p' \
            "$TMPD/uplnc_float_pool.s" | cmp -s - "$TMPD/uplnc_float_pool.want"; then
        ok "float and wide literal pool grows past 200 entries and 4000 bytes"
    else
        bad "float and wide literal pool growth"
    fi

    # 63 characters is the limit (tests/progs/long_names.e uses it); a 64th
    # is diagnosed, and so is a Struct.method mangle past 63 in total
    id63=$(printf '%063d' 0 | tr 0 a)
    printf 'func main(){ var int:%s; return 0; }\n' "${id63}b" > "$TMPD/uplnc_long_ident.e"
    if "$LANGC" -march=x86_64 > "$TMPD/uplnc_long_ident.s" 2>"$TMPD/uplnc_long_ident.err" \
            < "$TMPD/uplnc_long_ident.e"; then
        bad "long identifier exits nonzero"
    elif grep -q 'identifier too long' "$TMPD/uplnc_long_ident.s"; then
        ok "long identifier diagnosed"
    else
        bad "long identifier diagnostic"
    fi
    # raw input (no lpp1) gets the same 1023-byte line limit: an over-long
    # line is one diagnostic on its own line, not silently split in two
    printf 'func main()\n{\n  return 0;%1030s\n}\n' '' > "$TMPD/uplnc_long_line.e"
    if "$LANGC" -march=x86_64 > "$TMPD/uplnc_long_line.s" 2>"$TMPD/uplnc_long_line.err" \
            < "$TMPD/uplnc_long_line.e"; then
        bad "langc long raw line exits nonzero"
    elif grep -q 'line 3: Error:input line too long' "$TMPD/uplnc_long_line.err" \
            && [ "$(grep -c 'Error:' "$TMPD/uplnc_long_line.err")" = 1 ]; then
        ok "langc long raw line diagnosed once, on its own line"
    else
        bad "langc long raw line diagnostic"
    fi
    s31=$(printf '%031d' 0 | tr 0 s)
    m32=$(printf '%032d' 0 | tr 0 m)
    printf 'struct %s{int v; func %s;};\nmethod %s.%s(){return v;}\nfunc main(){return 0;}\n' \
        "$s31" "$m32" "$s31" "$m32" > "$TMPD/uplnc_long_mangle.e"
    if "$LANGC" -march=x86_64 > "$TMPD/uplnc_long_mangle.s" 2>"$TMPD/uplnc_long_mangle.err" \
            < "$TMPD/uplnc_long_mangle.e"; then
        bad "64-character method mangle exits nonzero"
    elif grep -q 'method name too long' "$TMPD/uplnc_long_mangle.err"; then
        ok "64-character method mangle diagnosed"
    else
        bad "64-character method mangle diagnostic"
    fi

    # The string-literal pool grows on demand (it was a fixed 16000 bytes):
    # a unit carrying ~90KB of literals must compile and run correctly. The
    # program checks its own literals so a pool-growth bug shows as data
    # corruption, not just a crash.
    strchunk=$(printf '%0100d' 0 | tr 0 a)
    {
        printf 'func strlen0(s:*char)\n{\n  var int:n;\n  n=0;\n  while(s[n])n=n+1;\n  return n;\n}\n'
        printf 'func main()\n{\n  var int:t;\n  t=0;\n'
        for _ in $(seq 1 900); do printf '  t=t+strlen0("%s");\n' "$strchunk"; done
        printf '  if(t==90000)return 42;\n  return 1;\n}\n'
    } > "$TMPD/uplnc_string_pool.e"
    # run natively where the host maps to a target; any host can at least
    # compile it (langc is a cross compiler) and must emit no diagnostics
    case "$(uname -m)" in
        x86_64) poolarch=x86_64;;
        i?86) poolarch=i386;;
        aarch64) poolarch=arm64;;
        riscv64) poolarch=riscv64;;
        mips64) poolarch=mips64;;
        *) poolarch="";;
    esac
    if [ -n "$poolarch" ]; then
        if perl "$DRIVER" "-march=$poolarch" -o "$TMPD/uplnc_string_pool_bin" \
                "$TMPD/uplnc_string_pool.e" >/dev/null 2>&1 \
                && "$TMPD/uplnc_string_pool_bin"; [ $? = 42 ]; then
            ok "the string-literal pool grows past the old 16KB limit"
        else
            bad "string-literal pool growth"
        fi
    elif "$LPP" "$TMPD/uplnc_string_pool.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_string_pool.s" 2>&1 \
            && ! grep -q 'Error' "$TMPD/uplnc_string_pool.s"; then
        ok "the string-literal pool grows past the old 16KB limit (compile-only)"
    else
        bad "string-literal pool growth"
    fi

    # 1023-byte lines and a growing macro table (it was a fixed 299 entries
    # in a 6000-byte pool): 600 macros, a 1023-byte #define, and a 1023-byte
    # line that reaches langc unchanged, all computing one checked value
    {
        for i in $(seq 1 600); do printf '#define K%d %d\n' "$i" "$i"; done
        printf '#define SEVENS %s\n' "$(printf '+7%.0s' $(seq 504))"
        printf 'func main()\n{\n  var int:t;\n  t=0;\n'
        printf '  t=t%s ;\n' "$(printf '+7%.0s' $(seq 508))"
        printf '  t=t SEVENS;\n  t=t+K1+K600;\n'
        printf '  if(t==7685)return 42;\n  return 1;\n}\n'
    } > "$TMPD/uplnc_long_lines.e"
    if [ -n "$poolarch" ]; then
        if perl "$DRIVER" "-march=$poolarch" -o "$TMPD/uplnc_long_lines_bin" \
                "$TMPD/uplnc_long_lines.e" >/dev/null 2>&1 \
                && "$TMPD/uplnc_long_lines_bin"; [ $? = 42 ]; then
            ok "1023-byte lines and 600 macros compile and run"
        else
            bad "1023-byte lines and macro table growth"
        fi
    elif "$LPP" "$TMPD/uplnc_long_lines.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_long_lines.s" 2>&1 \
            && ! grep -q 'Error' "$TMPD/uplnc_long_lines.s"; then
        ok "1023-byte lines and 600 macros compile (compile-only)"
    else
        bad "1023-byte lines and macro table growth"
    fi

    printf 'func main(){return 0;} /* unterminated\n' > "$TMPD/uplnc_bad_comment.e"
    if "$LPP" "$TMPD/uplnc_bad_comment.e" > "$TMPD/uplnc_bad_comment.pp" 2>"$TMPD/uplnc_bad_comment.err"; then
        bad "unterminated block comment exits nonzero"
    elif grep -q 'unterminated comment' "$TMPD/uplnc_bad_comment.err"; then
        ok "unterminated block comment diagnosed"
    else
        bad "unterminated block comment diagnostic"
    fi

    # A call with >32 arguments including a floating-point one used to overrun a
    # fixed [32] type array in ct_FUNC and stack-smash (SIGABRT).  It must now
    # error cleanly -- a normal nonzero exit, never a signal (>=128).
    printf 'func f();\nfunc main(){return f(1.0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1);}\n' > "$TMPD/uplnc_manyarg.e"
    "$LPP" "$TMPD/uplnc_manyarg.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_manyarg.s" 2>/dev/null
    rc=$?
    if [ "$rc" -ge 128 ]; then
        bad "many-arg FP call crashes langc (signal $((rc-128)))"
    elif grep -qE '[1-9][0-9]* error' "$TMPD/uplnc_manyarg.s"; then
        ok "many-arg FP call errors cleanly (no arg-array overflow)"
    else
        bad "many-arg FP call: expected clean arg-count error"
    fi

    # a write to a const array element must be rejected (const-safety hole fix)
    printf 'func main(){var const [4]int:a;a[0]=9;return a[0];}\n' > "$TMPD/uplnc_constarr.e"
    "$LPP" "$TMPD/uplnc_constarr.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_constarr.s" 2>/dev/null
    if grep -q 'const array element' "$TMPD/uplnc_constarr.s"; then
        ok "const array element write rejected"
    else
        bad "const array element write rejected"
    fi

    # const parameters: assignment and ++/-- on a const param are rejected
    printf 'func f(const a:int){a=5;return a;}\nfunc main(){return f(1);}\n' > "$TMPD/uplnc_constpar.e"
    "$LPP" "$TMPD/uplnc_constpar.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_constpar.s" 2>/dev/null
    if grep -q 'assignment to a const variable' "$TMPD/uplnc_constpar.s"; then
        ok "const parameter write rejected"
    else
        bad "const parameter write rejected"
    fi
    printf 'func f(const a:int){a++;return a;}\nfunc main(){return f(1);}\n' > "$TMPD/uplnc_constpar2.e"
    "$LPP" "$TMPD/uplnc_constpar2.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_constpar2.s" 2>/dev/null
    if grep -q 'modifying a const variable' "$TMPD/uplnc_constpar2.s"; then
        ok "const parameter ++ rejected"
    else
        bad "const parameter ++ rejected"
    fi

    # compound assignment takes `=`'s target rules (an lvalue, not const) and
    # a scalar target: one error per bad statement, on its own line
    printf 'struct pt{int x;};\nvar const [2]int:ca={1,2};\nfunc main(){var int:a;var const int:c=1;var pt:s;var [3]int:v;\n(a+1)+=1;\nc-=1;\nca[0]*=2;\ns|=1;\nv<<=1;\nreturn 0;}\n' > "$TMPD/uplnc_casgn.e"
    if "$LPP" "$TMPD/uplnc_casgn.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_casgn.s" 2>"$TMPD/uplnc_casgn.err"; then
        bad "compound assignment target errors exit nonzero"
    elif [ "$(grep -c 'Error:' "$TMPD/uplnc_casgn.err")" = 5 ] \
            && grep -q ':4: Error:must be lvalue' "$TMPD/uplnc_casgn.err" \
            && grep -q ':5: Error:assignment to a const variable' "$TMPD/uplnc_casgn.err" \
            && grep -q ':6: Error:assignment to a const array element' "$TMPD/uplnc_casgn.err" \
            && grep -q ':7: Error:compound assignment to a struct or an array' "$TMPD/uplnc_casgn.err" \
            && grep -q ':8: Error:compound assignment to a struct or an array' "$TMPD/uplnc_casgn.err"; then
        ok "compound assignment target errors"
    else
        bad "compound assignment target errors"
    fi

    # aggregate params must be rejected: the callee would lay them out by value
    # while the caller passes a pointer -- silent garbage pre-fix (PR #86 review)
    printf 'struct pr{int a;int b;};\nfunc f(p:pr){return p.a;}\nfunc main(){var s:pr;s.a=1;return f(s);}\n' > "$TMPD/uplnc_structpar.e"
    if "$LPP" "$TMPD/uplnc_structpar.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_structpar.s" 2>"$TMPD/uplnc_structpar.err"; then
        bad "struct parameter rejection exits nonzero"
    elif grep -q 'struct parameters are not supported' "$TMPD/uplnc_structpar.err"; then
        ok "struct parameter rejected"
    else
        bad "struct parameter rejection diagnostic"
    fi
    printf 'func f(a:[2]int){return a[0];}\nfunc main(){var [2]int:v;v[0]=1;return f(v);}\n' > "$TMPD/uplnc_arrpar.e"
    if "$LPP" "$TMPD/uplnc_arrpar.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_arrpar.s" 2>"$TMPD/uplnc_arrpar.err"; then
        bad "array parameter rejection exits nonzero"
    elif grep -q 'array parameters are not supported' "$TMPD/uplnc_arrpar.err"; then
        ok "array parameter rejected"
    else
        bad "array parameter rejection diagnostic"
    fi

    # error recovery (diagnostics part 2): one broken declaration = ONE error
    # (used to cascade, and inside a function it used to hang the parser)
    printf 'func main()\n{\n  var broken banana:int;\n  return 0;\n}\n' > "$TMPD/uplnc_rcv1.e"
    "$LPP" "$TMPD/uplnc_rcv1.e" 2>/dev/null | timeout 5 "$LANGC" -march=x86_64 > "$TMPD/uplnc_rcv1.s" 2>/dev/null
    rc=$?
    n=$(grep -c 'Error:' "$TMPD/uplnc_rcv1.s")
    if [ "$rc" = 124 ]; then bad "broken declaration does not hang"
    elif [ "$rc" = 0 ]; then bad "broken declaration exits nonzero"
    elif [ "$n" = 1 ]; then ok "broken declaration: exactly one error"
    else bad "broken declaration: one error (got $n)"; fi

    # unrecognized tokens: recover at the statement boundary, never loop
    printf 'func main()\n{\n  var x:int = 1;\n  @@@;\n  x = 2;\n  return x;\n}\n' > "$TMPD/uplnc_rcv2.e"
    "$LPP" "$TMPD/uplnc_rcv2.e" 2>/dev/null | timeout 5 "$LANGC" -march=x86_64 > "$TMPD/uplnc_rcv2.s" 2>/dev/null
    rc=$?
    if [ "$rc" = 124 ]; then bad "garbage statement does not hang"
    elif [ "$rc" = 0 ]; then bad "garbage statement exits nonzero"
    else ok "garbage statement recovered without hanging"; fi

    # If an erroneous statement already consumed its semicolon, recovery must
    # not skip the following statement. Both const writes must be diagnosed.
    printf 'func main(){var const int:x=1;var const int:y=1;x=2;y=3;return 0;}\n' > "$TMPD/uplnc_rcv3.e"
    "$LPP" "$TMPD/uplnc_rcv3.e" 2>/dev/null \
        | "$LANGC" -march=x86_64 > "$TMPD/uplnc_rcv3.s" 2>"$TMPD/uplnc_rcv3.err"
    n=$(grep -c 'assignment to a const variable' "$TMPD/uplnc_rcv3.err")
    [ "$n" = 2 ] && ok "recovery preserves the statement after a completed error" \
                   || bad "recovery skipped a following statement (got $n errors)"

    # switch has its own statement loop, so it needs the same recovery hook.
    printf 'func main(){switch(1){case 1:@@@;break;}return 0;}\n' > "$TMPD/uplnc_rcvsw.e"
    "$LPP" "$TMPD/uplnc_rcvsw.e" 2>/dev/null \
        | timeout 5 "$LANGC" -march=x86_64 > "$TMPD/uplnc_rcvsw.s" 2>/dev/null
    rc=$?
    n=$(grep -c 'Error:' "$TMPD/uplnc_rcvsw.s")
    if [ "$rc" = 124 ]; then bad "switch garbage does not hang"
    elif [ "$n" -lt 30 ] && ! grep -q 'too many errors' "$TMPD/uplnc_rcvsw.s"; then
        ok "switch statement recovery avoids the error flood cap"
    else bad "switch statement recovery (got $n errors)"; fi

    # error flood cap: pathological input stops at 30 with a clear message
    { printf 'func main()\n{\n'; for _ in $(seq 1 50); do printf '  var broken banana:int;\n'; done; printf '  return 0;\n}\n'; } > "$TMPD/uplnc_flood.e"
    "$LPP" "$TMPD/uplnc_flood.e" 2>/dev/null | timeout 5 "$LANGC" -march=x86_64 > "$TMPD/uplnc_flood.s" 2>/dev/null
    rc=$?
    if [ "$rc" = 124 ]; then bad "error flood does not hang"
    elif [ "$rc" = 0 ]; then bad "error flood exits nonzero"
    elif grep -q 'too many errors, giving up' "$TMPD/uplnc_flood.s"; then
        ok "error flood capped with a clear message"
    else bad "error flood cap"; fi

    # warnings: located, never fail the compile, and the output still runs
    printf 'func main()\n{\n  var dead:int;\n  var x:int = 41;\n  x == 42;\n  return x+1;\n}\n' > "$TMPD/uplnc_warn.e"
    if "$LPP" "$TMPD/uplnc_warn.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_warn.s" 2>"$TMPD/uplnc_warn.err"; then
        grep -q ":3: Warning:unused variable 'dead'" "$TMPD/uplnc_warn.err" \
            && ok "unused-variable warning located at the declaration" || bad "unused-variable warning"
        grep -q ':5: Warning:comparison result is not used' "$TMPD/uplnc_warn.err" \
            && ok "no-effect comparison statement warned" || bad "no-effect comparison warning"
        grep -q '2 warning(s)' "$TMPD/uplnc_warn.s" \
            && ok "warning count summarized" || bad "warning summary"
    else
        bad "warnings alone must not fail the compile"
    fi

    # Deferred unused-variable warnings retain both the declaration file and line.
    printf '  var incdead:int;\n' > "$TMPD/uplnc_warn_inc.he"
    printf 'func main()\n{\n#include "uplnc_warn_inc.he"\n  return 0;\n}\n' > "$TMPD/uplnc_warn_outer.e"
    if "$LPP" "$TMPD/uplnc_warn_outer.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_warn_inc.s" 2>"$TMPD/uplnc_warn_inc.err"; then
        grep -Fq "$TMPD/uplnc_warn_inc.he:1: Warning:unused variable 'incdead'" "$TMPD/uplnc_warn_inc.err" \
            && ok "unused-variable warning retains the declaration file" \
            || bad "unused-variable warning declaration file"
    else
        bad "include-local warning must not fail the compile"
    fi

    # A nested { } block is a name scope (tests/progs/block_scope.e runs the
    # positive cases). Shadowing an enclosing local stays an error; a name used
    # after its block no longer resolves to the dead slot; block-scoped locals
    # (plain and control-flow bodies alike) get the unused-variable warning.
    printf 'func main()\n{\n  var int:x;\n  x=1;\n  {\n    var int:x;\n    x=2;\n  }\n  return x;\n}\n' > "$TMPD/uplnc_shadow.e"
    "$LPP" "$TMPD/uplnc_shadow.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_shadow.s" 2>"$TMPD/uplnc_shadow.err"
    grep -q ':6: Error:local multidef' "$TMPD/uplnc_shadow.err" \
        && ok "a block local cannot shadow an enclosing local" \
        || bad "block-local shadowing diagnosed"
    printf 'func main()\n{\n  {\n    var int:gone;\n    gone=1;\n  }\n  return gone;\n}\n' > "$TMPD/uplnc_blkgone.e"
    if perl "$DRIVER" "-march=$DRVARCH" -o "$TMPD/uplnc_blkgone" "$TMPD/uplnc_blkgone.e" \
            >/dev/null 2>"$TMPD/uplnc_blkgone.err"; then
        bad "a block local must not be visible after its block"
    else
        grep -q 'undefined reference.*gone' "$TMPD/uplnc_blkgone.err" \
            && ok "a block local is not visible after its block" \
            || bad "block local after its block: $(tail -1 "$TMPD/uplnc_blkgone.err")"
    fi
    printf 'func main()\n{\n  var int:n;\n  n=1;\n  {\n    var int:pdead;\n  }\n  if(n)\n  {\n    var int:cdead;\n  }\n  return 0;\n}\n' > "$TMPD/uplnc_blkwarn.e"
    if "$LPP" "$TMPD/uplnc_blkwarn.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_blkwarn.s" 2>"$TMPD/uplnc_blkwarn.err"; then
        grep -q ":6: Warning:unused variable 'pdead'" "$TMPD/uplnc_blkwarn.err" \
            && grep -q ":10: Warning:unused variable 'cdead'" "$TMPD/uplnc_blkwarn.err" \
            && ok "block-scoped locals get the unused-variable warning" \
            || bad "block-scoped unused-variable warnings"
    else
        bad "block-scoped unused locals must not fail the compile"
    fi

    # Undeclared identifiers: a value use of a name with no declaration is a
    # warning, once per name, judged at the end of the unit. A stray block
    # local named like a libc symbol (time) would otherwise link silently.
    # Calls to undeclared functions stay quiet (old-style external calls), as
    # does a function used as a value before its definition (later); a global
    # used before its declaration (glate) took its address and is flagged.
    printf 'func main()\n{\n  {\n    var int:time;\n    time=7;\n  }\n  if(time==7)return 1;\n  if(time)return 2;\n  puts("x");\n  qsort(0,0,0,later);\n  return glate;\n}\nfunc later(){return 0;}\nvar int:glate;\n' > "$TMPD/uplnc_undecl.e"
    if "$LPP" "$TMPD/uplnc_undecl.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_undecl.s" 2>"$TMPD/uplnc_undecl.err"; then
        grep -q ":7: Warning:undeclared identifier 'time'" "$TMPD/uplnc_undecl.err" \
            && grep -q ":11: Warning:'glate' used before its declaration" "$TMPD/uplnc_undecl.err" \
            && [ "$(grep -c 'Warning:' "$TMPD/uplnc_undecl.err")" = 2 ] \
            && ok "value uses of undeclared names are warned, calls are not" \
            || bad "undeclared-identifier warnings: $(tr '\n' '|' < "$TMPD/uplnc_undecl.err")"
    else
        bad "undeclared-identifier warnings must not fail the compile"
    fi

    # duplicate case labels must be diagnosed
    printf 'func main(){var int:x;x=1;switch(x){case 1:return 7;case 1:return 8;}return 0;}\n' > "$TMPD/uplnc_dupcase.e"
    "$LPP" "$TMPD/uplnc_dupcase.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_dupcase.s" 2>/dev/null
    if grep -q 'duplicate case' "$TMPD/uplnc_dupcase.s"; then
        ok "duplicate case value diagnosed"
    else
        bad "duplicate case value diagnosed"
    fi

    # line-numbered diagnostics: errors carry <file>:<line> from lpp1's markers,
    # correct across an #include boundary and after returning from it
    printf '#define OK 1\n\nvar bad bad:int;\n' > "$TMPD/uplnc_loc.he"
    printf '#include "uplnc_loc.he"\nfunc main()\n{\n  var x:int = OK;\n  y = 2;\n  return x;\n}\n' > "$TMPD/uplnc_loc.e"
    (cd "$TMPD" && "$TDIR/build/lpp1" uplnc_loc.e 2>/dev/null) \
        | "$LANGC" -march=x86_64 > "$TMPD/uplnc_loc.s" 2>"$TMPD/uplnc_loc.err"
    grep -q 'uplnc_loc.he:3:' "$TMPD/uplnc_loc.err" && ok "error located in the include (file:line)" \
                                                    || bad "error located in the include"
    grep -q 'uplnc_loc.e:5:' "$TMPD/uplnc_loc.err"  && ok "error located after the include resync" \
                                                    || bad "error located after the include resync"

    # On register targets, user-defined variadic functions expose only the
    # register tail as a contiguous vastart() area. Calls that spill variadic
    # args to the stack must error instead of silently reading the wrong slots.
    printf 'func sum(n:int,...){var p:*int;var s:int;var i:int;p=vastart();s=0;i=0;while(i<n){s=s+p[i];i++;}return s;}\nfunc main(){return sum(7,1,2,3,4,5,6,7);}\n' > "$TMPD/uplnc_varargs_many.e"
    if "$LPP" "$TMPD/uplnc_varargs_many.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_varargs_many.s" 2>"$TMPD/uplnc_varargs_many.err"; then
        bad "variadic call with spilled args exits nonzero"
    elif grep -q 'variadic call' "$TMPD/uplnc_varargs_many.s"; then
        ok "variadic call with spilled args diagnosed"
    else
        bad "variadic call with spilled args diagnostic"
    fi

    # FP varargs travel as raw bits in the integer slots (see vararg_fp.e for
    # the cross-target run check); the call site must compile and marshal the
    # double through the integer registers, never %xmm (whose bits the
    # variadic callee's integer va-area spill would drop).
    printf 'func first(...){var p:*int;var dp:*double;p=vastart();dp=p;if(*dp==1.5)return 42;return 1;}\nfunc main(){return first(1.5);}\n' > "$TMPD/uplnc_varargs_fp.e"
    if "$LPP" "$TMPD/uplnc_varargs_fp.e" 2>/dev/null \
            | "$LANGC" -march=x86_64 > "$TMPD/uplnc_varargs_fp.s" 2>"$TMPD/uplnc_varargs_fp.err" \
            && ! grep -q 'movsd.*%xmm0, %xmm' "$TMPD/uplnc_varargs_fp.s" \
            && grep -qE 'movq [0-9]*\(%rsp\), %rdi' "$TMPD/uplnc_varargs_fp.s"; then
        ok "floating-point variadic arg marshals through integer registers"
    else
        bad "floating-point variadic arg marshaling"
    fi
    # typed-method diagnostics: the slot is authoritative; definitions must
    # agree, non-scalar returns and duplicate type forms are rejected, and an
    # unknown method is a compile-time error instead of a link failure.
    printf 'struct s{func m:double;};\nmethod s.m():int{return 1;}\nfunc main(){return 0;}\n' > "$TMPD/uplnc_meth1.e"
    "$LPP" "$TMPD/uplnc_meth1.e" 2>/dev/null | "$LANGC" -march=x86_64 >/dev/null 2>"$TMPD/uplnc_meth1.err"
    [ "$?" != 0 ] && grep -q 'conflicts with its struct declaration' "$TMPD/uplnc_meth1.err" \
        && ok "method definition/slot return-type conflict diagnosed" \
        || bad "method return-type conflict diagnostic"
    printf 'struct t{int v;};\nstruct s{func m:t;};\nfunc main(){return 0;}\n' > "$TMPD/uplnc_meth2.e"
    "$LPP" "$TMPD/uplnc_meth2.e" 2>/dev/null | "$LANGC" -march=x86_64 >/dev/null 2>"$TMPD/uplnc_meth2.err"
    [ "$?" != 0 ] && grep -q 'struct-returning method' "$TMPD/uplnc_meth2.err" \
        && ok "struct-returning method slot rejected" \
        || bad "struct-returning method diagnostic"
    printf 'struct s{int v;func m;};\nmethod s.m(){return 0;}\nfunc main(){var x:s;return x.nosuch();}\n' > "$TMPD/uplnc_meth3.e"
    "$LPP" "$TMPD/uplnc_meth3.e" 2>/dev/null | "$LANGC" -march=x86_64 >/dev/null 2>"$TMPD/uplnc_meth3.err"
    [ "$?" != 0 ] && grep -q 'no such method' "$TMPD/uplnc_meth3.err" \
        && ok "unknown method call diagnosed at compile time" \
        || bad "unknown method diagnostic"
    printf 'struct s{func m:[2]int;};\nfunc main(){return 0;}\n' > "$TMPD/uplnc_meth4.e"
    "$LPP" "$TMPD/uplnc_meth4.e" 2>/dev/null | "$LANGC" -march=x86_64 >/dev/null 2>"$TMPD/uplnc_meth4.err"
    [ "$?" != 0 ] && grep -q 'array-returning method' "$TMPD/uplnc_meth4.err" \
        && ok "array-returning method slot rejected" \
        || bad "array-returning method diagnostic"
    printf 'struct s{func int m:double;};\nfunc main(){return 0;}\n' > "$TMPD/uplnc_meth5.e"
    "$LPP" "$TMPD/uplnc_meth5.e" 2>/dev/null | "$LANGC" -march=x86_64 >/dev/null 2>"$TMPD/uplnc_meth5.err"
    [ "$?" != 0 ] && grep -q 'method return type given twice' "$TMPD/uplnc_meth5.err" \
        && ok "method slot with two return types rejected" \
        || bad "duplicate method return-type diagnostic"
    # i386 vastart() walks 4-byte slots; an 8-byte variadic integer would
    # misalign every following argument, so reject it at the known call site.
    printf 'func first(...){var p:*int;p=vastart();return p[0]+p[1];}\nfunc main(){return first(4294967295,42);}\n' > "$TMPD/uplnc_varargs_wide.e"
    if "$LPP" "$TMPD/uplnc_varargs_wide.e" 2>/dev/null \
            | "$LANGC" -march=i386 > "$TMPD/uplnc_varargs_wide.s" 2>"$TMPD/uplnc_varargs_wide.err"; then
        bad "64-bit i386 variadic arg exits nonzero"
    elif grep -q '64-bit variadic arguments' "$TMPD/uplnc_varargs_wide.err"; then
        ok "64-bit i386 variadic arg rejected"
    else
        bad "64-bit i386 variadic arg diagnostic"
    fi
else
    bad "langc not built"
fi

echo "[5] langc self-compiles its own units (stage-1) with 0 errors"
if [ -x "$LANGC" ] && [ -x "$LPP" ]; then
    # run from the src dir so lpp1's #include "tlangc.he" resolves; timeout
    # guards against a hang on (e.g. accidentally headerless) input.
    for u in langc codegen autodyn grph lpp1; do
        pp="$TMPD/uplnc_self_$u.pp"
        if ! (cd "$SRCDIR" && "$TDIR/build/lpp1" "$u.e" > "$pp" 2>"$TMPD/uplnc_self_$u.lpp.err"); then
            bad "self-compile $u.e (lpp1)"
            continue
        fi
        asm=$(timeout 60 "$TDIR/build/langc" < "$pp" 2>/dev/null)
        echo "$asm" | grep -qE '(^|[^0-9])0 error\(s\)' && ok "self-compile $u.e (0 errors)" || bad "self-compile $u.e"
    done
else
    bad "langc not built"
fi

echo "[5b] local promotion uses the target register budget and remains ABI-safe"
if [ -x "$LANGC" ] && [ -x "$LPP" ]; then
    for arch in x64 arm64 riscv mips; do
        case "$arch" in
            x64)   march=x86_64 ;;
            riscv) march=riscv64 ;;
            mips)  march=mips64 ;;
            *)     march="$arch" ;;
        esac
        for name in promote profit cold; do
            src="tests/progs/nonleaf_$name.e"
            "$LPP" "$src" 2>/dev/null \
                | "$LANGC" "-march=$march" > "$TMPD/uplnc_nonleaf_${arch}_$name.s" 2>/dev/null
        done
        "$LPP" tests/progs/leaf_promote4.e 2>/dev/null \
            | "$LANGC" "-march=$march" > "$TMPD/uplnc_leaf4_$arch.s" 2>/dev/null
        "$LPP" tests/progs/param_promote.e 2>/dev/null \
            | "$LANGC" "-march=$march" > "$TMPD/uplnc_param_$arch.s" 2>/dev/null
    done

    if grep -Fq 'movq %rax, %r10' "$TMPD/uplnc_leaf4_x64.s" \
            && grep -Fq 'movq %rax, %r11' "$TMPD/uplnc_leaf4_x64.s" \
            && grep -Fq 'movq %rax, %r8' "$TMPD/uplnc_leaf4_x64.s" \
            && grep -Fq 'movq %rax, %r9' "$TMPD/uplnc_leaf4_x64.s"; then
        ok "x86_64 leaf promotion uses four caller-saved registers"
    else
        bad "x86_64 four-register leaf promotion"
    fi

    awk '/^switchp:$/ { inside=1 }
         inside && /^forp:$/ { exit }
         inside { print }' \
        "$TMPD/uplnc_param_x64.s" > "$TMPD/uplnc_param_x64_switch.s"
    awk '/^forp:$/ { inside=1 }
         inside && /^dop:$/ { exit }
         inside { print }' \
        "$TMPD/uplnc_param_x64.s" > "$TMPD/uplnc_param_x64_for.s"
    awk '/^dop:$/ { inside=1 }
         inside && /^main:$/ { exit }
         inside { print }' \
        "$TMPD/uplnc_param_x64.s" > "$TMPD/uplnc_param_x64_do.s"
    if grep -Fq 'movq -8(%rbp), %r10' "$TMPD/uplnc_param_x64.s" \
            && ! grep -Fq 'movq -8(%rbp), %r10' "$TMPD/uplnc_param_x64_switch.s" \
            && grep -Fq 'movq -8(%rbp), %r10' "$TMPD/uplnc_param_x64_for.s" \
            && grep -Fq 'movq -8(%rbp), %r10' "$TMPD/uplnc_param_x64_do.s"; then
        ok "only real loop forms qualify parameter promotion"
    else
        bad "parameter-promotion loop classification"
    fi

    if grep -Fq 'mov x11, x0' "$TMPD/uplnc_leaf4_arm64.s" \
            && grep -Fq 'mov x12, x0' "$TMPD/uplnc_leaf4_arm64.s" \
            && grep -Fq 'mov x13, x0' "$TMPD/uplnc_leaf4_arm64.s" \
            && grep -Fq 'mov x14, x0' "$TMPD/uplnc_leaf4_arm64.s"; then
        ok "arm64 leaf promotion uses four caller-saved registers"
    else
        bad "arm64 four-register leaf promotion"
    fi

    if grep -Fq 'mv t4, a0' "$TMPD/uplnc_leaf4_riscv.s" \
            && grep -Fq 'mv t5, a0' "$TMPD/uplnc_leaf4_riscv.s" \
            && grep -Fq 'mv t6, a0' "$TMPD/uplnc_leaf4_riscv.s" \
            && grep -Fq 'mv a7, a0' "$TMPD/uplnc_leaf4_riscv.s"; then
        ok "riscv64 leaf promotion uses four caller-saved registers"
    else
        bad "riscv64 four-register leaf promotion"
    fi

    if grep -Fq 'move $8, $2' "$TMPD/uplnc_leaf4_mips.s" \
            && grep -Fq 'move $9, $2' "$TMPD/uplnc_leaf4_mips.s" \
            && grep -Fq 'move $10, $2' "$TMPD/uplnc_leaf4_mips.s" \
            && grep -Fq 'move $11, $2' "$TMPD/uplnc_leaf4_mips.s"; then
        ok "mips64 leaf promotion uses four caller-saved registers"
    else
        bad "mips64 four-register leaf promotion"
    fi

    if grep -Fq 'movq %r14, -16(%rbp)' "$TMPD/uplnc_nonleaf_x64_promote.s" \
            && grep -Fq 'movq -16(%rbp), %r14' "$TMPD/uplnc_nonleaf_x64_promote.s" \
            && grep -Fq 'movq %r14, -16(%rbp)' "$TMPD/uplnc_nonleaf_x64_profit.s" \
            && [ "$(grep -Fc 'movq %rax, %r14' "$TMPD/uplnc_nonleaf_x64_profit.s")" -ge 3 ] \
            && ! grep -Fq 'movq %r15, -8(%rbp)' "$TMPD/uplnc_nonleaf_x64_profit.s" \
            && ! grep -Fq 'movq %r14, -16(%rbp)' "$TMPD/uplnc_nonleaf_x64_cold.s"; then
        ok "x86_64 non-leaf promotion preserves only profitable registers"
    else
        bad "x86_64 non-leaf promotion profitability"
    fi

    if grep -Fq 'str x19, [x29, #-16]' "$TMPD/uplnc_nonleaf_arm64_promote.s" \
            && grep -Fq 'ldr x19, [x29, #-16]' "$TMPD/uplnc_nonleaf_arm64_promote.s" \
            && grep -Fq 'str x19, [x29, #-16]' "$TMPD/uplnc_nonleaf_arm64_profit.s" \
            && [ "$(grep -Fc 'mov x19, x0' "$TMPD/uplnc_nonleaf_arm64_profit.s")" -ge 3 ] \
            && ! grep -Fq 'str x20, [x29, #-8]' "$TMPD/uplnc_nonleaf_arm64_profit.s" \
            && ! grep -Fq 'str x19, [x29, #-16]' "$TMPD/uplnc_nonleaf_arm64_cold.s"; then
        ok "arm64 non-leaf promotion preserves only profitable registers"
    else
        bad "arm64 non-leaf promotion profitability"
    fi

    if grep -Fq 'sd s1, -16(s0)' "$TMPD/uplnc_nonleaf_riscv_promote.s" \
            && grep -Fq 'ld s1, -16(s0)' "$TMPD/uplnc_nonleaf_riscv_promote.s" \
            && grep -Fq 'sd s1, -16(s0)' "$TMPD/uplnc_nonleaf_riscv_profit.s" \
            && [ "$(grep -Fc 'mv s1, a0' "$TMPD/uplnc_nonleaf_riscv_profit.s")" -ge 3 ] \
            && ! grep -Fq 'sd s2, -8(s0)' "$TMPD/uplnc_nonleaf_riscv_profit.s" \
            && ! grep -Fq 'sd s1, -16(s0)' "$TMPD/uplnc_nonleaf_riscv_cold.s"; then
        ok "riscv64 non-leaf promotion preserves only profitable registers"
    else
        bad "riscv64 non-leaf promotion profitability"
    fi

    if grep -Fq 'sd $16, -16($fp)' "$TMPD/uplnc_nonleaf_mips_promote.s" \
            && grep -Fq 'ld $16, -16($fp)' "$TMPD/uplnc_nonleaf_mips_promote.s" \
            && grep -Fq 'sd $16, -16($fp)' "$TMPD/uplnc_nonleaf_mips_profit.s" \
            && [ "$(grep -Fc 'move $16, $2' "$TMPD/uplnc_nonleaf_mips_profit.s")" -ge 3 ] \
            && ! grep -Fq 'sd $17, -8($fp)' "$TMPD/uplnc_nonleaf_mips_profit.s" \
            && ! grep -Fq 'sd $16, -16($fp)' "$TMPD/uplnc_nonleaf_mips_cold.s"; then
        ok "mips64 non-leaf promotion preserves only profitable registers"
    else
        bad "mips64 non-leaf promotion profitability"
    fi
else
    bad "langc not built"
fi

echo "[6] x86_64 backend: programs compile (-march=x86_64), assemble + run correctly"
if [ ! -x "$LANGC" ]; then
    bad "langc not built"
elif [ "$(uname -m)" != "x86_64" ] || ! command -v gcc >/dev/null; then
    echo "  skip - host $(uname -m) cannot natively assemble x86_64 (need an x86_64 host)"
else
    while read -r name want; do
        [ -z "$name" ] && continue
        asm="$TMPD/uplnc_x64_$name.s"; bin="$TMPD/uplnc_x64_$name"
        "$TDIR/build/lpp1" "tests/progs/$name.e" 2>/dev/null \
            | "$TDIR/build/langc" -march=x86_64 > "$asm" 2>/dev/null
        if grep -qE 'not yet|[1-9][0-9]* error' "$asm"; then
            bad "x86_64 $name.e (compile)"
        # -no-pie: the backend emits non-PIC absolute addressing (like i386)
        elif ! gcc -no-pie "$asm" -o "$bin" 2>/dev/null; then
            bad "x86_64 $name.e (assemble/link)"
        else
            "$bin"; got=$?
            [ "$got" = "$want" ] && ok "x86_64 $name.e -> exit $got" \
                                 || bad "x86_64 $name.e (got $got, want $want)"
        fi
    done < tests/progs/expected.txt
    sortbin="$TMPD/uplnc_x64_sort"
    if buildsort x86_64 "$sortbin" 2>"$TMPD/uplnc_x64_sort.err"; then
        got=$(printf 'pear\napple\nBanana\nbanana\napple\n' | "$sortbin" -f)
        want=$(printf 'apple\napple\nBanana\nbanana\npear\n')
        [ "$got" = "$want" ] && ok "x86_64 multi-unit stable sort" \
                                 || bad "x86_64 multi-unit stable sort"
    else
        bad "x86_64 multi-unit sort build"
    fi
    calcbin="$TMPD/uplnc_x64_calc"
    if buildcalc x86_64 "$calcbin" 2>"$TMPD/uplnc_x64_calc.err"; then
        checkcalc x86_64 "$calcbin" ""
    else
        bad "x86_64 calc build"
    fi
    gatebenches x86_64
fi

echo "[6b] x86_64 ABI: a UPLNC function preserves callee-saved regs for a C caller"
if [ "$(uname -m)" = "x86_64" ] && command -v gcc >/dev/null && [ -x "$LANGC" ]; then
    # upf's expression is deep enough that regspill uses the callee-saved spill
    # registers (rbx/r12/r13). It returns 0, so a C caller that keeps a value in
    # a callee-saved register across three calls to upf must get it back unchanged.
    cat > "$TMPD/uplnc_csr.e" <<'EOFU'
func upf()
{
  var int:a;var int:b;var int:c;var int:d;var int:e;var int:f;
  a=1;b=2;c=3;d=4;e=5;f=6;
  return (a+b)*(c+d)+(b+c)*(d+e)+(c+d)*(e+f)+(a+f)*(b+e)-((a+b)*(c+d)+(b+c)*(d+e)+(c+d)*(e+f)+(a+f)*(b+e));
}
EOFU
    "$LPP" "$TMPD/uplnc_csr.e" 2>/dev/null | "$LANGC" -march=x86_64 > "$TMPD/uplnc_csr.s" 2>/dev/null
    cat > "$TMPD/uplnc_csr_h.c" <<'EOFC'
extern long upf(void);
long __attribute__((noinline)) outer(long x){
  long acc=x; acc+=upf(); acc+=upf(); acc+=upf(); return acc;
}
int main(void){ return outer(1000)==1000 ? 0 : 1; }
EOFC
    if gcc -no-pie -O2 -w "$TMPD/uplnc_csr_h.c" "$TMPD/uplnc_csr.s" -o "$TMPD/uplnc_csr" 2>/dev/null; then
        if "$TMPD/uplnc_csr"; then ok "callee-saved regs preserved across a UPLNC call"
        else bad "callee-saved regs clobbered across a UPLNC call"; fi
    else
        bad "C-interop test failed to build"
    fi
else
    echo "  skip - needs native x86_64 gcc"
fi

echo "[7] i386 x87 backend: programs compile (-march=i386), assemble + run (-m32)"
# Find a working 32-bit toolchain. The default 'gcc' may lack 32-bit libgcc on
# some hosts (e.g. gcc-8 here), so fall back to a versioned gcc that has it.
M32=""
for cc in "gcc -m32" "gcc-12 -m32" "gcc-11 -m32" "gcc-10 -m32" "gcc-9 -m32"; do
    if echo 'int main(void){return 0;}' | $cc -x c - -o "$TMPD/uplnc_m32probe" 2>/dev/null; then
        M32="$cc"; break
    fi
done
if [ ! -x "$LANGC" ]; then
    bad "langc not built"
elif [ -z "$M32" ]; then
    echo "  skip - no working -m32 toolchain (need gcc-multilib / libc6-dev-i386)"
else
    while read -r name want; do
        [ -z "$name" ] && continue
        asm="$TMPD/uplnc_i386_$name.s"; bin="$TMPD/uplnc_i386_$name"
        "$TDIR/build/lpp1" "tests/progs/$name.e" 2>/dev/null \
            | "$TDIR/build/langc" -march=i386 > "$asm" 2>/dev/null
        if grep -qE 'not yet|[1-9][0-9]* error' "$asm"; then
            bad "i386 $name.e (compile)"
        # -no-pie: non-PIC absolute addressing; -fsigned-char to match i386 char
        elif ! $M32 -no-pie -fsigned-char "$asm" -o "$bin" 2>/dev/null; then
            bad "i386 $name.e (assemble/link)"
        else
            "$bin"; got=$?
            [ "$got" = "$want" ] && ok "i386 $name.e -> exit $got" \
                                 || bad "i386 $name.e (got $got, want $want)"
        fi
    done < tests/progs/expected.txt
    drvbin="$TMPD/uplnc_i386_driver"
    if perl "$DRIVER" -march=i386 -o "$drvbin" tests/progs/ret_const.e \
            2>"$TMPD/uplnc_i386_driver.err"; then
        "$drvbin"; got=$?
        [ "$got" = 42 ] && ok "driver selects a working i386 toolchain" \
                            || bad "i386 driver binary exits $got, want 42"
    else
        bad "driver selects a working i386 toolchain"
    fi
    grepbin="$TMPD/uplnc_i386_grep"
    if buildgrep i386 "$grepbin" 2>"$TMPD/uplnc_i386_grep.err"; then
        got=$(printf 'abz\nno\naxyz\n' | "$grepbin" '^a.*z$')
        want=$(printf 'abz\naxyz\n')
        [ "$got" = "$want" ] && ok "i386 multi-file grep matcher" \
                                 || bad "i386 multi-file grep matcher"
    else
        bad "i386 multi-file grep build"
    fi
    sortbin="$TMPD/uplnc_i386_sort"
    if buildsort i386 "$sortbin" 2>"$TMPD/uplnc_i386_sort.err"; then
        got=$(printf 'pear\napple\nBanana\nbanana\napple\n' | "$sortbin" -f)
        want=$(printf 'apple\napple\nBanana\nbanana\npear\n')
        [ "$got" = "$want" ] && ok "i386 multi-unit stable sort" \
                                 || bad "i386 multi-unit stable sort"
    else
        bad "i386 multi-unit sort build"
    fi
    calcbin="$TMPD/uplnc_i386_calc"
    if buildcalc i386 "$calcbin" 2>"$TMPD/uplnc_i386_calc.err"; then
        checkcalc i386 "$calcbin" ""
    else
        bad "i386 calc build"
    fi
    gatebenches i386
fi

echo "[8] arm64 backend: programs compile (-march=arm64), assemble + run"
# Cross-toolchain on x86 (binaries run via qemu-user binfmt), or native gcc on
# an arm64 host. Integer + floating point both run; the skip branch below is a
# safety net for any feature that errors cleanly (e.g. float params/returns).
A64=""
if command -v aarch64-linux-gnu-gcc >/dev/null; then A64="aarch64-linux-gnu-gcc -static"
elif [ "$(uname -m)" = "aarch64" ]; then A64="gcc -no-pie"; fi
if [ ! -x "$LANGC" ]; then
    bad "langc not built"
elif [ -z "$A64" ]; then
    echo "  skip - no aarch64 toolchain (need gcc-aarch64-linux-gnu + qemu-user-static)"
else
    while read -r name want; do
        [ -z "$name" ] && continue
        asm="$TMPD/uplnc_arm64_$name.s"; bin="$TMPD/uplnc_arm64_$name"
        "$TDIR/build/lpp1" "tests/progs/$name.e" 2>/dev/null \
            | "$TDIR/build/langc" -march=arm64 > "$asm" 2>/dev/null
        if grep -q 'not supported on arm64' "$asm"; then
            echo "  skip - arm64 $name.e (floating point not implemented on arm64 yet)"
        elif grep -qE '[1-9][0-9]* error' "$asm"; then
            bad "arm64 $name.e (compile)"
        elif ! $A64 "$asm" -o "$bin" 2>/dev/null; then
            bad "arm64 $name.e (assemble/link)"
        else
            "$bin"; got=$?
            [ "$got" = "$want" ] && ok "arm64 $name.e -> exit $got" \
                                 || bad "arm64 $name.e (got $got, want $want)"
        fi
    done < tests/progs/expected.txt
    drvbin="$TMPD/uplnc_arm64_driver"
    if perl "$DRIVER" -march=arm64 -o "$drvbin" tests/progs/ret_const.e \
            2>"$TMPD/uplnc_arm64_driver.err"; then
        "$drvbin"; got=$?
        [ "$got" = 42 ] && ok "driver selects the arm64 toolchain and flags" \
                            || bad "arm64 driver binary exits $got, want 42"
    else
        bad "driver selects the arm64 toolchain and flags"
    fi
    grepbin="$TMPD/uplnc_arm64_grep"
    if buildgrep arm64 "$grepbin" 2>"$TMPD/uplnc_arm64_grep.err"; then
        got=$(printf 'abz\nno\naxyz\n' | "$grepbin" '^a.*z$')
        want=$(printf 'abz\naxyz\n')
        [ "$got" = "$want" ] && ok "arm64 multi-file grep matcher" \
                                 || bad "arm64 multi-file grep matcher"
    else
        bad "arm64 multi-file grep build"
    fi
    sortbin="$TMPD/uplnc_arm64_sort"
    if buildsort arm64 "$sortbin" 2>"$TMPD/uplnc_arm64_sort.err"; then
        got=$(printf 'pear\napple\nBanana\nbanana\napple\n' | "$sortbin" -f)
        want=$(printf 'apple\napple\nBanana\nbanana\npear\n')
        [ "$got" = "$want" ] && ok "arm64 multi-unit stable sort" \
                                 || bad "arm64 multi-unit stable sort"
    else
        bad "arm64 multi-unit sort build"
    fi
    calcbin="$TMPD/uplnc_arm64_calc"
    if buildcalc arm64 "$calcbin" 2>"$TMPD/uplnc_arm64_calc.err"; then
        checkcalc arm64 "$calcbin" ""
    else
        bad "arm64 calc build"
    fi
    gatebenches arm64
    gatealign arm64 "$A64" "$TMPD/uplnc_arm64_initarr.s"
fi

echo "[9] riscv64 backend: programs compile (-march=riscv64), assemble + run"
# Cross-toolchain + qemu-user binfmt on x86, or native gcc on riscv64. Integer
# and floating point both run; the skip branch is a safety net for any feature
# that errors cleanly (e.g. float params/returns).
RV=""
if command -v riscv64-linux-gnu-gcc >/dev/null; then RV="riscv64-linux-gnu-gcc -static"
elif command -v riscv64-linux-gnu-gcc-10 >/dev/null; then RV="riscv64-linux-gnu-gcc-10 -static"
elif [ "$(uname -m)" = "riscv64" ]; then RV="gcc -no-pie"; fi
if [ ! -x "$LANGC" ]; then
    bad "langc not built"
elif [ -z "$RV" ]; then
    echo "  skip - no riscv64 toolchain (need gcc-riscv64-linux-gnu + qemu-user-static)"
else
    while read -r name want; do
        [ -z "$name" ] && continue
        asm="$TMPD/uplnc_riscv_$name.s"; bin="$TMPD/uplnc_riscv_$name"
        "$TDIR/build/lpp1" "tests/progs/$name.e" 2>/dev/null \
            | "$TDIR/build/langc" -march=riscv64 > "$asm" 2>/dev/null
        if grep -q 'not supported on riscv' "$asm"; then
            echo "  skip - riscv64 $name.e (floating point not implemented on riscv64 yet)"
        elif grep -qE '[1-9][0-9]* error' "$asm"; then
            bad "riscv64 $name.e (compile)"
        elif ! $RV "$asm" -o "$bin" 2>/dev/null; then
            bad "riscv64 $name.e (assemble/link)"
        else
            "$bin"; got=$?
            [ "$got" = "$want" ] && ok "riscv64 $name.e -> exit $got" \
                                 || bad "riscv64 $name.e (got $got, want $want)"
        fi
    done < tests/progs/expected.txt
    drvbin="$TMPD/uplnc_riscv_driver"
    if perl "$DRIVER" -march=riscv64 -o "$drvbin" tests/progs/ret_const.e \
            2>"$TMPD/uplnc_riscv_driver.err"; then
        "$drvbin"; got=$?
        [ "$got" = 42 ] && ok "driver selects the riscv64 toolchain and flags" \
                            || bad "riscv64 driver binary exits $got, want 42"
    else
        bad "driver selects the riscv64 toolchain and flags"
    fi
    grepbin="$TMPD/uplnc_riscv_grep"
    if buildgrep riscv64 "$grepbin" 2>"$TMPD/uplnc_riscv_grep.err"; then
        got=$(printf 'abz\nno\naxyz\n' | "$grepbin" '^a.*z$')
        want=$(printf 'abz\naxyz\n')
        [ "$got" = "$want" ] && ok "riscv64 multi-file grep matcher" \
                                 || bad "riscv64 multi-file grep matcher"
    else
        bad "riscv64 multi-file grep build"
    fi
    sortbin="$TMPD/uplnc_riscv_sort"
    if buildsort riscv64 "$sortbin" 2>"$TMPD/uplnc_riscv_sort.err"; then
        got=$(printf 'pear\napple\nBanana\nbanana\napple\n' | "$sortbin" -f)
        want=$(printf 'apple\napple\nBanana\nbanana\npear\n')
        [ "$got" = "$want" ] && ok "riscv64 multi-unit stable sort" \
                                 || bad "riscv64 multi-unit stable sort"
    else
        bad "riscv64 multi-unit sort build"
    fi
    calcbin="$TMPD/uplnc_riscv_calc"
    if buildcalc riscv64 "$calcbin" 2>"$TMPD/uplnc_riscv_calc.err"; then
        checkcalc riscv64 "$calcbin" ""
    else
        bad "riscv64 calc build"
    fi
    gatebenches riscv64
    gatealign riscv64 "$RV" "$TMPD/uplnc_riscv_initarr.s"
fi

echo "[10] mips64 backend: programs compile (-march=mips64), assemble + run"
# MIPS64 N64, big-endian -- the one big-endian target. Cross-toolchain + qemu
# binfmt on x86, or native gcc on mips64. Integer + floating point both run; the
# skip branch below is a safety net for any feature that errors cleanly.
MIPS=""
# -mno-abicalls -fno-pic -G 0: non-PIC, and -G 0 disables small-data so `dla`
# forms a full 64-bit *absolute* address rather than a $gp-relative one (we
# never set up $gp; calls go through $t9). See fixpoint.sh for the rationale.
if command -v mips64-linux-gnuabi64-gcc >/dev/null; then MIPS="mips64-linux-gnuabi64-gcc -static -mno-abicalls -fno-pic -G 0"
elif [ "$(uname -m)" = "mips64" ]; then MIPS="gcc -no-pie -mno-abicalls -fno-pic -G 0"; fi
# QEMU_MIPS=/path/to/qemu-mips64-static runs the test binaries through that
# emulator instead of binfmt -- point it at a strict (CI-matching) qemu, since
# the system binfmt one may silently tolerate unaligned ld/sd. Empty -> binfmt.
MIPSRUN="${QEMU_MIPS:-}"
if [ ! -x "$LANGC" ]; then
    bad "langc not built"
elif [ -z "$MIPS" ]; then
    echo "  skip - no mips64 toolchain (need gcc-mips64-linux-gnuabi64 + qemu-user-static)"
else
    while read -r name want; do
        [ -z "$name" ] && continue
        asm="$TMPD/uplnc_mips_$name.s"; bin="$TMPD/uplnc_mips_$name"
        "$TDIR/build/lpp1" "tests/progs/$name.e" 2>/dev/null \
            | "$TDIR/build/langc" -march=mips64 > "$asm" 2>/dev/null
        if grep -q 'not supported on mips' "$asm"; then
            echo "  skip - mips64 $name.e (floating point not implemented on mips64 yet)"
        elif grep -qE '[1-9][0-9]* error' "$asm"; then
            bad "mips64 $name.e (compile)"
        elif ! $MIPS "$asm" -o "$bin" 2>/dev/null; then
            bad "mips64 $name.e (assemble/link)"
        else
            $MIPSRUN "$bin"; got=$?
            [ "$got" = "$want" ] && ok "mips64 $name.e -> exit $got" \
                                 || bad "mips64 $name.e (got $got, want $want)"
        fi
    done < tests/progs/expected.txt
    drvbin="$TMPD/uplnc_mips_driver"
    if perl "$DRIVER" -march=mips64 -o "$drvbin" tests/progs/ret_const.e \
            2>"$TMPD/uplnc_mips_driver.err"; then
        $MIPSRUN "$drvbin"; got=$?
        [ "$got" = 42 ] && ok "driver selects the mips64 toolchain and flags" \
                            || bad "mips64 driver binary exits $got, want 42"
    else
        bad "driver selects the mips64 toolchain and flags"
    fi
    grepbin="$TMPD/uplnc_mips_grep"
    if buildgrep mips64 "$grepbin" 2>"$TMPD/uplnc_mips_grep.err"; then
        got=$(printf 'abz\nno\naxyz\n' | $MIPSRUN "$grepbin" '^a.*z$')
        want=$(printf 'abz\naxyz\n')
        [ "$got" = "$want" ] && ok "mips64 multi-file grep matcher" \
                                 || bad "mips64 multi-file grep matcher"
    else
        bad "mips64 multi-file grep build"
    fi
    sortbin="$TMPD/uplnc_mips_sort"
    if buildsort mips64 "$sortbin" 2>"$TMPD/uplnc_mips_sort.err"; then
        got=$(printf 'pear\napple\nBanana\nbanana\napple\n' | $MIPSRUN "$sortbin" -f)
        want=$(printf 'apple\napple\nBanana\nbanana\npear\n')
        [ "$got" = "$want" ] && ok "mips64 multi-unit stable sort" \
                                 || bad "mips64 multi-unit stable sort"
    else
        bad "mips64 multi-unit sort build"
    fi
    calcbin="$TMPD/uplnc_mips_calc"
    if buildcalc mips64 "$calcbin" 2>"$TMPD/uplnc_mips_calc.err"; then
        checkcalc mips64 "$calcbin" "$MIPSRUN"
    else
        bad "mips64 calc build"
    fi
    gatebenches mips64
fi

echo "[10b] ppc64le backend: programs compile (-march=ppc64le), assemble + run"
# PPC64LE (ELFv2). Cross-toolchain + qemu-user binfmt on x86, or native gcc on
# ppc64le. Integer + floating point both run; the skip branch is a safety net
# for any feature that errors cleanly.
PPC=""
# Cross builds must be static: qemu-ppc64le-static has no ppc64le dynamic
# loader to interpret the PT_INTERP of a dynamically linked binary.
if command -v powerpc64le-linux-gnu-gcc >/dev/null; then PPC="powerpc64le-linux-gnu-gcc -static"
elif [ "$(uname -m)" = "ppc64le" ]; then PPC="gcc -no-pie"; fi
# QEMU_PPC64=/path/to/qemu-ppc64le-static runs the test binaries through that
# emulator instead of binfmt. Empty -> binfmt.
PPCRUN="${QEMU_PPC64:-}"
if [ ! -x "$LANGC" ]; then
    bad "langc not built"
elif [ -z "$PPC" ]; then
    echo "  skip - no ppc64le toolchain (need gcc-powerpc64le-linux-gnu + qemu-user-static)"
else
    while read -r name want; do
        [ -z "$name" ] && continue
        asm="$TMPD/uplnc_ppc64_$name.s"; bin="$TMPD/uplnc_ppc64_$name"
        "$TDIR/build/lpp1" "tests/progs/$name.e" 2>/dev/null \
            | "$TDIR/build/langc" -march=ppc64le > "$asm" 2>/dev/null
        if grep -q 'not supported on ppc64' "$asm"; then
            echo "  skip - ppc64le $name.e (feature not implemented on ppc64le yet)"
        elif grep -qE '[1-9][0-9]* error' "$asm"; then
            bad "ppc64le $name.e (compile)"
        elif ! $PPC "$asm" -o "$bin" 2>/dev/null; then
            bad "ppc64le $name.e (assemble/link)"
        else
            $PPCRUN "$bin"; got=$?
            [ "$got" = "$want" ] && ok "ppc64le $name.e -> exit $got" \
                                 || bad "ppc64le $name.e (got $got, want $want)"
        fi
    done < tests/progs/expected.txt
    drvbin="$TMPD/uplnc_ppc64_driver"
    if perl "$DRIVER" -march=ppc64le -o "$drvbin" tests/progs/ret_const.e \
            2>"$TMPD/uplnc_ppc64_driver.err"; then
        $PPCRUN "$drvbin"; got=$?
        [ "$got" = 42 ] && ok "driver selects the ppc64le toolchain and flags" \
                            || bad "ppc64le driver binary exits $got, want 42"
    else
        bad "driver selects the ppc64le toolchain and flags"
    fi
    grepbin="$TMPD/uplnc_ppc64_grep"
    if buildgrep ppc64le "$grepbin" 2>"$TMPD/uplnc_ppc64_grep.err"; then
        got=$(printf 'abz\nno\naxyz\n' | $PPCRUN "$grepbin" '^a.*z$')
        want=$(printf 'abz\naxyz\n')
        [ "$got" = "$want" ] && ok "ppc64le multi-file grep matcher" \
                                 || bad "ppc64le multi-file grep matcher"
    else
        bad "ppc64le multi-file grep build"
    fi
    sortbin="$TMPD/uplnc_ppc64_sort"
    if buildsort ppc64le "$sortbin" 2>"$TMPD/uplnc_ppc64_sort.err"; then
        got=$(printf 'pear\napple\nBanana\nbanana\napple\n' | $PPCRUN "$sortbin" -f)
        want=$(printf 'apple\napple\nBanana\nbanana\npear\n')
        [ "$got" = "$want" ] && ok "ppc64le multi-unit stable sort" \
                                 || bad "ppc64le multi-unit stable sort"
    else
        bad "ppc64le multi-unit sort build"
    fi
    calcbin="$TMPD/uplnc_ppc64_calc"
    if buildcalc ppc64le "$calcbin" 2>"$TMPD/uplnc_ppc64_calc.err"; then
        checkcalc ppc64le "$calcbin" "$PPCRUN"
    else
        bad "ppc64le calc build"
    fi
    gatebenches ppc64le
    gatealign ppc64le "$PPC" "$TMPD/uplnc_ppc64_initarr.s"
fi

echo "[11] example utilities: examples/*.e build and run (M7 'proof it's real')"
# Real self-contained utilities written in UPLNC. Build + run them for the host's
# native arch (x86_64 or arm64 CI runner) and check behaviour against the system.
HOSTM=$(uname -m)
if [ "$HOSTM" = "x86_64" ] && command -v gcc >/dev/null; then UM="-march=x86_64"
elif [ "$HOSTM" = "aarch64" ] && command -v gcc >/dev/null; then UM="-march=arm64"
else UM=""; fi
# build an example utility for the host arch; echoes the binary path or "" on fail
buildutil() {  # $1 = name (without .e); $2 = "fmt" to link lib/fmt.e
    local bin="$TMPD/uplnc_$1"
    local args=("$DRIVER" "$UM" -o "$bin" "../examples/$1.e")
    if [ "${2:-}" = fmt ]; then
        args+=("../lib/fmt.e")
    fi
    perl "${args[@]}" \
        2>"$TMPD/uplnc_$1.driver.err" || { bad "$1.e (driver build)"; return 1; }
    echo "$bin"
}
if [ ! -x "$LANGC" ]; then
    bad "langc not built"
elif [ -z "$UM" ]; then
    echo "  skip - no native toolchain to build the examples on $HOSTM"
else
    if WC=$(buildutil wc); then
        got=$(printf 'hello world\nfoo bar baz\n' | "$WC")
        [ "$got" = "2 5 24" ] && ok "wc.e -> '$got'" || bad "wc.e (got '$got', want '2 5 24')"
        got=$(printf '' | "$WC")
        [ "$got" = "0 0 0" ] && ok "wc.e empty input -> '$got'" || bad "wc.e empty (got '$got')"
        want=$(wc < "$0" | awk '{print $1, $2, $3}'); got=$("$WC" < "$0")
        [ "$got" = "$want" ] && ok "wc.e matches system wc on a real file" \
                             || bad "wc.e vs system wc (got '$got', want '$want')"
    else bad "wc.e build"; fi
    if CAT=$(buildutil cat); then
        printf 'line1\nline2\n' > "$TMPD/uplnc_catf1"; printf 'AAA\n' > "$TMPD/uplnc_catf2"
        cmp -s <("$CAT" "$TMPD/uplnc_catf1" "$TMPD/uplnc_catf2") <(cat "$TMPD/uplnc_catf1" "$TMPD/uplnc_catf2") \
            && ok "cat.e concatenates files" || bad "cat.e (files)"
        cmp -s <(printf 'piped\n' | "$CAT") <(printf 'piped\n') \
            && ok "cat.e reads stdin with no args" || bad "cat.e (stdin)"
        "$CAT" "$TMPD/uplnc_nope" 2>/dev/null; [ "$?" = 1 ] \
            && ok "cat.e exits 1 on a missing file" || bad "cat.e (error exit)"
    else bad "cat.e build"; fi
    # lib/fmt.e (stdlib v0): fmtdemo prints the library's fixed output contract
    if FD=$(buildutil fmtdemo fmt); then
        printf 'int: 42 -7 0\npad: [    42] [000042] [   -42]\nunsigned: 4294967295\nhex: ff [0000beef] [    beef]\nstr: abc, char: xyz, pct: 100%%\nmix: val=1000 (03e8)\nflt: 1.500000 3.14 3\nfpad: [    -2.500] [000002.500] [0.062]\nfedge: [-0.000000] [1.250000000000000000]\nfclamp: [1] [1.250000000000000000]\nsci: 1.500000e+00 1.00e+01 [00002.50e-04] -4.212500e+01\ngen: 2.5 100 0.0001 1e-05 123 1.23457e+06\nexact: 2.602900636204250e+180 8.41151214888311e+106 4.94065645841246544e-324 1.79769313486231571e+308\nhalf: 1.3e+00 1.3\n' > "$TMPD/uplnc_fmtdemo.want"
        if timeout 5 "$FD" > "$TMPD/uplnc_fmtdemo.out" 2>&1 \
                && cmp -s "$TMPD/uplnc_fmtdemo.out" "$TMPD/uplnc_fmtdemo.want"; then
            ok "fmtdemo.e matches the lib/fmt.e output contract"
        else
            bad "fmtdemo.e output or timeout"
        fi
    else bad "fmtdemo.e + lib/fmt.e build"; fi
    if HD=$(buildutil hexdump fmt); then
        printf 'hello world\n' | "$HD" > "$TMPD/uplnc_hex1.out"
        printf '00000000  68 65 6c 6c 6f 20 77 6f 72 6c 64 0a              |hello world.|\n' > "$TMPD/uplnc_hex1.want"
        cmp -s "$TMPD/uplnc_hex1.out" "$TMPD/uplnc_hex1.want" \
            && ok "hexdump.e partial line" || bad "hexdump.e partial line"
        printf 'ABCDEFGHIJKLMNO\377' | "$HD" > "$TMPD/uplnc_hex2.out"
        printf '00000000  41 42 43 44 45 46 47 48 49 4a 4b 4c 4d 4e 4f ff  |ABCDEFGHIJKLMNO.|\n' > "$TMPD/uplnc_hex2.want"
        cmp -s "$TMPD/uplnc_hex2.out" "$TMPD/uplnc_hex2.want" \
            && ok "hexdump.e full line + high byte" || bad "hexdump.e full line"
    else bad "hexdump.e + lib/fmt.e build"; fi

    GREP="$TMPD/uplnc_grep"
    if buildgrep "${UM#-march=}" "$GREP" 2>"$TMPD/uplnc_grep.driver.err"; then
        printf 'Alpha\naxb\nacccb\nomega\n' > "$TMPD/uplnc_grep_f1"
        printf 'alpha\nzzz\nab\n' > "$TMPD/uplnc_grep_f2"
        if cmp -s <("$GREP" '^a.*b$' "$TMPD/uplnc_grep_f1" "$TMPD/uplnc_grep_f2") \
                  <(grep '^a.*b$' "$TMPD/uplnc_grep_f1" "$TMPD/uplnc_grep_f2"); then
            ok "grep.e regex subset matches system grep across files"
        else
            bad "grep.e regex subset vs system grep"
        fi

        got=$(printf 'Alpha\nHELLO!\nalpha\n' | "$GREP" -ni '^alpha$')
        want=$(printf '1:Alpha\n3:alpha\n')
        [ "$got" = "$want" ] && ok "grep.e combined -n/-i options" \
                                 || bad "grep.e -n/-i (got '$got')"
        got=$(printf 'keep\ndrop\n' | "$GREP" -v '^drop$')
        [ "$got" = keep ] && ok "grep.e -v inversion" || bad "grep.e -v inversion"
        got=$(printf 'a.c\nabc\n' | "$GREP" 'a\.c')
        [ "$got" = 'a.c' ] && ok "grep.e backslash escaping" || bad "grep.e escaping"
        got=$(printf '%s\n' '-x' 'x' | "$GREP" -- '-x')
        [ "$got" = '-x' ] && ok "grep.e -- permits a dash pattern" \
                               || bad "grep.e -- handling"

        "$GREP" absent "$TMPD/uplnc_grep_f1" >/dev/null 2>&1
        [ "$?" = 1 ] && ok "grep.e exits 1 when no line is selected" \
                         || bad "grep.e no-match exit status"
        "$GREP" x "$TMPD/uplnc_grep_missing" >/dev/null 2>"$TMPD/uplnc_grep_missing.err"
        [ "$?" = 2 ] && grep -q 'cannot open' "$TMPD/uplnc_grep_missing.err" \
            && ok "grep.e exits 2 on an input error" || bad "grep.e input-error status"
        "$GREP" "abc\\" </dev/null >/dev/null 2>"$TMPD/uplnc_grep_pattern.err"
        [ "$?" = 2 ] && grep -q 'invalid or too long pattern' "$TMPD/uplnc_grep_pattern.err" \
            && ok "grep.e rejects an invalid pattern" || bad "grep.e invalid pattern"

        longline=$(printf '%01024d' 0 | tr 0 x)
        printf '%s\nok\n' "$longline" > "$TMPD/uplnc_grep_long"
        "$GREP" ok "$TMPD/uplnc_grep_long" >"$TMPD/uplnc_grep_long.out" \
            2>"$TMPD/uplnc_grep_long.err"
        rc=$?
        [ "$rc" = 2 ] && grep -q 'line too long' "$TMPD/uplnc_grep_long.err" \
            && grep -qx ok "$TMPD/uplnc_grep_long.out" \
            && ok "grep.e diagnoses and discards an overlong line" \
            || bad "grep.e overlong-line handling"

        hardpat=""
        for _ in $(seq 1 40); do hardpat="${hardpat}a*"; done
        hardpat="${hardpat}b"
        hardline="$(printf '%0500d' 0 | tr 0 a)c"
        printf '%s\n' "$hardline" | "$GREP" "$hardpat" >/dev/null \
            2>"$TMPD/uplnc_grep_steps.err"
        rc=$?
        [ "$rc" = 2 ] && grep -q 'match limit exceeded' "$TMPD/uplnc_grep_steps.err" \
            && ok "grep.e bounds pathological backtracking" \
            || bad "grep.e backtracking limit"
    else
        bad "grep.e multi-file build"
    fi

    SORT="$TMPD/uplnc_sort"
    if buildsort "${UM#-march=}" "$SORT" 2>"$TMPD/uplnc_sort.driver.err"; then
        printf 'pear\napple\n\nkiwi\n' > "$TMPD/uplnc_sort_f1"
        printf 'banana\napple\norange\n' > "$TMPD/uplnc_sort_f2"
        if cmp -s <("$SORT" "$TMPD/uplnc_sort_f1" "$TMPD/uplnc_sort_f2") \
                  <(LC_ALL=C sort "$TMPD/uplnc_sort_f1" "$TMPD/uplnc_sort_f2"); then
            ok "sort.e matches system sort across files"
        else
            bad "sort.e default ordering vs system sort"
        fi

        printf 'b\nA\na\nB\na\n' > "$TMPD/uplnc_sort_case"
        if cmp -s <("$SORT" -fr "$TMPD/uplnc_sort_case") \
                  <(LC_ALL=C sort -f -r -s "$TMPD/uplnc_sort_case"); then
            ok "sort.e combined -f/-r is stable"
        else
            bad "sort.e combined -f/-r"
        fi
        if cmp -s <("$SORT" -fu "$TMPD/uplnc_sort_case") \
                  <(LC_ALL=C sort -f -s -u "$TMPD/uplnc_sort_case"); then
            ok "sort.e -u uses the selected comparator"
        else
            bad "sort.e folded unique ordering"
        fi

        : > "$TMPD/uplnc_sort_grow"
        for n in $(seq 300 -1 1); do
            printf '%03d-%0200d\n' "$n" 0 >> "$TMPD/uplnc_sort_grow"
        done
        if cmp -s <("$SORT" "$TMPD/uplnc_sort_grow") \
                  <(LC_ALL=C sort "$TMPD/uplnc_sort_grow"); then
            ok "sort.e grows its line and pointer buffers"
        else
            bad "sort.e dynamic storage growth"
        fi

        printf 'z\n\ny' > "$TMPD/uplnc_sort_nonl"
        if cmp -s <("$SORT" "$TMPD/uplnc_sort_nonl") \
                  <(LC_ALL=C sort "$TMPD/uplnc_sort_nonl"); then
            ok "sort.e handles blank and unterminated final lines"
        else
            bad "sort.e final-line handling"
        fi
        if cmp -s <(printf '\377\n\200\nA\n' | "$SORT") \
                  <(printf '\377\n\200\nA\n' | LC_ALL=C sort); then
            ok "sort.e compares non-ASCII bytes as unsigned"
        else
            bad "sort.e unsigned-byte ordering"
        fi

        printf 'dash file\nalpha\n' > "$TMPD/-sort-data"
        if (cd "$TMPD" && "$SORT" -- -sort-data > uplnc_sort_dash.out) \
                && (cd "$TMPD" && LC_ALL=C sort -- -sort-data > uplnc_sort_dash.want) \
                && cmp -s "$TMPD/uplnc_sort_dash.out" "$TMPD/uplnc_sort_dash.want"; then
            ok "sort.e -- permits a dash-prefixed file"
        else
            bad "sort.e -- handling"
        fi

        "$SORT" "$TMPD/uplnc_sort_missing" "$TMPD/uplnc_sort_f2" \
            > "$TMPD/uplnc_sort_missing.out" 2> "$TMPD/uplnc_sort_missing.err"
        rc=$?
        [ "$rc" = 2 ] && grep -q 'cannot open' "$TMPD/uplnc_sort_missing.err" \
            && cmp -s "$TMPD/uplnc_sort_missing.out" <(LC_ALL=C sort "$TMPD/uplnc_sort_f2") \
            && ok "sort.e reports an input error after sorting valid files" \
            || bad "sort.e input-error handling"

        printf 'a\0b\n' | "$SORT" > "$TMPD/uplnc_sort_nul.out" \
            2> "$TMPD/uplnc_sort_nul.err"
        rc=$?
        [ "$rc" = 2 ] && grep -q 'embedded NUL' "$TMPD/uplnc_sort_nul.err" \
            && [ ! -s "$TMPD/uplnc_sort_nul.out" ] \
            && ok "sort.e rejects embedded NUL without truncating" \
            || bad "sort.e embedded-NUL handling"
    else
        bad "sort.e multi-unit build"
    fi

    # calc.e: expression interpreter (heap AST of struct nodes + methods, %f)
    if CALC=$(buildutil calc fmt); then
        printf '1+2*3\n(1+2)*3\n-4/8\nx = 2.5\nx*x\n3*(x-0.5)-1\n10/0\n-10/0\n0/0\n10000000000.0*3\n0.1+0.2\ny\n2+\n' \
            > "$TMPD/uplnc_calc.in"
        printf '7\n9\n-0.500000\n2.500000\n6.250000\n5\ninf\n-inf\nnan\n3.000000e+10\n0.300000\n' \
            > "$TMPD/uplnc_calc.want"
        printf 'calc:12: unset variable '"'"'y'"'"'\ncalc:13: parse error at column 3\n' \
            > "$TMPD/uplnc_calc.werr"
        timeout 5 "$CALC" < "$TMPD/uplnc_calc.in" \
            > "$TMPD/uplnc_calc.out" 2> "$TMPD/uplnc_calc.err"
        rc=$?
        [ "$rc" = 1 ] && cmp -s "$TMPD/uplnc_calc.out" "$TMPD/uplnc_calc.want" \
            && cmp -s "$TMPD/uplnc_calc.err" "$TMPD/uplnc_calc.werr" \
            && ok "calc.e evaluates the pinned session (values, inf/nan, errors)" \
            || bad "calc.e session transcript"
        got=$(printf '1+2*3\n-(2.5+1.5)/2\nz=1.5\nz*z*z\n' | timeout 5 "$CALC" -n)
        rc=$?
        want=$(printf '7  (5 nodes)\n-2  (6 nodes)\n1.500000  (1 nodes)\n3.375000  (5 nodes)\n')
        [ "$rc" = 0 ] && [ "$got" = "$want" ] \
            && ok "calc.e -n reports method-computed node counts, exit 0" \
            || bad "calc.e -n node counts"
        timeout 5 "$CALC" -q </dev/null >/dev/null 2>"$TMPD/uplnc_calc_use.err"
        [ "$?" = 2 ] && grep -q 'usage:' "$TMPD/uplnc_calc_use.err" \
            && ok "calc.e rejects unknown options with usage and status 2" \
            || bad "calc.e usage handling"
        python3 -c "print('1+'*100+'1'); print('2*3')" | timeout 5 "$CALC" \
            > "$TMPD/uplnc_calc_long.out" 2>/dev/null
        [ "$?" = 0 ] && [ "$(tail -1 "$TMPD/uplnc_calc_long.out")" = 6 ] \
            && [ "$(head -1 "$TMPD/uplnc_calc_long.out")" = 101 ] \
            && ok "calc.e handles a 100-term expression and continues" \
            || bad "calc.e long expression"
        python3 -c "print('1+'*200+'1')" | timeout 5 "$CALC" \
            >/dev/null 2>"$TMPD/uplnc_calc_over.err"
        [ "$?" = 1 ] && grep -q 'line too long' "$TMPD/uplnc_calc_over.err" \
            && ok "calc.e diagnoses an overlong line and exits 1" \
            || bad "calc.e overlong line"
        python3 -c "print('a='+'131'+'0'*152); print('a*a'); print('(a*a)/(a*a)'); print('2147483647')" \
            | timeout 5 "$CALC" >"$TMPD/uplnc_calc_bounds.out" 2>/dev/null
        rc=$?
        printf '1.310000e+154\n1.716100e+308\n1\n2147483647\n' \
            >"$TMPD/uplnc_calc_bounds.want"
        [ "$rc" = 0 ] && cmp -s "$TMPD/uplnc_calc_bounds.out" "$TMPD/uplnc_calc_bounds.want" \
            && ok "calc.e distinguishes finite extremes and exact integer bounds" \
            || bad "calc.e numeric output bounds"
        printf '1\0/0\n2+2\n' | timeout 5 "$CALC" \
            >"$TMPD/uplnc_calc_nul.out" 2>"$TMPD/uplnc_calc_nul.err"
        rc=$?
        [ "$rc" = 1 ] && [ "$(cat "$TMPD/uplnc_calc_nul.out")" = 4 ] \
            && grep -q 'calc:1: embedded NUL is not supported' "$TMPD/uplnc_calc_nul.err" \
            && ok "calc.e rejects an embedded NUL and continues with the next line" \
            || bad "calc.e embedded-NUL handling"
        timeout 5 "$CALC" < "$TMPD" \
            >"$TMPD/uplnc_calc_read.out" 2>"$TMPD/uplnc_calc_read.err"
        rc=$?
        [ "$rc" = 1 ] && [ ! -s "$TMPD/uplnc_calc_read.out" ] \
            && grep -q 'calc: input read error' "$TMPD/uplnc_calc_read.err" \
            && ok "calc.e reports an input read failure" \
            || bad "calc.e input read failure"
    else
        bad "calc.e + lib/fmt.e build"
    fi

    # uplncfmt.e: the source formatter. Its correctness bar is unique -- a
    # formatted source must compile to the SAME instructions, since lpp1
    # discards exactly the whitespace it rearranges. langc echoes each source
    # line as a `#:` assembler comment (reflecting the reindentation), so the
    # semantic-preservation check compares the emitted code with those echo
    # comments stripped.
    if FMT=$(buildutil uplncfmt); then
        # basic reindentation + idempotence, on a deliberately messy input
        printf 'func f()\n{\nvar int:x;\n    if(x){\n  x=1;\n      }\nreturn x;\n}\n' \
            > "$TMPD/uplnc_fmt_in.e"
        printf 'func f()\n{\n  var int:x;\n  if(x){\n    x=1;\n  }\n  return x;\n}\n' \
            > "$TMPD/uplnc_fmt_want.e"
        timeout 5 "$FMT" "$TMPD/uplnc_fmt_in.e" > "$TMPD/uplnc_fmt_out.e" 2>/dev/null
        cmp -s "$TMPD/uplnc_fmt_out.e" "$TMPD/uplnc_fmt_want.e" \
            && ok "uplncfmt reindents to canonical two-space depth" \
            || bad "uplncfmt reindentation"
        timeout 5 "$FMT" "$TMPD/uplnc_fmt_out.e" > "$TMPD/uplnc_fmt_out2.e" 2>/dev/null
        cmp -s "$TMPD/uplnc_fmt_out.e" "$TMPD/uplnc_fmt_out2.e" \
            && ok "uplncfmt is idempotent" || bad "uplncfmt idempotence"
        # braces inside strings/char-literals/comments must not move indentation
        printf 'func g(t:*char)\n{\nif(t[0]=='"'"'{'"'"'){\nt="a{b}c";   /* } { */\nreturn 0;\n}\nreturn 1;\n}\n' \
            > "$TMPD/uplnc_fmt_tricky.e"
        timeout 5 "$FMT" "$TMPD/uplnc_fmt_tricky.e" > "$TMPD/uplnc_fmt_tricky.out" 2>/dev/null
        "$LPP" "$TMPD/uplnc_fmt_tricky.e" 2>/dev/null | "$LANGC" -march=x86_64 2>/dev/null \
            | grep -v '^#' > "$TMPD/uplnc_fmt_orig.s"
        "$LPP" "$TMPD/uplnc_fmt_tricky.out" 2>/dev/null | "$LANGC" -march=x86_64 2>/dev/null \
            | grep -v '^#' > "$TMPD/uplnc_fmt_fmtd.s"
        cmp -s "$TMPD/uplnc_fmt_orig.s" "$TMPD/uplnc_fmt_fmtd.s" \
            && ok "uplncfmt preserves semantics with braces in strings/comments" \
            || bad "uplncfmt string/comment brace handling"
        # replacement-text braces on directives do not belong to the current
        # source location and must not shift the following top-level code
        printf '#define OPEN {\nfunc h()\n{\nreturn 0;\n}\n' > "$TMPD/uplnc_fmt_directive.e"
        printf '#define OPEN {\nfunc h()\n{\n  return 0;\n}\n' > "$TMPD/uplnc_fmt_directive.want"
        timeout 5 "$FMT" "$TMPD/uplnc_fmt_directive.e" \
            > "$TMPD/uplnc_fmt_directive.out" 2>/dev/null
        cmp -s "$TMPD/uplnc_fmt_directive.out" "$TMPD/uplnc_fmt_directive.want" \
            && ok "uplncfmt ignores braces in directive replacement text" \
            || bad "uplncfmt directive brace handling"
        # the flagship: formatting real sources compiles to byte-identical
        # instructions. -w rewrites a copy beside the original so any relative
        # #include (grep_match.he) still resolves; the compiler's own units and
        # a macro-using multi-unit example are the sharpest cases.
        fmt_bad=0
        fmtdir="$TMPD/uplnc_fmt_src"
        mkdir -p "$fmtdir"
        cp ../examples/*.e ../examples/*.he ../lib/*.e ../lib/*.he ../src/*.e ../src/*.he "$fmtdir/" 2>/dev/null
        for u in wc.e cat.e grep_match.e grep_match.he sort_lines.e fmt.e langc.e codegen.e lpp1.e; do
            [ -f "$fmtdir/$u" ] && timeout 15 "$FMT" -w "$fmtdir/$u" 2>/dev/null
        done
        for u in wc.e cat.e grep_match.e sort_lines.e fmt.e langc.e codegen.e lpp1.e; do
            case "$u" in wc.e|cat.e|grep_match.e) o="../examples/$u";;
                         sort_lines.e) o="../examples/$u";;
                         fmt.e) o="../lib/$u";; *) o="../src/$u";; esac
            "$LPP" "$o" 2>/dev/null | "$LANGC" -march=x86_64 2>/dev/null \
                | grep -v '^#' > "$TMPD/uplnc_fmt_ua.s"
            "$LPP" "$fmtdir/$u" 2>/dev/null | "$LANGC" -march=x86_64 2>/dev/null \
                | grep -v '^#' > "$TMPD/uplnc_fmt_ub.s"
            cmp -s "$TMPD/uplnc_fmt_ua.s" "$TMPD/uplnc_fmt_ub.s" || { fmt_bad=1; echo "         $u differs"; }
        done
        [ "$fmt_bad" = 0 ] \
            && ok "uplncfmt formats examples, lib, and the compiler without changing code" \
            || bad "uplncfmt semantic preservation on real sources"
        # -l check mode lists exactly the files whose formatting would change
        # (byte equality against the input); canonical files stay silent.
        printf 'func a()\n{\nreturn 1;\n}\n' > "$TMPD/uplnc_fmt_needs.e"
        printf 'func a()\n{\n  return 1;\n}\n' > "$TMPD/uplnc_fmt_canon.e"
        lout=$(timeout 5 "$FMT" -l "$TMPD/uplnc_fmt_needs.e" "$TMPD/uplnc_fmt_canon.e" 2>/dev/null)
        lrc=$?
        if [ "$lrc" = 1 ] && [ "$lout" = "$TMPD/uplnc_fmt_needs.e" ] \
                && timeout 5 "$FMT" -l "$TMPD/uplnc_fmt_canon.e" >/dev/null 2>&1; then
            ok "uplncfmt -l lists exactly the files needing formatting"
        else
            bad "uplncfmt -l check mode"
        fi
        # CRLF is not canonical: -l must list it and -w must normalize it to
        # LF, producing the same canonical source as a native-LF input.
        printf 'func a()\r\n{\r\n  return 1;\r\n}\r\n' > "$TMPD/uplnc_fmt_crlf.e"
        crlfout=$(timeout 5 "$FMT" -l "$TMPD/uplnc_fmt_crlf.e" 2>/dev/null)
        crlfrc=$?
        timeout 5 "$FMT" -w "$TMPD/uplnc_fmt_crlf.e" 2>/dev/null
        crlfwrc=$?
        if [ "$crlfrc" = 1 ] && [ "$crlfout" = "$TMPD/uplnc_fmt_crlf.e" ] \
                && [ "$crlfwrc" = 0 ] \
                && cmp -s "$TMPD/uplnc_fmt_crlf.e" "$TMPD/uplnc_fmt_canon.e"; then
            ok "uplncfmt lists and normalizes CRLF source"
        else
            bad "uplncfmt CRLF normalization"
        fi
        # A double-converted DOS file (\r\r\n) must normalize in ONE -w pass:
        # every CR before the LF is dropped, so -l is immediately silent and
        # the result matches the canonical LF file.
        printf 'func a()\r\r\n{\r\r\n  return 1;\r\r\n}\r\r\n' > "$TMPD/uplnc_fmt_crcr.e"
        timeout 5 "$FMT" -w "$TMPD/uplnc_fmt_crcr.e" 2>/dev/null
        crcrwrc=$?
        if [ "$crcrwrc" = 0 ] \
                && timeout 5 "$FMT" -l "$TMPD/uplnc_fmt_crcr.e" >/dev/null 2>&1 \
                && cmp -s "$TMPD/uplnc_fmt_crcr.e" "$TMPD/uplnc_fmt_canon.e"; then
            ok "uplncfmt normalizes stacked CRs in one pass (idempotence)"
        else
            bad "uplncfmt stacked-CR idempotence"
        fi
        # The format gate: every tracked source file is canonical. Input
        # fixtures are excluded on principle -- fuzz corpus files and
        # pp_input.e are byte-exact test inputs, not source to style.
        if command -v git >/dev/null \
                && git -C .. rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            gfiles=()
            while IFS= read -r -d '' gf; do
                case "$gf" in
                    transpiler/fuzz/corpus/*|transpiler/tests/pp_input.e) continue;;
                esac
                gfiles+=("../$gf")
            done < <(git -C .. ls-files -z '*.e' '*.he')
            # Keep one canonical space-containing path in the invocation so
            # the gate's argv handling stays pinned even if the tracked tree
            # currently has no such pathname.
            spaced="$TMPD/uplnc format gate.e"
            cp "$TMPD/uplnc_fmt_canon.e" "$spaced"
            gfiles+=("$spaced")
            gout=$(timeout 60 "$FMT" -l "${gfiles[@]}" 2>/dev/null)
            if [ "$?" = 0 ] && [ -z "$gout" ]; then
                ok "format gate: every tracked source is canonically formatted"
            else
                bad "format gate: run uplncfmt -w on: $(printf '%s\n' "$gout" | tr '\n' ' ')"
            fi
        else
            echo "  skip - format gate needs a git checkout"
        fi
        # a line that overflows 1023 bytes after formatting warns and exits 1
        printf 'func f()\n{\n  var int:%s;\n}\n' "$(python3 -c 'print("x"*1020)')" \
            > "$TMPD/uplnc_fmt_long.e"
        timeout 5 "$FMT" "$TMPD/uplnc_fmt_long.e" >/dev/null 2>"$TMPD/uplnc_fmt_long.err"
        [ "$?" = 1 ] && grep -q 'exceeds 1023 bytes' "$TMPD/uplnc_fmt_long.err" \
            && ok "uplncfmt warns and exits 1 on an over-long formatted line" \
            || bad "uplncfmt overlong-line warning"
        # Physical lines are not capped by an internal scratch buffer. The
        # warning is expected, but every byte must survive, especially with -w.
        python3 -c 'print("x"*5000)' > "$TMPD/uplnc_fmt_verylong.e"
        cp "$TMPD/uplnc_fmt_verylong.e" "$TMPD/uplnc_fmt_verylong.want"
        timeout 5 "$FMT" -w "$TMPD/uplnc_fmt_verylong.e" 2>/dev/null
        [ "$?" = 1 ] && cmp -s "$TMPD/uplnc_fmt_verylong.e" "$TMPD/uplnc_fmt_verylong.want" \
            && ok "uplncfmt -w preserves physical lines beyond 4095 bytes" \
            || bad "uplncfmt physical-line preservation"
        # Atomic replacement retains mode bits and follows a symlink rather
        # than replacing the link itself.
        printf 'func z()\n{\nreturn 0;\n}\n' > "$TMPD/uplnc_fmt_mode.e"
        chmod 755 "$TMPD/uplnc_fmt_mode.e"
        ln -s "$TMPD/uplnc_fmt_mode.e" "$TMPD/uplnc_fmt_link.e"
        timeout 5 "$FMT" -w "$TMPD/uplnc_fmt_link.e" 2>/dev/null
        fmt_rc=$?
        mode=$(stat -c %a "$TMPD/uplnc_fmt_mode.e")
        [ "$fmt_rc" = 0 ] && [ -L "$TMPD/uplnc_fmt_link.e" ] && [ "$mode" = 755 ] \
            && grep -q '^  return 0;$' "$TMPD/uplnc_fmt_mode.e" \
            && ok "uplncfmt -w preserves modes and symlink identity" \
            || bad "uplncfmt atomic replacement metadata"
        # A failed temp-file creation must be diagnosed as such (mkstemp's C
        # `int` -1 is unextended on 64-bit-word targets; cint() recovers the
        # sign so the fd<0 check fires and the message is accurate) and the
        # original file left byte-for-byte intact.
        mkdir -p "$TMPD/uplnc_fmt_rodir"
        printf 'func q()\n{\nreturn 1;\n}\n' > "$TMPD/uplnc_fmt_rodir/f.e"
        cp "$TMPD/uplnc_fmt_rodir/f.e" "$TMPD/uplnc_fmt_rodir_orig"
        chmod 555 "$TMPD/uplnc_fmt_rodir"
        timeout 5 "$FMT" -w "$TMPD/uplnc_fmt_rodir/f.e" 2>"$TMPD/uplnc_fmt_rodir.err"
        fmt_rc=$?
        chmod 755 "$TMPD/uplnc_fmt_rodir"
        [ "$fmt_rc" = 2 ] \
            && grep -q 'cannot create temporary file' "$TMPD/uplnc_fmt_rodir.err" \
            && cmp -s "$TMPD/uplnc_fmt_rodir/f.e" "$TMPD/uplnc_fmt_rodir_orig" \
            && ok "uplncfmt diagnoses a failed temp file and keeps the original" \
            || bad "uplncfmt temp-file failure handling"
        # Buffered output failures must be visible to scripts.
        if [ -e /dev/full ]; then
            timeout 5 "$FMT" "$TMPD/uplnc_fmt_want.e" > /dev/full 2>"$TMPD/uplnc_fmt_full.err"
            [ "$?" = 2 ] && grep -q 'write error' "$TMPD/uplnc_fmt_full.err" \
                && ok "uplncfmt reports output write failures" \
                || bad "uplncfmt output failure status"
        fi
        # usage/error statuses
        timeout 5 "$FMT" -z </dev/null >/dev/null 2>&1; [ "$?" = 2 ] \
            && ok "uplncfmt rejects unknown options (status 2)" || bad "uplncfmt usage"
        timeout 5 "$FMT" "$TMPD/uplnc_fmt_absent.e" >/dev/null 2>&1; [ "$?" = 2 ] \
            && ok "uplncfmt reports a missing file (status 2)" || bad "uplncfmt missing file"
    else
        bad "uplncfmt.e build"
    fi
fi

echo "[12] -g debug info: .file/.loc line tables, with machine code unchanged"
cat > "$TMPD/uplnc_dbg.e" <<'DBGEOF'
func addone(x:int)
{
  return x+1;
}
func main()
{
  var int:i;
  i=addone(41);
  i=i+1;
  return i-1;
}
DBGEOF
./build/lpp1 "$TMPD/uplnc_dbg.e" > "$TMPD/uplnc_dbg.i" 2>/dev/null

# line accuracy: the statements on lines 3 and 8..10 must appear verbatim
./build/langc -march=x86_64 -g < "$TMPD/uplnc_dbg.i" > "$TMPD/uplnc_dbg_g.s" 2>/dev/null
if grep -q '\.file 1 ' "$TMPD/uplnc_dbg_g.s" \
        && grep -q '^	\.loc 1 3$' "$TMPD/uplnc_dbg_g.s" \
        && grep -q '^	\.loc 1 8$' "$TMPD/uplnc_dbg_g.s" \
        && grep -q '^	\.loc 1 9$' "$TMPD/uplnc_dbg_g.s" \
        && grep -q '^	\.loc 1 10$' "$TMPD/uplnc_dbg_g.s"; then
    ok "-g emits .file and statement-accurate .loc directives"
else
    bad "-g .loc line accuracy"
fi

# default output stays free of debug directives
./build/langc -march=x86_64 < "$TMPD/uplnc_dbg.i" > "$TMPD/uplnc_dbg_ng.s" 2>/dev/null
if grep -q '\.loc\|\.file' "$TMPD/uplnc_dbg_ng.s"; then
    bad "no .loc/.file without -g"
else
    ok "no .loc/.file without -g"
fi

# -g must not change the generated instructions on any backend. Strip the
# debug-only output (whole .debug_* sections, CFI/line directives, debug
# labels) from the -g assembly and normalize redundant .text directives on
# both sides; what remains must be byte-identical.
cat > "$TMPD/uplnc_stripdbg.awk" <<'DBGEOF'
/^\t\.section \.debug_/ { indbg=1; next }
/^\t\.section / { indbg=0 }
/^\t\.text/ { indbg=0; next }
/^\t\.data/ { indbg=0 }
indbg { next }
/^\t\.cfi_/ { next }
/^\t\.loc / { next }
/^\t\.file / { next }
/^\.LFB[0-9]+:$/ { next }
/^\.LFE[0-9]+:$/ { next }
/^\.LPS[0-9]+:$/ { next }
/^\.Ltext0:$/ { next }
/^\.Letext0:$/ { next }
{ print }
DBGEOF
for a in i386 x86_64 arm64 riscv64 mips64; do
    ./build/langc "-march=$a"    < "$TMPD/uplnc_dbg.i" > "$TMPD/uplnc_dbg_$a.s"  2>/dev/null
    ./build/langc "-march=$a" -g < "$TMPD/uplnc_dbg.i" > "$TMPD/uplnc_dbg_${a}_g.s" 2>/dev/null
    if awk -f "$TMPD/uplnc_stripdbg.awk" "$TMPD/uplnc_dbg_${a}_g.s" \
            | cmp -s - <(grep -v '^	\.text$' "$TMPD/uplnc_dbg_$a.s"); then
        ok "-g leaves $a code unchanged (directives only)"
    else
        bad "-g perturbs $a code"
    fi
done

# a second file via #include gets its own .file number
cat > "$TMPD/uplnc_dbg_inc.he" <<'DBGEOF'
func triple(x:int)
{
  return x*3;
}
DBGEOF
printf '#include "uplnc_dbg_inc.he"\nfunc main()\n{\n  return triple(14);\n}\n' \
    > "$TMPD/uplnc_dbg_multi.e"
./build/lpp1 "$TMPD/uplnc_dbg_multi.e" 2>/dev/null \
    | ./build/langc -march=x86_64 -g > "$TMPD/uplnc_dbg_multi.s" 2>/dev/null
if grep -q '\.file 1 .*uplnc_dbg_inc\.he' "$TMPD/uplnc_dbg_multi.s" \
        && grep -q '\.file 2 .*uplnc_dbg_multi\.e' "$TMPD/uplnc_dbg_multi.s" \
        && grep -q '^	\.loc 2 4$' "$TMPD/uplnc_dbg_multi.s"; then
    ok "-g assigns per-file numbers across #include"
else
    bad "-g multi-file .file numbering"
fi

# preserve lpp1's full filename instead of truncating it at the old 79-byte limit
DBGLONG="$TMPD/uplnc_dbg_abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnop.e"
cp "$TMPD/uplnc_dbg.e" "$DBGLONG"
./build/lpp1 "$DBGLONG" > "$TMPD/uplnc_dbg_long.i" 2>/dev/null
./build/langc -march=x86_64 -g < "$TMPD/uplnc_dbg_long.i" \
    > "$TMPD/uplnc_dbg_long.s" 2>/dev/null
if grep -Fq "$DBGLONG" "$TMPD/uplnc_dbg_long.s"; then
    ok "-g preserves long source filenames"
else
    bad "-g long source filename"
fi

# gas quoted strings treat backslash as an escape, so .file must double it
DBGBSL="$TMPD/uplnc_dbg_back\\name.e"
cp "$TMPD/uplnc_dbg.e" "$DBGBSL"
./build/lpp1 "$DBGBSL" > "$TMPD/uplnc_dbg_bslash.i" 2>/dev/null
./build/langc -march=x86_64 -g < "$TMPD/uplnc_dbg_bslash.i" \
    > "$TMPD/uplnc_dbg_bslash.s" 2>/dev/null
if grep -Fq 'uplnc_dbg_back\\name.e"' "$TMPD/uplnc_dbg_bslash.s"; then
    ok "-g escapes backslashes in assembler filenames"
else
    bad "-g assembler filename escaping"
fi

# comp_dir is also a quoted GAS string. A newline in the working directory
# must remain data rather than terminating the directive and injecting syntax.
DBGCTRL="$TMPD/uplnc_dbg_ctrl"$'\n'"dir"
mkdir "$DBGCTRL"
cp "$TMPD/uplnc_dbg.e" "$DBGCTRL/main.e"
if (cd "$DBGCTRL" \
        && "$TDIR/build/lpp1" main.e 2>/dev/null \
           | "$TDIR/build/langc" -march="$DRVARCH" -g \
             > "$TMPD/uplnc_dbg_ctrl.s" 2>"$TMPD/uplnc_dbg_ctrl.err") \
        && grep -Fq '\012' "$TMPD/uplnc_dbg_ctrl.s" \
        && cc -c -o "$TMPD/uplnc_dbg_ctrl.o" "$TMPD/uplnc_dbg_ctrl.s" \
              2>>"$TMPD/uplnc_dbg_ctrl.err" \
        && ! grep -q 'unterminated string' "$TMPD/uplnc_dbg_ctrl.err"; then
    ok "-g escapes control bytes in comp_dir assembler strings"
else
    bad "-g comp_dir control-byte escaping"
fi

# sequential includes may reference more files than the nesting depth; every
# distinct file must retain its own DWARF number.
i=0
while [ "$i" -le 100 ]; do
    printf '# 1 "uplnc_dbg_file_%03d.e"\nfunc dbg%03d(){return %d;}\n' \
        "$i" "$i" "$i"
    i=$((i+1))
done > "$TMPD/uplnc_dbg_many.i"
./build/langc -march=x86_64 -g < "$TMPD/uplnc_dbg_many.i" \
    > "$TMPD/uplnc_dbg_many.s" 2>/dev/null
if [ "$(grep -c '^	\.file ' "$TMPD/uplnc_dbg_many.s")" = 101 ] \
        && grep -q '^	\.file 101 "uplnc_dbg_file_100\.e"$' "$TMPD/uplnc_dbg_many.s" \
        && grep -q '^	\.loc 101 1$' "$TMPD/uplnc_dbg_many.s"; then
    ok "-g assigns distinct numbers beyond 100 source files"
else
    bad "-g dynamic source file table"
fi

# driver -g end-to-end on the host: binary runs and carries a .debug_line table
case "$(uname -m)" in
x86_64)
    if perl "$DRIVER" -march=x86_64 -g -o "$TMPD/uplnc_dbg_bin" "$TMPD/uplnc_dbg.e" \
            >/dev/null 2>&1 && "$TMPD/uplnc_dbg_bin"; [ $? = 42 ]; then
        ok "driver -g binary builds and runs (42)"
    else
        bad "driver -g build/run"
    fi
    if command -v objdump >/dev/null \
            && objdump --dwarf=decodedline "$TMPD/uplnc_dbg_bin" 2>/dev/null \
               | grep -q 'uplnc_dbg\.e'; then
        ok "driver -g binary has a DWARF line table"
    else
        bad "driver -g DWARF line table"
    fi
    if command -v gdb >/dev/null; then
        if gdb -batch -q -ex 'break uplnc_dbg.e:9' -ex run -ex 'info line' \
                "$TMPD/uplnc_dbg_bin" 2>/dev/null \
                | grep -q 'Line 9 of .*uplnc_dbg\.e'; then
            ok "gdb stops at a source line set by file:line"
        else
            bad "gdb file:line breakpoint"
        fi
    else
        echo "  skip - no gdb on host"
    fi

    # debug part 2: CFI unwinding + variable/type DIEs (print, locals, bt)
    cat > "$TMPD/uplnc_dbg2.e" <<'DBGEOF'
struct point{int x;int y;};
func dist2(p:*point)
{
  var int:dx,dy;
  dx=p->x;
  dy=p->y;
  return dx*dx+dy*dy;
}
func main()
{
  var p:point;
  var int:r;
  var double:scale;
  scale=2.5;
  p.x=3;
  p.y=4;
  r=dist2(&p);
  if(r==25)return 42;
  return 1;
}
DBGEOF
    if perl "$DRIVER" -march=x86_64 -g -o "$TMPD/uplnc_dbg2_bin" "$TMPD/uplnc_dbg2.e" \
            >/dev/null 2>&1 && "$TMPD/uplnc_dbg2_bin"; [ $? = 42 ]; then
        ok "debug-part2 test binary builds and runs (42)"
    else
        bad "debug-part2 build/run"
    fi
    if command -v readelf >/dev/null; then
        readelf --debug-dump=info "$TMPD/uplnc_dbg2_bin" > "$TMPD/uplnc_dbg2.info" 2>/dev/null
        if grep -q 'DW_TAG_structure_type' "$TMPD/uplnc_dbg2.info" \
                && grep -q 'DW_TAG_member' "$TMPD/uplnc_dbg2.info" \
                && grep -q 'DW_TAG_formal_parameter' "$TMPD/uplnc_dbg2.info" \
                && grep -q 'DW_OP_fbreg' "$TMPD/uplnc_dbg2.info"; then
            ok "-g emits struct/member/parameter DIEs with frame locations"
        else
            bad "-g DIE structure"
        fi
        if readelf --debug-dump=frames "$TMPD/uplnc_dbg2_bin" 2>/dev/null \
                | grep -q 'FDE'; then
            ok "-g emits .debug_frame FDEs (CFI)"
        else
            bad "-g CFI frames"
        fi
    else
        echo "  skip - no readelf on host"
    fi
    if command -v gdb >/dev/null; then
        gdb -batch -q -ex 'break uplnc_dbg2.e:17' -ex run \
            -ex 'print p' -ex 'print scale' -ex 'ptype p' \
            "$TMPD/uplnc_dbg2_bin" > "$TMPD/uplnc_dbg2.gdb" 2>/dev/null
        if grep -q '{x = 3, y = 4}' "$TMPD/uplnc_dbg2.gdb" \
                && grep -q '= 2\.5' "$TMPD/uplnc_dbg2.gdb" \
                && grep -q 'int x;' "$TMPD/uplnc_dbg2.gdb"; then
            ok "gdb prints struct locals, doubles, and member types"
        else
            bad "gdb variable DIEs (print/ptype)"
        fi
        gdb -batch -q -ex 'break uplnc_dbg2.e:5' -ex run -ex bt \
            "$TMPD/uplnc_dbg2_bin" > "$TMPD/uplnc_dbg2.bt" 2>/dev/null
        if grep -q '#0 .*dist2' "$TMPD/uplnc_dbg2.bt" \
                && grep -q '#1 .*main.*uplnc_dbg2\.e' "$TMPD/uplnc_dbg2.bt"; then
            ok "gdb backtraces through CFI with parameter values"
        else
            bad "gdb CFI backtrace"
        fi
    fi

    # Metadata edges: stack-passed args stay formal parameters, globals retain
    # their type/location, and variadic signatures retain the ellipsis.
    cat > "$TMPD/uplnc_dbgmeta.e" <<'DBGEOF'
var int:dbg_global = 99;
func sum7(a:int,b:int,c:int,d:int,e:int,f:int,g:int)
{
  return a+b+c+d+e+f+g;
}
func vari(fmt:*char,...)
{
  return 0;
}
func main()
{
  if((sum7(1,2,3,4,5,6,7)==28)&&(dbg_global==99))return 42;
  return 1;
}
DBGEOF
    if perl "$DRIVER" -march=x86_64 -g -o "$TMPD/uplnc_dbgmeta_bin" \
            "$TMPD/uplnc_dbgmeta.e" >/dev/null 2>&1 \
            && "$TMPD/uplnc_dbgmeta_bin"; [ $? = 42 ]; then
        ok "debug metadata edge test binary builds and runs (42)"
    else
        bad "debug metadata edge build/run"
    fi
    if command -v readelf >/dev/null; then
        readelf --debug-dump=info "$TMPD/uplnc_dbgmeta_bin" \
            > "$TMPD/uplnc_dbgmeta.info" 2>/dev/null
        if [ "$(grep -c 'DW_TAG_formal_parameter' "$TMPD/uplnc_dbgmeta.info")" = 8 ] \
                && grep -q 'DW_TAG_unspecified_parameters' "$TMPD/uplnc_dbgmeta.info" \
                && grep -q 'DW_AT_name.*dbg_global' "$TMPD/uplnc_dbgmeta.info" \
                && grep -q 'DW_OP_addr' "$TMPD/uplnc_dbgmeta.info"; then
            ok "-g preserves stack parameters, varargs, and global locations"
        else
            bad "-g parameter/global DIE edges"
        fi

        printf 'var int:only_global = 7;\n' > "$TMPD/uplnc_dbgglobal.e"
        if perl "$DRIVER" -march=x86_64 -g -c -o "$TMPD/uplnc_dbgglobal.o" \
                "$TMPD/uplnc_dbgglobal.e" >/dev/null 2>&1 \
                && readelf --debug-dump=info "$TMPD/uplnc_dbgglobal.o" \
                   > "$TMPD/uplnc_dbgglobal.info" 2>/dev/null \
                && grep -q 'DW_AT_name.*only_global' "$TMPD/uplnc_dbgglobal.info" \
                && grep -q 'DW_OP_addr' "$TMPD/uplnc_dbgglobal.info"; then
            ok "-g emits globals for a function-free translation unit"
        else
            bad "-g global-only compile unit"
        fi
    fi
    if command -v gdb >/dev/null; then
        gdb -batch -q -ex 'ptype sum7' -ex 'ptype vari' -ex 'ptype dbg_global' \
            "$TMPD/uplnc_dbgmeta_bin" > "$TMPD/uplnc_dbgmeta.gdb" 2>/dev/null
        if grep -q 'int (int, int, int, int, int, int, int)' "$TMPD/uplnc_dbgmeta.gdb" \
                && grep -q 'int (char \*, \.\.\.)' "$TMPD/uplnc_dbgmeta.gdb" \
                && grep -q '^type = int$' "$TMPD/uplnc_dbgmeta.gdb"; then
            ok "gdb sees complete signatures and the global type"
        else
            bad "gdb parameter/global metadata"
        fi
    fi

    # debug part 3: register-promoted locals carry DW_OP_reg locations (they
    # used to be "optimized out"), and the CU carries DW_AT_comp_dir. leafsum's
    # s/i live in caller-saved leaf registers; outersum's acc/i live in the
    # callee-saved non-leaf registers, which inner reuses for its own k/t -- so
    # reading outersum's values from inside inner forces the debugger through
    # the prologue's .cfi_offset save slots.
    cat > "$TMPD/uplnc_dbg3.e" <<'DBGEOF'
func leafsum(n:int)
{
  var int:i,s;
  s=0;
  i=1;
  while(i<=n)
  {
    s=s+i;
    i=i+1;
  }
  return s;
}
func inner(v:int)
{
  var int:k,t;
  t=0;
  k=0;
  while(k<v)
  {
    t=t+leafsum(k);
    k=k+1;
  }
  return t+v;
}
func outersum(n:int)
{
  var int:i,acc;
  acc=0;
  i=0;
  while(i<n)
  {
    acc=acc+inner(i);
    i=i+1;
  }
  return acc;
}
func main()
{
  var int:r;
  r=leafsum(10)+outersum(4);
  if(r==66)return 42;
  return 1;
}
DBGEOF
    if perl "$DRIVER" -march=x86_64 -g -o "$TMPD/uplnc_dbg3_bin" \
            "$TMPD/uplnc_dbg3.e" >/dev/null 2>&1 \
            && "$TMPD/uplnc_dbg3_bin"; [ $? = 42 ]; then
        ok "debug-part3 test binary builds and runs (42)"
    else
        bad "debug-part3 build/run"
    fi

    # Build this shared fixture independently of optional inspection tools:
    # the GDB check must not acquire a hidden readelf dependency.
    cp tests/progs/param_promote.e "$TMPD/uplnc_pprom.e"
    if perl "$DRIVER" -march=x86_64 -g -o "$TMPD/uplnc_pprom_bin" \
            "$TMPD/uplnc_pprom.e" >/dev/null 2>&1 \
            && "$TMPD/uplnc_pprom_bin"; [ $? = 42 ]; then
        ok "parameter-promotion -g test binary builds and runs (42)"
    else
        bad "parameter-promotion -g build/run"
    fi

    if command -v readelf >/dev/null; then
        readelf --debug-dump=info "$TMPD/uplnc_dbg3_bin" \
            > "$TMPD/uplnc_dbg3.info" 2>/dev/null
        if grep -q 'DW_OP_reg10' "$TMPD/uplnc_dbg3.info" \
                && grep -q 'DW_OP_reg14' "$TMPD/uplnc_dbg3.info" \
                && grep -q 'DW_AT_comp_dir' "$TMPD/uplnc_dbg3.info"; then
            ok "-g promoted locals get DW_OP_reg locations; CU gets comp_dir"
        else
            bad "-g register-location/comp_dir DIEs"
        fi

        # Sequential block scopes reuse frame slots. The later double is not a
        # promotion candidate and must not inherit the earlier int's register.
        cat > "$TMPD/uplnc_dbg_alias.e" <<'DBGEOF'
func main()
{
  if(1)
  {
    var int:a;
    a=7;
    if(a!=7)return 1;
  }
  if(1)
  {
    var double:d;
    d=2.5;
    if(d==2.5)return 42;
  }
  return 1;
}
DBGEOF
        if perl "$DRIVER" -march=x86_64 -g -o "$TMPD/uplnc_dbg_alias_bin" \
                "$TMPD/uplnc_dbg_alias.e" >/dev/null 2>&1 \
                && "$TMPD/uplnc_dbg_alias_bin"; [ $? = 42 ]; then
            readelf --debug-dump=info "$TMPD/uplnc_dbg_alias_bin" \
                > "$TMPD/uplnc_dbg_alias.info" 2>/dev/null
            if grep -A3 'DW_AT_name.*: a$' "$TMPD/uplnc_dbg_alias.info" \
                    | grep -q 'DW_OP_reg10' \
                    && grep -A3 'DW_AT_name.*: d$' "$TMPD/uplnc_dbg_alias.info" \
                       | grep -q 'DW_OP_fbreg'; then
                ok "-g keeps reused frame slots tied to the correct source local"
            else
                bad "-g reused-slot variable location"
            fi
        else
            bad "-g reused-slot debug test build/run"
        fi

        # M5 parameter promotion: sgcd's loop-used parameters live in leaf
        # registers after their entry loads. The DIEs name those registers and
        # start their validity at the post-prologue label, not at machine entry.
        readelf --debug-dump=info "$TMPD/uplnc_pprom_bin" \
            > "$TMPD/uplnc_pprom.info" 2>/dev/null
        if grep -A4 'DW_AT_name.*: a$' "$TMPD/uplnc_pprom.info" \
                | grep -q 'DW_OP_reg10' \
                && grep -A4 'DW_AT_name.*: a$' "$TMPD/uplnc_pprom.info" \
                   | grep -q 'DW_AT_start_scope' \
                && grep -A4 'DW_AT_name.*: b$' "$TMPD/uplnc_pprom.info" \
                   | grep -q 'DW_OP_reg11' \
                && grep -A4 'DW_AT_name.*: b$' "$TMPD/uplnc_pprom.info" \
                   | grep -q 'DW_AT_start_scope'; then
            ok "-g promoted parameters carry scoped register locations"
        else
            bad "-g promoted-parameter DIEs"
        fi
    fi
    if command -v gdb >/dev/null; then
        # Promoted parameters print their exact register values (they had
        # frame locations before parameter promotion; the values are the
        # unmodified arguments at the first loop test).
        gdb -batch -q -ex 'break uplnc_pprom.e:11' -ex run \
            -ex 'print a' -ex 'print b' \
            "$TMPD/uplnc_pprom_bin" > "$TMPD/uplnc_pprom.gdb" 2>/dev/null
        if grep -q '^\$1 = 1071$' "$TMPD/uplnc_pprom.gdb" \
                && grep -q '^\$2 = 462$' "$TMPD/uplnc_pprom.gdb" \
                && ! grep -q 'optimized out' "$TMPD/uplnc_pprom.gdb"; then
            ok "gdb prints promoted parameters from their registers"
        else
            bad "gdb promoted-parameter values"
        fi
        # Stop 1: leafsum(10) from main (its first call): s=55, i=11 from the
        # live leaf registers. Stop 2: the 4th arrival at inner's return is
        # inner(3): t=4, k=3 from inner's own registers, then outersum's
        # acc=4, i=3 recovered from the CFI save slots under them.
        gdb -batch -q \
            -ex 'break uplnc_dbg3.e:11' -ex run -ex 'print s' -ex 'print i' \
            -ex 'delete' \
            -ex 'break uplnc_dbg3.e:23' -ex 'ignore 2 3' -ex continue \
            -ex 'print t' -ex 'print k' \
            -ex 'frame 1' -ex 'print acc' -ex 'print i' \
            "$TMPD/uplnc_dbg3_bin" > "$TMPD/uplnc_dbg3.gdb" 2>/dev/null
        if grep -q '^\$1 = 55$' "$TMPD/uplnc_dbg3.gdb" \
                && grep -q '^\$2 = 11$' "$TMPD/uplnc_dbg3.gdb" \
                && grep -q '^\$3 = 4$' "$TMPD/uplnc_dbg3.gdb" \
                && grep -q '^\$4 = 3$' "$TMPD/uplnc_dbg3.gdb" \
                && grep -q '^\$5 = 4$' "$TMPD/uplnc_dbg3.gdb" \
                && grep -q '^\$6 = 3$' "$TMPD/uplnc_dbg3.gdb" \
                && ! grep -q 'optimized out' "$TMPD/uplnc_dbg3.gdb"; then
            ok "gdb prints promoted locals, including an outer frame's via CFI"
        else
            bad "gdb promoted-local register locations"
        fi
        # comp_dir end to end: compile with a relative source path, then make
        # gdb resolve the source from an unrelated working directory.
        ( cd "$TMPD" && perl "$DRIVER" -march=x86_64 -g -o uplnc_dbg3_rel \
            uplnc_dbg3.e ) >/dev/null 2>&1
        ( cd / && gdb -batch -q -ex 'break uplnc_dbg3.e:11' -ex run \
            -ex 'info source' "$TMPD/uplnc_dbg3_rel" ) \
            > "$TMPD/uplnc_dbg3_rel.gdb" 2>/dev/null
        if grep -q 'Located in.*/uplnc_dbg3\.e' "$TMPD/uplnc_dbg3_rel.gdb"; then
            ok "comp_dir resolves a relative-path build from another directory"
        else
            bad "comp_dir source resolution"
        fi
    fi
    # The same DIEs on the cross backends, checked in the emitted assembly
    # (toolchain-free): each variable location is a 1-byte exprloc whose
    # operand is DW_OP_reg0+n = 80+n for that target's leaf/non-leaf registers.
    while read -r xarch leafb nonleafb; do
        "$TDIR/build/lpp1" "$TMPD/uplnc_dbg3.e" 2>/dev/null \
            | "$TDIR/build/langc" -march="$xarch" -g \
            > "$TMPD/uplnc_dbg3_$xarch.s" 2>/dev/null
        if grep -A1 '\.uleb128 1$' "$TMPD/uplnc_dbg3_$xarch.s" \
                | grep -q "\.byte $leafb\$" \
                && grep -A1 '\.uleb128 1$' "$TMPD/uplnc_dbg3_$xarch.s" \
                | grep -q "\.byte $nonleafb\$"; then
            ok "$xarch -g promoted locals get DW_OP_reg (bytes $leafb/$nonleafb)"
        else
            bad "$xarch -g register-location DIEs"
        fi
    done <<'XREGEOF'
arm64 91 99
riscv64 109 89
mips64 88 96
XREGEOF
    ;;
*)
    echo "  skip - host is not x86_64"
    ;;
esac

echo "[13] benchmark harness + peephole assembly-shape regressions"
if bash bench/bench.sh --time-runs 0 >"$TMPD/uplnc_bench_bad.out" \
        2>"$TMPD/uplnc_bench_bad.err"; then
    bad "benchmark harness rejects an invalid timing count"
elif grep -q 'positive integer' "$TMPD/uplnc_bench_bad.err"; then
    ok "benchmark harness rejects an invalid timing count"
else
    bad "benchmark harness invalid timing diagnostic"
fi

# Exercise the IR pass directly, including the arm64 case that valid source
# currently avoids by allocating locals in full stack slots. Link the same four
# generated units as stage-0, renaming langc's entry point so the harness owns
# main while still using the compiler's real target global and peephole code.
cat > "$TMPD/uplnc_peephole_unit.c" <<'PCEOF'
#include "codegen.h"
#ifdef main
#undef main
#endif
extern int peephole();
static void op(scode *c,int code,int arg,int reg)
{
  c->code=code;c->arg=arg;c->reg=reg;c->promid=0;c->str=0;
}
int main(void)
{
  scode c[3];scodegen cg;
  target.wordsize=8;target.stackslot=16;
  cg.ncodeitems=3;cg.codeptr=3;cg.codes=c;

  op(c+0,CD_MODSTK,-8,RG_A);op(c+1,CD_LOC,1,RG_A);
  op(c+2,CD_MODSTK,-8,RG_A);peephole(&cg);
  if((c[0].code!=CD_MODSTK)||(c[2].code!=CD_MODSTK)||(c[2].arg!=-8))return 1;

  op(c+0,CD_MODSTK,-16,RG_A);op(c+1,CD_LOC,1,RG_A);
  op(c+2,CD_MODSTK,-16,RG_A);peephole(&cg);
  if((c[0].code!=CD_IGNORE)||(c[2].code!=CD_MODSTK)||(c[2].arg!=-32))return 2;

  op(c+0,CD_STLW,-8,RG_A);op(c+1,CD_LOC,1,RG_A);
  op(c+2,CD_LDLW,-8,RG_A);peephole(&cg);
  if(c[2].code!=CD_IGNORE)return 3;

  op(c+0,CD_STLW,-8,RG_A);op(c+1,CD_LOC,1,RG_A);
  op(c+2,CD_LDLW,-8,RG_D);peephole(&cg);
  if((c[2].code!=CD_MOVR)||(c[2].reg!=RG_D)||(c[2].arg!=RG_A))return 4;

  op(c+0,CD_STLW,-8,RG_A);op(c+1,CD_LOC,1,RG_A);
  op(c+2,CD_LDLW,-8,RG_A);c[0].promid=1;c[2].promid=2;peephole(&cg);
  if(c[2].code!=CD_LDLW)return 5;
  return 0;
}
PCEOF
if gcc -std=gnu89 -fsigned-char -w -Dmain=uplnc_langc_main -I build \
        "$TMPD/uplnc_peephole_unit.c" build/langc.c build/codegen.c \
        build/autodyn.c build/grph.c \
        -o "$TMPD/uplnc_peephole_unit" \
        && "$TMPD/uplnc_peephole_unit"; then
    ok "peephole IR rules merge only safe stack pairs and forward same-slot loads"
else
    bad "peephole IR rule unit coverage"
fi

# The two declarations produce adjacent CD_MODSTK operations separated only by
# -g markers. They must coalesce to one physical adjustment on both x86_64 and
# arm64; these exact sizes also exercise arm64's physical-delta calculation.
"$LPP" tests/progs/arith.e 2>/dev/null \
    | "$LANGC" -march=x86_64 -g > "$TMPD/uplnc_peephole_x64.s" 2>/dev/null
if [ "$(grep -c $'^\tsubq \$16, %rsp$' "$TMPD/uplnc_peephole_x64.s")" = 1 ] \
        && ! grep -q $'^\tsubq \$8, %rsp$' "$TMPD/uplnc_peephole_x64.s"; then
    ok "x86_64 coalesces adjacent frame adjustments across debug markers"
else
    bad "x86_64 modstk coalescing shape"
fi
"$LPP" tests/progs/arith.e 2>/dev/null \
    | "$LANGC" -march=arm64 -g > "$TMPD/uplnc_peephole_arm64.s" 2>/dev/null
if [ "$(grep -c $'^\tsub sp, sp, #32$' "$TMPD/uplnc_peephole_arm64.s")" = 1 ] \
        && ! grep -q $'^\tsub sp, sp, #16$' "$TMPD/uplnc_peephole_arm64.s"; then
    ok "arm64 coalesces only physically equivalent frame adjustments"
else
    bad "arm64 modstk coalescing shape"
fi

# Taking a's address prevents local promotion. The store in `a=40` and load in
# the next statement are separated only by a CD_LOC under -g; forwarding should
# preserve the store and eliminate the frame reload into the accumulator.
cat > "$TMPD/uplnc_storeload.e" <<'PEEOF'
func touch(p:*int){return 0;}
func main()
{
  var int:a;
  touch(&a);
  a=40;
  return a+2;
}
PEEOF
"$LPP" "$TMPD/uplnc_storeload.e" 2>/dev/null \
    | "$LANGC" -march=x86_64 -g > "$TMPD/uplnc_storeload.s" 2>/dev/null
if grep -qE $'^\tmovq %rax, -[0-9]+\(%rbp\)$' "$TMPD/uplnc_storeload.s" \
        && ! grep -qE $'^\tmovq -[0-9]+\(%rbp\), %rax$' "$TMPD/uplnc_storeload.s"; then
    ok "same-slot store/load forwarding crosses debug markers safely"
else
    bad "store/load forwarding shape"
fi

echo "[14] IDE platform slice: shim ABI, PTY terminal control, key decoding"
# ide/tshim.c owns every C struct and returns intptr_t everywhere; shimtest.e
# proves the pipe round-trip through full-width descriptor slots, poll's
# hangup/error distinction, and that a failing C call's -1 arrives
# sign-extended (the cint hazard class, owned by the shim forever). The native
# run uses the HOST arch; a cross target needs both a toolchain and qemu.
case "$(uname -m)" in
    x86_64) TUIHOST=x86_64;;
    i?86) TUIHOST=i386;;
    aarch64) TUIHOST=arm64;;
    riscv64) TUIHOST=riscv64;;
    mips64) TUIHOST=mips64;;
    ppc64le) TUIHOST=ppc64le;;
    *) TUIHOST="";;
esac
if [ -z "$TUIHOST" ]; then
    echo "  skip - no native UPLNC target for host $(uname -m)"
elif perl "$DRIVER" "-march=$TUIHOST" -o "$TMPD/uplnc_shimtest" \
        ../ide/shimtest.e ../ide/tshim.c >/dev/null 2>&1 \
        && "$TMPD/uplnc_shimtest"; [ $? = 42 ]; then
    ok "shim ABI: pipe/poll round-trip + sign-extended failure ($TUIHOST native)"
else
    bad "shim ABI $TUIHOST native"
fi
if [ "$TUIHOST" = x86_64 ]; then
    if perl "$DRIVER" -march=i386 -o "$TMPD/uplnc_shimtest32" \
            ../ide/shimtest.e ../ide/tshim.c >/dev/null 2>&1; then
        "$TMPD/uplnc_shimtest32"
        [ $? = 42 ] && ok "shim ABI: pipe/poll i386" || bad "shim ABI i386"
    else
        echo "  skip - no i386 C toolchain with 32-bit system headers"
    fi
fi
for xspec in "arm64:aarch64-linux-gnu-gcc:qemu-aarch64-static" \
             "riscv64:riscv64-linux-gnu-gcc:qemu-riscv64-static" \
             "mips64:mips64-linux-gnuabi64-gcc:${QEMU_MIPS:-qemu-mips64-static}" \
             "ppc64le:powerpc64le-linux-gnu-gcc:${QEMU_PPC64:-qemu-ppc64le-static}"; do
    xarch=${xspec%%:*}; rest=${xspec#*:}
    xcc=${rest%%:*}; xrun=${rest#*:}
    [ "$xarch" = "$TUIHOST" ] && continue   # already covered natively above
    if ! command -v "$xcc" >/dev/null || ! command -v "${xrun%% *}" >/dev/null; then
        echo "  skip - no $xarch cross toolchain + qemu"
        continue
    fi
    if perl "$DRIVER" "-march=$xarch" -o "$TMPD/uplnc_shimtest_$xarch" \
            ../ide/shimtest.e ../ide/tshim.c >/dev/null 2>&1; then
        $xrun "$TMPD/uplnc_shimtest_$xarch"
        [ $? = 42 ] && ok "shim ABI: pipe/poll $xarch (qemu)" || bad "shim ABI $xarch"
    else
        bad "shim build $xarch"
    fi
done
printf '#define K_EOF 279\nfunc tuikey(ms:int);\n' \
    > "$TMPD/uplnc_tui_eof.e"
printf 'func main(){if(tuikey(0)==K_EOF)return 42;return 1;}\n' \
    >> "$TMPD/uplnc_tui_eof.e"
if [ -z "$TUIHOST" ]; then
    echo "  skip - no native target for tui EOF test"
elif perl "$DRIVER" "-march=$TUIHOST" -o "$TMPD/uplnc_tui_eof" \
        "$TMPD/uplnc_tui_eof.e" ../ide/tui.e ../ide/tshim.c >/dev/null 2>&1 \
        && "$TMPD/uplnc_tui_eof" </dev/null; [ $? = 42 ]; then
        ok "tui reports closed input as K_EOF"
else
    bad "tui EOF event"
fi
# The terminal layer, PTY-hosted on the native target: exact termios restore,
# a pinned byte transcript at 24x80 (the stream is target-independent, so the
# same golden pins the arm64 host too), decoded-key echoes, and resize
# redelivery.
if [ -n "$TUIHOST" ] && command -v python3 >/dev/null \
        && perl "$DRIVER" "-march=$TUIHOST" -o "$TMPD/uplnc_tuidemo" \
            ../ide/tuidemo.e ../ide/tui.e ../ide/tshim.c >/dev/null 2>&1; then
    python3 tests/ptyrun.py "$TMPD/uplnc_tuidemo" 24x80 w:71 \
        > "$TMPD/uplnc_tui_q.bin" 2> "$TMPD/uplnc_tui_q.err"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_tui_q.err" \
            && grep -qa $'\x1b\[?1049l' "$TMPD/uplnc_tui_q.bin"; then
        ok "tui restores the terminal exactly (termios + alternate screen)"
    else
        bad "tui terminal restore"
    fi
    python3 tests/ptyrun.py "$TMPD/uplnc_tuidemo" 24x80 w:1b5b42 w:71 \
        > "$TMPD/uplnc_tui_g.bin" 2>/dev/null
    if cmp -s "$TMPD/uplnc_tui_g.bin" tests/tui_transcript.expected; then
        ok "tui emits the pinned 24x80 byte transcript"
    else
        bad "tui transcript drifted from tests/tui_transcript.expected"
    fi
    # The palette is PC/CGA-numbered (C_BLUE=1) but ANSI SGR numbers colours in
    # the opposite bit order, so the emitted code must be TRANSLATED, not
    # copied. tuidemo paints C_BWHITE on C_BLUE: that is SGR 44, and 41 (red)
    # is what the untranslated bug produced -- invisible to every test that
    # only checks which characters land where.
    if grep -qa $'\x1b\[0;1;37;44m' "$TMPD/uplnc_tui_g.bin" \
            && ! grep -qa $'\x1b\[0;1;37;41m' "$TMPD/uplnc_tui_g.bin"; then
        ok "tui maps the PC palette onto ANSI (blue desktop, not red)"
    else
        bad "tui palette mapping"
    fi
    python3 tests/ptyrun.py "$TMPD/uplnc_tuidemo" 24x80 \
        w:1b5b41 w:1b5b337e w:1b4f50 w:1b5b31357e w:1b p w:71 \
        > "$TMPD/uplnc_tui_k.bin" 2>/dev/null
    tui_keys_ok=1
    for kname in UP DEL F1 F5 C27; do
        grep -qa "$kname" "$TMPD/uplnc_tui_k.bin" || tui_keys_ok=0
    done
    [ "$tui_keys_ok" = 1 ] \
        && ok "tui decodes CSI, CSI~, SS3, and a lone ESC" \
        || bad "tui key decoding"
    # Alt+key is ESC-prefixed, so it must not be mistaken for a lone ESC (which
    # would silently swallow the letter, as it did before Alt existed).
    python3 tests/ptyrun.py "$TMPD/uplnc_tuidemo" 24x80 w:1b78 p w:71 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_tui_alt.screen"
    grep -q 'ALT-x' "$TMPD/uplnc_tui_alt.screen" \
        && ok "tui decodes Alt+key without eating the letter" \
        || bad "tui Alt+key decoding"
    python3 tests/ptyrun.py "$TMPD/uplnc_tuidemo" 24x80 \
        w:1b5b31353b327e w:71 > "$TMPD/uplnc_tui_mod.bin" 2>/dev/null
    if grep -Fqa 'F5' "$TMPD/uplnc_tui_mod.bin" \
            && ! grep -Fqa 'INS' "$TMPD/uplnc_tui_mod.bin"; then
        ok "tui preserves the primary key in modified CSI sequences"
    else
        bad "tui modified CSI key decoding"
    fi
    # xterm's modifier parameter (1 + shift + 2*alt + 4*ctrl) reaches the
    # program as K_SHIFT/K_ALT/K_CTRL added to the key, including the CSI
    # form of F1-F4; tuidemo names the modifiers. One snapshot per key.
    python3 tests/ptyrun.py "$TMPD/uplnc_tuidemo" 24x80 \
        w:1b5b323b357e s w:1b5b31393b337e s w:1b5b313b3241 s w:1b5b313b3550 s \
        w:1b5b313b3846 s w:71 > "$TMPD/uplnc_tui_mods.bin" 2>/dev/null
    mods_ok=1
    n=1
    for want in 'key CTRL-INS' 'key ALT-F8' 'key SHIFT-UP' 'key CTRL-F1' \
            'key CTRL-ALT-SHIFT-END'; do
        python3 tests/screen.py 24x80 --snap $n < "$TMPD/uplnc_tui_mods.bin" \
            | grep -q "$want" || mods_ok=0
        n=$((n+1))
    done
    [ "$mods_ok" = 1 ] && ok "tui decodes Shift/Alt/Ctrl modifiers on special keys" \
        || bad "tui modifier decoding"
    {
        printf 'func tuiinit();\nfunc tuidone();\n'
        printf 'func tuitext(x:int,y:int,s:*char,attr:int);\nfunc tuiflush();\n'
        printf 'func main()\n{\n  var [12]char:s;\n  if(tuiinit())return 2;\n'
        printf '  s[0]=27;s[1]=91;s[2]=51;s[3]=49;s[4]=109;s[5]=88;\n'
        printf '  s[6]=155;s[7]=51;s[8]=49;s[9]=109;s[10]=89;s[11]=0;\n'
        printf '  tuitext(1,1,s,7);tuiflush();tuidone();return 0;\n}\n'
    } > "$TMPD/uplnc_tui_cells.e"
    if perl "$DRIVER" "-march=$TUIHOST" -o "$TMPD/uplnc_tui_cells" \
            "$TMPD/uplnc_tui_cells.e" ../ide/tui.e ../ide/tshim.c >/dev/null 2>&1; then
        python3 tests/ptyrun.py "$TMPD/uplnc_tui_cells" 24x80 \
            > "$TMPD/uplnc_tui_cells.bin" 2> "$TMPD/uplnc_tui_cells.err"
        if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_tui_cells.err" \
                && grep -Fqa '?[31mX?31mY' "$TMPD/uplnc_tui_cells.bin" \
                && ! grep -Fqa $'\x1b[31mX' "$TMPD/uplnc_tui_cells.bin" \
                && ! grep -Fqa $'\x9b' "$TMPD/uplnc_tui_cells.bin"; then
            ok "tui renders control cells without terminal-sequence injection"
        else
            bad "tui control-cell sanitization"
        fi
    else
        bad "tui control-cell test build"
    fi
    python3 tests/ptyrun.py "$TMPD/uplnc_tuidemo" 24x80 z:30x100 p w:71 \
        > "$TMPD/uplnc_tui_r.bin" 2>/dev/null
    if grep -qa 'size 100x30' "$TMPD/uplnc_tui_r.bin" \
            && grep -qa 'RESIZE' "$TMPD/uplnc_tui_r.bin"; then
        ok "tui redraws at the new size after SIGWINCH"
    else
        bad "tui resize redelivery"
    fi
else
    echo "  skip - PTY tests need python3 and an x86_64 build"
fi

echo "[15] IDE editor: the text buffer and the editor window"
# The buffer is pure logic plus file I/O, so it is proved on every backend
# with a toolchain: buftest.e walks every editing primitive, the growth paths,
# and a save/load round trip, and returns the number of the step that failed.
bufhost=0
if [ -z "$TUIHOST" ]; then
    echo "  skip - no native UPLNC target for host $(uname -m)"
elif hostbuild "$TMPD/uplnc_buftest" ../ide/buftest.e ../ide/buf.e >/dev/null 2>&1 \
        && "$TMPD/uplnc_buftest" "$TMPD/uplnc_buftest.txt"; [ $? = 42 ]; then
    ok "text buffer: every editing primitive ($TUIHOST native)"
    bufhost=1
else
    bad "text buffer $TUIHOST native (step $?)"
fi
for xspec in "arm64:aarch64-linux-gnu-gcc:qemu-aarch64-static" \
             "riscv64:riscv64-linux-gnu-gcc:qemu-riscv64-static" \
             "mips64:mips64-linux-gnuabi64-gcc:${QEMU_MIPS:-qemu-mips64-static}" \
             "ppc64le:powerpc64le-linux-gnu-gcc:${QEMU_PPC64:-qemu-ppc64le-static}"; do
    xarch=${xspec%%:*}; rest=${xspec#*:}
    xcc=${rest%%:*}; xrun=${rest#*:}
    [ "$xarch" = "$TUIHOST" ] && continue
    if ! command -v "$xcc" >/dev/null || ! command -v "${xrun%% *}" >/dev/null; then
        echo "  skip - no $xarch cross toolchain + qemu"
        continue
    fi
    if perl "$DRIVER" "-march=$xarch" -o "$TMPD/uplnc_buftest_$xarch" \
            ../ide/buftest.e ../ide/buf.e >/dev/null 2>&1; then
        $xrun "$TMPD/uplnc_buftest_$xarch" "$TMPD/uplnc_buftest_$xarch.txt"
        [ $? = 42 ] && ok "text buffer: $xarch (qemu)" || bad "text buffer $xarch"
    else
        bad "text buffer build $xarch"
    fi
done
if [ "$TUIHOST" = x86_64 ]; then
    if perl "$DRIVER" -march=i386 -o "$TMPD/uplnc_buftest32" \
            ../ide/buftest.e ../ide/buf.e >/dev/null 2>&1; then
        "$TMPD/uplnc_buftest32" "$TMPD/uplnc_buftest32.txt"
        [ $? = 42 ] && ok "text buffer: i386" || bad "text buffer i386"
    else
        echo "  skip - no i386 toolchain"
    fi
fi
if [ "$bufhost" = 1 ]; then
    # Atomic replacement follows an existing symlink and retains the target's
    # mode, matching direct fopen semantics without exposing a partial file.
    printf 'old\n' > "$TMPD/uplnc_buf_target.txt"
    chmod 640 "$TMPD/uplnc_buf_target.txt"
    ln -s "$TMPD/uplnc_buf_target.txt" "$TMPD/uplnc_buf_link.txt"
    "$TMPD/uplnc_buftest" "$TMPD/uplnc_buf_link.txt" >/dev/null 2>&1
    buf_rc=$?
    buf_mode=$(stat -c %a "$TMPD/uplnc_buf_target.txt")
    if [ "$buf_rc" = 42 ] && [ -L "$TMPD/uplnc_buf_link.txt" ] \
            && [ "$buf_mode" = 640 ]; then
        ok "text buffer atomic save preserves modes and symlinks"
    else
        bad "text buffer atomic-save metadata"
    fi
    # Kill a save at its first write. fopen(...,"w") used to truncate the
    # destination before this failure; the temporary-file path must not.
    if command -v prlimit >/dev/null; then
        printf 'original survives\n' > "$TMPD/uplnc_buf_atomic.txt"
        cp "$TMPD/uplnc_buf_atomic.txt" "$TMPD/uplnc_buf_atomic.want"
        sh -c 'prlimit --core=0:0 --fsize=0:0 "$1" "$2" savefail \
            >/dev/null 2>&1; exit $?' sh "$TMPD/uplnc_buftest" \
            "$TMPD/uplnc_buf_atomic.txt" 2>/dev/null
        buf_rc=$?
        if [ "$buf_rc" != 42 ] \
                && cmp -s "$TMPD/uplnc_buf_atomic.txt" "$TMPD/uplnc_buf_atomic.want"; then
            ok "text buffer failed save leaves the original intact"
        else
            bad "text buffer failed-save atomicity"
        fi
    else
        echo "  skip - failed-save atomicity needs prlimit"
    fi
fi
# The editor window, driven on a pseudo-terminal. Assertions read the RENDERED
# SCREEN (tests/screen.py replays the escape stream), never the raw bytes: the
# compositor emits only changed cells, so after a scroll no whole line appears
# contiguously in the stream even though the user plainly sees it.
if [ -n "$TUIHOST" ] && command -v python3 >/dev/null \
        && hostbuild "$TMPD/uplnc_ed" ../ide/ed.e ../ide/menu.e ../ide/build.e \
            ../ide/buf.e ../ide/tui.e ../ide/debug.e ../ide/gdb.e ../ide/mi.e \
            ../ide/tshim.c >/dev/null 2>&1; then
    printf 'alpha\nbeta\ngamma\n' > "$TMPD/uplnc_ed_edit.txt"
    # type X at the top, move to the end of the last line, open a new line,
    # type "new", save with F2, quit with Alt-X
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_edit.txt" \
        w:58 w:1b5b42 w:1b5b42 w:1b5b46 w:0d w:6e6577 w:1b4f51 p w:1b78 \
        > "$TMPD/uplnc_ed_edit.bin" 2> "$TMPD/uplnc_ed_edit.err"
    printf 'Xalpha\nbeta\ngamma\nnew\n' > "$TMPD/uplnc_ed_edit.want"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_edit.err" \
            && cmp -s "$TMPD/uplnc_ed_edit.txt" "$TMPD/uplnc_ed_edit.want"; then
        ok "editor types, splits lines, saves, and restores the terminal"
    else
        bad "editor edit/save session"
    fi
    # Backspace at column 0 joins with the previous line.
    printf 'ab\ncd\n' > "$TMPD/uplnc_ed_join.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_join.txt" \
        w:1b5b42 w:1b5b48 w:7f w:1b4f51 p w:1b78 >/dev/null 2>&1
    printf 'abcd\n' > "$TMPD/uplnc_ed_join.want"
    cmp -s "$TMPD/uplnc_ed_join.txt" "$TMPD/uplnc_ed_join.want" \
        && ok "editor joins lines with backspace at column 0" \
        || bad "editor backspace join"
    # Scrolling: two PgDn through a 60-line file must leave the viewport and
    # the status line agreeing about where the cursor is.
    python3 -c "
import sys
open(sys.argv[1],'w').write(''.join('line%02d\n'%i for i in range(60)))" \
        "$TMPD/uplnc_ed_scroll.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_scroll.txt" \
        w:1b5b367e w:1b5b367e p w:1b78 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_scroll.screen"
    if grep -q '^line44$' "$TMPD/uplnc_ed_scroll.screen" \
            && grep -q '^line45$' "$TMPD/uplnc_ed_scroll.screen" \
            && ! grep -q '^line00$' "$TMPD/uplnc_ed_scroll.screen" \
            && grep -q 'L45 C1' "$TMPD/uplnc_ed_scroll.screen"; then
        ok "editor scrolls the viewport and reports the cursor position"
    else
        bad "editor scrolling"
    fi
    # Alt-X quits, because terminal emulators commonly capture F10 themselves
    # (MATE Terminal opens its menu bar with it), which would strand the user.
    printf 'keep\n' > "$TMPD/uplnc_ed_altx.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_altx.txt" \
        w:1b78 > /dev/null 2> "$TMPD/uplnc_ed_altx.err"
    grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_altx.err" \
        && ok "editor quits on Alt-X with the terminal restored" \
        || bad "editor Alt-X quit"
    # A file with no trailing newline gains one; the text is otherwise exact.
    printf 'one\ntwo' > "$TMPD/uplnc_ed_nl.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_nl.txt" \
        w:1b4f51 p w:1b78 >/dev/null 2>&1
    printf 'one\ntwo\n' > "$TMPD/uplnc_ed_nl.want"
    cmp -s "$TMPD/uplnc_ed_nl.txt" "$TMPD/uplnc_ed_nl.want" \
        && ok "editor round-trips a file lacking its final newline" \
        || bad "editor final-newline handling"
    # An existing path that cannot be read is an error, not a blank new file.
    "$TMPD/uplnc_ed" "$TMPD" >/dev/null 2>"$TMPD/uplnc_ed_load.err"
    if [ $? = 2 ] && grep -q 'cannot load' "$TMPD/uplnc_ed_load.err"; then
        ok "editor rejects an existing path that cannot be loaded"
    else
        bad "editor load-error handling"
    fi
    # A quit request on a dirty buffer is modal. Escape cancels the first one;
    # a later explicit discard leaves the on-disk file untouched.
    printf 'keep\n' > "$TMPD/uplnc_ed_quit.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_quit.txt" \
        w:58 w:1b78 p w:1b p w:59 w:1b78 p w:1b78 \
        > "$TMPD/uplnc_ed_quit.bin" 2> "$TMPD/uplnc_ed_quit.err"
    python3 tests/screen.py 24x80 < "$TMPD/uplnc_ed_quit.bin" \
        > "$TMPD/uplnc_ed_quit.screen"
    printf 'keep\n' > "$TMPD/uplnc_ed_quit.want"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_quit.err" \
            && grep -q 'F2 Save' "$TMPD/uplnc_ed_quit.screen" \
            && grep -q 'Discard' "$TMPD/uplnc_ed_quit.screen" \
            && grep -q 'Esc Cancel' "$TMPD/uplnc_ed_quit.screen" \
            && cmp -s "$TMPD/uplnc_ed_quit.txt" "$TMPD/uplnc_ed_quit.want"; then
        ok "editor confirms before discarding unsaved changes"
    else
        bad "editor dirty-quit confirmation"
    fi
    # F2 from that modal state saves atomically and returns to the editor; the
    # following Alt-X then exits immediately because the buffer is clean.
    printf 'keep\n' > "$TMPD/uplnc_ed_qsave.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_qsave.txt" \
        w:58 w:1b78 p w:1b4f51 p w:1b78 \
        > "$TMPD/uplnc_ed_qsave.bin" 2> "$TMPD/uplnc_ed_qsave.err"
    python3 tests/screen.py 24x80 < "$TMPD/uplnc_ed_qsave.bin" \
        > "$TMPD/uplnc_ed_qsave.screen"
    printf 'Xkeep\n' > "$TMPD/uplnc_ed_qsave.want"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_qsave.err" \
            && grep -Eq '^ L1 C2 +saved$' "$TMPD/uplnc_ed_qsave.screen" \
            && cmp -s "$TMPD/uplnc_ed_qsave.txt" "$TMPD/uplnc_ed_qsave.want"; then
        ok "editor can save from the dirty-quit confirmation"
    else
        bad "editor dirty-quit save"
    fi
    # --- phase 1: menus, dialogs, selection, search, open, build ---
    # Keys as the terminal sends them: Alt-F/E/S = ESC f/e/s, Alt-X = ESC x,
    # F2 = ESC O Q, F3 = ESC O R, F9 = CSI 20~, F10 = CSI 21~, Esc = ESC,
    # Shift+arrow = CSI 1;2 A-D, Ctrl-Ins = CSI 2;5~, Shift-Ins = CSI 2;2~,
    # Shift-Del = CSI 3;2~, Alt-F7/F8 = CSI 18;3~ / CSI 19;3~.
    edhex() { printf '%s' "$1" | od -An -tx1 | tr -d ' \n'; }
    # Alt-F pulls down File; F10 opens the bar at File too, and Right moves
    # on to Edit. Snapshots ('s') show each menu while it is open.
    printf 'alpha\n' > "$TMPD/uplnc_ed_menu.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_menu.txt" \
        w:1b66 s w:1b w:1b5b32317e w:1b5b43 s w:1b w:1b78 \
        > "$TMPD/uplnc_ed_menu.bin" 2> "$TMPD/uplnc_ed_menu.err"
    python3 tests/screen.py 24x80 --snap 1 < "$TMPD/uplnc_ed_menu.bin" \
        > "$TMPD/uplnc_ed_menu1.screen"
    python3 tests/screen.py 24x80 --snap 2 < "$TMPD/uplnc_ed_menu.bin" \
        > "$TMPD/uplnc_ed_menu2.screen"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_menu.err" \
            && grep -q '^ *File  Edit  Search  Run  Compile  Project  Debug$' "$TMPD/uplnc_ed_menu1.screen" \
            && grep -q 'x Open\.\.\. *F3 x' "$TMPD/uplnc_ed_menu1.screen" \
            && grep -q 'x Exit *Alt-X x' "$TMPD/uplnc_ed_menu1.screen" \
            && grep -q 'x Undo *Alt-BkSp x' "$TMPD/uplnc_ed_menu2.screen" \
            && grep -q 'x Copy *Ctrl-Ins x' "$TMPD/uplnc_ed_menu2.screen" \
            && ! grep -q 'Open\.\.\.' "$TMPD/uplnc_ed_menu2.screen"; then
        ok "editor menus: Alt-F and F10 open them, Right moves along the bar"
    else
        bad "editor menus"
    fi
    # Search menu: Go to line 45, then Find "line50" (selected, the cursor
    # after it), then Ctrl-L finds no second one.
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_scroll.txt" \
        w:1b73 w:67 w:3435 w:0d s w:1b73 w:66 w:$(edhex line50) w:0d s w:0c s w:1b78 \
        > "$TMPD/uplnc_ed_find.bin" 2>/dev/null
    for n in 1 2 3; do
        python3 tests/screen.py 24x80 --snap $n < "$TMPD/uplnc_ed_find.bin" \
            > "$TMPD/uplnc_ed_find$n.screen"
    done
    if grep -q '^ L45 C1 ' "$TMPD/uplnc_ed_find1.screen" \
            && grep -q '^ L51 C7 ' "$TMPD/uplnc_ed_find2.screen" \
            && grep -q '^ L51 C7 *Search string not found' "$TMPD/uplnc_ed_find3.screen"; then
        ok "editor goes to a line, finds text, and repeats the search"
    else
        bad "editor go-to-line / find"
    fi
    # Shift+Right x3 selects "alp", Ctrl-Ins copies, Shift-Ins pastes it at
    # the end of line 2; then Shift+Down/Right selects "betaalp\ng" and
    # Shift-Del cuts it. F2 saves.
    printf 'alpha\nbeta\ngamma\n' > "$TMPD/uplnc_ed_sel.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_sel.txt" \
        w:1b5b313b3243 w:1b5b313b3243 w:1b5b313b3243 w:1b5b323b357e \
        w:1b5b42 w:1b5b46 w:1b5b323b327e s w:1b5b48 w:1b5b313b3242 \
        w:1b5b313b3243 w:1b5b333b327e w:1b4f51 p w:1b78 \
        > "$TMPD/uplnc_ed_sel.bin" 2>/dev/null
    python3 tests/screen.py 24x80 --snap 1 < "$TMPD/uplnc_ed_sel.bin" \
        > "$TMPD/uplnc_ed_sel.screen"
    printf 'alpha\namma\n' > "$TMPD/uplnc_ed_sel.want"
    if grep -q '^betaalp$' "$TMPD/uplnc_ed_sel.screen" \
            && cmp -s "$TMPD/uplnc_ed_sel.txt" "$TMPD/uplnc_ed_sel.want"; then
        ok "editor selects with Shift+arrows; copies, pastes, and cuts blocks"
    else
        bad "editor selection and clipboard"
    fi
    # The Edit menu's Copy/Paste across lines, then File/Save as: typing
    # replaces the preselected name, and the original file is untouched.
    printf 'one\ntwo\nthree\n' > "$TMPD/uplnc_ed_saveas.txt"
    rm -f "$TMPD/uplnc_ed_saveas2.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_saveas.txt" \
        w:1b5b42 w:1b5b313b3242 w:1b65 w:63 w:1b5b46 w:1b5b42 w:1b5b46 w:0d \
        w:1b65 w:70 w:1b66 w:61 w:$(edhex "$TMPD/uplnc_ed_saveas2.txt") w:0d \
        p w:1b78 > /dev/null 2> "$TMPD/uplnc_ed_saveas.err"
    printf 'one\ntwo\nthree\ntwo\n\n' > "$TMPD/uplnc_ed_saveas.want"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_saveas.err" \
            && cmp -s "$TMPD/uplnc_ed_saveas2.txt" "$TMPD/uplnc_ed_saveas.want" \
            && [ "$(cat "$TMPD/uplnc_ed_saveas.txt")" = "$(printf 'one\ntwo\nthree')" ]; then
        ok "editor Edit-menu copy/paste and File/Save as"
    else
        bad "editor Save as"
    fi
    # F3 on a modified buffer asks first: Esc stays put, Y saves and then
    # the named file is opened.
    printf 'first\n' > "$TMPD/uplnc_ed_open1.txt"
    printf 'second\n' > "$TMPD/uplnc_ed_open2.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_open1.txt" \
        w:58 w:1b4f52 s w:1b w:1b4f52 w:79 w:$(edhex "$TMPD/uplnc_ed_open2.txt") \
        w:0d s w:1b78 > "$TMPD/uplnc_ed_open.bin" 2> "$TMPD/uplnc_ed_open.err"
    python3 tests/screen.py 24x80 --snap 1 < "$TMPD/uplnc_ed_open.bin" \
        > "$TMPD/uplnc_ed_open1.screen"
    python3 tests/screen.py 24x80 --snap 2 < "$TMPD/uplnc_ed_open.bin" \
        > "$TMPD/uplnc_ed_open2.screen"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_open.err" \
            && grep -q 'unsaved changes' "$TMPD/uplnc_ed_open1.screen" \
            && grep -q '^second$' "$TMPD/uplnc_ed_open2.screen" \
            && [ "$(cat "$TMPD/uplnc_ed_open1.txt")" = Xfirst ]; then
        ok "editor F3 asks before leaving a modified file, then opens"
    else
        bad "editor F3 open"
    fi
    # F9 builds through the driver. These assert on the final screen (Alt-X
    # leaves a clean buffer without repainting), so a slow build cannot
    # race a snapshot. Two errors: the first is landed on at langc's caret
    # column, Alt-F8 steps to the second, and Alt-F7 back.
    printf 'func main()\n{\n  var int:x;\n  x=1;\n  x=x+;\n  return x;\n}\nfunc g()\n{\n  return 1+;\n}\n' \
        > "$TMPD/uplnc_ed_bad.e"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_ed_bad.e" w:1b5b32307e p w:1b78 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_bad1.screen"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_ed_bad.e" w:1b5b32307e w:1b5b31393b337e p w:1b78 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_bad2.screen"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_ed_bad.e" w:1b5b32307e w:1b5b31393b337e w:1b5b31393b337e \
        w:1b5b31383b337e p w:1b78 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_bad3.screen"
    if grep -q '^ L5 C7  *uplnc_ed_bad\.e:5: Error:wrong expression' "$TMPD/uplnc_ed_bad1.screen" \
            && grep -q ' Messages ' "$TMPD/uplnc_ed_bad1.screen" \
            && grep -q '^ uplnc_ed_bad\.e:10: Error:wrong expression' "$TMPD/uplnc_ed_bad1.screen" \
            && grep -q '^ L10 C12  *uplnc_ed_bad\.e:10:' "$TMPD/uplnc_ed_bad2.screen" \
            && grep -q '^ L5 C7  *uplnc_ed_bad\.e:5:' "$TMPD/uplnc_ed_bad3.screen"; then
        ok "editor F9 lands on the first error; Alt-F8/Alt-F7 step through them"
    else
        bad "editor build error navigation"
    fi
    # An error inside an #include'd file opens that file at the error.
    printf 'func helper()\n{\n  return 1+;\n}\n' > "$TMPD/uplnc_ed_inc.he"
    printf '#include "uplnc_ed_inc.he"\nfunc main()\n{\n  return helper();\n}\n' \
        > "$TMPD/uplnc_ed_incmain.e"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_ed_incmain.e" w:1b5b32307e p w:1b78 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_inc.screen"
    if grep -q '^func helper()$' "$TMPD/uplnc_ed_inc.screen" \
            && grep -q '^ L3 C12  *uplnc_ed_inc\.he:3:' "$TMPD/uplnc_ed_inc.screen"; then
        ok "editor jumps into the included file an error is in"
    else
        bad "editor include-file error jump"
    fi
    # A clean build reports success and leaves the program beside the source.
    printf 'func main()\n{\n  return 42;\n}\n' > "$TMPD/uplnc_ed_good.e"
    rm -f "$TMPD/uplnc_ed_good"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_ed_good.e" w:1b5b32307e p w:1b78 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_good.screen"
    if grep -q '^ L1 C1  *Build OK' "$TMPD/uplnc_ed_good.screen" \
            && { "$TMPD/uplnc_ed_good"; [ $? = 42 ]; }; then
        ok "editor F9 builds a clean program that runs"
    else
        bad "editor clean build"
    fi
    # Undo (Alt-Backspace = ESC DEL) takes back a run of typing at a time:
    # "cd" first, then "ab" with the Enter that ended it, each time putting
    # the cursor back where the run began; Edit/Redo replays "ab" and Enter.
    printf 'one\n' > "$TMPD/uplnc_ed_undo.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_undo.txt" \
        w:6162 w:0d w:6364 w:1b7f w:1b7f s w:1b65 w:72 s w:1b4f51 p w:1b78 \
        > "$TMPD/uplnc_ed_undo.bin" 2> "$TMPD/uplnc_ed_undo.err"
    python3 tests/screen.py 24x80 --snap 1 < "$TMPD/uplnc_ed_undo.bin" \
        > "$TMPD/uplnc_ed_undo1.screen"
    python3 tests/screen.py 24x80 --snap 2 < "$TMPD/uplnc_ed_undo.bin" \
        > "$TMPD/uplnc_ed_undo2.screen"
    printf 'ab\none\n' > "$TMPD/uplnc_ed_undo.want"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_undo.err" \
            && [ "$(sed -n 2,3p "$TMPD/uplnc_ed_undo1.screen")" = one ] \
            && grep -q '^ L1 C1 ' "$TMPD/uplnc_ed_undo1.screen" \
            && [ "$(sed -n 2,3p "$TMPD/uplnc_ed_undo2.screen")" = "$(printf 'ab\none')" ] \
            && grep -q '^ L2 C1 ' "$TMPD/uplnc_ed_undo2.screen" \
            && cmp -s "$TMPD/uplnc_ed_undo.txt" "$TMPD/uplnc_ed_undo.want"; then
        ok "editor undoes a run of typing at a time; Edit/Redo replays it"
    else
        bad "editor undo/redo"
    fi
    # With nothing to undo it says so. Typing over a selection is one step,
    # and undoing back to the loaded text leaves the buffer clean: Alt-X
    # then quits at once, and the file is never written. (The second undo
    # is ESC BS: Alt-Backspace where Backspace sends ^H.)
    printf 'alpha\n' > "$TMPD/uplnc_ed_undo2.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_undo2.txt" \
        w:1b7f s w:1b5b313b3246 w:5a w:1b08 w:1b78 \
        > "$TMPD/uplnc_ed_undo2.bin" 2> "$TMPD/uplnc_ed_undo2.err"
    python3 tests/screen.py 24x80 --snap 1 < "$TMPD/uplnc_ed_undo2.bin" \
        > "$TMPD/uplnc_ed_undo3.screen"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_undo2.err" \
            && grep -q 'Nothing to undo' "$TMPD/uplnc_ed_undo3.screen" \
            && [ "$(cat "$TMPD/uplnc_ed_undo2.txt")" = alpha ]; then
        ok "editor undo back to the loaded text leaves the buffer clean"
    else
        bad "editor undo to a clean buffer"
    fi
    # Search/Replace asks for both texts, then stops at each match with the
    # question on the status line: Y replaces, N skips, A does the rest.
    printf 'foo bar foo\nfoo\nx foo\n' > "$TMPD/uplnc_ed_repl.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_repl.txt" \
        w:1b73 w:72 w:$(edhex foo) w:0d w:$(edhex qux) w:0d s w:79 w:6e w:61 s \
        w:1b4f51 p w:1b78 > "$TMPD/uplnc_ed_repl.bin" 2> "$TMPD/uplnc_ed_repl.err"
    python3 tests/screen.py 24x80 --snap 1 < "$TMPD/uplnc_ed_repl.bin" \
        > "$TMPD/uplnc_ed_repl1.screen"
    python3 tests/screen.py 24x80 --snap 2 < "$TMPD/uplnc_ed_repl.bin" \
        > "$TMPD/uplnc_ed_repl2.screen"
    printf 'qux bar foo\nqux\nx qux\n' > "$TMPD/uplnc_ed_repl.want"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_repl.err" \
            && grep -q '^ L1 C4  *Replace this occurrence?' "$TMPD/uplnc_ed_repl1.screen" \
            && grep -q '^ L3 C6  *3 occurrences replaced' "$TMPD/uplnc_ed_repl2.screen" \
            && cmp -s "$TMPD/uplnc_ed_repl.txt" "$TMPD/uplnc_ed_repl.want"; then
        ok "editor replaces with Y/N/All answers at each match"
    else
        bad "editor Replace"
    fi
    # A whole Replace is one undo step, and Ctrl-L repeats the Replace, not a
    # Find: after undoing "All", Y then Esc replaces just the first again.
    printf 'a1 a2\n' > "$TMPD/uplnc_ed_repl2.txt"
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$TMPD/uplnc_ed_repl2.txt" \
        w:1b73 w:72 w:61 w:0d w:62 w:0d w:61 w:1b7f w:0c w:79 w:1b s \
        w:1b4f51 p w:1b78 > "$TMPD/uplnc_ed_repl2.bin" 2> "$TMPD/uplnc_ed_repl2.err"
    python3 tests/screen.py 24x80 --snap 1 < "$TMPD/uplnc_ed_repl2.bin" \
        > "$TMPD/uplnc_ed_repl3.screen"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_repl2.err" \
            && grep -q '^ L1 C5  *1 occurrence replaced' "$TMPD/uplnc_ed_repl3.screen" \
            && [ "$(cat "$TMPD/uplnc_ed_repl2.txt")" = "b1 a2" ]; then
        ok "editor undoes a whole Replace at once; Ctrl-L repeats it"
    else
        bad "editor Replace undo / repeat"
    fi
    # Projects: a .prj names a program's units, relative to itself, skipping
    # blank and # lines. "ed app.prj" opens the first unit with the project
    # set, Project/Open project shows its name, and F9 builds every unit
    # into app beside the project file.
    mkdir -p "$TMPD/uplnc_prj"
    printf 'func twice(x:int);\nfunc main()\n{\n  return twice(21);\n}\n' \
        > "$TMPD/uplnc_prj/main.e"
    printf 'func twice(x:int)\n{\n  return x+x;\n}\n' > "$TMPD/uplnc_prj/util.e"
    printf '# the test program\nmain.e\n\n  util.e  \n' > "$TMPD/uplnc_prj/app.prj"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_prj/app.prj" w:1b70 s w:1b w:1b5b32307e "u:Build OK" \
        w:1b78 > "$TMPD/uplnc_ed_prj.bin" 2>/dev/null
    python3 tests/screen.py 24x80 --snap 1 < "$TMPD/uplnc_ed_prj.bin" \
        > "$TMPD/uplnc_ed_prj1.screen"
    python3 tests/screen.py 24x80 < "$TMPD/uplnc_ed_prj.bin" \
        > "$TMPD/uplnc_ed_prj2.screen"
    if grep -q 'x Open project\.\.\. *app\.prj x' "$TMPD/uplnc_ed_prj1.screen" \
            && grep -q '^func twice(x:int);$' "$TMPD/uplnc_ed_prj2.screen" \
            && grep -q '^ L1 C1  *Build OK' "$TMPD/uplnc_ed_prj2.screen" \
            && { "$TMPD/uplnc_prj/app"; [ $? = 42 ]; }; then
        ok "editor opens a project and F9 builds all its units"
    else
        bad "editor project build"
    fi
    # Opened from the Project menu this time, with the error in a unit that
    # is not open: F9 lands in util.e at it. After Close project, F9 builds
    # the open file alone again, and main.e cannot link without util.e; with
    # -g the linker names the line of the call, and F9 lands there. ld 2.36
    # and later add the section offset: "main.e:4:(.text+0x1e): undefined".
    printf 'func twice(x:int)\n{\n  return x+;\n}\n' > "$TMPD/uplnc_prj/util.e"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_prj/main.e" w:1b70 w:6f \
        w:$(edhex "$TMPD/uplnc_prj/app.prj") w:0d w:1b5b32307e \
        "u:Error:" w:1b78 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_prj3.screen"
    printf 'func twice(x:int)\n{\n  return x+x;\n}\n' > "$TMPD/uplnc_prj/util.e"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_prj/app.prj" w:1b70 w:63 w:1b5b32307e \
        "u:undefined reference" w:1b78 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_prj4.screen"
    if grep -q '^  return x+;$' "$TMPD/uplnc_ed_prj3.screen" \
            && grep -q '^ L3 C12  *util\.e:3: Error' "$TMPD/uplnc_ed_prj3.screen" \
            && grep -Eq \
                '^ L4 C1  *main\.e:4:(\([^)]*\):)? undefined reference to .twice' \
                "$TMPD/uplnc_ed_prj4.screen"; then
        ok "editor jumps to an error in another unit; Close project ends it"
    else
        bad "editor project error jump / close"
        # the status lines, since the linker's wording varies by version
        sed -n 's/^ L[0-9]/    &/p' "$TMPD/uplnc_ed_prj3.screen" \
            "$TMPD/uplnc_ed_prj4.screen"
    fi
    # A build that cannot start keeps the last program's name: a good build,
    # then the project emptied (F3 opens it, five Dels, F2) and F9 twice.
    # The second F9 used to free that name a second time and abort the IDE.
    mkdir -p "$TMPD/uplnc_prj1"
    printf 'func main()\n{\n  return 42;\n}\n' > "$TMPD/uplnc_prj1/one.e"
    printf 'one.e\n' > "$TMPD/uplnc_prj1/one.prj"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_prj1/one.prj" w:1b5b32307e "u:Build OK" \
        w:1b4f52 w:$(edhex "$TMPD/uplnc_prj1/one.prj") w:0d \
        w:1b5b337e w:1b5b337e w:1b5b337e w:1b5b337e w:1b5b337e w:1b4f51 \
        w:1b5b32307e "u:no units listed" w:1b5b32307e "u:no units listed" p \
        w:1b78 2> "$TMPD/uplnc_ed_prj1.err" \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_prj1.screen"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_prj1.err" \
            && grep -q 'no units listed in project file' "$TMPD/uplnc_ed_prj1.screen" \
            && [ -z "$(cat "$TMPD/uplnc_prj1/one.prj")" ]; then
        ok "editor survives a project build that cannot start, twice"
    else
        bad "editor project build that cannot start"
    fi
    # A project file that does not exist yet opens itself, to be filled in;
    # F9 saves it and builds the units it now names.
    rm -f "$TMPD/uplnc_prj/new.prj" "$TMPD/uplnc_prj/new"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_prj/new.prj" w:$(edhex main.e) w:0d w:$(edhex util.e) \
        w:1b5b32307e "u:Build OK" w:1b78 >/dev/null 2>&1
    if [ "$(cat "$TMPD/uplnc_prj/new.prj")" = "$(printf 'main.e\nutil.e')" ] \
            && { "$TMPD/uplnc_prj/new"; [ $? = 42 ]; }; then
        ok "editor writes a new project file and F9 builds it"
    else
        bad "editor new project"
    fi
    # The IDE's own project: from a copy of ide/, "ed ed.prj" and F9 build
    # the IDE again -- every unit, the C shim included -- and it runs.
    mkdir -p "$TMPD/uplnc_self"
    cp ../ide/*.e ../ide/*.he ../ide/tshim.c ../ide/ed.prj "$TMPD/uplnc_self/"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_self/ed.prj" w:1b5b32307e "u:Build OK" w:1b78 2>/dev/null \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_self.screen"
    "$TMPD/uplnc_self/ed" >/dev/null 2>"$TMPD/uplnc_ed_self.err"
    if grep -q '^ L1 C1  *Build OK' "$TMPD/uplnc_ed_self.screen" \
            && grep -q '^usage: ed ' "$TMPD/uplnc_ed_self.err"; then
        ok "editor builds itself from ide/ed.prj"
    else
        bad "editor self-build from ide/ed.prj"
    fi
    # Run (Ctrl-F9 = CSI 20;5~) builds, gives the program the terminal, and
    # takes it back with the exit code on the status line. Alt-F5 (CSI 15;3~)
    # shows the screen the program wrote -- the primary one, which --alt
    # models -- until a key; Run/Arguments sets what it is passed, a quoted
    # stretch being one argument.
    printf 'func puts(s:*char);\nfunc main(argc:int,argv:**char)\n{\n  puts("hello from run");\n  return 40+argc;\n}\n' \
        > "$TMPD/uplnc_ed_run.e"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 \
        "a:$TMPD/uplnc_ed_run.e" w:1b5b32303b357e "u:Exit code 41" s \
        w:1b5b31353b337e s w:20 s w:1b72 w:61 w:$(edhex 'x "y z"') w:0d \
        w:1b5b32303b357e "u:Exit code 43" w:1b78 \
        > "$TMPD/uplnc_ed_run.bin" 2> "$TMPD/uplnc_ed_run.err"
    python3 tests/screen.py 24x80 --snap 1 < "$TMPD/uplnc_ed_run.bin" \
        > "$TMPD/uplnc_ed_run1.screen"
    python3 tests/screen.py 24x80 --snap 2 --alt < "$TMPD/uplnc_ed_run.bin" \
        > "$TMPD/uplnc_ed_run2.screen"
    python3 tests/screen.py 24x80 --snap 3 < "$TMPD/uplnc_ed_run.bin" \
        > "$TMPD/uplnc_ed_run3.screen"
    python3 tests/screen.py 24x80 < "$TMPD/uplnc_ed_run.bin" \
        > "$TMPD/uplnc_ed_run4.screen"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_run.err" \
            && grep -q '^ L1 C1  *Exit code 41$' "$TMPD/uplnc_ed_run1.screen" \
            && [ "$(grep -v '^$' "$TMPD/uplnc_ed_run2.screen")" = "hello from run" ] \
            && grep -q '^ *File  Edit  Search  Run' "$TMPD/uplnc_ed_run3.screen" \
            && ! grep -q '^hello from run$' "$TMPD/uplnc_ed_run3.screen" \
            && grep -q '^ L1 C1  *Exit code 43$' "$TMPD/uplnc_ed_run4.screen"; then
        ok "editor runs the program, shows its screen, and passes arguments"
    else
        bad "editor Run / user screen / arguments"
    fi
    # Ctrl-C ends a running program but not the IDE, which ignores SIGINT
    # while it waits. ctty makes the pty the controlling terminal, so the
    # ^C becomes SIGINT for the foreground group, as at a real terminal.
    printf 'func puts(s:*char);\nfunc main()\n{\n  puts("spinning");\n  while(1);\n  return 0;\n}\n' \
        > "$TMPD/uplnc_ed_spin.e"
    UPLNC_DRIVER="$DRIVER" python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 ctty \
        "a:$TMPD/uplnc_ed_spin.e" w:1b5b32303b357e u:spinning w:03 \
        "u:Terminated by signal" w:1b78 2> "$TMPD/uplnc_ed_spin.err" \
        | python3 tests/screen.py 24x80 > "$TMPD/uplnc_ed_spin.screen"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_ed_spin.err" \
            && grep -q '^ L1 C1  *Terminated by signal 2$' "$TMPD/uplnc_ed_spin.screen"; then
        ok "editor Run: Ctrl-C stops the program, not the IDE"
    else
        bad "editor Run Ctrl-C"
    fi
else
    echo "  skip - editor tests need python3 and a native build"
fi

echo "[16] IDE debugger: the gdb/MI parser, a gdb session, and the debugger in the editor"
# The MI parser is pure logic, and gdb.e's line assembly and record queue can
# be fed through a pipe, so both are proved on every backend with a
# toolchain: mitest.e parses real and malformed records, gdbtest.e without
# arguments feeds a session by hand. A real session needs gdb on the host.
for spec in "mitest:../ide/mitest.e ../ide/mi.e:MI parser" \
            "gdbtest:../ide/gdbtest.e ../ide/gdb.e ../ide/mi.e ../ide/tshim.c:gdb session queue"; do
    name=${spec%%:*}; rest=${spec#*:}
    srcs=${rest%%:*}; what=${rest#*:}
    if [ -z "$TUIHOST" ]; then
        echo "  skip - no native UPLNC target for host $(uname -m)"
    # shellcheck disable=SC2086
    elif hostbuild "$TMPD/uplnc_$name" $srcs >/dev/null 2>&1 \
            && "$TMPD/uplnc_$name"; [ $? = 42 ]; then
        ok "$what ($TUIHOST native)"
    else
        bad "$what $TUIHOST native"
    fi
    for xspec in "arm64:aarch64-linux-gnu-gcc:qemu-aarch64-static" \
                 "riscv64:riscv64-linux-gnu-gcc:qemu-riscv64-static" \
                 "mips64:mips64-linux-gnuabi64-gcc:${QEMU_MIPS:-qemu-mips64-static}"; do
        xarch=${xspec%%:*}; xrest=${xspec#*:}
        xcc=${xrest%%:*}; xrun=${xrest#*:}
        [ "$xarch" = "$TUIHOST" ] && continue
        if ! command -v "$xcc" >/dev/null || ! command -v "${xrun%% *}" >/dev/null; then
            echo "  skip - no $xarch cross toolchain + qemu"
            continue
        fi
        # shellcheck disable=SC2086
        if perl "$DRIVER" "-march=$xarch" -o "$TMPD/uplnc_${name}_$xarch" $srcs \
                >/dev/null 2>&1; then
            $xrun "$TMPD/uplnc_${name}_$xarch"
            [ $? = 42 ] && ok "$what: $xarch (qemu)" || bad "$what $xarch"
        else
            bad "$what build $xarch"
        fi
    done
    if [ "$TUIHOST" = x86_64 ]; then
        # shellcheck disable=SC2086
        if perl "$DRIVER" -march=i386 -o "$TMPD/uplnc_${name}32" $srcs >/dev/null 2>&1; then
            "$TMPD/uplnc_${name}32"
            [ $? = 42 ] && ok "$what: i386" || bad "$what i386"
        else
            echo "  skip - $what: no i386 toolchain"
        fi
    fi
done
if [ -z "$TUIHOST" ]; then
    echo "  skip - no native UPLNC target for host $(uname -m)"
elif ! command -v gdb >/dev/null; then
    echo "  skip - no gdb on host"
else
    # The program sits in a directory with a blank in its name, so the path
    # gdb is given must travel as an MI C string.
    GDBDIR="$TMPD/uplnc gdb dir"
    mkdir -p "$GDBDIR"
    cp ../ide/gdbprog.e "$GDBDIR/gdbprog.e"
    if (cd "$GDBDIR" && perl "$DRIVER" "-march=$DRVARCH" -g -o gdbprog gdbprog.e) \
            >/dev/null 2>&1 && [ -x "$TMPD/uplnc_gdbtest" ]; then
        (cd "$GDBDIR" && timeout 300 "$TMPD/uplnc_gdbtest" "$GDBDIR/gdbprog" \
            > "$TMPD/uplnc_gdbtest.out" 2>&1)
        if [ $? = 42 ]; then
            ok "gdb session: break, run, stop, the program's own terminal, exit"
        else
            bad "gdb session ($(head -1 "$TMPD/uplnc_gdbtest.out"))"
        fi
    else
        bad "gdb session: building gdbprog or gdbtest"
    fi
fi
# The debugger in the editor (slice 2b), driven on a pseudo-terminal like
# [15]. dbgshot prints snapshot N's screen; dbglit says whether screen row R
# of snapshot N is lit all across in background colour C (screen.py --bg:
# 1 red for a breakpoint, 6 cyan for the execution line); dbgnlit counts
# the text rows (1-14, above an open pane's cyan rule) in colour C.
dbghex() { printf '%s' "$1" | od -An -tx1 | tr -d ' \n'; }
dbgshot() { python3 "$TDIR/tests/screen.py" 24x80 --snap "$2" < "$1"; }
dbglit() {
    [ "$(python3 "$TDIR/tests/screen.py" 24x80 --snap "$2" --bg < "$1" \
        | sed -n "$(($3 + 1))p")" = "$(printf '%080d' 0 | tr 0 "$4")" ]
}
dbgnlit() {
    python3 "$TDIR/tests/screen.py" 24x80 --snap "$2" --bg < "$1" \
        | sed -n 2,15p | grep -c "^$3"
}
DBGDIR="$TMPD/uplnc dbg dir"
mkdir -p "$DBGDIR"
# g=add(2,3) at line 8 (main's first statement), the printf at 9
cat > "$DBGDIR/dbg.e" <<'EOF'
var g:int;
func add(a:int,b:int)
{
  return a+b;
}
func main()
{
  g=add(2,3);
  printf("g=%d\n",g);
  return g;
}
EOF
# prints its arguments, then "<" and each byte it reads; blocks at line 10
cat > "$DBGDIR/dbgin.e" <<'EOF'
func main(argc:int,argv:**char)
{
  var c:int;
  printf("argc=%d [%s] [%s]\n",argc,argv[1],argv[2]);
  c=getchar();
  while(c!=0-1)
  {
    if(c==10)printf("<\n");
    else printf("<%c",c);
    c=getchar();
  }
  return 7;
}
EOF
cp "$DBGDIR/dbg.e" "$DBGDIR/dbg.orig"
F8=1b5b31397e; F7=1b5b31387e; F4=1b5b31347e; CF9=1b5b32303b357e
CF8=1b5b31393b357e; CF2=1b5b313b3551; DN=1b5b42; AX=1b78
DN8="w:$DN w:$DN w:$DN w:$DN w:$DN w:$DN w:$DN w:$DN"
# No gdb: the debugger keys say why, and with a breakpoint set Ctrl-F9
# still runs the program, as it would without one.
if [ -n "$TUIHOST" ] && [ -x "$TMPD/uplnc_ed" ]; then
    # shellcheck disable=SC2086
    UPLNC_GDB=/nonexistent/gdb UPLNC_DRIVER="$DRIVER" \
        python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$DBGDIR/dbg.e" \
        w:$F8 "u:Cannot start gdb" s $DN8 w:$CF8 w:$CF9 "u:Exit code 5" s w:$AX \
        > "$TMPD/uplnc_dbg5.bin" 2> "$TMPD/uplnc_dbg5.err"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_dbg5.err" \
            && dbgshot "$TMPD/uplnc_dbg5.bin" 1 | grep -q 'Cannot start gdb' \
            && dbgshot "$TMPD/uplnc_dbg5.bin" 2 | grep -q 'L9 C1  *Exit code 5'; then
        ok "debugger without gdb: F8 says so, Ctrl-F9 runs past a breakpoint"
    else
        bad "debugger without gdb"
    fi
fi
if [ -z "$TUIHOST" ] || [ ! -x "$TMPD/uplnc_ed" ]; then
    echo "  skip - the editor was not built"
elif ! command -v gdb >/dev/null; then
    echo "  skip - no gdb on host"
else
    export UPLNC_DRIVER="$DRIVER"
    # F8 starts at main's first line; F7 goes into add; F8 comes back out,
    # finishing line 8; F8 steps on; F8 off the end of main ends the program
    # (not a stop in the C library). The execution line is the one cyan row.
    # shellcheck disable=SC2086
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$DBGDIR/dbg.e" \
        w:$F8 "u:F7 Trace" s w:$F7 "u:L4 " s w:$F8 "u:L9 " s w:$F8 "u:L10 " s \
        w:$F8 "u:Exit code 5" s w:$AX \
        > "$TMPD/uplnc_dbg1.bin" 2> "$TMPD/uplnc_dbg1.err"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_dbg1.err" \
            && dbgshot "$TMPD/uplnc_dbg1.bin" 1 | grep -q 'L8 C1  *F7 Trace' \
            && dbglit "$TMPD/uplnc_dbg1.bin" 1 8 6 \
            && dbglit "$TMPD/uplnc_dbg1.bin" 2 4 6 \
            && dbglit "$TMPD/uplnc_dbg1.bin" 3 9 6 \
            && dbglit "$TMPD/uplnc_dbg1.bin" 4 10 6 \
            && [ "$(dbgnlit "$TMPD/uplnc_dbg1.bin" 4 6)" = 1 ] \
            && dbgshot "$TMPD/uplnc_dbg1.bin" 5 | grep -q 'L10 C1  *Exit code 5' \
            && dbgshot "$TMPD/uplnc_dbg1.bin" 5 | grep -q '^ g=5$' \
            && [ "$(dbgnlit "$TMPD/uplnc_dbg1.bin" 5 6)" = 0 ]; then
        ok "debugger: F8 stops in main, F7 steps into a call, F8 out and off main's end"
    else
        bad "debugger F7/F8 stepping"
    fi
    # Ctrl-F8 lights line 9 red; Ctrl-F9 runs to it (the execution line
    # wins); Ctrl-F9 runs on to the end, its output in the Output pane.
    # shellcheck disable=SC2086
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$DBGDIR/dbg.e" \
        $DN8 w:$CF8 p s w:$CF9 "u:Breakpoint" s w:$CF9 "u:Exit code 5" s w:$AX \
        > "$TMPD/uplnc_dbg2.bin" 2> "$TMPD/uplnc_dbg2.err"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_dbg2.err" \
            && dbglit "$TMPD/uplnc_dbg2.bin" 1 9 1 \
            && [ "$(dbgnlit "$TMPD/uplnc_dbg2.bin" 1 1)" = 1 ] \
            && dbgshot "$TMPD/uplnc_dbg2.bin" 2 | grep -q 'L9 C1  *Breakpoint' \
            && dbglit "$TMPD/uplnc_dbg2.bin" 2 9 6 \
            && dbgshot "$TMPD/uplnc_dbg2.bin" 3 | grep -q 'qq Output qq' \
            && dbgshot "$TMPD/uplnc_dbg2.bin" 3 | grep -q '^ g=5$' \
            && dbglit "$TMPD/uplnc_dbg2.bin" 3 9 1; then
        ok "debugger: a red breakpoint line, Ctrl-F9 to it, then to the end and its output"
    else
        bad "debugger breakpoint and Output pane"
    fi
    # Keys go to the running program on its own terminal (and its arguments
    # split as Run splits them); Ctrl-C breaks into it inside the C
    # library's read, which shows as its caller's line; Ctrl-F2 resets.
    # shellcheck disable=SC2086
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$DBGDIR/dbgin.e" \
        w:1b72 w:61 w:$(dbghex 'one "two  words"') w:0d w:$F8 "u:F7 Trace" \
        w:$CF9 "u:argc=3" w:$(dbghex zq) w:0d "u:<z<q<" s w:03 "u:SIGINT" s \
        w:$CF2 "u:Program reset" s w:$AX \
        > "$TMPD/uplnc_dbg3.bin" 2> "$TMPD/uplnc_dbg3.err"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_dbg3.err" \
            && dbgshot "$TMPD/uplnc_dbg3.bin" 1 | grep -q 'argc=3 \[one\] \[two  words\]' \
            && dbgshot "$TMPD/uplnc_dbg3.bin" 1 | grep -q '^ zq$' \
            && dbgshot "$TMPD/uplnc_dbg3.bin" 1 | grep -q 'Running: keys go to the program' \
            && dbgshot "$TMPD/uplnc_dbg3.bin" 2 | grep -q 'L10 C1  *Program received SIGINT' \
            && dbglit "$TMPD/uplnc_dbg3.bin" 2 10 6 \
            && dbgshot "$TMPD/uplnc_dbg3.bin" 3 | grep -q 'Program reset' \
            && [ "$(dbgnlit "$TMPD/uplnc_dbg3.bin" 3 6)" = 0 ]; then
        ok "debugger: keys and arguments reach the program, Ctrl-C breaks in, Ctrl-F2 resets"
    else
        bad "debugger program input, Ctrl-C, reset"
    fi
    # F4 runs to the cursor's line; an Enter above it moves the execution
    # line down with its text; the next step asks to rebuild, and Y does
    # (saving the edit), starting again at main.
    # shellcheck disable=SC2086
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$DBGDIR/dbg.e" \
        $DN8 w:$F4 "u:F7 Trace" s w:1b5b48 w:0d p s w:$F8 "u:Source modified" s \
        w:79 "u:F7 Trace" s w:$AX \
        > "$TMPD/uplnc_dbg4.bin" 2> "$TMPD/uplnc_dbg4.err"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_dbg4.err" \
            && dbgshot "$TMPD/uplnc_dbg4.bin" 1 | grep -q 'L9 C1  *F7 Trace' \
            && dbglit "$TMPD/uplnc_dbg4.bin" 1 9 6 \
            && dbglit "$TMPD/uplnc_dbg4.bin" 2 10 6 \
            && [ "$(dbgnlit "$TMPD/uplnc_dbg4.bin" 2 6)" = 1 ] \
            && dbgshot "$TMPD/uplnc_dbg4.bin" 3 | grep -q 'Source modified, rebuild?' \
            && dbgshot "$TMPD/uplnc_dbg4.bin" 4 | grep -q 'L8 C1  *F7 Trace' \
            && dbglit "$TMPD/uplnc_dbg4.bin" 4 8 6 \
            && [ -z "$(sed -n 9p "$DBGDIR/dbg.e")" ]; then
        ok "debugger: F4 to the cursor, the execution line follows an edit, Y rebuilds"
    else
        bad "debugger F4, edit, rebuild"
    fi
    cp "$DBGDIR/dbg.orig" "$DBGDIR/dbg.e"
    # A project: a breakpoint set in other.e, which is then left for main.e,
    # is still given to gdb, and the stop opens other.e at it (by its
    # relative name, as the IDE runs in the project's directory).
    DBGPRJ="$DBGDIR/prj"
    mkdir -p "$DBGPRJ"
    printf 'func twice(x:int);\nfunc main()\n{\n  printf("r=%%d\\n",twice(21));\n  return 0;\n}\n' \
        > "$DBGPRJ/main.e"
    printf 'func twice(x:int)\n{\n  var y:int;\n  y=x+x;\n  return y;\n}\n' \
        > "$DBGPRJ/other.e"
    printf 'main.e\nother.e\n' > "$DBGPRJ/app.prj"
    # shellcheck disable=SC2086
    (cd "$DBGPRJ" && python3 "$TDIR/tests/ptyrun.py" "$TMPD/uplnc_ed" 24x80 a:app.prj \
        w:1b4f52 w:$(dbghex other.e) w:0d p w:$DN w:$DN w:$DN w:$CF8 \
        w:1b4f52 w:$(dbghex main.e) w:0d p s w:$CF9 "u:Breakpoint" s \
        w:$CF9 "u:Exit code 0" s w:$AX) \
        > "$TMPD/uplnc_dbg6.bin" 2> "$TMPD/uplnc_dbg6.err"
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_dbg6.err" \
            && dbgshot "$TMPD/uplnc_dbg6.bin" 1 | head -1 | grep -q 'main\.e$' \
            && [ "$(dbgnlit "$TMPD/uplnc_dbg6.bin" 1 1)" = 0 ] \
            && dbgshot "$TMPD/uplnc_dbg6.bin" 2 | head -1 | grep -q ' other\.e$' \
            && dbgshot "$TMPD/uplnc_dbg6.bin" 2 | grep -q 'L4 C1  *Breakpoint' \
            && dbglit "$TMPD/uplnc_dbg6.bin" 2 4 6 \
            && dbgshot "$TMPD/uplnc_dbg6.bin" 3 | grep -q '^ r=42$' \
            && dbglit "$TMPD/uplnc_dbg6.bin" 3 4 1; then
        ok "debugger: a breakpoint in a file not open, and the stop opens it"
    else
        bad "debugger project breakpoint in another unit"
    fi
    # Alt-X while the program runs ends the session -- gdb and the program
    # both gone -- and the IDE exits with the terminal restored.
    # shellcheck disable=SC2086
    python3 tests/ptyrun.py "$TMPD/uplnc_ed" 24x80 "a:$DBGDIR/dbgin.e" \
        w:$F8 "u:F7 Trace" w:$CF9 "u:Running" w:$AX \
        > "$TMPD/uplnc_dbg7.bin" 2> "$TMPD/uplnc_dbg7.err"
    sleep 1
    if grep -q 'RC=0 TERMIOS_RESTORED=True' "$TMPD/uplnc_dbg7.err" \
            && ! pgrep -f "$DBGDIR/dbgin" >/dev/null; then
        ok "debugger: Alt-X while the program runs ends gdb and the program, then quits"
    else
        bad "debugger quit while running"
    fi
    unset UPLNC_DRIVER
fi

echo
echo "==== $pass passed, $fail failed ===="
[ "$fail" -eq 0 ]

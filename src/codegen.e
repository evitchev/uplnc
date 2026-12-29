/*                    -*- C -*-                                            */
/*               code generation by E.V., (C) 2003                         */
/*
  This program is free software; you can redistribute it and/or modify
  it under the terms of the GNU General Public License as published by
  the Free Software Foundation; either version 2 of the License, or
  (at your option) any later version.

  This program is distributed in the hope that it will be useful,
  but WITHOUT ANY WARRANTY; without even the implied warranty of
  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
  GNU General Public License for more details.

  You should have received a copy of the GNU General Public License
  along with this program; if not, write to the Free Software
  Foundation, Inc., 59 Temple Place, Suite 330, Boston, MA  02111-1307  USA
*/
#include "codegen.he"
var extern *int:stderr;
var extern int:stlab;
var u2flab:int;

func cg_init(this:*scodegen)
{
  this->ncodeitems=NCODEITEMS;
  chkmem(this->codes=calloc(this->ncodeitems,sizeof(scode)));
  this->codeptr=0;
}
func cg_done(this:*scodegen)
{
  if(this->codes)
  {
    var i:int;
    for(i=0;i<this->codeptr;i++)
    cd_done(this->codes+i);
    free(this->codes);
  }
  this->codes=0;
  this->codeptr=0;
  this->ncodeitems=0;
}
func cg_getitem(this :*scodegen)
{
  if(this->codeptr>=this->ncodeitems)
  {
    this->ncodeitems=this->ncodeitems+NCODEITEMS;
    /*fprintf(stderr,"ncodeitems=%d, reallocating\n",
    this->ncodeitems);*/
    chkmem(this->codes=realloc(this->codes,
    this->ncodeitems*sizeof(scode)));
  }
  cd_init(this->codes+this->codeptr);
  return this->codes+this->codeptr++;
}
/* emit "<mnem> <a>, <b>" -- the backends call this for CD_MOVR with their own
   operand order (AT&T x86 is src,dst; arm64/riscv/mips are dst,src). */
func movins(mnem:*char,a:*char,b:*char)
{
  ot(mnem);outstr(a);outstr(", ");outstr(b);nl();
}
/* emit "<mnem> <d>, <a>, <b>" -- the 3-operand RISC arithmetic form. */
func op3(mnem:*char,d:*char,a:*char,b:*char)
{
  ot(mnem);outstr(d);outstr(", ");outstr(a);outstr(", ");outstr(b);nl();
}
/* The 2nd-operand register for a binary op. Default RG_D (the popped operand);
   when regspill kept the operand in a save register it sets scode.reg to it, so
   the op reads it straight from there and the spill->RG_D move is dropped. */
func r2nd(this:*scode)
{
  if(this->reg)return regnames[this->reg];
  return regnames[RG_D];
}
/* x86/i386 compare: "<cmp> <acc>, <r2nd> ; set<cc> %al ; <movzx> %al, <acc>".
   The 2nd operand (left) is r2nd; acc holds the right operand. */
func x86cmp(this:*scode,cmpins:*char,acc:*char,cc:*char,movzx:*char)
{
  ot(cmpins);outstr(" ");outstr(acc);outstr(", ");outstr(r2nd(this));nl();
  ot("set");outstr(cc);outstr(" %al");nl();
  ot(movzx);outstr(" %al, ");outstr(acc);nl();
}
var ll64lab:int;
/* i386 64-bit compare helpers: left is 8 bytes on the stack, right = %edx:%eax.
   The sub/sbb sets flags for the whole 64-bit value; ZF only reflects the high
   word, so only ZF-free conditions are used (setl/setge/setb/setae) -- '>' and
   '<=' are done as the swapped subtraction. All pop the 8-byte left and leave
   0/1 in %eax. %ecx is the only scratch. */
func lcmp64lr(cc:*char)   /* flags = left(stack) - right(%edx:%eax) */
{
  ol("movl (%esp), %ecx");ol("subl %eax, %ecx");
  ol("movl 4(%esp), %ecx");ol("sbbl %edx, %ecx");
  ot("set");outstr(cc);outstr(" %al");nl();
  ol("movzbl %al, %eax");ol("addl $8, %esp");
}
func lcmp64rl(cc:*char)   /* flags = right(%edx:%eax) - left(stack) */
{
  ol("cmpl (%esp), %eax");ol("movl %edx, %ecx");ol("sbbl 4(%esp), %ecx");
  ot("set");outstr(cc);outstr(" %al");nl();
  ol("movzbl %al, %eax");ol("addl $8, %esp");
}
func lcmp64eq(cc:*char)   /* cc = "e" (==) or "ne" (!=): both words compared */
{
  var int:l;
  l=++ll64lab;
  ol("cmpl %eax, (%esp)");
  ot("jne .LC64");outdec(l);nl();
  ol("cmpl %edx, 4(%esp)");
  outstr(".LC64");outdec(l);col();nl();
  ot("set");outstr(cc);outstr(" %al");nl();
  ol("movzbl %al, %eax");ol("addl $8, %esp");
}
/* i386 64-bit shift: value 8 bytes on the stack, count in %eax. shld/shrd handle
   the cross-word bits (count masked to 0..31); testb $32 handles count>=32 by
   moving a whole word over. big2 fills the vacated word (0, or sign for sar). */
func llshift(cross:*char,main:*char,big1:*char,big2:*char)
{
  var int:l;
  l=++ll64lab;
  ol("movl %eax, %ecx");        /* count -> %cl */
  ol("movl (%esp), %eax");      /* lo */
  ol("movl 4(%esp), %edx");     /* hi */
  ol(cross);
  ol(main);
  ol("testb $32, %cl");
  ot("je .LS64");outdec(l);nl();
  ol(big1);ol(big2);
  outstr(".LS64");outdec(l);col();nl();
  ol("addl $8, %esp");
}
/* i386 unsigned-64->double correction. A signed fildll reads %edx:%eax as signed,
   so a value >= 2^63 comes out as (v - 2^64); when the preceding test set SF (the
   64-bit value's top bit), add back 2^64 (the exact double 0x43F0000000000000,
   pushed as bytes so no data-section constant is needed). x87's 80-bit registers
   make the correction exact -- no double rounding. */
func ull2fcorr()
{
  var int:l;
  l=++ll64lab;
  ot("jns .LU64");outdec(l);nl();
  ol("pushl $0x43f00000");      /* high 32 bits of 2^64 as a double */
  ol("pushl $0");               /* low 32 bits */
  ol("fldl (%esp)");            /* st0 = 2^64, st1 = value */
  ol("addl $8, %esp");
  ol("faddp %st, %st(1)");      /* st0 = value + 2^64 */
  outstr(".LU64");outdec(l);col();nl();
}
func x64u2f(src:*char,dst:*char)
{
  var int:lpos,lend;
  lpos=++u2flab;lend=++u2flab;
  ot("testq ");outstr(src);outstr(", ");outstr(src);nl();
  ot("jns .LU2F");outdec(lpos);nl();
  ot("movq ");outstr(src);outstr(", %rcx");nl();
  ol("andq $1, %rcx");
  ot("shrq $1, ");outstr(src);nl();
  ot("orq %rcx, ");outstr(src);nl();
  ot("cvtsi2sd ");outstr(src);outstr(", ");outstr(dst);nl();
  ot("addsd ");outstr(dst);outstr(", ");outstr(dst);nl();
  ot("jmp .LU2F");outdec(lend);nl();
  outstr(".LU2F");outdec(lpos);col();nl();
  ot("cvtsi2sd ");outstr(src);outstr(", ");outstr(dst);nl();
  outstr(".LU2F");outdec(lend);col();nl();
}
func mipsu2f(src:*char,dst:*char)
{
  var int:lpos,lend;
  lpos=++u2flab;lend=++u2flab;
  ot("bgez ");outstr(src);outstr(", .LU2F");outdec(lpos);nl();
  ol("nop");
  ot("dsrl $12, ");outstr(src);outstr(", 1");nl();
  ot("andi $13, ");outstr(src);outstr(", 1");nl();
  ol("or $12, $12, $13");
  ot("dmtc1 $12, ");outstr(dst);nl();
  ot("cvt.d.l ");outstr(dst);outstr(", ");outstr(dst);nl();
  ot("add.d ");outstr(dst);outstr(", ");outstr(dst);outstr(", ");outstr(dst);nl();
  ot("b .LU2F");outdec(lend);nl();
  ol("nop");
  outstr(".LU2F");outdec(lpos);col();nl();
  ot("dmtc1 ");outstr(src);outstr(", ");outstr(dst);nl();
  ot("cvt.d.l ");outstr(dst);outstr(", ");outstr(dst);nl();
  outstr(".LU2F");outdec(lend);col();nl();
}
/* binary ops that consume the 2nd operand (the popped/saved left operand) */
func is2ndop(code:int)
{
  return ((code>=CD_ADD2REGS)&&(code<=CD_UGT))
  ||(code==CD_MUL2REGS)||(code==CD_DIV2REGS)||(code==CD_MOD2REGS)
  ||(code==CD_UDIV2REGS)||(code==CD_UMOD2REGS);
}
/* the i-th regspill save register (i = nesting depth among open register saves).
   Each maps, per backend, to a register clear of RG_A/RG_D and of every op's
   scratch, so a held save survives anything in its call-free span. */
func savereg(i:int)
{
  if(i==0)return RG_B;
  if(i==1)return RG_C;
  return RG_E;
}
func ispureload(code:int)
{
  /* M5: opcodes that load a value into the accumulator (%rax) and read neither
     %rax nor %rdx -- so the value can be commuted past a saved left operand.
     Deliberately excludes CD_LBR* (those dereference %rax). */
  return (code==CD_LDLIT)||(code==CD_LDN)||(code==CD_LDA)||(code==CD_LEA)
  ||(code==CD_LDW)||(code==CD_LDB)||(code==CD_LDLW)||(code==CD_LDLB);
}
/* M5 peephole optimizer: target-neutral rewrites over the CD_* stream, run just
   before lowering, so both backends (and both self-host fixpoints) benefit.
   Eliminated items become CD_IGNORE (lowered to nothing), so indices are
   stable and a single forward pass suffices. */
/* ops that lower to no machine instruction: safe to hop when matching
   adjacent instructions (CD_LOC/CD_PROMSTART emit only debug metadata;
   CD_LOCAL and CD_PARAM are promote-locals markers stripped before lowering) */
func noemit(c:int)
{
  return (c==CD_IGNORE)||(c==CD_LOC)||(c==CD_PROMSTART)
  ||(c==CD_LOCAL)||(c==CD_PARAM);
}
/* the PHYSICAL stack-pointer delta a CD_MODSTK with argument k lowers to on
   the current target: exact on every backend except arm64, whose lowering
   rounds the magnitude up to 16 to keep sp aligned (stackslot 16). Two
   adjacent adjustments may merge only when this mapping is distributive over
   the pair -- summing then rounding is NOT the same as rounding each (the
   naive coalescer broke arm64 self-hosting once before). */
func modstkphys(k:int)
{
  var int:a;
  if(target.stackslot==target.wordsize)return k;
  a=k;if(a<0)a=0-a;
  a=(a+target.stackslot-1)/target.stackslot*target.stackslot;
  if(k<0)return 0-a;
  return a;
}
func peephole(this:*scodegen)
{
  var int:i;var int:n;var int:j;
  n=this->codeptr;
  i=0;
  while(i<n)
  {
    /* A/D: a binary op whose right operand is a single accumulator-only load
       doesn't need the stack. If the left operand (the instruction just before
       the PUSH) is *also* a pure load, retarget it straight into the 2nd
       register (reg=RG_D) and drop the PUSH/POP outright; otherwise keep the
       left operand in the 2nd register with a MOVAD copy.
         <load X> ; PUSH ; <load Y> ; POP  ==>  <load X -> 2nd> ; <load Y>
                   PUSH ; <load Y> ; POP   ==>  MOVAD ; <load Y>            */
    if((i+2<n)&&(this->codes[i].code==CD_PUSH)
    &&ispureload(this->codes[i+1].code)
    &&(this->codes[i+2].code==CD_POP))
    {
      if((i>0)&&ispureload(this->codes[i-1].code))
      {
        this->codes[i-1].reg=RG_D;          /* left operand -> 2nd register */
        this->codes[i].code=CD_IGNORE;      /* drop PUSH */
        this->codes[i+2].code=CD_IGNORE;    /* drop POP */
      }
      else
      {
        this->codes[i].code=CD_MOVAD;
        this->codes[i+2].code=CD_IGNORE;
      }
      i=i+3;
    }
    /* B: code after an unconditional RET/JUMP is unreachable until the next
       label -- drop it (e.g. the function epilogue after a trailing return). */
    else if((this->codes[i].code==CD_RET)||(this->codes[i].code==CD_JUMP))
    {
      j=i+1;
      while((j<n)&&(this->codes[j].code!=CD_LAB))
      {this->codes[j].code=CD_IGNORE;j=j+1;}
      i=j;
    }
    /* C: coalesce adjacent stack-pointer adjustments (nothing that emits code
       may sit between them, so only the NET sp change is observable). The
       physical-delta check keeps arm64's per-op 16-rounding exact; on every
       other target it is always true and cancelling pairs vanish outright. */
    else if(this->codes[i].code==CD_MODSTK)
    {
      j=i+1;
      while((j<n)&&noemit(this->codes[j].code))j=j+1;
      if((j<n)&&(this->codes[j].code==CD_MODSTK)
      &&(modstkphys(this->codes[i].arg)+modstkphys(this->codes[j].arg)
      ==modstkphys(this->codes[i].arg+this->codes[j].arg)))
      {
        this->codes[j].arg=this->codes[i].arg+this->codes[j].arg;
        this->codes[i].code=CD_IGNORE;
        if(this->codes[j].arg==0)this->codes[j].code=CD_IGNORE;
        i=j;                     /* the merged op may chain with the next */
      }
      else i=i+1;
    }
    /* E: store-load forwarding -- a frame store immediately reloaded from the
       same slot still has the value in the accumulator: drop an accumulator
       reload outright; a reload retargeted at the 2nd register (rule A)
       becomes a register copy instead of a memory read.
         STLW off ; LDLW off        ==>  STLW off
         STLW off ; LDLW off -> 2nd ==>  STLW off ; MOVR 2nd <- acc        */
    else if(this->codes[i].code==CD_STLW)
    {
      j=i+1;
      while((j<n)&&noemit(this->codes[j].code))j=j+1;
      if((j<n)&&(this->codes[j].code==CD_LDLW)
      &&(this->codes[j].arg==this->codes[i].arg)
      &&(this->codes[j].promid==this->codes[i].promid))
      {
        if(this->codes[j].reg==RG_A)this->codes[j].code=CD_IGNORE;
        else{this->codes[j].code=CD_MOVR;this->codes[j].arg=RG_A;}
      }
      i=i+1;
    }
    else i=i+1;
  }
}
/* M5 light register allocation (slice 1), as a target-neutral peephole over the
   CD_* stream, run after peephole() so the easy pure-load pairs are already
   gone. A binary op saves its left operand across the (complex) right operand;
   instead of spilling it to the *memory* operand stack (PUSH/POP) we hold it in
   a free register (RG_B, then RG_C) and copy it to RG_D for the operate step:
     PUSH ; <right> ; POP            (memory round-trip)
     mov acc->RG_B ; <right> ; mov RG_B->RG_D     (register, no memory)
   RG_B/RG_C are otherwise unused as IR destinations on every backend, so the
   only thing that can clobber a held save in a call-free span is a *nested*
   save -- which takes the next register (the openreg discipline). A function
   CALL, though, clobbers them (they are caller-saved on arm64/riscv/mips), so a
   span containing a CD_ZCALL reverts to the memory PUSH/POP. PUSH/POP are
   balanced per function, so a simple match-stack pairs them; nesting deeper than
   two register saves (or REGSPILL_MAX) just stays in memory. */
#define REGSPILL_MAX 256
func regspill(this:*scodegen)
{
  var int:i;var int:n;var int:j;var int:r;var int:c;var int:done;
  var int:sp;var int:openreg;var int:bail;
  var [REGSPILL_MAX]int:sidx;   /* PUSH index of each open save            */
  var [REGSPILL_MAX]int:sreg;   /* its register (RG_B/RG_C), or 0-1 = memory */
  n=this->codeptr;
  sp=0;openreg=0;bail=0;
  i=0;
  while(i<n)
  {
    c=this->codes[i].code;
    if((c==CD_ZCALL)||(c==CD_ICALL)) /* clobbers every register-held open save */
    {
      /* CD_ICALL matters twice over: the callee may clobber the caller-saved
         save registers (like any call), and the indirect callee-address PUSH
         has no matching POP -- left register-held it would mispair with a later
         operand POP, and the address slot CD_ICALL reads would never be written
         (an indirect jump through garbage). */
      for(j=0;j<sp;j++)if(sreg[j]>=0)sreg[j]=0-1;
      openreg=0;
    }
    else if(c==CD_PUSH)
    {
      if(bail||(sp>=REGSPILL_MAX))bail=1;  /* too deep -> leave the rest in memory */
      else
      {
        sidx[sp]=i;
        if(openreg<target.nsavereg){sreg[sp]=savereg(openreg);openreg=openreg+1;}
        else sreg[sp]=0-1;       /* no free save reg -> memory */
        sp=sp+1;
      }
    }
    else if(c==CD_POP)
    {
      if((!bail)&&(sp>0))
      {
        sp=sp-1;
        r=sreg[sp];
        if(r>=0)
        {
          openreg=openreg-1;
          /* PUSH -> save the accumulator into the register r */
          this->codes[sidx[sp]].code=CD_MOVR;
          this->codes[sidx[sp]].reg=r;
          this->codes[sidx[sp]].arg=RG_A;
          /* POP: if the backend's op lowerings read their 2nd operand via r2nd
             (directop) and the next live opcode is such a binary op, point it at
             r and drop the POP outright; otherwise copy r into RG_D as before. */
          done=0;
          if(target.directop)
          {
            j=i+1;
            /* skip CD_LOC like CD_IGNORE: a -g line marker between a POP and
               its consumer must not block the retarget (else -g changes code) */
            while((j<n)&&((this->codes[j].code==CD_IGNORE)||(this->codes[j].code==CD_LOC)))j=j+1;
            if((j<n)&&is2ndop(this->codes[j].code))
            {this->codes[j].reg=r;this->codes[i].code=CD_IGNORE;done=1;}
          }
          if(!done)
          {this->codes[i].code=CD_MOVR;this->codes[i].reg=RG_D;this->codes[i].arg=r;}
        }
      }
    }
    i=i+1;
  }
}
/* M5 promote-locals: leaf functions use up to four free caller-saved RG_L
   registers with no save cost. Profitable non-leaf candidates use up to four
   callee-saved RG_N registers (targets may expose fewer of either class). The
   late pass reserves their save area by shifting every negative frame-relative
   reference; CD_STKENTER/LEAVE use the metadata below to allocate/save/restore.
   The front end gives each candidate and its accesses a stable promotion
   identity; address-taken locals stay in memory. Reused frame slots may share
   one register, but their operations remain tied to the correct source local.
   Parameters are candidates too (CD_PARAM, placed after the prologue's
   argument spills): a promoted parameter costs one extra load at entry -- its
   marker becomes that load, slot -> register -- so it must save at least two
   frame accesses to profit. The load reads the already-spilled slot, so leaf
   registers that double as argument registers stay safe: every incoming value
   is in memory before any promotion register is written. */
#define PROMLOC_MAX 512
var prom_nreg:int;
var prom_shift:int;
/* -g: which source-local identities were register-promoted by the LAST
   cg_print, into which register, and by how much surviving negative offsets were
   shifted -- langc's DWARF variable emitter (dumpfndbg) asks after each
   function: a promoted local gets a DW_OP_reg location naming its register
   (debug part 3; the whole live range is in that one register, so no
   location list is needed), a memory local gets its post-shift frame
   offset. */
var prom_idlist:[PROMLOC_MAX]int;
var prom_reglist:[PROMLOC_MAX]int;
var prom_noff:int;
/* DWARF register number holding source-local identity promid, or -1 */
func dbgpromreg(promid:int)
{
  var int:i;
  if(!promid)return 0-1;
  for(i=0;i<prom_noff;i++)
  if(prom_idlist[i]==promid)return dwpromreg(prom_reglist[i]);
  return 0-1;
}
func dbgpromshift()
{
  return prom_shift;
}
/* DWARF number of the frame-base register on the current target */
func dwframe()
{
  if(target.arch==ARCH_X86_64)return 6;   /* rbp */
  if(target.arch==ARCH_ARM64)return 29;   /* x29 */
  if(target.arch==ARCH_RISCV)return 8;    /* s0  */
  if(target.arch==ARCH_MIPS)return 30;    /* fp  */
  return 5;                               /* ebp */
}
func promframeop(c:int)
{
  return (c==CD_LEA)||(c==CD_STLW)||(c==CD_STLB)
  ||(c==CD_LDLW)||(c==CD_LDLB)||(c==CD_LDLBU)
  ||(c==CD_FLDLOC)||(c==CD_FSTLOC)
  ||(c==CD_FLDLOCS)||(c==CD_FSTLOCS)
  ||(c==CD_SARGINT)||(c==CD_SARGFP)
  ||(c==CD_SAVECSR)||(c==CD_RESTCSR)
  ||(c==CD_LDLW64)||(c==CD_STLW64);
}
func promote_locals(this:*scodegen)
{
  var int:i;var int:n;var int:c;var int:o;var int:leaf;
  var int:ncand;var int:nused;var int:r;var int:j;var int:id;
  var int:nreg;var int:rbase;var int:reserve;var int:align;
  var int:nleave;var int:slot;var int:best;var int:score;var int:bestscore;
  var int:k;var int:nspan;
  var [PROMLOC_MAX]int:cand;   /* candidate local offsets (from CD_LOCAL)     */
  var [PROMLOC_MAX]int:cid;    /* unique source-local identity                */
  var [PROMLOC_MAX]int:creg;   /* the register assigned to each, or -1        */
  var [PROMLOC_MAX]int:uses;   /* frame loads/stores avoided by promotion     */
  var [PROMLOC_MAX]int:luse;   /* uses inside a loop body (see spans below)   */
  var [PROMLOC_MAX]int:ctaken; /* this exact source local had its address used */
  var [PROMLOC_MAX]int:cpar;   /* candidate is a parameter (entry load needed) */
  var [PROMLOC_MAX]int:cpos;   /* a parameter's marker index = its load site   */
  var [PROMLOC_MAX]int:spans;  /* loop bodies: label position ...             */
  var [PROMLOC_MAX]int:spane;  /* ... to the backward jump that targets it    */
  var int:nlab;
  var [PROMLOC_MAX]int:labarg; /* labels seen so far, for backward-jump tests */
  var [PROMLOC_MAX]int:labpos;
  n=this->codeptr;prom_nreg=0;prom_shift=0;prom_noff=0;
  leaf=1;ncand=0;nleave=0;nspan=0;nlab=0;
  for(i=0;i<n;i++)             /* pass 1: collect, strip markers, find leaf   */
  {
    c=this->codes[i].code;
    if((c==CD_ZCALL)||(c==CD_ICALL))leaf=0;
    else if(c==CD_STKLEAVE)nleave=nleave+1;
    else if((c==CD_LOCAL)||(c==CD_PARAM))
    {
      if(ncand<PROMLOC_MAX)
      {
        cand[ncand]=this->codes[i].arg;
        cid[ncand]=this->codes[i].promid;
        creg[ncand]=0-1;uses[ncand]=0;luse[ncand]=0;ctaken[ncand]=0;
        cpar[ncand]=0;cpos[ncand]=0;
        if(c==CD_PARAM){cpar[ncand]=1;cpos[ncand]=i;}
        ncand=ncand+1;
      }
      this->codes[i].code=CD_IGNORE;
    }
  }
  if(leaf){nreg=target.nlocalreg;rbase=RG_L0;}
  else{nreg=target.nnonleafreg;rbase=RG_N0;}
  /* On overflow, or where this target has no register in the needed ABI class,
     leave every local in memory. Markers are already safely stripped. */
  if((nreg==0)||(ncand>=PROMLOC_MAX))return;
  if(leaf)
  {
    /* Loop spans, needed only to qualify leaf parameters (below): the front
       end marks real loop-header labels with promid, so switch dispatch and
       other backward control flow cannot masquerade as loops. A jump to an
       already-seen marked label closes the span. Confined to leaf functions,
       which are small, so the scan stays cheap; non-leaf functions never
       promote parameters. */
    var int:haspar;
    haspar=0;
    for(i=0;i<ncand;i++)if(cpar[i])haspar=1;
    if(haspar)
    {
      for(i=0;i<n;i++)
      {
        c=this->codes[i].code;
        if((c==CD_LAB)&&this->codes[i].promid)
        {
          if(nlab<PROMLOC_MAX){labarg[nlab]=this->codes[i].arg;labpos[nlab]=i;nlab=nlab+1;}
        }
        else if((c==CD_JUMP)||(c==CD_TESTJUMP)||(c==CD_TESTNEJUMP)
        ||(c==CD_TESTJUMP64)||(c==CD_TESTNEJUMP64))
        {
          /* only labels recorded so far match: backward by construction */
          for(j=nlab-1;j>=0;j=j-1)
          if(labarg[j]==this->codes[i].arg)
          {
            if(nspan<PROMLOC_MAX){spans[nspan]=labpos[j];spane[nspan]=i;nspan=nspan+1;}
            break;
          }
        }
      }
    }
  }
  for(i=0;i<ncand;i++)         /* inspect only operations for this source local */
  for(j=0;j<n;j++)
  if(this->codes[j].promid==cid[i])
  {
    if(this->codes[j].code==CD_LEA)ctaken[i]=1;
    else if((this->codes[j].code==CD_LDLW)||(this->codes[j].code==CD_STLW))
    {
      uses[i]=uses[i]+1;
      for(k=0;k<nspan;k++)
      if((spans[k]<=j)&&(j<=spane[k])){luse[i]=luse[i]+1;break;}
    }
  }
  nused=0;
  if(leaf)
  {
    /* Leaf promotion has no preservation cost; retain its declaration-order
       assignment so this profitability change cannot perturb that path.
       Locals are assigned first (both passes below): a parameter must never
       displace a loop local from the register file -- a hot loop's locals
       are the historical winners, and a parameter that misses out only
       keeps its frame slot. */
    var int:pass;
    for(pass=0;pass<2;pass++)
    for(i=0;i<ncand;i++)
    {
      if(cpar[i]!=pass)continue;
      o=cand[i];
      if(ctaken[i])continue;
      /* A parameter pays for its entry load every call. Straight-line uses
         repay ~nothing (a frame slot freshly written by the argument spill
         reads back at store-forwarding speed -- measured ~+1% self-compile
         when short branchy leaves promoted on static counts alone), so a
         parameter must have a use inside a loop, where each iteration
         repays the load again. */
      if(cpar[i]&&(luse[i]==0))continue;
      r=0-1;                   /* a reused frame slot keeps its register      */
      for(j=0;j<ncand;j++)if((j!=i)&&(cand[j]==o)&&(creg[j]>=0))r=creg[j];
      if(r>=0){creg[i]=r;continue;}
      if(nused<nreg){creg[i]=rbase+nused;nused=nused+1;}
    }
  }
  else
  {
    /* A non-leaf register costs one save at entry and one restore at every
       surviving return. Pick the hottest profitable offsets, independent of
       declaration order; break-even candidates remain in memory. */
    for(slot=0;slot<nreg;slot++)
    {
      best=0-1;bestscore=0;
      for(i=0;i<ncand;i++)
      {
        if(creg[i]>=0)continue;
        o=cand[i];
        if(ctaken[i])continue;
        /* Parameters stay in memory in non-leaf functions: the compiler's
           own recursive tree-walkers exit early far more often than their
           static use counts suggest, so the entry load plus save/restore
           cost every call what the long path only sometimes repays
           (measured: ~+1% self-compile). Leaf loops keep the win. */
        if(cpar[i])continue;
        /* Disjoint locals that reuse one frame offset can share one saved
           register, so rank the offset by their combined identity-safe uses. */
        score=0;
        for(j=0;j<ncand;j++)
        if((cand[j]==o)&&(!ctaken[j]))score=score+uses[j];
        score=score-1-nleave;
        if(score>bestscore){best=i;bestscore=score;}
      }
      if(best<0)break;
      o=cand[best];r=rbase+nused;
      for(j=0;j<ncand;j++)if((cand[j]==o)&&(!ctaken[j]))creg[j]=r;
      nused=nused+1;
    }
  }
  for(i=0;i<ncand;i++)        /* record every promoted source identity for -g */
  if(creg[i]>=0)
  {
    prom_idlist[prom_noff]=cid[i];
    prom_reglist[prom_noff]=creg[i];
    prom_noff=prom_noff+1;
  }
  for(i=0;i<n;i++)            /* pass 3: rewrite promoted local accesses      */
  {
    c=this->codes[i].code;
    if((c==CD_LDLW)||(c==CD_STLW))
    {
      id=this->codes[i].promid;
      r=0-1;
      for(j=0;j<ncand;j++)if((cid[j]==id)&&(creg[j]>=0))r=creg[j];
      if(r>=0)
      {
        if(c==CD_LDLW){this->codes[i].code=CD_MOVR;this->codes[i].arg=r;}  /* mov R->dst */
        else{this->codes[i].code=CD_MOVR;this->codes[i].reg=r;this->codes[i].arg=RG_A;} /* mov acc->R */
      }
    }
  }
  /* A promoted parameter's marker becomes its entry load, slot -> register.
     This runs after pass 3 so the load itself is not rewritten into a register
     move, and before the shift below so a negative slot offset moves with the
     rest of the frame. Unpromoted markers stay CD_IGNORE. */
  for(i=0;i<ncand;i++)
  if(cpar[i]&&(creg[i]>=0))
  {
    this->codes[cpos[i]].code=CD_LDLW;
    this->codes[cpos[i]].arg=cand[i];
    this->codes[cpos[i]].reg=creg[i];
    this->codes[cpos[i]].promid=0;   /* plain frame load, never re-promoted */
  }
  if(!leaf)
  {
    /* r29/r30 (RG_N0/RG_N1) are callee-saved per the ppc64 ELFv2 ABI, but the
       other targets treat them as promotion-only. On ppc64 we MUST save them in
       every non-leaf function: the caller may hold live values in r29/r30 across
       our call, and our callees may clobber them. On other targets, only save
       the registers we actually promote. */
    var int:nreq;
    if(target.arch==ARCH_PPC64)nreq=target.nnonleafreg;   /* always save r29/r30 */
    else nreq=nused;
    if(nreq)
    {
      /* Keep the ABI's call alignment unchanged. The saved registers occupy the
         negative slots nearest the frame pointer; all prior negative frame slots
         move below them. Positive incoming stack-argument offsets do not move. */
      align=2*target.wordsize;
      reserve=nreq*target.wordsize;
      if(reserve&(align-1))reserve=reserve+align-(reserve&(align-1));
      prom_nreg=nreq;
      prom_shift=0-reserve;
      for(i=0;i<n;i++)
      if(promframeop(this->codes[i].code)&&(this->codes[i].arg<0))
      this->codes[i].arg=this->codes[i].arg+prom_shift;
    }
  }
}
func cg_print(*scodegen this)
{
  var int:i;
  peephole(this);
  regspill(this);
  promote_locals(this);
  for(i=0;i<this->codeptr;i++)
  cd_write(this->codes+i);
}
func cg_transfer(*scodegen this,*scodegen dest)
{
  /*fprintf(stderr,"transfer(),dest=%d\n",dest);*/
  var int:i;
  for(i=0;i<this->codeptr;++i)
  cg_insert(dest,this->codes+i);
  /*fprintf(stderr,"!transfer()\n");*/
}
func cg_insert(*scodegen this,*scode s)
{
  /*fprintf(stderr,"insert()\n");*/
  var *scode:d;
  d=cg_getitem(this);
  d->code=s->code;
  d->arg=s->arg;
  d->reg=s->reg;
  d->promid=s->promid;
  if(s->str)
  d->str=strdyn(s->str);
  else
  d->str=0;
  /*fprintf(stderr,"!insert()\n");*/
}
/* -g CFI (M6 debug part 2): unwind annotations for the DWARF .debug_frame
   table (selected over .eh_frame by `.cfi_sections .debug_frame` in header(),
   keeping compiler-generated unwind data out of loaded segments; linker
   metadata such as the GNU build ID may still differ). The frame model is the
   same on every target -- CFA = frame register + 16 (8 on i386) after the
   prologue -- and each backend emits the directives between its own
   prologue/epilogue instructions. Mid-function epilogues are bracketed by
   remember_state (in CD_STKLEAVE) and restore_state (after CD_RET's return
   instruction), because the CFI table is address-ordered: without the bracket,
   the epilogue's sp-based CFA rule would leak onto the code that follows a
   mid-function `return`. All of it is gated on -g, like CD_LOC. */
var extern g_debug:int;
func cfi(s:*char)
{
  if(!g_debug)return 0;
  ot(".cfi_");outstr(s);nl();
  return 0;
}
func cfi1(s:*char,a:int)
{
  if(!g_debug)return 0;
  ot(".cfi_");outstr(s);outstr(" ");outdec(a);nl();
  return 0;
}
func cfi2(s:*char,a:int,b:int)
{
  if(!g_debug)return 0;
  ot(".cfi_");outstr(s);outstr(" ");outdec(a);outstr(", ");outdec(b);nl();
  return 0;
}
/* DWARF register number of promotion register r (an RG_L/RG_N index), or -1
   if this target has none there. Non-leaf saves (RG_N0+i): r14/r15, x19..x22,
   s1..s4, $16..$19; riscv is non-contiguous (s1 = x9, s2..s4 = x18..x20).
   Leaf registers (RG_L0+i): r10/r11/r8/r9, x11..x14, t4/t5/t6/a7 (x29..x31,
   x17), $8..$11. All are below 32, so a variable DIE can use the one-byte
   DW_OP_reg0+n form. */
func dwpromreg(r:int)
{
  var int:i;
  if(r>=RG_N0)
  {
    i=r-RG_N0;
    if(target.arch==ARCH_X86_64)return 14+i;
    if(target.arch==ARCH_ARM64)return 19+i;
    if(target.arch==ARCH_RISCV){if(i)return 17+i;return 9;}
    if(target.arch==ARCH_MIPS)return 16+i;
    if(target.arch==ARCH_PPC64)return 29+i;   /* r29/r30 */
    return 0-1;
  }
  if(r>=RG_L0)
  {
    i=r-RG_L0;
    if(target.arch==ARCH_X86_64){if(i==0)return 10;if(i==1)return 11;if(i==2)return 8;return 9;}
    if(target.arch==ARCH_ARM64)return 11+i;
    if(target.arch==ARCH_RISCV){if(i==3)return 17;return 29+i;}
    if(target.arch==ARCH_MIPS)return 8+i;
    if(target.arch==ARCH_PPC64)return 5+i;   /* r5..r7: leaf promotion regs */
  }
  return 0-1;
}
func dwfnsave(i:int)
{
  return dwpromreg(RG_N0+i);
}
/* -g line info (M6): CD_LOC lowers to GNU-as `.file N "name"` / `.loc N line`
   directives, which make the assembler build the DWARF .debug_line table --
   the same syntax on all five targets, so it is handled here before the
   per-arch dispatch. The file table maps each distinct file name to its DWARF
   file number for the whole translation unit (numbers are per-object-file);
   `.file` is emitted lazily the first time a file is referenced, which
   satisfies gas's requirement that it precede the first `.loc` using it. */
#define LOCFGROW 32
var locfname:**char;
var nlocf:int;
var locfmax:int;
func outgasstr(s:*char)
{
  var int:c;
  while(*s)
  {
    c=*s++;
    if(c<0)c=c+256;
    if((c>=32)&&(c<=126))
    {
      if((c==92)||(c=='"'))outbyte(92);
      outbyte(c);
    }
    else
    {
      /* Fixed-width octal cannot terminate the quoted GAS directive or absorb
         a following digit. It also preserves arbitrary non-ASCII path bytes. */
      outbyte(92);
      outbyte('0'+((c>>6)&3));
      outbyte('0'+((c>>3)&7));
      outbyte('0'+(c&7));
    }
  }
}
func cdloc(this:*scode)
{
  var int:i;
  if(!this->str)return 0;
  for(i=0;i<nlocf;i=i+1)if(strid(locfname[i],this->str))break;
  if(i>=nlocf)
  {
    if(nlocf>=locfmax)
    {
      locfmax=locfmax+LOCFGROW;
      chkmem(locfname=realloc(locfname,locfmax*sizeof(*char)));
    }
    i=nlocf++;
    locfname[i]=strdyn(this->str);
    ot(".file ");outdec(i+1);outstr(" \"");outgasstr(this->str);outstr("\"");nl();
  }
  ot(".loc ");outdec(i+1);outstr(" ");outdec(this->arg);nl();
  return 0;
}
/* cd_write lowers one IR opcode to assembly. It dispatches to the per-target
   backend selected by target.arch (M2 Phase 2a). UPLNC has no function
   pointers, so this is an arch-id switch rather than a vtable. */
func cd_write(*scode:this)
{
  if(this->code==CD_LOC){cdloc(this);return;}
  if(this->code==CD_PROMSTART)
  {
    outstr(".LPS");outdec(this->arg);col();nl();
    return;
  }
  if(target.arch==ARCH_X86_64)cd_write_x86_64(this);
  else if(target.arch==ARCH_ARM64)cd_write_arm64(this);
  else if(target.arch==ARCH_RISCV)cd_write_riscv(this);
  else if(target.arch==ARCH_MIPS)cd_write_mips(this);
  else if(target.arch==ARCH_PPC64)cd_write_ppc64(this);
  else cd_write_i386(this);
}
/* System V AMD64 integer/pointer argument registers, in order. */
func sysvargreg(i:int)
{
  if(i==0)return "%rdi";
  else if(i==1)return "%rsi";
  else if(i==2)return "%rdx";
  else if(i==3)return "%rcx";
  else if(i==4)return "%r8";
  else if(i==5)return "%r9";
  error("x86_64: more than 6 register arguments not supported");
  return "%rax";
}
func xmmreg(i:int)   /* M4: System V floating-point argument registers */
{
  if(i==0)return "%xmm0";
  else if(i==1)return "%xmm1";
  else if(i==2)return "%xmm2";
  else if(i==3)return "%xmm3";
  else if(i==4)return "%xmm4";
  else if(i==5)return "%xmm5";
  else if(i==6)return "%xmm6";
  else if(i==7)return "%xmm7";
  error("x86_64: more than 8 floating-point arguments not supported");
  return "%xmm0";
}
/* x86_64 (System V) instruction lowering. Mirrors cd_write_i386 with 64-bit
   registers and `q` suffixes; UPLNC's word is 8 bytes here (int==pointer).
   Calls follow the SysV ABI (register args, 16-byte alignment) -- see
   CD_ZCALL / CD_MARSHAL / CD_SPILLARGS and the caller code in langc.e. */
func cd_write_x86_64(*scode:this)
{
  if(this->code==CD_ZCALL)
  {
    /* System V AMD64: args are already in %rdi../%xmm.. (via CD_MARSHAL etc.)
       and %rsp is 16-byte aligned. %al = number of vector (xmm) registers used,
       required for variadic callees like printf (this->arg). */
    ot("movb $");
    outdec(this->arg);
    outstr(", %al");
    nl();
    ot("call ");
    outname(this->str);
    nl();
    /* getchar/fgetc return a 32-bit int in %eax with the upper half of %rax
       undefined, and the compiler compares that result (EOF / char value), so
       sign-extend %eax->%rax. Do NOT extend other calls: pointer/long returns
       (strcat/strcpy return a possibly-high stack address, calloc/fopen a heap
       pointer, UPLNC functions set the full %rax) would be corrupted. */
    if(this->str)
    if(strid(this->str,"getchar")||strid(this->str,"fgetc")||strid(this->str,"getc"))
    ol("cltq");
  }
  else if(this->code==CD_ICALL)
  {
    /* the callee address was pushed below the args; %r11 is caller-saved, not
       an arg register, and untouched by CD_MARSHAL. %al=0: no xmm args. */
    ot("movq ");outdec(this->arg);outstr("(%rsp), %r11");nl();
    ol("movb $0, %al");
    ol("call *%r11");
  }
  else if(this->code==CD_SPILLARGS)
  {
    /* callee prologue: spill the incoming arg registers to their param slots
       (-8(%rbp), -16(%rbp), ...), so params resolve as ordinary stack slots. */
    var int:i;
    for(i=0;i<this->arg;i++)
    {
      ot("movq ");
      outstr(sysvargreg(i));
      outstr(", ");
      outdec(prom_shift-(i+1)*target.wordsize);
      outstr("(%rbp)");
      nl();
    }
  }
  else if(this->code==CD_MARSHAL)
  {
    /* caller: load the pushed args (arg1 at (%rsp), arg2 at wordsize(%rsp), ...)
       into the SysV argument registers. */
    var int:i;
    for(i=0;i<this->arg;i++)
    {
      ot("movq ");
      outdec(i*target.wordsize);
      outstr("(%rsp), ");
      outstr(sysvargreg(i));
      nl();
    }
  }
  else if(this->code==CD_LAB)
  {
    printlab(this->arg);
    col();
    nl();
  }
  else if(this->code==CD_JUMP)
  {
    ot("jmp ");
    printlab(this->arg);
    nl();
  }
  else if(this->code==CD_TESTJUMP)
  {
    ol("testq %rax, %rax");
    ot("je");
    tab();
    printlab(this->arg);
    nl();
  }
  else if(this->code==CD_TESTNEJUMP)
  {
    ol("testq %rax, %rax");
    ot("jne");
    tab();
    printlab(this->arg);
    nl();
  }
  else if(this->code==CD_NEG)
  {
    ol("negq %rax");
  }
  else if(this->code==CD_LNOT)
  {
    ol("testq %rax,%rax");
    ol("sete %al");
    ol("movzbq %al, %rax");
  }
  else if(this->code==CD_BYTECONV)
  {
    if(this->arg)ol("movsbq %al, %rax");
    else ol("movzbq %al, %rax");
  }
  else if(this->code==CD_BNOT)
  {
    ol("notq %rax");
  }
  else if(this->code==CD_EQ)x86cmp(this,"cmpq","%rax","e","movzbq");
  else if(this->code==CD_NEQ)x86cmp(this,"cmpq","%rax","ne","movzbq");
  else if(this->code==CD_ZGE)x86cmp(this,"cmpq","%rax","ge","movzbq");
  else if(this->code==CD_UGE)x86cmp(this,"cmpq","%rax","ae","movzbq");
  else if(this->code==CD_ZLE)x86cmp(this,"cmpq","%rax","le","movzbq");
  else if(this->code==CD_ULE)x86cmp(this,"cmpq","%rax","be","movzbq");
  else if(this->code==CD_ZLT)x86cmp(this,"cmpq","%rax","l","movzbq");
  else if(this->code==CD_ULT)x86cmp(this,"cmpq","%rax","b","movzbq");
  else if(this->code==CD_ZGT)x86cmp(this,"cmpq","%rax","g","movzbq");
  else if(this->code==CD_UGT)x86cmp(this,"cmpq","%rax","a","movzbq");
  else if(this->code==CD_BOR2REGS)movins("orq ",r2nd(this),"%rax");
  else if(this->code==CD_BXOR2REGS)movins("xorq ",r2nd(this),"%rax");
  else if(this->code==CD_BAND2REGS)movins("andq ",r2nd(this),"%rax");
  else if(this->code==CD_ADD2REGS)movins("addq ",r2nd(this),"%rax");
  else if(this->code==CD_SUB2REGS)              /* left-right; r2nd holds left */
  {movins("subq ","%rax",r2nd(this));movins("movq ",r2nd(this),"%rax");}
  else if(this->code==CD_MUL2REGS){ot("imulq ");outstr(r2nd(this));nl();}
  else if(this->code==CD_DIV2REGS)              /* left/right; %rcx=divisor, %rdx scratch */
  {movins("xchgq ","%rax",r2nd(this));movins("movq ",r2nd(this),"%rcx");
    ol("cqto");ol("idivq %rcx");}
  else if(this->code==CD_MOD2REGS)              /* left%right; remainder ends in %rdx */
  {movins("xchgq ","%rax",r2nd(this));movins("movq ",r2nd(this),"%rcx");
    ol("cqto");ol("idivq %rcx");ol("movq %rdx, %rax");}
  else if(this->code==CD_UDIV2REGS)             /* unsigned left/right */
  {movins("xchgq ","%rax",r2nd(this));movins("movq ",r2nd(this),"%rcx");
    ol("xorq %rdx, %rdx");ol("divq %rcx");}
  else if(this->code==CD_UMOD2REGS)             /* unsigned left%right */
  {movins("xchgq ","%rax",r2nd(this));movins("movq ",r2nd(this),"%rcx");
    ol("xorq %rdx, %rdx");ol("divq %rcx");ol("movq %rdx, %rax");}
  else if(this->code==CD_STKENTER)
  {
    var int:i;
    ol("pushq %rbp");
    cfi1("def_cfa_offset",16);
    cfi2("offset",6,-16);
    ol("movq %rsp, %rbp");
    cfi1("def_cfa_register",6);
    if(prom_shift)
    {ot("subq $");outdec(0-prom_shift);outstr(", %rsp");nl();}
    for(i=0;i<prom_nreg;i++)
    {
      ot("movq ");outstr(regnames[RG_N0+i]);outstr(", ");
      outdec(prom_shift+i*target.wordsize);outstr("(%rbp)");nl();
      cfi2("offset",dwfnsave(i),prom_shift+i*target.wordsize-16);
    }
  }
  else if(this->code==CD_STKLEAVE)
  {
    var int:i;
    cfi("remember_state");
    for(i=0;i<prom_nreg;i++)
    {
      ot("movq ");outdec(prom_shift+i*target.wordsize);outstr("(%rbp), ");
      outstr(regnames[RG_N0+i]);nl();
    }
    ol("movq %rbp, %rsp");
    ol("popq %rbp");
    cfi2("def_cfa",7,8);
    cfi1("restore",6);
  }
  else if(this->code==CD_SAVECSR)
  {
    ot("movq %rbx, ");outdec(this->arg);outstr("(%rbp)");nl();
    ot("movq %r12, ");outdec(this->arg+8);outstr("(%rbp)");nl();
    ot("movq %r13, ");outdec(this->arg+16);outstr("(%rbp)");nl();
    cfi2("offset",3,this->arg-16);
    cfi2("offset",12,this->arg+8-16);
    cfi2("offset",13,this->arg+16-16);
  }
  else if(this->code==CD_RESTCSR)
  {
    ot("movq ");outdec(this->arg);outstr("(%rbp), %rbx");nl();
    ot("movq ");outdec(this->arg+8);outstr("(%rbp), %r12");nl();
    ot("movq ");outdec(this->arg+16);outstr("(%rbp), %r13");nl();
  }
  else if(this->code==CD_INCREG)
  {
    if(this->arg>0)
    {
      if(this->arg<3)
      while(this->arg--)
      ol("incq %rax");
      else
      {
        ot("addq $");
        outdec(this->arg);
        outstr(", %rax");
        nl();
      }
    }
  }
  else if(this->code==CD_DECREG)
  {
    if(this->arg>0)
    {
      if(this->arg<3)
      while(this->arg--)
      ol("decq %rax");
      else
      {
        ot("subq $");
        outdec(this->arg);
        outstr(", %rax");
        nl();
      }
    }
  }
  else if(this->code==CD_MODSTK)
  {
    if(this->arg>0)
    {
      ot("addq $");
      outdec(this->arg);
      outasm(", %rsp");
      nl();
    }
    else if(this->arg<0)
    {
      ot("subq $");
      outdec(-this->arg);
      outasm(", %rsp");
      nl();
    }
  }
  else if(this->code==CD_SHL)            /* count in %cl, value (left) = r2nd */
  {ol("movq %rax, %rcx");movins("movq ",r2nd(this),"%rax");ol("salq %cl, %rax");}
  else if(this->code==CD_ASR)
  {ol("movq %rax, %rcx");movins("movq ",r2nd(this),"%rax");ol("sarq %cl, %rax");}
  else if(this->code==CD_SHR)
  {ol("movq %rax, %rcx");movins("movq ",r2nd(this),"%rax");ol("shrq %cl, %rax");}
  else if(this->code==CD_MULREG)
  {
    xmulreg_x86_64(this->arg,this->reg[regnames]);
  }
  else if(this->code==CD_DIVCONST)
  {
    xdivc_x86_64(this->arg);
  }
  else if(this->code==CD_PUSH)
  {
    ol("pushq %rax");
  }
  else if(this->code==CD_POP)
  {
    ol("popq %rdx");
  }
  else if(this->code==CD_MOVAD)
  ol("movq %rax, %rdx");
  else if(this->code==CD_MOVR)   /* AT&T: src, dst */
  movins("movq ",regnames[this->arg],regnames[this->reg]);
  else if(this->code==CD_RET)
  {
    ol("ret");
    cfi("restore_state");
  }
  else if(this->code==CD_LDLIT)
  {
    ot("movq $");
    printlab(stlab);
    outstr("+");
    outdec(this->arg);
    outstr(", ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_LDN)
  {
    if(this->arg==0)
    {ot("xorq ");outstr(regnames[this->reg]);outstr(", ");outstr(regnames[this->reg]);nl();}
    else
    {
      ot("movq $");
      outdec(this->arg);
      outstr(", ");outstr(regnames[this->reg]);
      nl();
    }
  }
  else if(this->code==CD_LDNW)   /* wide literal: the assembler computes the value */
  {ot("movabsq $");outstr(this->str);outstr(", ");outstr(regnames[this->reg]);nl();}
  else if(this->code==CD_LDA)
  {
    ot("movq $");
    outname(this->str);
    if(this->arg)
    {outasm("+");outdec(this->arg);}
    outasm(", ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_LEA)
  {
    ot("leaq ");
    outdec(this->arg);
    outasm("(%rbp), ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_STOW)
  {
    ot("movq %rax, ");
    outname(this->str);
    if(this->arg)
    {outstr("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_STOB)
  {
    ot("movb %al, ");
    outname(this->str);
    if(this->arg)
    {outstr("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_STOB2)
  {
    ot("movb %al, ");
    outdec(this->arg);
    outstr("(%rdx)");nl();
  }
  else if(this->code==CD_STOW2)
  {
    ot("movq %rax, ");
    outdec(this->arg);
    outstr("(%rdx)");nl();
  }
  else if(this->code==CD_STLW)
  {
    ot("movq %rax, ");
    outdec(this->arg);outasm("(%rbp)");nl();
  }
  else if(this->code==CD_STLB)
  {
    ot("movb %al, ");
    outdec(this->arg);outasm("(%rbp)");nl();
  }
  else if(this->code==CD_LBRB)
  {
    ot("movsbq ");
    outdec(this->arg);
    outstr("(%rax), %rax");nl();
  }
  else if(this->code==CD_LBRBU)
  {
    ot("movzbq ");
    outdec(this->arg);
    outstr("(%rax), %rax");nl();
  }
  else if(this->code==CD_LBRW)
  {
    ot("movq ");
    outdec(this->arg);
    outstr("(%rax), %rax");nl();
  }
  else if(this->code==CD_LBRA)
  {
    ot("leaq ");
    outdec(this->arg);
    outstr("(%rax), %rax");nl();
  }
  else if(this->code==CD_LDW)
  {
    ot("movq ");
    outname(this->str);
    if(this->arg)
    {
      outasm("+");
      outdec(this->arg);
    }
    outasm(", ");outstr(regnames[this->reg]);nl();
  }
  else if(this->code==CD_LDB)
  {
    ot("movsbq ");
    outname(this->str);
    if(this->arg)
    {
      outasm("+");
      outdec(this->arg);
    }
    outasm(", ");outstr(regnames[this->reg]);nl();
  }
  else if(this->code==CD_LDLW)
  {
    ot("movq ");
    outdec(this->arg);
    outasm("(%rbp), ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_LDLB)
  {
    ot("movsbq ");
    outdec(this->arg);
    outasm("(%rbp), ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_LDBU)   /* unsigned char: zero-extend */
  {
    ot("movzbq ");
    outname(this->str);
    if(this->arg)
    {
      outasm("+");
      outdec(this->arg);
    }
    outasm(", %rax");nl();
  }
  else if(this->code==CD_LDLBU)
  {
    ot("movzbq ");
    outdec(this->arg);
    outasm("(%rbp), %rax");
    nl();
  }
  else if(this->code==CD_FLDLIT)
  {
    /* load a double literal from .rodata into the FP accumulator %xmm0 */
    ot("movsd ");
    outstr(".LF");
    outdec(this->arg);
    outstr("(%rip), %xmm0");
    nl();
  }
  else if(this->code==CD_F2I)
  {
    ol("cvttsd2si %xmm0, %rax");
  }
  else if(this->code==CD_FLDLOC)
  {
    ot("movsd ");outdec(this->arg);outstr("(%rbp), %xmm0");nl();
  }
  else if(this->code==CD_FLDGLB)
  {
    ot("movsd ");outname(this->str);
    if(this->arg){outasm("+");outdec(this->arg);}
    outstr(", %xmm0");nl();
  }
  else if(this->code==CD_FSTLOC)
  {
    ot("movsd %xmm0, ");outdec(this->arg);outstr("(%rbp)");nl();
  }
  else if(this->code==CD_FSTGLB)
  {
    ot("movsd %xmm0, ");outname(this->str);
    if(this->arg){outasm("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_FLDLOCS)
  {
    /* load a 4-byte float and widen it into the (double) FP accumulator */
    ot("cvtss2sd ");outdec(this->arg);outstr("(%rbp), %xmm0");nl();
  }
  else if(this->code==CD_FLDGLBS)
  {
    ot("cvtss2sd ");outname(this->str);
    if(this->arg){outasm("+");outdec(this->arg);}
    outstr(", %xmm0");nl();
  }
  else if(this->code==CD_FSTLOCS)
  {
    /* narrow the double accumulator to single in %xmm1 (preserving %xmm0) and
       store its 4 bytes */
    ol("cvtsd2ss %xmm0, %xmm1");
    ot("movss %xmm1, ");outdec(this->arg);outstr("(%rbp)");nl();
  }
  else if(this->code==CD_FSTGLBS)
  {
    ol("cvtsd2ss %xmm0, %xmm1");
    ot("movss %xmm1, ");outname(this->str);
    if(this->arg){outasm("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_FLBR)
  {
    /* load a double from the address in %rax (deref / array element) */
    ot("movsd ");outdec(this->arg);outstr("(%rax), %xmm0");nl();
  }
  else if(this->code==CD_FLBRS)
  {
    /* load a 4-byte float from %rax and widen it to a double */
    ot("cvtss2sd ");outdec(this->arg);outstr("(%rax), %xmm0");nl();
  }
  else if(this->code==CD_FSTBR2)
  {
    /* store the double accumulator to the popped address in %rdx */
    ot("movsd %xmm0, ");outdec(this->arg);outstr("(%rdx)");nl();
  }
  else if(this->code==CD_FSTBR2S)
  {
    ol("cvtsd2ss %xmm0, %xmm1");
    ot("movss %xmm1, ");outdec(this->arg);outstr("(%rdx)");nl();
  }
  else if(this->code==CD_FPUSH)
  {
    ol("subq $8, %rsp");
    ol("movsd %xmm0, (%rsp)");
  }
  else if(this->code==CD_FPOP)
  {
    ol("movsd (%rsp), %xmm1");
    ol("addq $8, %rsp");
  }
  else if(this->code==CD_FADD)
  ol("addsd %xmm1, %xmm0");
  else if(this->code==CD_FMUL)
  ol("mulsd %xmm1, %xmm0");
  else if(this->code==CD_FSUB)
  {
    ol("subsd %xmm0, %xmm1");
    ol("movsd %xmm1, %xmm0");
  }
  else if(this->code==CD_FDIV)
  {
    ol("divsd %xmm0, %xmm1");
    ol("movsd %xmm1, %xmm0");
  }
  else if(this->code==CD_I2F)
  ol("cvtsi2sd %rax, %xmm0");
  else if(this->code==CD_I2F1)
  ol("cvtsi2sd %rdx, %xmm1");
  else if(this->code==CD_U2F)
  x64u2f("%rax","%xmm0");
  else if(this->code==CD_U2F1)
  x64u2f("%rdx","%xmm1");
  else if(this->code==CD_FCMP)
  {
    ol("ucomisd %xmm0, %xmm1");   /* flags for left(%xmm1) vs right(%xmm0) */
    if(this->arg==FCMP_NE){ol("setne %al");ol("setp %cl");ol("orb %cl, %al");}
    else
    {
      if(this->arg==FCMP_EQ)ol("sete %al");
      else if(this->arg==FCMP_GT)ol("seta %al");
      else if(this->arg==FCMP_LT)ol("setb %al");
      else if(this->arg==FCMP_GE)ol("setae %al");
      else ol("setbe %al");
      ol("setnp %cl");
      ol("andb %cl, %al");
    }
    ol("movzbq %al, %rax");
  }
  else if(this->code==CD_FBOOL)
  {
    ol("xorpd %xmm1, %xmm1");
    ol("ucomisd %xmm1, %xmm0");   /* right(%xmm0) vs 0.0 */
    ol("setne %al");
    ol("setp %cl");
    ol("orb %cl, %al");
    ol("movzbq %al, %rax");
  }
  else if(this->code==CD_FNEG)
  {
    ol("pxor %xmm1, %xmm1");
    ol("subsd %xmm0, %xmm1");     /* xmm1 = 0 - xmm0 */
    ol("movsd %xmm1, %xmm0");
  }
  else if(this->code==CD_FINC)
  {ol("pushq %rax");ol("movq $1, %rax");ol("cvtsi2sd %rax, %xmm1");ol("popq %rax");ol("addsd %xmm1, %xmm0");}
  else if(this->code==CD_FDEC)
  {ol("pushq %rax");ol("movq $1, %rax");ol("cvtsi2sd %rax, %xmm1");ol("popq %rax");ol("subsd %xmm1, %xmm0");}
  else if(this->code==CD_MARGINT)
  {
    ot("movq ");outdec(this->arg);outstr("(%rsp), ");
    outstr(sysvargreg(this->reg));nl();
  }
  else if(this->code==CD_MARGFP)
  {
    ot("movsd ");outdec(this->arg);outstr("(%rsp), ");
    outstr(xmmreg(this->reg));nl();
  }
  else if(this->code==CD_SARGINT)
  {
    ot("movq ");outstr(sysvargreg(this->reg));outstr(", ");
    outdec(this->arg);outstr("(%rbp)");nl();
  }
  else if(this->code==CD_SARGFP)
  {
    ot("movsd ");outstr(xmmreg(this->reg));outstr(", ");
    outdec(this->arg);outstr("(%rbp)");nl();
  }
  else if(this->code==CD_IGNORE)
  ;
  else
  {
    fprintf(stderr,"%d ",this->code);
    error("unknown opcode (x86_64)");
  }
}
func xdivc_x86_64(k:int)
{
  var int:l;
  if(k==1)return ;
  if(!k){
    error("division by zero");
    return ;
  }
  l=1;
  while(l<15)if(k==(1<<l)){
    ot("sarq $");
    outdec(l);
    outstr(", %rax");
    nl();
    return ;
  }
  else
  l++;
  ol("cqto");
  ot("movq $");outdec(k);outstr(", %rcx");nl();
  ol("idivq %rcx");
}
func xmulreg_x86_64(k:int,s:*char)
{
  var int:l;
  if(k==1)return ;
  else
  if(k==0){
    ot("xorq ");
    outstr(s);
    outstr(", ");
    outstr(s);
    nl();
  }
  else
  {
    l=1;
    while(l<15)if(k==(1<<l)){
      ot("salq $");
      outdec(l);
      outstr(", ");
      outstr(s);
      nl();
      return ;
    }
    else
    l++;
  }
  ot("imulq $");
  outdec(k);
  outstr(", ");
  outstr(s);
  nl();
}
/* ===================== AArch64 (ARM64) backend (M3) =======================
   x0 = accumulator (RG_A), x1 = 2nd operand (RG_D), x9/x10 = scratch, x29 =
   frame pointer, x30 = link register, sp = stack (must stay 16-byte aligned).
   Load/store architecture: arithmetic is register-register; memory needs an
   address. Calls follow AAPCS64 (args x0..x5 here, return x0, `bl`/`ret`).
   Integer/pointer only for now -- the FP opcodes error cleanly. */
func loadimm_arm64(reg:*char,val:int)
{
  /* Load a 32-bit-representable immediate: low 16 bits (movz), bits 16-31
     (movk), then sign-extend a negative value to 64 bits. We deliberately
     avoid >>32/>>48 because the bootstrap stage-0 (uplnc2c -> C) uses 32-bit
     `int`, where those shifts are masked to 0; integer literals in this
     codebase all fit in 32 bits, so this is sufficient and stage-independent. */
  ot("movz ");outstr(reg);outstr(", #");outdec(val&65535);nl();
  if((val>>16)&65535)
  {ot("movk ");outstr(reg);outstr(", #");outdec((val>>16)&65535);outstr(", lsl #16");nl();}
  if(val<0)
  {ot("sxtw ");outstr(reg);outstr(", w");outstr(reg+1);nl();}  /* w<n> of x<n> */
}
func addimm_arm64(dst:*char,src:*char,val:int)
{
  /* dst = src + val (val may be negative); 12-bit immediate, scratch for big */
  var int:a;
  a=val;if(a<0)a=-a;
  if(a<4096)
  {
    if(val<0)ot("sub ");else ot("add ");
    outstr(dst);outstr(", ");outstr(src);outstr(", #");outdec(a);nl();
  }
  else
  {
    loadimm_arm64("x9",a);
    if(val<0)ot("sub ");else ot("add ");
    outstr(dst);outstr(", ");outstr(src);outstr(", x9");nl();
  }
}
func gaddr_arm64(reg:*char,name:*char,off:int)
{
  /* reg = &name[+off], non-PIC (adrp/add :lo12:, fixed at static link) */
  ot("adrp ");outstr(reg);outstr(", ");outname(name);
  if(off){outstr("+");outdec(off);}
  nl();
  ot("add ");outstr(reg);outstr(", ");outstr(reg);outstr(", :lo12:");outname(name);
  if(off){outstr("+");outdec(off);}
  nl();
}
func litaddr_arm64(reg:*char,off:int)
{
  /* reg = &.L<stlab>[+off] (string-literal pool base) */
  ot("adrp ");outstr(reg);outstr(", ");printlab(stlab);
  if(off){outstr("+");outdec(off);}
  nl();
  ot("add ");outstr(reg);outstr(", ");outstr(reg);outstr(", :lo12:");printlab(stlab);
  if(off){outstr("+");outdec(off);}
  nl();
}
func framemem_arm64(op:*char,reg:*char,off:int)
{
  /* op reg, [x29+off]; compute the address in x9 when off is out of range */
  if((off<=255)&&(off>=-256))
  {ot(op);outstr(" ");outstr(reg);outstr(", [x29, #");outdec(off);outstr("]");nl();}
  else
  {addimm_arm64("x9","x29",off);ot(op);outstr(" ");outstr(reg);outstr(", [x9]");nl();}
}
func ptrmem_arm64(op:*char,reg:*char,base:*char,off:int)
{
  /* op reg, [base+off]; fold large off into the base via x9 */
  if((off<=255)&&(off>=-256))
  {ot(op);outstr(" ");outstr(reg);outstr(", [");outstr(base);outstr(", #");outdec(off);outstr("]");nl();}
  else
  {addimm_arm64("x9",base,off);ot(op);outstr(" ");outstr(reg);outstr(", [x9]");nl();}
}
func armcmpset(this:*scode,cond:*char)
{
  ot("cmp ");outstr(r2nd(this));outstr(", x0");nl();   /* left - right (x0=right) */
  ot("cset x0, ");outstr(cond);nl();
}
func spadjust_arm64(a:int,isadd:int)
{
  if(a<4096)
  {
    if(isadd)ot("add sp, sp, #");else ot("sub sp, sp, #");
    outdec(a);nl();
  }
  else
  {
    loadimm_arm64("x9",a);
    if(isadd)ol("add sp, sp, x9");else ol("sub sp, sp, x9");
  }
}
func argreg_arm64(i:int)
{
  if(i==0)return "x0";
  else if(i==1)return "x1";
  else if(i==2)return "x2";
  else if(i==3)return "x3";
  else if(i==4)return "x4";
  else if(i==5)return "x5";
  error("arm64: more than 6 register arguments not supported");
  return "x0";
}
func fpargreg_arm64(i:int)   /* AAPCS64 floating-point arg/return registers */
{
  if(i==0)return "d0";
  else if(i==1)return "d1";
  else if(i==2)return "d2";
  else if(i==3)return "d3";
  else if(i==4)return "d4";
  else if(i==5)return "d5";
  else if(i==6)return "d6";
  else if(i==7)return "d7";
  error("arm64: more than 8 floating-point arguments not supported");
  return "d0";
}
func xmulreg_arm64(k:int,s:*char)
{
  var int:l;
  if(k==1)return ;
  if(k==0){ot("mov ");outstr(s);outstr(", #0");nl();return ;}
  l=1;
  while(l<31)if(k==(1<<l))
  {ot("lsl ");outstr(s);outstr(", ");outstr(s);outstr(", #");outdec(l);nl();return ;}
  else l++;
  loadimm_arm64("x9",k);
  ot("mul ");outstr(s);outstr(", ");outstr(s);outstr(", x9");nl();
}
func xdivconst_arm64(k:int)
{
  var int:l;
  if(k==1)return ;
  if(!k){error("division by zero");return ;}
  l=1;
  while(l<31)if(k==(1<<l))
  {ot("asr x0, x0, #");outdec(l);nl();return ;}
  else l++;
  loadimm_arm64("x9",k);
  ol("sdiv x0, x0, x9");
}
func cd_write_arm64(*scode:this)
{
  if(this->code==CD_ZCALL)
  {
    ot("bl ");outname(this->str);nl();
    /* sign-extend a 32-bit int return (getchar/fgetc) -- the compiler compares
       it; other returns set the full x0 (see the x86_64 cltq note). */
    if(this->str)
    if(strid(this->str,"getchar")||strid(this->str,"fgetc")||strid(this->str,"getc"))
    ol("sxtw x0, w0");
  }
  else if(this->code==CD_ICALL)
  {
    ot("ldr x9, [sp, #");outdec(this->arg);outstr("]");nl();
    ol("blr x9");
  }
  else if(this->code==CD_SPILLARGS)
  {
    var int:i;
    for(i=0;i<this->arg;i++)
    framemem_arm64("str",argreg_arm64(i),prom_shift-(i+1)*target.wordsize);
  }
  else if(this->code==CD_MARSHAL)
  {
    /* load the pushed args (16-byte slots) into x0..x5 */
    var int:i;
    for(i=0;i<this->arg;i++)
    {ptrmem_arm64("ldr",argreg_arm64(i),"sp",i*target.stackslot);}
  }
  else if(this->code==CD_LAB)
  {printlab(this->arg);col();nl();}
  else if(this->code==CD_JUMP)
  {ot("b ");printlab(this->arg);nl();}
  else if(this->code==CD_TESTJUMP)
  {ot("cbz x0, ");printlab(this->arg);nl();}
  else if(this->code==CD_TESTNEJUMP)
  {ot("cbnz x0, ");printlab(this->arg);nl();}
  else if(this->code==CD_NEG)
  ol("neg x0, x0");
  else if(this->code==CD_LNOT)
  {ol("cmp x0, #0");ol("cset x0, eq");}
  else if(this->code==CD_BYTECONV)
  {
    ol("lsl x0, x0, #56");
    if(this->arg)ol("asr x0, x0, #56");
    else ol("lsr x0, x0, #56");
  }
  else if(this->code==CD_BNOT)
  ol("mvn x0, x0");
  else if(this->code==CD_EQ)armcmpset(this,"eq");
  else if(this->code==CD_NEQ)armcmpset(this,"ne");
  else if(this->code==CD_ZGE)armcmpset(this,"ge");
  else if(this->code==CD_UGE)armcmpset(this,"hs");
  else if(this->code==CD_ZLE)armcmpset(this,"le");
  else if(this->code==CD_ULE)armcmpset(this,"ls");
  else if(this->code==CD_ZLT)armcmpset(this,"lt");
  else if(this->code==CD_ULT)armcmpset(this,"lo");
  else if(this->code==CD_ZGT)armcmpset(this,"gt");
  else if(this->code==CD_UGT)armcmpset(this,"hi");
  else if(this->code==CD_BOR2REGS)op3("orr ","x0","x0",r2nd(this));
  else if(this->code==CD_BXOR2REGS)op3("eor ","x0","x0",r2nd(this));
  else if(this->code==CD_BAND2REGS)op3("and ","x0","x0",r2nd(this));
  else if(this->code==CD_ADD2REGS)op3("add ","x0","x0",r2nd(this));
  else if(this->code==CD_SUB2REGS)op3("sub ","x0",r2nd(this),"x0");   /* left-right */
  else if(this->code==CD_MUL2REGS)op3("mul ","x0","x0",r2nd(this));
  else if(this->code==CD_DIV2REGS)op3("sdiv ","x0",r2nd(this),"x0");  /* left/right */
  else if(this->code==CD_MOD2REGS)                                    /* left%right */
  {op3("sdiv ","x9",r2nd(this),"x0");ot("msub x0, x9, x0, ");outstr(r2nd(this));nl();}
  else if(this->code==CD_UDIV2REGS)op3("udiv ","x0",r2nd(this),"x0"); /* unsigned left/right */
  else if(this->code==CD_UMOD2REGS)                                   /* unsigned left%right */
  {op3("udiv ","x9",r2nd(this),"x0");ot("msub x0, x9, x0, ");outstr(r2nd(this));nl();}
  else if(this->code==CD_STKENTER)
  {
    var int:i;
    ol("stp x29, x30, [sp, #-16]!");
    cfi1("def_cfa_offset",16);
    cfi2("offset",29,-16);
    cfi2("offset",30,-8);
    ol("mov x29, sp");
    cfi1("def_cfa_register",29);
    if(prom_shift)addimm_arm64("sp","sp",prom_shift);
    for(i=0;i<prom_nreg;i++)
    {
      framemem_arm64("str",regnames[RG_N0+i],prom_shift+i*target.wordsize);
      cfi2("offset",dwfnsave(i),prom_shift+i*target.wordsize-16);
    }
  }
  else if(this->code==CD_STKLEAVE)
  {
    var int:i;
    cfi("remember_state");
    for(i=0;i<prom_nreg;i++)
    framemem_arm64("ldr",regnames[RG_N0+i],prom_shift+i*target.wordsize);
    ol("mov sp, x29");ol("ldp x29, x30, [sp], #16");
    cfi2("def_cfa",31,0);
    cfi1("restore",29);
    cfi1("restore",30);
  }
  else if(this->code==CD_INCREG)
  {if(this->arg>0)addimm_arm64("x0","x0",this->arg);}
  else if(this->code==CD_DECREG)
  {if(this->arg>0)addimm_arm64("x0","x0",-this->arg);}
  else if(this->code==CD_MODSTK)
  {
    var int:a;
    a=this->arg;if(a<0)a=-a;
    a=(a+15)/16*16;   /* keep sp 16-byte aligned */
    if(this->arg>0)spadjust_arm64(a,1);
    else if(this->arg<0)spadjust_arm64(a,0);
  }
  else if(this->code==CD_SHL)op3("lsl ","x0",r2nd(this),"x0");
  else if(this->code==CD_ASR)op3("asr ","x0",r2nd(this),"x0");
  else if(this->code==CD_SHR)op3("lsr ","x0",r2nd(this),"x0");
  else if(this->code==CD_MULREG)xmulreg_arm64(this->arg,this->reg[regnames]);
  else if(this->code==CD_DIVCONST)xdivconst_arm64(this->arg);
  else if(this->code==CD_PUSH)ol("str x0, [sp, #-16]!");
  else if(this->code==CD_POP)ol("ldr x1, [sp], #16");
  else if(this->code==CD_MOVAD)ol("mov x1, x0");
  else if(this->code==CD_MOVR)   /* dst, src */
  movins("mov ",regnames[this->reg],regnames[this->arg]);
  else if(this->code==CD_RET){ol("ret");cfi("restore_state");}
  else if(this->code==CD_LDLIT)litaddr_arm64(regnames[this->reg],this->arg);
  else if(this->code==CD_LDN)loadimm_arm64(regnames[this->reg],this->arg);
  else if(this->code==CD_LDNW)   /* wide literal: gas ldr= pseudo (literal pool) */
  {ot("ldr ");outstr(regnames[this->reg]);outstr(", =");outstr(this->str);nl();}
  else if(this->code==CD_LDA)gaddr_arm64(regnames[this->reg],this->str,this->arg);
  else if(this->code==CD_LEA)addimm_arm64(regnames[this->reg],"x29",this->arg);
  else if(this->code==CD_STOW)
  {gaddr_arm64("x9",this->str,this->arg);ol("str x0, [x9]");}
  else if(this->code==CD_STOB)
  {gaddr_arm64("x9",this->str,this->arg);ol("strb w0, [x9]");}
  else if(this->code==CD_STOW2)ptrmem_arm64("str","x0","x1",this->arg);
  else if(this->code==CD_STOB2)ptrmem_arm64("strb","w0","x1",this->arg);
  else if(this->code==CD_STLW)framemem_arm64("str","x0",this->arg);
  else if(this->code==CD_STLB)framemem_arm64("strb","w0",this->arg);
  else if(this->code==CD_LBRB)ptrmem_arm64("ldrsb","x0","x0",this->arg);
  else if(this->code==CD_LBRW)ptrmem_arm64("ldr","x0","x0",this->arg);
  else if(this->code==CD_LBRA)addimm_arm64("x0","x0",this->arg);
  else if(this->code==CD_LDW)
  {gaddr_arm64("x9",this->str,this->arg);ot("ldr ");outstr(regnames[this->reg]);outstr(", [x9]");nl();}
  else if(this->code==CD_LDB)
  {gaddr_arm64("x9",this->str,this->arg);ot("ldrsb ");outstr(regnames[this->reg]);outstr(", [x9]");nl();}
  else if(this->code==CD_LDLW)framemem_arm64("ldr",regnames[this->reg],this->arg);
  else if(this->code==CD_LDLB)framemem_arm64("ldrsb",regnames[this->reg],this->arg);
  /* unsigned char: ldrb writes w0, zeroing the upper 32 bits of x0 too */
  else if(this->code==CD_LDBU)
  {gaddr_arm64("x9",this->str,this->arg);ol("ldrb w0, [x9]");}
  else if(this->code==CD_LDLBU)framemem_arm64("ldrb","w0",this->arg);
  else if(this->code==CD_LBRBU)ptrmem_arm64("ldrb","w0","x0",this->arg);
  /* ---- AArch64 floating point: d0 = FP accumulator, d1 = 2nd operand ------ */
  else if(this->code==CD_FLDLIT)
  {
    /* add :lo12: (unscaled reloc) then ldr -- the scaled ldr lo12 form would
       require the .double pool to be 8-byte aligned, which it isn't. */
    ot("adrp x9, .LF");outdec(this->arg);nl();
    ot("add x9, x9, #:lo12:.LF");outdec(this->arg);nl();
    ol("ldr d0, [x9]");
  }
  else if(this->code==CD_F2I)ol("fcvtzs x0, d0");   /* double->int, truncate */
  else if(this->code==CD_FLDLOC)framemem_arm64("ldr","d0",this->arg);
  else if(this->code==CD_FLDGLB)
  {gaddr_arm64("x9",this->str,this->arg);ol("ldr d0, [x9]");}
  else if(this->code==CD_FSTLOC)framemem_arm64("str","d0",this->arg);
  else if(this->code==CD_FSTGLB)
  {gaddr_arm64("x9",this->str,this->arg);ol("str d0, [x9]");}
  else if(this->code==CD_FPUSH)ol("str d0, [sp, #-16]!");
  else if(this->code==CD_FPOP)ol("ldr d1, [sp], #16");
  else if(this->code==CD_FADD)ol("fadd d0, d1, d0");
  else if(this->code==CD_FSUB)ol("fsub d0, d1, d0");   /* left-right */
  else if(this->code==CD_FMUL)ol("fmul d0, d1, d0");
  else if(this->code==CD_FDIV)ol("fdiv d0, d1, d0");   /* left/right */
  else if(this->code==CD_I2F)ol("scvtf d0, x0");       /* promote right */
  else if(this->code==CD_I2F1)ol("scvtf d1, x1");      /* promote left */
  else if(this->code==CD_U2F)ol("ucvtf d0, x0");
  else if(this->code==CD_U2F1)ol("ucvtf d1, x1");
  else if(this->code==CD_FCMP)
  {
    ol("fcmp d1, d0");                                 /* left(d1) vs right(d0) */
    if(this->arg==FCMP_EQ)ol("cset x0, eq");
    else if(this->arg==FCMP_NE)ol("cset x0, ne");
    else if(this->arg==FCMP_GT)ol("cset x0, gt");
    else if(this->arg==FCMP_LT){ol("cset x0, lt");ol("cset x9, vc");ol("and x0, x0, x9");}
    else if(this->arg==FCMP_GE)ol("cset x0, ge");
    else {ol("cset x0, le");ol("cset x9, vc");ol("and x0, x0, x9");}
  }
  else if(this->code==CD_FBOOL){ol("fcmp d0, #0.0");ol("cset x0, ne");}
  else if(this->code==CD_FNEG)ol("fneg d0, d0");
  else if(this->code==CD_FINC){ol("fmov d1, #1.0");ol("fadd d0, d0, d1");}
  else if(this->code==CD_FDEC){ol("fmov d1, #1.0");ol("fsub d0, d0, d1");}
  else if(this->code==CD_MARGINT)
  ptrmem_arm64("ldr",argreg_arm64(this->reg),"sp",this->arg);
  else if(this->code==CD_MARGFP)
  ptrmem_arm64("ldr",fpargreg_arm64(this->reg),"sp",this->arg);
  else if(this->code==CD_SARGINT)
  framemem_arm64("str",argreg_arm64(this->reg),this->arg);
  else if(this->code==CD_SARGFP)
  framemem_arm64("str",fpargreg_arm64(this->reg),this->arg);
  else if(this->code==CD_FLDLOCS)            /* 4-byte float: load + widen */
  {framemem_arm64("ldr","s0",this->arg);ol("fcvt d0, s0");}
  else if(this->code==CD_FLDGLBS)
  {gaddr_arm64("x9",this->str,this->arg);ol("ldr s0, [x9]");ol("fcvt d0, s0");}
  else if(this->code==CD_FSTLOCS)            /* narrow into s1 (preserve d0) */
  {ol("fcvt s1, d0");framemem_arm64("str","s1",this->arg);}
  else if(this->code==CD_FSTGLBS)
  {ol("fcvt s1, d0");gaddr_arm64("x9",this->str,this->arg);ol("str s1, [x9]");}
  else if(this->code==CD_FLBR)ptrmem_arm64("ldr","d0","x0",this->arg);
  else if(this->code==CD_FLBRS)
  {ptrmem_arm64("ldr","s0","x0",this->arg);ol("fcvt d0, s0");}
  else if(this->code==CD_FSTBR2)ptrmem_arm64("str","d0","x1",this->arg);
  else if(this->code==CD_FSTBR2S)
  {ol("fcvt s1, d0");ptrmem_arm64("str","s1","x1",this->arg);}
  else if(this->code==CD_IGNORE)
  ;
  else
  {fprintf(stderr,"%d ",this->code);error("unknown opcode (arm64)");}
}
/* ===================== RISC-V (RV64) backend (M3) ==========================
   a0 = accumulator (RG_A), a1 = 2nd operand (RG_D), t0/t1 = scratch, s0/fp =
   frame pointer, sp = stack, ra = return address. Load/store machine with NO
   condition flags: comparisons synthesise a 0/1 with slt/seqz/snez/xori, and
   the test-and-branch opcodes use beqz/bnez. `li` assembles any immediate
   (so loadimm needs no chunking). Integer/pointer only -- FP errors cleanly. */
func riscvarg(i:int)   /* RV64 integer argument registers a0..a7 */
{
  if(i==0)return "a0";
  else if(i==1)return "a1";
  else if(i==2)return "a2";
  else if(i==3)return "a3";
  else if(i==4)return "a4";
  else if(i==5)return "a5";
  else if(i==6)return "a6";
  else if(i==7)return "a7";
  error("riscv: more than 8 register arguments not supported");
  return "a0";
}
func addimm_riscv(dst:*char,src:*char,val:int)
{
  /* dst = src + val; addi has a 12-bit signed immediate, scratch t0 for big */
  if((val>=(0-2048))&&(val<2048))
  {ot("addi ");outstr(dst);outstr(", ");outstr(src);outstr(", ");outdec(val);nl();}
  else
  {
    ot("li t0, ");outdec(val);nl();
    ot("add ");outstr(dst);outstr(", ");outstr(src);outstr(", t0");nl();
  }
}
func gaddr_riscv(reg:*char,name:*char,off:int)
{
  /* reg = &name[+off]; `la` adapts to the code model (non-PIC static here) */
  ot("la ");outstr(reg);outstr(", ");outname(name);nl();
  if(off)addimm_riscv(reg,reg,off);
}
func framemem_riscv(op:*char,reg:*char,off:int)
{
  /* op reg, off(s0); compute the address in t0 when off exceeds 12 bits */
  if((off>=(0-2048))&&(off<2048))
  {ot(op);outstr(" ");outstr(reg);outstr(", ");outdec(off);outstr("(s0)");nl();}
  else
  {addimm_riscv("t0","s0",off);ot(op);outstr(" ");outstr(reg);outstr(", 0(t0)");nl();}
}
func ptrmem_riscv(op:*char,reg:*char,base:*char,off:int)
{
  if((off>=(0-2048))&&(off<2048))
  {ot(op);outstr(" ");outstr(reg);outstr(", ");outdec(off);outstr("(");outstr(base);outstr(")");nl();}
  else
  {addimm_riscv("t0",base,off);ot(op);outstr(" ");outstr(reg);outstr(", 0(t0)");nl();}
}
func xmulreg_riscv(k:int,s:*char)
{
  var int:l;
  if(k==1)return ;
  if(k==0){ot("li ");outstr(s);outstr(", 0");nl();return ;}
  l=1;
  while(l<31)if(k==(1<<l))
  {ot("slli ");outstr(s);outstr(", ");outstr(s);outstr(", ");outdec(l);nl();return ;}
  else l++;
  ot("li t0, ");outdec(k);nl();
  ot("mul ");outstr(s);outstr(", ");outstr(s);outstr(", t0");nl();
}
func xdivconst_riscv(k:int)
{
  var int:l;
  if(k==1)return ;
  if(!k){error("division by zero");return ;}
  l=1;
  while(l<31)if(k==(1<<l))
  {ot("srai a0, a0, ");outdec(l);nl();return ;}
  else l++;
  ot("li t0, ");outdec(k);nl();
  ol("div a0, a0, t0");
}
func cd_write_riscv(*scode:this)
{
  if(this->code==CD_ZCALL)
  {
    /* RV64 callee sign-extends a 32-bit int return to 64 bits per the psABI, so
       getchar/fgetc need no fixup (unlike the x86_64 cltq). */
    ot("call ");outname(this->str);nl();
  }
  else if(this->code==CD_ICALL)
  {ot("ld t0, ");outdec(this->arg);outstr("(sp)");nl();ol("jalr t0");}
  else if(this->code==CD_SPILLARGS)
  {
    var int:i;
    for(i=0;i<this->arg;i++)
    framemem_riscv("sd",riscvarg(i),prom_shift-(i+1)*target.wordsize);
  }
  else if(this->code==CD_SARGINT)   /* single arg-register spill (varargs va area) */
  framemem_riscv("sd",riscvarg(this->reg),this->arg);
  else if(this->code==CD_MARSHAL)
  {
    var int:i;
    for(i=0;i<this->arg;i++)
    ptrmem_riscv("ld",riscvarg(i),"sp",i*target.stackslot);
  }
  else if(this->code==CD_LAB)
  {printlab(this->arg);col();nl();}
  else if(this->code==CD_JUMP)
  {ot("j ");printlab(this->arg);nl();}
  else if(this->code==CD_TESTJUMP)
  {ot("beqz a0, ");printlab(this->arg);nl();}
  else if(this->code==CD_TESTNEJUMP)
  {ot("bnez a0, ");printlab(this->arg);nl();}
  else if(this->code==CD_NEG)ol("neg a0, a0");
  else if(this->code==CD_LNOT)ol("seqz a0, a0");
  else if(this->code==CD_BYTECONV)
  {
    ol("slli a0, a0, 56");
    if(this->arg)ol("srai a0, a0, 56");
    else ol("srli a0, a0, 56");
  }
  else if(this->code==CD_BNOT)ol("not a0, a0");
  /* compares: 2nd operand (left) = r2nd, a0 = right; result 0/1 in a0 */
  else if(this->code==CD_EQ){op3("xor ","a0",r2nd(this),"a0");ol("seqz a0, a0");}
  else if(this->code==CD_NEQ){op3("xor ","a0",r2nd(this),"a0");ol("snez a0, a0");}
  else if(this->code==CD_ZLT)op3("slt ","a0",r2nd(this),"a0");
  else if(this->code==CD_ULT)op3("sltu ","a0",r2nd(this),"a0");
  else if(this->code==CD_ZGT)op3("slt ","a0","a0",r2nd(this));
  else if(this->code==CD_UGT)op3("sltu ","a0","a0",r2nd(this));
  else if(this->code==CD_ZLE){op3("slt ","a0","a0",r2nd(this));ol("xori a0, a0, 1");}
  else if(this->code==CD_ULE){op3("sltu ","a0","a0",r2nd(this));ol("xori a0, a0, 1");}
  else if(this->code==CD_ZGE){op3("slt ","a0",r2nd(this),"a0");ol("xori a0, a0, 1");}
  else if(this->code==CD_UGE){op3("sltu ","a0",r2nd(this),"a0");ol("xori a0, a0, 1");}
  else if(this->code==CD_BOR2REGS)op3("or ","a0","a0",r2nd(this));
  else if(this->code==CD_BXOR2REGS)op3("xor ","a0","a0",r2nd(this));
  else if(this->code==CD_BAND2REGS)op3("and ","a0","a0",r2nd(this));
  else if(this->code==CD_ADD2REGS)op3("add ","a0","a0",r2nd(this));
  else if(this->code==CD_SUB2REGS)op3("sub ","a0",r2nd(this),"a0");   /* left-right */
  else if(this->code==CD_MUL2REGS)op3("mul ","a0","a0",r2nd(this));
  else if(this->code==CD_DIV2REGS)op3("div ","a0",r2nd(this),"a0");   /* left/right */
  else if(this->code==CD_MOD2REGS)op3("rem ","a0",r2nd(this),"a0");   /* left%right */
  else if(this->code==CD_UDIV2REGS)op3("divu ","a0",r2nd(this),"a0"); /* unsigned left/right */
  else if(this->code==CD_UMOD2REGS)op3("remu ","a0",r2nd(this),"a0"); /* unsigned left%right */
  else if(this->code==CD_STKENTER)
  {
    var int:i;
    /* save ra+fp, set s0 to point at the saved fp (like %rbp): saved fp at
       0(s0), saved ra at 8(s0), incoming stack args at 16(s0). */
    ol("addi sp, sp, -16");
    cfi1("def_cfa_offset",16);
    ol("sd s0, 0(sp)");
    cfi2("offset",8,-16);
    ol("sd ra, 8(sp)");
    cfi2("offset",1,-8);
    ol("mv s0, sp");
    cfi1("def_cfa_register",8);
    if(prom_shift)addimm_riscv("sp","sp",prom_shift);
    for(i=0;i<prom_nreg;i++)
    {
      framemem_riscv("sd",regnames[RG_N0+i],prom_shift+i*target.wordsize);
      cfi2("offset",dwfnsave(i),prom_shift+i*target.wordsize-16);
    }
  }
  else if(this->code==CD_STKLEAVE)
  {
    var int:i;
    cfi("remember_state");
    for(i=0;i<prom_nreg;i++)
    framemem_riscv("ld",regnames[RG_N0+i],prom_shift+i*target.wordsize);
    ol("mv sp, s0");
    /* the CFA rule was s0-based; rebase onto sp BEFORE s0 is reloaded */
    cfi2("def_cfa",2,16);
    ol("ld s0, 0(sp)");
    cfi1("restore",8);
    ol("ld ra, 8(sp)");
    cfi1("restore",1);
    ol("addi sp, sp, 16");
    cfi1("def_cfa_offset",0);
  }
  else if(this->code==CD_INCREG)
  {if(this->arg>0)addimm_riscv("a0","a0",this->arg);}
  else if(this->code==CD_DECREG)
  {if(this->arg>0)addimm_riscv("a0","a0",-this->arg);}
  else if(this->code==CD_MODSTK)
  {if(this->arg)addimm_riscv("sp","sp",this->arg);}
  else if(this->code==CD_SHL)op3("sll ","a0",r2nd(this),"a0");
  else if(this->code==CD_ASR)op3("sra ","a0",r2nd(this),"a0");
  else if(this->code==CD_SHR)op3("srl ","a0",r2nd(this),"a0");
  else if(this->code==CD_MULREG)xmulreg_riscv(this->arg,this->reg[regnames]);
  else if(this->code==CD_DIVCONST)xdivconst_riscv(this->arg);
  else if(this->code==CD_PUSH){ol("addi sp, sp, -8");ol("sd a0, 0(sp)");}
  else if(this->code==CD_POP){ol("ld a1, 0(sp)");ol("addi sp, sp, 8");}
  else if(this->code==CD_MOVAD)ol("mv a1, a0");
  else if(this->code==CD_MOVR)   /* dst, src */
  movins("mv ",regnames[this->reg],regnames[this->arg]);
  else if(this->code==CD_RET){ol("ret");cfi("restore_state");}
  else if(this->code==CD_LDLIT)   /* address of string-literal pool + offset */
  {ot("la ");outstr(regnames[this->reg]);outstr(", ");printlab(stlab);nl();
    if(this->arg)addimm_riscv(regnames[this->reg],regnames[this->reg],this->arg);}
  else if(this->code==CD_LDN)
  {ot("li ");outstr(regnames[this->reg]);outstr(", ");outdec(this->arg);nl();}
  else if(this->code==CD_LDNW)   /* wide literal: the li macro takes any 64-bit value */
  {ot("li ");outstr(regnames[this->reg]);outstr(", ");outstr(this->str);nl();}
  else if(this->code==CD_LDA)gaddr_riscv(regnames[this->reg],this->str,this->arg);
  else if(this->code==CD_LEA)addimm_riscv(regnames[this->reg],"s0",this->arg);
  else if(this->code==CD_STOW)
  {gaddr_riscv("t0",this->str,this->arg);ol("sd a0, 0(t0)");}
  else if(this->code==CD_STOB)
  {gaddr_riscv("t0",this->str,this->arg);ol("sb a0, 0(t0)");}
  else if(this->code==CD_STOW2)ptrmem_riscv("sd","a0","a1",this->arg);
  else if(this->code==CD_STOB2)ptrmem_riscv("sb","a0","a1",this->arg);
  else if(this->code==CD_STLW)framemem_riscv("sd","a0",this->arg);
  else if(this->code==CD_STLB)framemem_riscv("sb","a0",this->arg);
  else if(this->code==CD_LBRB)ptrmem_riscv("lb","a0","a0",this->arg);
  else if(this->code==CD_LBRW)ptrmem_riscv("ld","a0","a0",this->arg);
  else if(this->code==CD_LBRA)addimm_riscv("a0","a0",this->arg);
  else if(this->code==CD_LDW)
  {gaddr_riscv("t0",this->str,this->arg);ot("ld ");outstr(regnames[this->reg]);outstr(", 0(t0)");nl();}
  else if(this->code==CD_LDB)
  {gaddr_riscv("t0",this->str,this->arg);ot("lb ");outstr(regnames[this->reg]);outstr(", 0(t0)");nl();}
  else if(this->code==CD_LDLW)framemem_riscv("ld",regnames[this->reg],this->arg);
  else if(this->code==CD_LDLB)framemem_riscv("lb",regnames[this->reg],this->arg);
  else if(this->code==CD_LDBU)   /* unsigned char: zero-extend */
  {gaddr_riscv("t0",this->str,this->arg);ol("lbu a0, 0(t0)");}
  else if(this->code==CD_LDLBU)framemem_riscv("lbu","a0",this->arg);
  else if(this->code==CD_LBRBU)ptrmem_riscv("lbu","a0","a0",this->arg);
  /* ---- RV64 floating point (D ext): fa0 = accumulator, fa1 = 2nd operand --- */
  else if(this->code==CD_FLDLIT)
  {ot("la t0, .LF");outdec(this->arg);nl();ol("fld fa0, 0(t0)");}
  else if(this->code==CD_F2I)ol("fcvt.l.d a0, fa0, rtz");   /* double->long, trunc */
  else if(this->code==CD_FLDLOC)framemem_riscv("fld","fa0",this->arg);
  else if(this->code==CD_FLDGLB)
  {gaddr_riscv("t0",this->str,this->arg);ol("fld fa0, 0(t0)");}
  else if(this->code==CD_FSTLOC)framemem_riscv("fsd","fa0",this->arg);
  else if(this->code==CD_FSTGLB)
  {gaddr_riscv("t0",this->str,this->arg);ol("fsd fa0, 0(t0)");}
  else if(this->code==CD_FPUSH){ol("addi sp, sp, -8");ol("fsd fa0, 0(sp)");}
  else if(this->code==CD_FPOP){ol("fld fa1, 0(sp)");ol("addi sp, sp, 8");}
  else if(this->code==CD_FADD)ol("fadd.d fa0, fa1, fa0");
  else if(this->code==CD_FSUB)ol("fsub.d fa0, fa1, fa0");   /* left-right */
  else if(this->code==CD_FMUL)ol("fmul.d fa0, fa1, fa0");
  else if(this->code==CD_FDIV)ol("fdiv.d fa0, fa1, fa0");   /* left/right */
  else if(this->code==CD_I2F)ol("fcvt.d.l fa0, a0");        /* promote right */
  else if(this->code==CD_I2F1)ol("fcvt.d.l fa1, a1");       /* promote left */
  else if(this->code==CD_U2F)ol("fcvt.d.lu fa0, a0");
  else if(this->code==CD_U2F1)ol("fcvt.d.lu fa1, a1");
  else if(this->code==CD_FCMP)
  {
    if(this->arg==FCMP_EQ)ol("feq.d a0, fa1, fa0");
    else if(this->arg==FCMP_NE){ol("feq.d a0, fa1, fa0");ol("xori a0, a0, 1");}
    else if(this->arg==FCMP_GT)ol("flt.d a0, fa0, fa1");   /* right<left */
    else if(this->arg==FCMP_LT)ol("flt.d a0, fa1, fa0");
    else if(this->arg==FCMP_GE)ol("fle.d a0, fa0, fa1");   /* right<=left */
    else ol("fle.d a0, fa1, fa0");
  }
  else if(this->code==CD_FBOOL)
  {ol("fmv.d.x fa1, zero");ol("feq.d a0, fa0, fa1");ol("xori a0, a0, 1");}
  else if(this->code==CD_FNEG)ol("fneg.d fa0, fa0");
  else if(this->code==CD_FINC){ol("li t0, 1");ol("fcvt.d.w fa1, t0");ol("fadd.d fa0, fa0, fa1");}
  else if(this->code==CD_FDEC){ol("li t0, 1");ol("fcvt.d.w fa1, t0");ol("fsub.d fa0, fa0, fa1");}
  else if(this->code==CD_FLDLOCS)            /* 4-byte float: load + widen */
  {framemem_riscv("flw","ft0",this->arg);ol("fcvt.d.s fa0, ft0");}
  else if(this->code==CD_FLDGLBS)
  {gaddr_riscv("t0",this->str,this->arg);ol("flw ft0, 0(t0)");ol("fcvt.d.s fa0, ft0");}
  else if(this->code==CD_FSTLOCS)            /* narrow into ft0 (preserve fa0) */
  {ol("fcvt.s.d ft0, fa0");framemem_riscv("fsw","ft0",this->arg);}
  else if(this->code==CD_FSTGLBS)
  {ol("fcvt.s.d ft0, fa0");gaddr_riscv("t0",this->str,this->arg);ol("fsw ft0, 0(t0)");}
  else if(this->code==CD_FLBR)ptrmem_riscv("fld","fa0","a0",this->arg);
  else if(this->code==CD_FLBRS)
  {ptrmem_riscv("flw","ft0","a0",this->arg);ol("fcvt.d.s fa0, ft0");}
  else if(this->code==CD_FSTBR2)ptrmem_riscv("fsd","fa0","a1",this->arg);
  else if(this->code==CD_FSTBR2S)
  {ol("fcvt.s.d ft0, fa0");ptrmem_riscv("fsw","ft0","a1",this->arg);}
  else if((this->code>=CD_FLDLIT)&&(this->code<=CD_FSTBR2S))
  error("riscv: this FP opcode is not used (FP args go in integer registers)");
  else if(this->code==CD_IGNORE)
  ;
  else
  {fprintf(stderr,"%d ",this->code);error("unknown opcode (riscv)");}
}
/* ---- MIPS64 (N64 ABI, big-endian) integer backend --------------------------
   Mirrors cd_write_riscv: a load/store machine with slt-style compares and no
   condition flags. $2 = accumulator (RG_A), $3 = 2nd operand (RG_D); $12/$13
   are address/immediate scratch (never IR destinations); $4..$11 carry args;
   $fp is the frame pointer, $sp/$ra as usual. N64 is LP64 (int==ptr==8 bytes)
   so all arithmetic uses the d-prefixed 64-bit instructions. The assembler runs
   in its default `.set reorder` mode, so it fills branch delay slots for us. */
func mipsarg(i:int)   /* N64 integer argument registers $a0..$a7 == $4..$11 */
{
  if(i==0)return "$4";
  else if(i==1)return "$5";
  else if(i==2)return "$6";
  else if(i==3)return "$7";
  else if(i==4)return "$8";
  else if(i==5)return "$9";
  else if(i==6)return "$10";
  else if(i==7)return "$11";
  error("mips: more than 8 register arguments not supported");
  return "$4";
}
func addimm_mips(dst:*char,src:*char,val:int)
{
  /* dst = src + val; daddiu has a 16-bit signed immediate. For bigger values
     load into $13 first (a scratch distinct from the $12 address scratch, so
     this stays correct even when dst==src==$12, as in gaddr_mips). */
  if((val>=(0-32768))&&(val<32768))
  {ot("daddiu ");outstr(dst);outstr(", ");outstr(src);outstr(", ");outdec(val);nl();}
  else
  {
    ot("li $13, ");outdec(val);nl();
    ot("daddu ");outstr(dst);outstr(", ");outstr(src);outstr(", $13");nl();
  }
}
func gaddr_mips(reg:*char,name:*char,off:int)
{
  /* reg = &name[+off]; `dla` forms the full 64-bit absolute address (non-PIC) */
  ot("dla ");outstr(reg);outstr(", ");outname(name);nl();
  if(off)addimm_mips(reg,reg,off);
}
func framemem_mips(op:*char,reg:*char,off:int)
{
  /* op reg, off($fp); compute the address in $12 when off exceeds 16 bits */
  if((off>=(0-32768))&&(off<32768))
  {ot(op);outstr(" ");outstr(reg);outstr(", ");outdec(off);outstr("($fp)");nl();}
  else
  {addimm_mips("$12","$fp",off);ot(op);outstr(" ");outstr(reg);outstr(", 0($12)");nl();}
}
func ptrmem_mips(op:*char,reg:*char,base:*char,off:int)
{
  if((off>=(0-32768))&&(off<32768))
  {ot(op);outstr(" ");outstr(reg);outstr(", ");outdec(off);outstr("(");outstr(base);outstr(")");nl();}
  else
  {addimm_mips("$12",base,off);ot(op);outstr(" ");outstr(reg);outstr(", 0($12)");nl();}
}
func xmulreg_mips(k:int,s:*char)
{
  var int:l;
  if(k==1)return ;
  if(k==0){ot("li ");outstr(s);outstr(", 0");nl();return ;}
  l=1;
  while(l<31)if(k==(1<<l))
  {ot("dsll ");outstr(s);outstr(", ");outstr(s);outstr(", ");outdec(l);nl();return ;}
  else l++;
  ot("li $12, ");outdec(k);nl();
  ot("dmul ");outstr(s);outstr(", ");outstr(s);outstr(", $12");nl();
}
func xdivconst_mips(k:int)
{
  var int:l;
  if(k==1)return ;
  if(!k){error("division by zero");return ;}
  l=1;
  while(l<31)if(k==(1<<l))
  {ot("dsra $2, $2, ");outdec(l);nl();return ;}
  else l++;
  ot("li $12, ");outdec(k);nl();
  ol("ddiv $2, $2, $12");
}
func cd_write_mips(*scode:this)
{
  if(this->code==CD_ZCALL)
  {
    /* Call through $t9 ($25): the MIPS PIC convention requires the callee's
       address to be in $t9 at entry, because glibc's PIC functions recompute
       their own $gp from it (gp = t9 + gp_offset). A plain `jal name` leaves
       $t9 garbage, so e.g. malloc then dereferences a wrong-$gp GOT slot and
       crashes. Our own (non-PIC) functions ignore $t9, so this is uniform.
       N64 sign-extends a 32-bit int return in $v0 per the psABI, so getchar/
       fgetc need no fixup (like riscv, unlike the x86_64 cltq). */
    ot("dla $25, ");outname(this->str);nl();
    ol("jalr $25");
  }
  else if(this->code==CD_ICALL)
  {
    /* indirect through $t9 -- exactly the MIPS PIC callee convention above */
    ot("ld $25, ");outdec(this->arg);outstr("($sp)");nl();
    ol("jalr $25");
  }
  else if(this->code==CD_SPILLARGS)
  {
    var int:i;
    for(i=0;i<this->arg;i++)
    framemem_mips("sd",mipsarg(i),prom_shift-(i+1)*target.wordsize);
  }
  else if(this->code==CD_SARGINT)   /* single arg-register spill (varargs va area) */
  framemem_mips("sd",mipsarg(this->reg),this->arg);
  else if(this->code==CD_MARSHAL)
  {
    var int:i;
    for(i=0;i<this->arg;i++)
    ptrmem_mips("ld",mipsarg(i),"$sp",i*target.stackslot);
  }
  else if(this->code==CD_LAB)
  {printlab(this->arg);col();nl();}
  else if(this->code==CD_JUMP)
  {ot("b ");printlab(this->arg);nl();}
  else if(this->code==CD_TESTJUMP)
  {ot("beqz $2, ");printlab(this->arg);nl();}
  else if(this->code==CD_TESTNEJUMP)
  {ot("bnez $2, ");printlab(this->arg);nl();}
  else if(this->code==CD_NEG)ol("dsubu $2, $0, $2");
  else if(this->code==CD_LNOT)ol("sltiu $2, $2, 1");
  else if(this->code==CD_BYTECONV)
  {
    ol("dsll $2, $2, 56");
    if(this->arg)ol("dsra $2, $2, 56");
    else ol("dsrl $2, $2, 56");
  }
  else if(this->code==CD_BNOT)ol("nor $2, $2, $0");
  /* compares: 2nd operand (left) = r2nd, $2 = right; result 0/1 in $2 */
  else if(this->code==CD_EQ){op3("xor ","$2",r2nd(this),"$2");ol("sltiu $2, $2, 1");}
  else if(this->code==CD_NEQ){op3("xor ","$2",r2nd(this),"$2");ol("sltu $2, $0, $2");}
  else if(this->code==CD_ZLT)op3("slt ","$2",r2nd(this),"$2");
  else if(this->code==CD_ULT)op3("sltu ","$2",r2nd(this),"$2");
  else if(this->code==CD_ZGT)op3("slt ","$2","$2",r2nd(this));
  else if(this->code==CD_UGT)op3("sltu ","$2","$2",r2nd(this));
  else if(this->code==CD_ZLE){op3("slt ","$2","$2",r2nd(this));ol("xori $2, $2, 1");}
  else if(this->code==CD_ULE){op3("sltu ","$2","$2",r2nd(this));ol("xori $2, $2, 1");}
  else if(this->code==CD_ZGE){op3("slt ","$2",r2nd(this),"$2");ol("xori $2, $2, 1");}
  else if(this->code==CD_UGE){op3("sltu ","$2",r2nd(this),"$2");ol("xori $2, $2, 1");}
  else if(this->code==CD_BOR2REGS)op3("or ","$2","$2",r2nd(this));
  else if(this->code==CD_BXOR2REGS)op3("xor ","$2","$2",r2nd(this));
  else if(this->code==CD_BAND2REGS)op3("and ","$2","$2",r2nd(this));
  else if(this->code==CD_ADD2REGS)op3("daddu ","$2","$2",r2nd(this));
  else if(this->code==CD_SUB2REGS)op3("dsubu ","$2",r2nd(this),"$2");   /* left-right */
  else if(this->code==CD_MUL2REGS)op3("dmul ","$2","$2",r2nd(this));
  else if(this->code==CD_DIV2REGS)op3("ddiv ","$2",r2nd(this),"$2");    /* left/right */
  else if(this->code==CD_MOD2REGS)op3("drem ","$2",r2nd(this),"$2");    /* left%right */
  else if(this->code==CD_UDIV2REGS)op3("ddivu ","$2",r2nd(this),"$2");  /* unsigned left/right */
  else if(this->code==CD_UMOD2REGS)op3("dremu ","$2",r2nd(this),"$2");  /* unsigned left%right */
  else if(this->code==CD_STKENTER)
  {
    var int:i;
    /* save ra+fp, point $fp at the saved fp (like %rbp): saved fp at 0($fp),
       saved ra at 8($fp), incoming stack args at 16($fp). */
    ol("daddiu $sp, $sp, -16");
    cfi1("def_cfa_offset",16);
    ol("sd $fp, 0($sp)");
    cfi2("offset",30,-16);
    ol("sd $ra, 8($sp)");
    cfi2("offset",31,-8);
    ol("move $fp, $sp");
    cfi1("def_cfa_register",30);
    if(prom_shift)addimm_mips("$sp","$sp",prom_shift);
    for(i=0;i<prom_nreg;i++)
    {
      framemem_mips("sd",regnames[RG_N0+i],prom_shift+i*target.wordsize);
      cfi2("offset",dwfnsave(i),prom_shift+i*target.wordsize-16);
    }
  }
  else if(this->code==CD_STKLEAVE)
  {
    var int:i;
    cfi("remember_state");
    for(i=0;i<prom_nreg;i++)
    framemem_mips("ld",regnames[RG_N0+i],prom_shift+i*target.wordsize);
    ol("move $sp, $fp");
    /* the CFA rule was $fp-based; rebase onto $sp BEFORE $fp is reloaded */
    cfi2("def_cfa",29,16);
    ol("ld $fp, 0($sp)");
    cfi1("restore",30);
    ol("ld $ra, 8($sp)");
    cfi1("restore",31);
    ol("daddiu $sp, $sp, 16");
    cfi1("def_cfa_offset",0);
  }
  else if(this->code==CD_INCREG)
  {if(this->arg>0)addimm_mips("$2","$2",this->arg);}
  else if(this->code==CD_DECREG)
  {if(this->arg>0)addimm_mips("$2","$2",-this->arg);}
  else if(this->code==CD_MODSTK)
  {if(this->arg)addimm_mips("$sp","$sp",this->arg);}
  else if(this->code==CD_SHL)op3("dsllv ","$2",r2nd(this),"$2");
  else if(this->code==CD_ASR)op3("dsrav ","$2",r2nd(this),"$2");
  else if(this->code==CD_SHR)op3("dsrlv ","$2",r2nd(this),"$2");
  else if(this->code==CD_MULREG)xmulreg_mips(this->arg,regnames[this->reg]);
  else if(this->code==CD_DIVCONST)xdivconst_mips(this->arg);
  else if(this->code==CD_PUSH){ol("daddiu $sp, $sp, -8");ol("sd $2, 0($sp)");}
  else if(this->code==CD_POP){ol("ld $3, 0($sp)");ol("daddiu $sp, $sp, 8");}
  else if(this->code==CD_MOVAD)ol("move $3, $2");
  else if(this->code==CD_MOVR)   /* dst, src */
  movins("move ",regnames[this->reg],regnames[this->arg]);
  else if(this->code==CD_RET){ol("jr $ra");cfi("restore_state");}
  else if(this->code==CD_LDLIT)   /* address of string-literal pool + offset */
  {ot("dla ");outstr(regnames[this->reg]);outstr(", ");printlab(stlab);nl();
    if(this->arg)addimm_mips(regnames[this->reg],regnames[this->reg],this->arg);}
  else if(this->code==CD_LDN)
  {ot("li ");outstr(regnames[this->reg]);outstr(", ");outdec(this->arg);nl();}
  else if(this->code==CD_LDNW)   /* wide literal: dli builds any 64-bit value */
  {ot("dli ");outstr(regnames[this->reg]);outstr(", ");outstr(this->str);nl();}
  else if(this->code==CD_LDA)gaddr_mips(regnames[this->reg],this->str,this->arg);
  else if(this->code==CD_LEA)addimm_mips(regnames[this->reg],"$fp",this->arg);
  else if(this->code==CD_STOW)
  {gaddr_mips("$12",this->str,this->arg);ol("sd $2, 0($12)");}
  else if(this->code==CD_STOB)
  {gaddr_mips("$12",this->str,this->arg);ol("sb $2, 0($12)");}
  else if(this->code==CD_STOW2)ptrmem_mips("sd","$2","$3",this->arg);
  else if(this->code==CD_STOB2)ptrmem_mips("sb","$2","$3",this->arg);
  else if(this->code==CD_STLW)framemem_mips("sd","$2",this->arg);
  else if(this->code==CD_STLB)framemem_mips("sb","$2",this->arg);
  else if(this->code==CD_LBRB)ptrmem_mips("lb","$2","$2",this->arg);
  else if(this->code==CD_LBRW)ptrmem_mips("ld","$2","$2",this->arg);
  else if(this->code==CD_LBRA)addimm_mips("$2","$2",this->arg);
  else if(this->code==CD_LDW)
  {gaddr_mips("$12",this->str,this->arg);ot("ld ");outstr(regnames[this->reg]);outstr(", 0($12)");nl();}
  else if(this->code==CD_LDB)
  {gaddr_mips("$12",this->str,this->arg);ot("lb ");outstr(regnames[this->reg]);outstr(", 0($12)");nl();}
  else if(this->code==CD_LDLW)framemem_mips("ld",regnames[this->reg],this->arg);
  else if(this->code==CD_LDLB)framemem_mips("lb",regnames[this->reg],this->arg);
  else if(this->code==CD_LDBU)   /* unsigned char: zero-extend */
  {gaddr_mips("$12",this->str,this->arg);ol("lbu $2, 0($12)");}
  else if(this->code==CD_LDLBU)framemem_mips("lbu","$2",this->arg);
  else if(this->code==CD_LBRBU)ptrmem_mips("lbu","$2","$2",this->arg);
  /* ---- MIPS64 floating point (N64, hard-float): $f0 = accumulator (also the
     N64 double return reg, so `return d` needs no move), $f2 = 2nd operand,
     $f4 = scratch for the 4-byte-float widen/narrow. FP args are passed as raw
     bits in the integer registers (the N64 variadic convention -- what printf
     reads), so they reuse the integer marshaling; the double return is $f0. */
  else if(this->code==CD_FLDLIT)
  {ot("dla $12, .LF");outdec(this->arg);nl();ol("ldc1 $f0, 0($12)");}
  else if(this->code==CD_F2I){ol("trunc.l.d $f0, $f0");ol("dmfc1 $2, $f0");} /* double->long, trunc */
  else if(this->code==CD_FLDLOC)framemem_mips("ldc1","$f0",this->arg);
  else if(this->code==CD_FLDGLB)
  {gaddr_mips("$12",this->str,this->arg);ol("ldc1 $f0, 0($12)");}
  else if(this->code==CD_FSTLOC)framemem_mips("sdc1","$f0",this->arg);
  else if(this->code==CD_FSTGLB)
  {gaddr_mips("$12",this->str,this->arg);ol("sdc1 $f0, 0($12)");}
  else if(this->code==CD_FPUSH){ol("daddiu $sp, $sp, -8");ol("sdc1 $f0, 0($sp)");}
  else if(this->code==CD_FPOP){ol("ldc1 $f2, 0($sp)");ol("daddiu $sp, $sp, 8");}
  else if(this->code==CD_FADD)ol("add.d $f0, $f2, $f0");
  else if(this->code==CD_FSUB)ol("sub.d $f0, $f2, $f0");   /* left-right */
  else if(this->code==CD_FMUL)ol("mul.d $f0, $f2, $f0");
  else if(this->code==CD_FDIV)ol("div.d $f0, $f2, $f0");   /* left/right */
  else if(this->code==CD_I2F){ol("dmtc1 $2, $f0");ol("cvt.d.l $f0, $f0");}  /* promote right */
  else if(this->code==CD_I2F1){ol("dmtc1 $3, $f2");ol("cvt.d.l $f2, $f2");} /* promote left */
  else if(this->code==CD_U2F)mipsu2f("$2","$f0");
  else if(this->code==CD_U2F1)mipsu2f("$3","$f2");
  else if(this->code==CD_FCMP)
  {
    if(this->arg==FCMP_EQ){ol("c.eq.d $f2, $f0");ol("li $2, 1");ol("movf $2, $0, $fcc0");}
    else if(this->arg==FCMP_NE){ol("c.eq.d $f2, $f0");ol("li $2, 1");ol("movt $2, $0, $fcc0");}
    else if(this->arg==FCMP_GT){ol("c.lt.d $f0, $f2");ol("li $2, 1");ol("movf $2, $0, $fcc0");}
    else if(this->arg==FCMP_LT){ol("c.lt.d $f2, $f0");ol("li $2, 1");ol("movf $2, $0, $fcc0");}
    else if(this->arg==FCMP_GE){ol("c.le.d $f0, $f2");ol("li $2, 1");ol("movf $2, $0, $fcc0");}
    else {ol("c.le.d $f2, $f0");ol("li $2, 1");ol("movf $2, $0, $fcc0");}
  }
  else if(this->code==CD_FBOOL)
  {ol("dmtc1 $0, $f4");ol("c.eq.d $f0, $f4");ol("li $2, 1");ol("movt $2, $0, $fcc0");}
  else if(this->code==CD_FNEG)ol("neg.d $f0, $f0");
  else if(this->code==CD_FINC){ol("li $2, 1");ol("dmtc1 $2, $f4");ol("cvt.d.l $f4, $f4");ol("add.d $f0, $f0, $f4");}
  else if(this->code==CD_FDEC){ol("li $2, 1");ol("dmtc1 $2, $f4");ol("cvt.d.l $f4, $f4");ol("sub.d $f0, $f0, $f4");}
  else if(this->code==CD_FLDLOCS)            /* 4-byte float: load + widen */
  {framemem_mips("lwc1","$f4",this->arg);ol("cvt.d.s $f0, $f4");}
  else if(this->code==CD_FLDGLBS)
  {gaddr_mips("$12",this->str,this->arg);ol("lwc1 $f4, 0($12)");ol("cvt.d.s $f0, $f4");}
  else if(this->code==CD_FSTLOCS)            /* narrow into $f4 (preserve $f0) */
  {ol("cvt.s.d $f4, $f0");framemem_mips("swc1","$f4",this->arg);}
  else if(this->code==CD_FSTGLBS)
  {ol("cvt.s.d $f4, $f0");gaddr_mips("$12",this->str,this->arg);ol("swc1 $f4, 0($12)");}
  else if(this->code==CD_FLBR)ptrmem_mips("ldc1","$f0","$2",this->arg);
  else if(this->code==CD_FLBRS)
  {ptrmem_mips("lwc1","$f4","$2",this->arg);ol("cvt.d.s $f0, $f4");}
  else if(this->code==CD_FSTBR2)ptrmem_mips("sdc1","$f0","$3",this->arg);
  else if(this->code==CD_FSTBR2S)
  {ol("cvt.s.d $f4, $f0");ptrmem_mips("swc1","$f4","$3",this->arg);}
  else if((this->code>=CD_FLDLIT)&&(this->code<=CD_FSTBR2S))
  error("mips: this FP opcode is not used (FP args go in integer registers)");
  else if(this->code==CD_IGNORE)
  ;
  else
  {fprintf(stderr,"%d ",this->code);error("unknown opcode (mips)");}
}
/* ===================== PPC64LE (POWER, 64-bit, little-endian) backend ======
   ELFv2. r3 = accumulator (RG_A), r4 = 2nd operand (RG_D); r11/r12 = scratch
   (the helpers hardcode them, clear of every IR-destination register); r31 =
   frame pointer, r1 = stack (16-byte aligned at every call boundary), r2 = TOC,
   r0 = LR save / literal zero. Integer args r3..r10, FP args travel as raw bits
   in those same integer registers (the variadic convention -- what printf
   reads -- exactly like riscv/mips), return r3 (int) / f1 (double). FP ops use
   f1 = accumulator (also the ELFv2 double return register), f2 = 2nd operand,
   f0/f3 = conversion scratch. Every function opens with gcc's TOC pair anchored
   at a self-emitted .LCF<n> label so libc calls work in a static non-PIC
   executable (the linker relaxes the pair to an absolute lis/addi of .TOC.).
   Integer/pointer + full double FP; conversions and compares use VSX/isel
   (POWER7+). Operand order matches the sibling RISC backends: for a binary op
   the LEFT operand is r2nd (RG_D) and the RIGHT is the accumulator (RG_A), the
   result lands in the accumulator (see the x86cmp/armcmpset comments). */
var ppc64_tocid:int;   /* unique .LCF<n> TOC-anchor label, one per function */
func ppc64arg(i:int)   /* ELFv2 integer argument registers r3..r10 */
{
  if(i==0)return "3";
  else if(i==1)return "4";
  else if(i==2)return "5";
  else if(i==3)return "6";
  else if(i==4)return "7";
  else if(i==5)return "8";
  else if(i==6)return "9";
  else if(i==7)return "10";
  error("ppc64: more than 8 register arguments not supported");
  return "3";
}
func loadimm_ppc64(reg:*char,val:int)
{
  /* Load a 32-bit-representable immediate, sign-extended to 64 bits. li covers
     the 16-bit signed range; larger values go through lis+oris+ori. As in
     loadimm_arm64 we deliberately rely on every literal fitting 32 bits (the
     bootstrap stage-0 uses 32-bit int), so no >>32 chunk is emitted. */
  if((val>=(0-32768))&&(val<32768))
  {ot("li ");outstr(reg);outstr(", ");outdec(val);nl();return ;}
  ot("lis ");outstr(reg);outstr(", ");outdec((val>>16)&65535);nl();
  ot("oris ");outstr(reg);outstr(", ");outstr(reg);outstr(", ");
  outdec((val>>16)&65535);nl();
  ot("ori ");outstr(reg);outstr(", ");outstr(reg);outstr(", ");
  outdec(val&65535);nl();
}
func addimm_ppc64(dst:*char,src:*char,val:int)
{
  /* dst = src + val (val may be negative); addi has a 16-bit signed immediate,
     scratch r12 for bigger (distinct from the r11 address scratch). */
  if((val>=(0-32768))&&(val<32768))
  {ot("addi ");outstr(dst);outstr(", ");outstr(src);outstr(", ");outdec(val);nl();}
  else
  {
    loadimm_ppc64("12",val);
    ot("add ");outstr(dst);outstr(", ");outstr(src);outstr(", 12");nl();
  }
}
func gaddr_ppc64(reg:*char,name:*char,off:int)
{
  /* reg = &name[+off]: the 6-instruction absolute-address sequence for a static
     non-PIC executable (addis with an r0 base acts as li for @highest).
     The last step is ORI, not ADDI: addi sign-extends its 16-bit immediate,
     so a @l part >= 0x8000 subtracted and landed the address 0x10000 low
     (matmul bench: a[] at 0x1016f360 built as 0x1015f360, overlapping c[]).
     ori zero-extends, exact once the upper 48 bits are in place. */
  ot("addis ");outstr(reg);outstr(", 0, ");outname(name);outstr("@highest");nl();
  ot("addi ");outstr(reg);outstr(", ");outstr(reg);outstr(", ");outname(name);outstr("@higher");nl();
  ot("sldi ");outstr(reg);outstr(", ");outstr(reg);outstr(", 16");nl();
  ot("addi ");outstr(reg);outstr(", ");outstr(reg);outstr(", ");outname(name);outstr("@h");nl();
  ot("sldi ");outstr(reg);outstr(", ");outstr(reg);outstr(", 16");nl();
  ot("ori ");outstr(reg);outstr(", ");outstr(reg);outstr(", ");outname(name);outstr("@l");nl();
  if(off)addimm_ppc64(reg,reg,off);
}
func gaddr_lab_ppc64(reg:*char,idx:int)
{
  /* reg = &.LF<idx>: the float-literal pool label (dumpfloats emits
     `.LF<i>: .double` in .rodata). Static non-PIC absolute-address sequence;
     `la` is not accepted by this gas. The @highest/@higher/@h/@l modifiers
     resolve against a local .LF label (run-verified under qemu). The final
     @l step is ORI so a low half >= 0x8000 is not sign-extended (see
     gaddr_ppc64). */
  ot("addis ");outstr(reg);outstr(", 0, .LF");outdec(idx);outstr("@highest");nl();
  ot("addi ");outstr(reg);outstr(", ");outstr(reg);outstr(", .LF");outdec(idx);outstr("@higher");nl();
  ot("sldi ");outstr(reg);outstr(", ");outstr(reg);outstr(", 16");nl();
  ot("addi ");outstr(reg);outstr(", ");outstr(reg);outstr(", .LF");outdec(idx);outstr("@h");nl();
  ot("sldi ");outstr(reg);outstr(", ");outstr(reg);outstr(", 16");nl();
  ot("ori ");outstr(reg);outstr(", ");outstr(reg);outstr(", .LF");outdec(idx);outstr("@l");nl();
}
func gaddr_lit_ppc64(reg:*char,off:int)
{
  /* reg = &.L<stlab>[+off]: the string-literal pool base (dumplits emits it at
     printlab(stlab)). Static non-PIC absolute-address sequence; the
     @highest/@higher/@h/@l modifiers resolve against the local .L label the
     same way they do for the .LF float-pool labels. Final @l step is ORI
     (see gaddr_ppc64). */
  ot("addis ");outstr(reg);outstr(", 0, ");printlab(stlab);outstr("@highest");nl();
  ot("addi ");outstr(reg);outstr(", ");outstr(reg);outstr(", ");printlab(stlab);outstr("@higher");nl();
  ot("sldi ");outstr(reg);outstr(", ");outstr(reg);outstr(", 16");nl();
  ot("addi ");outstr(reg);outstr(", ");outstr(reg);outstr(", ");printlab(stlab);outstr("@h");nl();
  ot("sldi ");outstr(reg);outstr(", ");outstr(reg);outstr(", 16");nl();
  ot("ori ");outstr(reg);outstr(", ");outstr(reg);outstr(", ");printlab(stlab);outstr("@l");nl();
  if(off)addimm_ppc64(reg,reg,off);
}
func framemem_ppc64(op:*char,reg:*char,off:int)
{
  /* op reg, off(r31); compute the address in r11 when off exceeds 16 bits */
  if((off>=(0-32768))&&(off<32768))
  {ot(op);outstr(" ");outstr(reg);outstr(", ");outdec(off);outstr("(31)");nl();}
  else
  {addimm_ppc64("11","31",off);ot(op);outstr(" ");outstr(reg);outstr(", 0(11)");nl();}
}
func ptrmem_ppc64(op:*char,reg:*char,base:*char,off:int)
{
  /* op reg, off(base); fold a large off into the base via r11 */
  if((off>=(0-32768))&&(off<32768))
  {ot(op);outstr(" ");outstr(reg);outstr(", ");outdec(off);outstr("(");outstr(base);outstr(")");nl();}
  else
  {addimm_ppc64("11",base,off);ot(op);outstr(" ");outstr(reg);outstr(", 0(11)");nl();}
}
/* Integer compare -> 0/1 in the accumulator. UPLNC puts the LEFT operand in
   r2nd (RG_D/r4) and the RIGHT in the accumulator (r3), so we compare r2nd
   against r3. Positive conditions (lt/gt/eq) load r11=0,r12=1 and isel picks
   r12 when true; negated forms (le/ge/ne) load r11=1 and isel picks r0 (=0)
   when true, leaving r11 (=1) otherwise. BO: lt=0, gt=1, eq=2 (cr0). Unsigned
   uses cmpld; eq is sign-agnostic so cmpd suffices. Verified under qemu. */
func ppc64cmpset(this:*scode,bo:int,negp:int,unsp:int)
{
  ot("li 11,");outdec(negp?1:0);nl();
  if(!negp){ot("li 12,1");nl();}
  ot(unsp?"cmpld 0, ":"cmpd 0, ");outstr(r2nd(this));outstr(", 3");nl();
  ot("isel 3, ");outstr(negp?"0":"12");outstr(", 11, ");outdec(bo);nl();
}
func xmulreg_ppc64(k:int,s:*char)
{
  var int:l;
  if(k==1)return ;
  if(k==0){ot("li ");outstr(s);outstr(", 0");nl();return ;}
  l=1;
  while(l<31)if(k==(1<<l))
  {ot("sldi ");outstr(s);outstr(", ");outstr(s);outstr(", ");outdec(l);nl();return ;}
  else l++;
  loadimm_ppc64("12",k);
  ot("mulld ");outstr(s);outstr(", ");outstr(s);outstr(", 12");nl();
}
func xdivconst_ppc64(k:int)
{
  var int:l;
  if(k==1)return ;
  if(!k){error("division by zero");return ;}
  l=1;
  while(l<31)if(k==(1<<l))
  {ot("srdi 3, 3, ");outdec(l);nl();return ;}   /* srdi, NOT srad: gas reads
     `srad 3, 3, <imm>` as the register form and shifts by r3's own value */
  else l++;
  loadimm_ppc64("12",k);
  ol("divd 3, 3, 12");   /* quotient straight to RT=r3 */
}
func cd_write_ppc64(*scode:this)
{
  if(this->code==CD_ZCALL)
  {
    /* ELFv2 global entry: the callee sets up its own TOC, so a plain `bl` is
       enough. The extsw after getchar/getc/fgetc is a redundant guard we
       keep: the ELFv2 ABI's "Return Values" section already requires the
       callee to place a char/short/int result in r3 "sign extended or zero
       extended to 64 bits where necessary", and glibc's getchar complies --
       `extsw r3,r29` before every blr. (The guard was added on the mistaken
       assumption that ELFv2 leaves the upper half of r3 undefined; it is
       harmless, so it stays.)
       The nop after the call is the linker's TOC-restore slot: calls to
       IFUNC libc symbols (strncpy/strcat/... -- glibc picks an optimized
       variant at startup) go through a PLT stub even in a static link, the
       stub clobbers r2, and the linker restores it HERE. Without the nop the
       link fails: "call to `strncpy' lacks nop, can't restore toc". gcc
       emits the same nop after every external call. */
    ot("bl ");outname(this->str);nl();
    ol("nop");
    if(this->str)
    if(strid(this->str,"getchar")||strid(this->str,"getc")||strid(this->str,"fgetc"))
    ol("extsw 3, 3");
  }
  else if(this->code==CD_ICALL)
  {
    /* the callee address was pushed below the args; r11 is scratch, not an arg
       register, and untouched by CD_MARSHAL. */
    ot("ld 11, ");outdec(this->arg);outstr("(1)");nl();
    ol("mtctr 11");
    ol("bctrl");   /* bctr does NOT set LR -- the callee's mflr would then
                      save the CALLER's stale return address and blr into the
                      caller's caller. gcc emits bctrl here for the same reason. */
    ol("nop");     /* same TOC-restore slot as the bl above */
  }
  else if(this->code==CD_SPILLARGS)
  {
    /* callee prologue: spill the incoming arg registers to their param slots
       (prom_shift-8, prom_shift-16, ...), so params resolve as ordinary slots.
       FP args already travel as raw bits in these integer registers. */
    var int:i;
    for(i=0;i<this->arg;i++)
    framemem_ppc64("std",ppc64arg(i),prom_shift-(i+1)*target.wordsize);
  }
  else if(this->code==CD_MARSHAL)
  {
    /* caller: load the pushed args (16-byte slots) into r3..r10 */
    var int:i;
    for(i=0;i<this->arg;i++)
    ptrmem_ppc64("ld",ppc64arg(i),"1",i*target.stackslot);
  }
  else if(this->code==CD_LAB)
  {printlab(this->arg);col();nl();}
  else if(this->code==CD_JUMP)
  {ot("b ");printlab(this->arg);nl();}
  else if(this->code==CD_TESTJUMP)
  {ol("cmpdi 3, 0");ot("beq ");printlab(this->arg);nl();}
  else if(this->code==CD_TESTNEJUMP)
  {ol("cmpdi 3, 0");ot("bne ");printlab(this->arg);nl();}
  else if(this->code==CD_NEG)ol("neg 3, 3");
  else if(this->code==CD_LNOT)   /* (r3 == 0) ? 1 : 0 -- cntlzd+srdi idiom */
  {ol("cntlzd 11, 3");ol("srdi 3, 11, 6");}
  else if(this->code==CD_BYTECONV)
  {
    /* sign: extsb; zero: clrldi keeps only the low byte (sldi/srad cannot take
       a 56 shift -- their immediate field is 0-31). Run-verified under qemu. */
    if(this->arg)ol("extsb 3, 3");
    else ol("clrldi 3, 3, 56");
  }
  else if(this->code==CD_BNOT)ol("not 3, 3");
  else if(this->code==CD_EQ)ppc64cmpset(this,2,0,0);
  else if(this->code==CD_NEQ)ppc64cmpset(this,2,1,0);
  else if(this->code==CD_ZGE)ppc64cmpset(this,0,1,0);
  else if(this->code==CD_UGE)ppc64cmpset(this,0,1,1);
  else if(this->code==CD_ZLE)ppc64cmpset(this,1,1,0);
  else if(this->code==CD_ULE)ppc64cmpset(this,1,1,1);
  else if(this->code==CD_ZLT)ppc64cmpset(this,0,0,0);
  else if(this->code==CD_ULT)ppc64cmpset(this,0,0,1);
  else if(this->code==CD_ZGT)ppc64cmpset(this,1,0,0);
  else if(this->code==CD_UGT)ppc64cmpset(this,1,0,1);
  else if(this->code==CD_BOR2REGS)op3("or ","3","3",r2nd(this));
  else if(this->code==CD_BXOR2REGS)op3("xor ","3","3",r2nd(this));
  else if(this->code==CD_BAND2REGS)op3("and ","3","3",r2nd(this));
  else if(this->code==CD_ADD2REGS)op3("add ","3","3",r2nd(this));
  else if(this->code==CD_SUB2REGS)op3("subf ","3","3",r2nd(this));   /* left-right: subf rA,rS,rB = rB - rS, so r3 = r4 - r3 */
  else if(this->code==CD_MUL2REGS)op3("mulld ","3","3",r2nd(this));
  else if(this->code==CD_DIV2REGS)op3("divd ","3",r2nd(this),"3");   /* left/right: r3 = r4 / r3 */
  else if(this->code==CD_MOD2REGS)                                    /* left%right */
  {op3("divd ","11",r2nd(this),"3");op3("mulld ","11","11","3");op3("subf ","3","11",r2nd(this));}
  else if(this->code==CD_UDIV2REGS)op3("divdu ","3",r2nd(this),"3"); /* unsigned left/right */
  else if(this->code==CD_UMOD2REGS)                                   /* unsigned left%right */
  {op3("divdu ","11",r2nd(this),"3");op3("mulld ","11","11","3");op3("subf ","3","11",r2nd(this));}
  else if(this->code==CD_STKENTER)
  {
    var int:i;var int:frame;
    /* gcc's TOC pair FIRST, anchored at a self-emitted .LCF<n> at function
       offset 0 -- the linker relaxes it to an absolute .TOC. load, so r2 is
       correct regardless of the runtime r12 and libc calls work. */
    ppc64_tocid=ppc64_tocid+1;
    ot(".LCF");outdec(ppc64_tocid);col();nl();
    ot("addis 2, 12, .TOC.-.LCF");outdec(ppc64_tocid);outstr("@ha");nl();
    ot("addi 2, 2, .TOC.-.LCF");outdec(ppc64_tocid);outstr("@l");nl();
    ol("mflr 0");
    ol("std 0, 16(1)");
    cfi1("def_cfa_offset",24);
    ol("std 31, -8(1)");
    cfi2("offset",31,-8);
    /* fp-anchored model, the same one %rbp/x29/s0/$fp use on the other four
       targets: r31 becomes the entry-sp save area (stdu 16 for the r31 save;
       the LR lives in the 16(r1) slot above the entry sp, the ELFv2 standard
       slot), the promoted registers go in [r31+prom_shift, r31), and the
       frontend's negative frame offsets -- which the promotion pass shifted
       by prom_shift -- are then relative to r31. CD_MODSTK grows sp below
       them for the locals. The old code set r31 to the bottom of a combined
       save+RG_N frame instead, so every local landed below sp and callees
       clobbered them (calc.e readline: nul/over read back as garbage). */
    ol("stdu 1, -16(1)");
    cfi1("def_cfa_offset",24);
    ol("mr 31, 1");
    cfi1("def_cfa_register",31);
    if(prom_shift)addimm_ppc64("1","1",prom_shift);
    for(i=0;i<prom_nreg;i++)
    {
      framemem_ppc64("std",regnames[RG_N0+i],prom_shift+i*target.wordsize);
      cfi2("offset",dwfnsave(i),prom_shift+i*target.wordsize-24);
    }
  }
  else if(this->code==CD_STKLEAVE)
  {
    var int:i;
    cfi("remember_state");
    for(i=0;i<prom_nreg;i++)
    framemem_ppc64("ld",regnames[RG_N0+i],prom_shift+i*target.wordsize);
    /* Restore order: promoted regs from the save area (r31-relative), then
       sp = r31 + 16 -- the entry sp, which drops every CD_MODSTK growth --
       and only then LR and r31 from the entry-r1 slots: the r31 save lives
       at -8 of OLD r1 and the LR at 16 of OLD r1, both addressed through
       the entry-sp r1. (sp must be rebuilt from OUR r31 before that r31 is
       overwritten with the caller's.) */
    cfi1("def_cfa_offset",24);
    ol("addi 1, 31, 16");
    ol("ld 0, 16(1)");
    ol("mtlr 0");
    ol("ld 31, -8(1)");
    cfi2("def_cfa",1,16);
    cfi1("restore",0);
    cfi1("restore",31);
  }
  else if(this->code==CD_INCREG)
  {if(this->arg>0)addimm_ppc64("3","3",this->arg);}
  else if(this->code==CD_DECREG)
  {if(this->arg>0)addimm_ppc64("3","3",0-this->arg);}
  else if((this->code==CD_MODSTK)||(this->code==CD_CALLPAD))
  {
    var int:a;
    a=this->arg;if(a<0)a=0-a;
    a=(a+target.stackslot-1)/target.stackslot*target.stackslot;   /* keep sp aligned */
    if(this->arg>0)addimm_ppc64("1","1",a);
    else if(this->arg<0)addimm_ppc64("1","1",0-a);
  }
  else if(this->code==CD_SHL)op3("sld ","3",r2nd(this),"3");
  else if(this->code==CD_ASR)op3("srad ","3",r2nd(this),"3");
  else if(this->code==CD_SHR)op3("srd ","3",r2nd(this),"3");
  else if(this->code==CD_MULREG)xmulreg_ppc64(this->arg,regnames[this->reg]);
  else if(this->code==CD_DIVCONST)xdivconst_ppc64(this->arg);
  else if(this->code==CD_PUSH){ol("stdu 1, -16(1)");ol("std 3, 0(1)");}
  else if(this->code==CD_POP){ol("ld 4, 0(1)");ol("addi 1, 1, 16");}
  else if(this->code==CD_MOVAD)ol("mr 4, 3");
  else if(this->code==CD_MOVR)   /* dst, src */
  movins("mr ",regnames[this->reg],regnames[this->arg]);
  else if(this->code==CD_RET){ol("blr");cfi("restore_state");}
  else if(this->code==CD_LDLIT)   /* address of the string-literal pool + offset */
  {gaddr_lit_ppc64(regnames[this->reg],this->arg);}
  else if(this->code==CD_LDN)
  {if(this->arg==0){ol("li 3, 0");if(regnames[this->reg]!="3")movins("mr ",regnames[this->reg],"3");}
    else loadimm_ppc64(regnames[this->reg],this->arg);}
  else if(this->code==CD_LDNW)   /* wide literal: load the .LF<arg> .quad pool
                                     entry -- gas `li` here takes only a 16-bit
                                     immediate, unlike x86 movabsq / mips dli */
  {gaddr_lab_ppc64("11",this->arg);ot("ld ");outstr(regnames[this->reg]);ot(", 0(11)");nl();}
  else if(this->code==CD_LDA)gaddr_ppc64(regnames[this->reg],this->str,this->arg);
  else if(this->code==CD_LEA)addimm_ppc64(regnames[this->reg],"31",this->arg);
  else if(this->code==CD_STOW)
  {gaddr_ppc64("11",this->str,this->arg);ol("std 3, 0(11)");}
  else if(this->code==CD_STOB)
  {gaddr_ppc64("11",this->str,this->arg);ol("stb 3, 0(11)");}
  else if(this->code==CD_STOW2)ptrmem_ppc64("std","3","4",this->arg);
  else if(this->code==CD_STOB2)ptrmem_ppc64("stb","3","4",this->arg);
  else if(this->code==CD_STLW)framemem_ppc64("std","3",this->arg);
  else if(this->code==CD_STLB)framemem_ppc64("stb","3",this->arg);
  else if(this->code==CD_LBRB)   /* sign-extended byte load: lbz + extsb (no `lb` on ppc64) */
  {ptrmem_ppc64("lbz","3","3",this->arg);ol("extsb 3, 3");}
  else if(this->code==CD_LBRW)ptrmem_ppc64("ld","3","3",this->arg);
  else if(this->code==CD_LBRA)addimm_ppc64("3","3",this->arg);
  else if(this->code==CD_LDW)
  {gaddr_ppc64("11",this->str,this->arg);ot("ld ");outstr(regnames[this->reg]);outstr(", 0(11)");nl();}
  else if(this->code==CD_LDB)   /* signed global byte: lbz + extsb */
  {gaddr_ppc64("11",this->str,this->arg);
    ot("lbz ");outstr(regnames[this->reg]);outstr(", 0(11)");nl();
    ot("extsb ");outstr(regnames[this->reg]);outstr(", ");outstr(regnames[this->reg]);nl();}
  else if(this->code==CD_LDLW)framemem_ppc64("ld",regnames[this->reg],this->arg);
  else if(this->code==CD_LDLB)   /* signed local byte: lbz + extsb (cf. ldrsb/lb) */
  {framemem_ppc64("lbz",regnames[this->reg],this->arg);
    movins("extsb ",regnames[this->reg],regnames[this->reg]);}
  else if(this->code==CD_LDBU)   /* unsigned char: zero-extend (lbz) */
  {gaddr_ppc64("11",this->str,this->arg);ot("lbz ");outstr(regnames[this->reg]);outstr(", 0(11)");nl();}
  else if(this->code==CD_LDLBU)framemem_ppc64("lbz",regnames[this->reg],this->arg);
  else if(this->code==CD_LBRBU)ptrmem_ppc64("lbz","3","3",this->arg);
  /* ---- PPC64LE floating point (ELFv2): f1 = accumulator (also the double
     return register, so `return d` needs no move), f2 = 2nd operand, f0/f3 =
     conversion scratch. FP args are raw bits in the integer registers (the
     variadic convention), so they reuse the integer marshaling above. ---- */
  else if(this->code==CD_FLDLIT)
  {gaddr_lab_ppc64("11",this->arg);ol("lfd 1, 0(11)");}
  else if(this->code==CD_F2I){ol("fctidz 0, 1");ol("mfvsrd 3, 0");}   /* double->long, trunc */
  else if(this->code==CD_FLDLOC)framemem_ppc64("lfd","1",this->arg);
  else if(this->code==CD_FLDGLB)
  {gaddr_ppc64("11",this->str,this->arg);ol("lfd 1, 0(11)");}
  else if(this->code==CD_FSTLOC)framemem_ppc64("stfd","1",this->arg);
  else if(this->code==CD_FSTGLB)
  {gaddr_ppc64("11",this->str,this->arg);ol("stfd 1, 0(11)");}
  else if(this->code==CD_FPUSH){ol("stdu 1, -16(1)");ol("stfd 1, 0(1)");}
  else if(this->code==CD_FPOP){ol("lfd 2, 0(1)");ol("addi 1, 1, 16");}
  else if(this->code==CD_FADD)ol("fadd 1, 2, 1");
  else if(this->code==CD_FSUB)ol("fsub 1, 2, 1");   /* left-right: fsub fA,fS,fB = fS - fB, so f1 = f2 - f1 */
  else if(this->code==CD_FMUL)ol("fmul 1, 2, 1");
  else if(this->code==CD_FDIV)ol("fdiv 1, 2, 1");   /* left/right: f1 = f2 / f1 */
  else if(this->code==CD_I2F){ol("mtvsrd 1, 3");ol("fcfid 1, 1");}   /* promote right (signed) */
  else if(this->code==CD_I2F1){ol("mtvsrd 2, 4");ol("fcfid 2, 2");}  /* promote left (signed) */
  else if(this->code==CD_U2F){ol("mtvsrd 1, 3");ol("fcfidu 1, 1");}  /* unsigned: hardware convert */
  else if(this->code==CD_U2F1){ol("mtvsrd 2, 4");ol("fcfidu 2, 2");}
  else if(this->code==CD_FCMP)
  {
    /* fcmpu 0, f2, f1 compares left(f2) vs right(f1); mfcr 128 pulls cr0's bits
       down, rlwinm picks the field bit. fne = eq-shape inverted; fle/fge pre-or
       the neighbouring bit in with cror. Result 0/1 in the int accumulator r3. */
    ol("fcmpu 0, 2, 1");
    if(this->arg==FCMP_LE)ol("cror 2, 0, 2");
    else if(this->arg==FCMP_GE)ol("cror 2, 1, 2");
    if(this->arg==FCMP_NE){ol("mfcr 11, 128");ol("rlwinm 11, 11, 3, 1");ol("xori 3, 11, 1");}
    else
    {
      var int:bit;
      if(this->arg==FCMP_LT)bit=1;
      else if(this->arg==FCMP_GT)bit=2;
      else bit=3;   /* EQ, LE, GE all read the EQ bit after the cror */
      ol("mfcr 11, 128");
      ot("rlwinm 3, 11, ");outdec(bit);outstr(", 1");nl();
    }
  }
  else if(this->code==CD_FBOOL)   /* (f1 != 0.0) */
  {
    /* Compare the value against a materialized 0.0, not against itself:
       fcmpu 0, 1, 1 always reports "equal", so every FP truthiness test
       read as false (fp_bool.e lost the !z branch). li+mtvsrd puts the
       raw bits of r11=0 into f0, which is +0.0. */
    ol("li 11, 0");ol("mtvsrd 0, 11");
    ol("fcmpu 0, 1, 0");
    /* mfocrf 128 puts cr0 in bits 28-31; the EQ bit is raw bit 29, so
       rotate left 3 lands it in bit 0 (MB=1 keeps it); xori inverts EQ
       into "value != 0.0". Verified bit-exact under qemu. */
    ol("mfcr 11, 128");ol("rlwinm 11, 11, 3, 1");ol("xori 3, 11, 1");
  }
  else if(this->code==CD_FNEG)ol("fneg 1, 1");
  else if(this->code==CD_FINC){ol("fmr 3, 1");ol("li 2, 1");ol("mtvsrd 2, 2");ol("fcfid 2, 2");ol("fadd 1, 3, 2");}
  else if(this->code==CD_FDEC){ol("fmr 3, 1");ol("li 2, 1");ol("mtvsrd 2, 2");ol("fcfid 2, 2");ol("fsub 1, 3, 2");}
  else if(this->code==CD_FLDLOCS)            /* 4-byte float: lfs widens single->double in place */
  {framemem_ppc64("lfs","1",this->arg);}
  else if(this->code==CD_FLDGLBS)
  {gaddr_ppc64("11",this->str,this->arg);ol("lfs 1, 0(11)");}
  else if(this->code==CD_FSTLOCS)            /* narrow the double into a float slot */
  {ol("frsp 3, 1");framemem_ppc64("stfs","3",this->arg);}
  else if(this->code==CD_FSTGLBS)
  {ol("frsp 3, 1");gaddr_ppc64("11",this->str,this->arg);ol("stfs 3, 0(11)");}
  else if(this->code==CD_FLBR)ptrmem_ppc64("lfd","1","3",this->arg);
  else if(this->code==CD_FLBRS)
  {ptrmem_ppc64("lfs","1","3",this->arg);}
  else if(this->code==CD_FSTBR2)ptrmem_ppc64("stfd","1","4",this->arg);
  else if(this->code==CD_FSTBR2S)
  {ol("frsp 3, 1");ptrmem_ppc64("stfs","3","4",this->arg);}
  else if(this->code==CD_MARGINT)
  ptrmem_ppc64("ld",ppc64arg(this->reg),"1",this->arg);
  else if(this->code==CD_MARGFP)   /* FP args are raw bits in integer regs */
  ptrmem_ppc64("ld",ppc64arg(this->reg),"1",this->arg);
  else if(this->code==CD_SARGINT)
  framemem_ppc64("std",ppc64arg(this->reg),this->arg);
  else if(this->code==CD_SARGFP)
  framemem_ppc64("std",ppc64arg(this->reg),this->arg);
  else if(this->code==CD_IGNORE)
  ;
  else
  {fprintf(stderr,"%d ",this->code);error("unknown opcode (ppc64)");}
}
func cd_write_i386(*scode:this)
{
  if(this->code==CD_ZCALL)
  {
    ot("call ");
    outname(this->str);
    nl();
  }
  else if(this->code==CD_ICALL)
  {
    /* cdecl: args are on the stack; the callee address sits just below them */
    ot("movl ");outdec(this->arg);outstr("(%esp), %ecx");nl();
    ol("call *%ecx");
  }
  else if(this->code==CD_LAB)
  {
    printlab(this->arg);
    col();
    nl();
  }
  else if(this->code==CD_JUMP)
  {
    ot("jmp ");
    printlab(this->arg);
    nl();
  }
  else if(this->code==CD_TESTJUMP)
  {
    ol("testl %eax, %eax");
    ot("je");
    tab();
    printlab(this->arg);
    nl();
  }
  else if(this->code==CD_TESTNEJUMP)
  {
    ol("testl %eax, %eax");
    ot("jne");
    tab();
    printlab(this->arg);
    nl();
  }
  else if(this->code==CD_NEG)
  {
    ol("negl %eax");
  }
  else if(this->code==CD_LNOT)
  {
    ol("testl %eax,%eax");
    ol("sete %al");
    ol("movzbl %al, %eax");
  }
  else if(this->code==CD_BYTECONV)
  {
    if(this->arg)ol("movsbl %al, %eax");
    else ol("movzbl %al, %eax");
  }
  else if(this->code==CD_BNOT)
  {
    ol("notl %eax");
  }
  else if(this->code==CD_EQ)x86cmp(this,"cmpl","%eax","e","movzbl");
  else if(this->code==CD_NEQ)x86cmp(this,"cmpl","%eax","ne","movzbl");
  else if(this->code==CD_ZGE)x86cmp(this,"cmpl","%eax","ge","movzbl");
  else if(this->code==CD_UGE)x86cmp(this,"cmpl","%eax","ae","movzbl");
  else if(this->code==CD_ZLE)x86cmp(this,"cmpl","%eax","le","movzbl");
  else if(this->code==CD_ULE)x86cmp(this,"cmpl","%eax","be","movzbl");
  else if(this->code==CD_ZLT)x86cmp(this,"cmpl","%eax","l","movzbl");
  else if(this->code==CD_ULT)x86cmp(this,"cmpl","%eax","b","movzbl");
  else if(this->code==CD_ZGT)x86cmp(this,"cmpl","%eax","g","movzbl");
  else if(this->code==CD_UGT)x86cmp(this,"cmpl","%eax","a","movzbl");
  else if(this->code==CD_BOR2REGS)movins("orl ",r2nd(this),"%eax");
  else if(this->code==CD_BXOR2REGS)movins("xorl ",r2nd(this),"%eax");
  else if(this->code==CD_BAND2REGS)movins("andl ",r2nd(this),"%eax");
  else if(this->code==CD_ADD2REGS)movins("addl ",r2nd(this),"%eax");
  else if(this->code==CD_SUB2REGS)              /* left-right; r2nd holds left */
  {movins("subl ","%eax",r2nd(this));movins("movl ",r2nd(this),"%eax");}
  else if(this->code==CD_MUL2REGS){ot("imull ");outstr(r2nd(this));nl();}
  else if(this->code==CD_DIV2REGS)              /* left/right; %ecx=divisor, %edx scratch */
  {movins("xchgl ","%eax",r2nd(this));movins("movl ",r2nd(this),"%ecx");
    ol("cltd");ol("idivl %ecx");}
  else if(this->code==CD_MOD2REGS)              /* left%right; remainder ends in %edx */
  {movins("xchgl ","%eax",r2nd(this));movins("movl ",r2nd(this),"%ecx");
    ol("cltd");ol("idivl %ecx");ol("movl %edx, %eax");}
  else if(this->code==CD_UDIV2REGS)             /* unsigned left/right */
  {movins("xchgl ","%eax",r2nd(this));movins("movl ",r2nd(this),"%ecx");
    ol("xorl %edx, %edx");ol("divl %ecx");}
  else if(this->code==CD_UMOD2REGS)             /* unsigned left%right */
  {movins("xchgl ","%eax",r2nd(this));movins("movl ",r2nd(this),"%ecx");
    ol("xorl %edx, %edx");ol("divl %ecx");ol("movl %edx, %eax");}
  /* ---- i386 64-bit long long: value in %edx:%eax, left operand on the stack -- */
  else if(this->code==CD_LDN64)
  {
    ot("movl $");outdec(this->arg);outstr(", %eax");nl();
    if(this->arg<0)ol("movl $-1, %edx");
    else ol("xorl %edx, %edx");
  }
  else if(this->code==CD_LDLW64)
  {
    ot("movl ");outdec(this->arg);outstr("(%ebp), %eax");nl();
    ot("movl ");outdec(this->arg+4);outstr("(%ebp), %edx");nl();
  }
  else if(this->code==CD_STLW64)
  {
    ot("movl %eax, ");outdec(this->arg);outstr("(%ebp)");nl();
    ot("movl %edx, ");outdec(this->arg+4);outstr("(%ebp)");nl();
  }
  else if(this->code==CD_LDW64)
  {
    ot("movl ");outname(this->str);if(this->arg){outstr("+");outdec(this->arg);}outstr(", %eax");nl();
    ot("movl ");outname(this->str);outstr("+");outdec(this->arg+4);outstr(", %edx");nl();
  }
  else if(this->code==CD_STOW64)
  {
    ot("movl %eax, ");outname(this->str);if(this->arg){outstr("+");outdec(this->arg);}nl();
    ot("movl %edx, ");outname(this->str);outstr("+");outdec(this->arg+4);nl();
  }
  else if(this->code==CD_PUSH64){ol("pushl %edx");ol("pushl %eax");}
  else if(this->code==CD_ADD64)
  {ol("addl (%esp), %eax");ol("adcl 4(%esp), %edx");ol("addl $8, %esp");}
  else if(this->code==CD_SUB64)
  {ol("negl %eax");ol("adcl $0, %edx");ol("negl %edx");
    ol("addl (%esp), %eax");ol("adcl 4(%esp), %edx");ol("addl $8, %esp");}
  else if(this->code==CD_NEG64)
  {ol("negl %eax");ol("adcl $0, %edx");ol("negl %edx");}
  else if(this->code==CD_LNOT64)
  {ol("orl %edx, %eax");ol("sete %al");ol("movzbl %al, %eax");}
  else if(this->code==CD_BNOT64)
  {ol("notl %eax");ol("notl %edx");}
  else if(this->code==CD_I2LL)
  {if(this->arg)ol("cltd");else ol("xorl %edx, %edx");}
  else if(this->code==CD_EQ64)lcmp64eq("e");
  else if(this->code==CD_NEQ64)lcmp64eq("ne");
  else if(this->code==CD_ZLT64)lcmp64lr("l");
  else if(this->code==CD_ZGE64)lcmp64lr("ge");
  else if(this->code==CD_ZGT64)lcmp64rl("l");
  else if(this->code==CD_ZLE64)lcmp64rl("ge");
  else if(this->code==CD_ULT64)lcmp64lr("b");
  else if(this->code==CD_UGE64)lcmp64lr("ae");
  else if(this->code==CD_UGT64)lcmp64rl("b");
  else if(this->code==CD_ULE64)lcmp64rl("ae");
  else if(this->code==CD_MUL64)
  {
    /* low 64 bits of A(stack)*B(%edx:%eax): a_lo=(%esp) a_hi=4(%esp) b_lo=%eax
       b_hi=%edx. cross = a_lo*b_hi + a_hi*b_lo (low 32), added to the high word of
       the full a_lo*b_lo product. Signedness is irrelevant to the low 64 bits. */
    ol("movl %eax, %ecx");        /* ecx = b_lo */
    ol("imull (%esp), %edx");     /* edx = b_hi*a_lo */
    ol("imull 4(%esp), %ecx");    /* ecx = b_lo*a_hi */
    ol("addl %edx, %ecx");        /* ecx = cross */
    ol("mull (%esp)");            /* edx:eax = b_lo*a_lo */
    ol("addl %ecx, %edx");        /* high += cross */
    ol("addl $8, %esp");
  }
  else if(this->code==CD_DIVMOD64)
  {
    /* cdecl call f(A,B): A(dividend) is on the stack, B(divisor) in %edx:%eax.
       Push B, then a copy of A on top, so the args land as f(A,B) -> %edx:%eax. */
    ol("pushl %edx");             /* b_hi */
    ol("pushl %eax");             /* b_lo ; A now at 8(%esp),12(%esp) */
    ol("pushl 12(%esp)");         /* a_hi */
    ol("pushl 12(%esp)");         /* a_lo ; args now [esp]=A, [esp+8]=B */
    ot("call ");outstr(this->str);nl();
    ol("addl $24, %esp");         /* pop 16 call args + the 8-byte A operand */
  }
  else if(this->code==CD_SHL64)
  llshift("shld %cl, %eax, %edx","sall %cl, %eax","movl %eax, %edx","xorl %eax, %eax");
  else if(this->code==CD_SHR64)
  llshift("shrd %cl, %edx, %eax","shrl %cl, %edx","movl %edx, %eax","xorl %edx, %edx");
  else if(this->code==CD_SAR64)
  llshift("shrd %cl, %edx, %eax","sarl %cl, %edx","movl %edx, %eax","sarl $31, %edx");
  else if(this->code==CD_BOR64)
  {ol("orl (%esp), %eax");ol("orl 4(%esp), %edx");ol("addl $8, %esp");}
  else if(this->code==CD_BXOR64)
  {ol("xorl (%esp), %eax");ol("xorl 4(%esp), %edx");ol("addl $8, %esp");}
  else if(this->code==CD_BAND64)
  {ol("andl (%esp), %eax");ol("andl 4(%esp), %edx");ol("addl $8, %esp");}
  else if(this->code==CD_INC64)
  {
    if(this->arg>0)
    {ot("addl $");outdec(this->arg);outstr(", %eax");nl();ol("adcl $0, %edx");}
  }
  else if(this->code==CD_DEC64)
  {
    if(this->arg>0)
    {ot("subl $");outdec(this->arg);outstr(", %eax");nl();ol("sbbl $0, %edx");}
  }
  else if(this->code==CD_TESTJUMP64)
  {
    ol("movl %eax, %ecx");ol("orl %edx, %ecx");
    ot("je");tab();printlab(this->arg);nl();
  }
  else if(this->code==CD_TESTNEJUMP64)
  {
    ol("movl %eax, %ecx");ol("orl %edx, %ecx");
    ot("jne");tab();printlab(this->arg);nl();
  }
  else if(this->code==CD_LBRW64)
  {
    ol("movl %eax, %ecx");
    ot("movl ");outdec(this->arg);outstr("(%ecx), %eax");nl();
    ot("movl ");outdec(this->arg+4);outstr("(%ecx), %edx");nl();
  }
  else if(this->code==CD_STOW264)
  {
    ol("movl (%esp), %ecx");
    ot("movl %eax, ");outdec(this->arg);outstr("(%ecx)");nl();
    ot("movl %edx, ");outdec(this->arg+4);outstr("(%ecx)");nl();
    ol("addl $4, %esp");
  }
  else if(this->code==CD_STKENTER)
  {
    ol("pushl %ebp");
    cfi1("def_cfa_offset",8);
    cfi2("offset",5,-8);
    ol("movl %esp, %ebp");
    cfi1("def_cfa_register",5);
  }
  else if(this->code==CD_STKLEAVE)
  {
    cfi("remember_state");
    ol("movl %ebp, %esp");
    ol("popl %ebp");
    cfi2("def_cfa",4,4);
    cfi1("restore",5);
  }
  else if(this->code==CD_SAVECSR)
  {
    ot("movl %ebx, ");outdec(this->arg);outstr("(%ebp)");nl();
    ot("movl %esi, ");outdec(this->arg+4);outstr("(%ebp)");nl();
    ot("movl %edi, ");outdec(this->arg+8);outstr("(%ebp)");nl();
    cfi2("offset",3,this->arg-8);
    cfi2("offset",6,this->arg+4-8);
    cfi2("offset",7,this->arg+8-8);
  }
  else if(this->code==CD_RESTCSR)
  {
    ot("movl ");outdec(this->arg);outstr("(%ebp), %ebx");nl();
    ot("movl ");outdec(this->arg+4);outstr("(%ebp), %esi");nl();
    ot("movl ");outdec(this->arg+8);outstr("(%ebp), %edi");nl();
  }
  else if(this->code==CD_INCREG)
  {
    if(this->arg>0)
    {
      if(this->arg<3)
      while(this->arg--)
      ol("incl %eax");
      else
      {
        ot("addl $");
        outdec(this->arg);
        outstr(", %eax");
        nl();
      }
    }
  }
  else if(this->code==CD_DECREG)
  {
    if(this->arg>0)
    {
      if(this->arg<3)
      while(this->arg--)
      ol("decl %eax");
      else
      {
        ot("subl $");
        outdec(this->arg);
        outstr(", %eax");
        nl();
      }
    }
  }
  else if(this->code==CD_MODSTK)
  {
    if(this->arg>0)
    {
      ot("addl $");
      outdec(this->arg);
      outasm(", %esp");
      nl();
    }
    else if(this->arg<0)
    {
      ot("subl $");
      outdec(-this->arg);
      outasm(", %esp");
      nl();
    }
  }
  else if(this->code==CD_SHL)            /* count in %cl, value (left) = r2nd */
  {ol("movl %eax, %ecx");movins("movl ",r2nd(this),"%eax");ol("sall %cl, %eax");}
  else if(this->code==CD_ASR)
  {ol("movl %eax, %ecx");movins("movl ",r2nd(this),"%eax");ol("sarl %cl, %eax");}
  else if(this->code==CD_SHR)
  {ol("movl %eax, %ecx");movins("movl ",r2nd(this),"%eax");ol("shrl %cl, %eax");}
  else if(this->code==CD_MULREG)
  {
    xmulreg(this->arg,this->reg[regnames]);
  }
  else if(this->code==CD_DIVCONST)
  {
    xdivconst(this->arg);
  }
  else if(this->code==CD_PUSH)
  {
    ol("pushl %eax");
  }
  else if(this->code==CD_POP)
  {
    ol("popl %edx");
  }
  else if(this->code==CD_MOVAD)
  ol("movl %eax, %edx");
  else if(this->code==CD_MOVR)   /* AT&T: src, dst */
  movins("movl ",regnames[this->arg],regnames[this->reg]);
  else if(this->code==CD_RET)
  {
    ol("ret");
    cfi("restore_state");
  }
  else if(this->code==CD_LDLIT)
  {
    ot("movl $");
    printlab(stlab);
    outstr("+");
    outdec(this->arg);
    outstr(", ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_LDN)
  {
    if(this->arg==0)
    {ot("xorl ");outstr(regnames[this->reg]);outstr(", ");outstr(regnames[this->reg]);nl();}
    else
    {
      ot("movl $");
      outdec(this->arg);
      outstr(", ");outstr(regnames[this->reg]);
      nl();
    }
  }
  else if(this->code==CD_LDNW)
  {
    /* wide literal on i386: the 64-bit value lands in %edx:%eax. dumpfloats
       emitted it as `.LF<arg>: .quad <text>` (the assembler computed the two's
       complement), so load its two little-endian words. */
    ot("movl .LF");outdec(this->arg);outstr(", %eax");nl();
    ot("movl .LF");outdec(this->arg);outstr("+4, %edx");nl();
  }
  else if(this->code==CD_LDA)
  {
    ot("movl $");
    outname(this->str);
    if(this->arg)
    {outasm("+");outdec(this->arg);}
    outasm(", ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_LEA)
  {
    ot("leal ");
    outdec(this->arg);
    outasm("(%ebp), ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_STOW)
  {
    ot("movl %eax, ");
    outname(this->str);
    if(this->arg)
    {outstr("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_STOB)
  {
    ot("movb %al, ");
    outname(this->str);
    if(this->arg)
    {outstr("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_STOB2)
  {
    ot("movb %al, ");
    outdec(this->arg);
    outstr("(%edx)");nl();
  }
  else if(this->code==CD_STOW2)
  {
    ot("movl %eax, ");
    outdec(this->arg);
    outstr("(%edx)");nl();
  }
  else if(this->code==CD_STLW)
  {
    ot("movl %eax, ");
    outdec(this->arg);outasm("(%ebp)");nl();
  }
  else if(this->code==CD_STLB)
  {
    ot("movb %al, ");
    outdec(this->arg);outasm("(%ebp)");nl();
  }
  else if(this->code==CD_LBRB)
  {
    ot("movsbl ");
    outdec(this->arg);
    outstr("(%eax), %eax");nl();
  }
  else if(this->code==CD_LBRBU)
  {
    ot("movzbl ");
    outdec(this->arg);
    outstr("(%eax), %eax");nl();
  }
  else if(this->code==CD_LBRW)
  {
    ot("movl ");
    outdec(this->arg);
    outstr("(%eax), %eax");nl();
  }
  else if(this->code==CD_LBRA)
  {
    ot("leal ");
    outdec(this->arg);
    outstr("(%eax), %eax");nl();
  }
  else if(this->code==CD_LDW)
  {
    ot("movl ");
    outname(this->str);
    if(this->arg)
    {
      outasm("+");
      outdec(this->arg);
    }
    outasm(", ");outstr(regnames[this->reg]);nl();
  }
  else if(this->code==CD_LDB)
  {
    ot("movsbl ");
    outname(this->str);
    if(this->arg)
    {
      outasm("+");
      outdec(this->arg);
    }
    outasm(", ");outstr(regnames[this->reg]);nl();
  }
  else if(this->code==CD_LDBU)   /* unsigned char: zero-extend */
  {
    ot("movzbl ");
    outname(this->str);
    if(this->arg)
    {
      outasm("+");
      outdec(this->arg);
    }
    outasm(", %eax");nl();
  }
  else if(this->code==CD_LDLW)
  {
    ot("movl ");
    outdec(this->arg);
    outasm("(%ebp), ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_LDLB)
  {
    ot("movsbl ");
    outdec(this->arg);
    outasm("(%ebp), ");outstr(regnames[this->reg]);
    nl();
  }
  else if(this->code==CD_LDLBU)
  {
    ot("movzbl ");
    outdec(this->arg);
    outasm("(%ebp), %eax");
    nl();
  }
  /* ---- i386 x87 floating point (M4 slice 6) -----------------------------
     The flat-register FP IR maps onto the x87 register stack with st(0) as the
     accumulator (mirroring %xmm0). Loads push (fld), stores pop (fstp), and
     binary-op operands spill to the integer stack via FPUSH/FPOP, so st depth
     stays <= 2 during evaluation and 0 between statements. After FPOP the stack
     is st0=left, st1=right; the GAS mnemonics faddp/fsubp/fmulp/fdivp then give
     left OP right (verified empirically -- GAS reverses fsub/fdiv vs Intel).
     Scope: scalar arithmetic, conversions, float, arrays/deref, double->int at
     return. The FP *calling convention* (passing/returning doubles across calls)
     is not done here -- see the i386 caller guard in langc.e. */
  else if(this->code==CD_FLDLIT)
  {ot("fldl .LF");outdec(this->arg);nl();}
  else if(this->code==CD_FLDLOC)
  {ot("fldl ");outdec(this->arg);outstr("(%ebp)");nl();}
  else if(this->code==CD_FLDGLB)
  {
    ot("fldl ");outname(this->str);
    if(this->arg){outasm("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_FSTLOC)
  {ot("fstpl ");outdec(this->arg);outstr("(%ebp)");nl();}
  else if(this->code==CD_FSTGLB)
  {
    ot("fstpl ");outname(this->str);
    if(this->arg){outasm("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_FPUSH)
  {ol("subl $8, %esp");ol("fstpl (%esp)");}
  else if(this->code==CD_FPOP)
  {ol("fldl (%esp)");ol("addl $8, %esp");}
  else if(this->code==CD_FADD)
  ol("faddp %st, %st(1)");
  else if(this->code==CD_FSUB)
  ol("fsubp %st, %st(1)");
  else if(this->code==CD_FMUL)
  ol("fmulp %st, %st(1)");
  else if(this->code==CD_FDIV)
  ol("fdivp %st, %st(1)");
  else if(this->code==CD_I2F)
  {ol("pushl %eax");ol("fildl (%esp)");ol("addl $4, %esp");}
  else if(this->code==CD_I2F1)
  {ol("pushl %edx");ol("fildl (%esp)");ol("addl $4, %esp");}
  else if(this->code==CD_U2F)
  {ol("pushl $0");ol("pushl %eax");ol("fildll (%esp)");ol("addl $8, %esp");}
  else if(this->code==CD_U2F1)
  {ol("pushl $0");ol("pushl %edx");ol("fildll (%esp)");ol("addl $8, %esp");}
  else if(this->code==CD_FCMP)
  {
    /* after FPOP: st0=left, st1=right. compare, pop both, then setcc on eflags */
    ol("fucomip %st(1), %st");
    ol("fstp %st(0)");
    if(this->arg==FCMP_NE){ol("setne %al");ol("setp %cl");ol("orb %cl, %al");}
    else
    {
      if(this->arg==FCMP_EQ)ol("sete %al");
      else if(this->arg==FCMP_GT)ol("seta %al");
      else if(this->arg==FCMP_LT)ol("setb %al");
      else if(this->arg==FCMP_GE)ol("setae %al");
      else ol("setbe %al");
      ol("setnp %cl");
      ol("andb %cl, %al");
    }
    ol("movzbl %al, %eax");
  }
  else if(this->code==CD_FBOOL)
  {
    ol("fldz");                   /* st0=0.0, st1=value */
    ol("fucomip %st(1), %st");    /* 0.0 vs value; pop 0.0 */
    ol("fstp %st(0)");            /* pop value */
    ol("setne %al");
    ol("setp %cl");
    ol("orb %cl, %al");
    ol("movzbl %al, %eax");
  }
  else if(this->code==CD_FNEG)ol("fchs");
  else if(this->code==CD_FINC){ol("fld1");ol("faddp %st, %st(1)");}
  else if(this->code==CD_FDEC){ol("fld1");ol("fsubrp %st, %st(1)");}
  else if(this->code==CD_FDUP)ol("fld %st(0)");
  else if(this->code==CD_FDROP)ol("fstp %st(0)");
  else if(this->code==CD_F2I)
  {
    /* truncate st0 -> int %eax (round-toward-zero), popping st0. Save the x87
       control word, set RC=11 (chop), fistpl, restore. */
    ol("subl $8, %esp");
    ol("fnstcw (%esp)");
    ol("movzwl (%esp), %eax");
    ol("orb $12, %ah");          /* set rounding-control bits (0x0C00) */
    ol("movw %ax, 2(%esp)");
    ol("fldcw 2(%esp)");
    ol("fistpl 4(%esp)");
    ol("fldcw (%esp)");
    ol("movl 4(%esp), %eax");
    ol("addl $8, %esp");
  }
  else if(this->code==CD_LL2F)     /* signed 64-bit %edx:%eax -> x87 double */
  {ol("pushl %edx");ol("pushl %eax");ol("fildll (%esp)");ol("addl $8, %esp");}
  else if(this->code==CD_LL2F1)    /* signed 64-bit left(stack) -> x87 (2nd operand) */
  {ol("fildll (%esp)");ol("addl $8, %esp");}
  else if(this->code==CD_ULL2F)    /* unsigned 64-bit %edx:%eax -> x87 double */
  {ol("pushl %edx");ol("pushl %eax");ol("fildll (%esp)");ol("addl $8, %esp");
    ol("testl %edx, %edx");ull2fcorr();}   /* %edx = high word; correct if top bit set */
  else if(this->code==CD_ULL2F1)   /* unsigned 64-bit left(stack) -> x87 (2nd operand) */
  {ol("fildll (%esp)");ol("testl $-2147483648, 4(%esp)");ull2fcorr();
    ol("addl $8, %esp");}
  else if(this->code==CD_F2LL)     /* x87 double -> signed 64-bit %edx:%eax (chop) */
  {
    ol("subl $12, %esp");
    ol("fnstcw (%esp)");           /* save control word */
    ol("movzwl (%esp), %eax");
    ol("orb $12, %ah");            /* rounding-control = chop (toward zero) */
    ol("movw %ax, 2(%esp)");
    ol("fldcw 2(%esp)");
    ol("fistpll 4(%esp)");         /* store 64-bit int */
    ol("fldcw (%esp)");            /* restore control word */
    ol("movl 4(%esp), %eax");      /* low */
    ol("movl 8(%esp), %edx");      /* high */
    ol("addl $12, %esp");
  }
  else if(this->code==CD_FLDLOCS)   /* 4-byte float: x87 loads/stores it directly */
  {ot("flds ");outdec(this->arg);outstr("(%ebp)");nl();}
  else if(this->code==CD_FLDGLBS)
  {
    ot("flds ");outname(this->str);
    if(this->arg){outasm("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_FSTLOCS)
  {ot("fstps ");outdec(this->arg);outstr("(%ebp)");nl();}
  else if(this->code==CD_FSTGLBS)
  {
    ot("fstps ");outname(this->str);
    if(this->arg){outasm("+");outdec(this->arg);}
    nl();
  }
  else if(this->code==CD_FLBR)      /* deref: address in %eax */
  {ot("fldl ");outdec(this->arg);outstr("(%eax)");nl();}
  else if(this->code==CD_FLBRS)
  {ot("flds ");outdec(this->arg);outstr("(%eax)");nl();}
  else if(this->code==CD_FSTBR2)    /* store through popped address in %edx */
  {ot("fstpl ");outdec(this->arg);outstr("(%edx)");nl();}
  else if(this->code==CD_FSTBR2S)
  {ot("fstps ");outdec(this->arg);outstr("(%edx)");nl();}
  else if((this->code>=CD_MARGINT)&&(this->code<=CD_SARGFP))
  error("FP register marshaling is x86_64-only (no i386 FP calling convention)");
  else if(this->code==CD_IGNORE)
  ;
  else
  {
    fprintf(stderr,"%d ",this->code);
    error("unknown opcode");
  }
}
func xdivconst(k:int)
{
  var int:l;
  if(k==1)return ;
  if(!k){
    error("division by zero");
    return ;
  }
  l=1;
  while(l<15)if(k==(1<<l)){
    ot("sarl $");
    outdec(l);
    outstr(", %eax");
    nl();
    return ;
  }
  else
  l++;
  ol("cltd");
  ot("movl $");outdec(k);outstr(", %ecx");nl();
  ol("idivl %ecx");
}
func xmulreg(k:int,s:*char)
{
  var int:l;
  if(k==1)return ;
  else
  if(k==0){
    ot("xorl ");
    outstr(s);
    outstr(", ");
    outstr(s);
    nl();
  }
  else
  {
    l=1;
    while(l<15)if(k==(1<<l)){
      ot("sall $");
      outdec(l);
      outstr(", ");
      outstr(s);
      nl();
      return ;
    }
    else
    l++;
  }
  ot("imull $");
  outdec(k);
  outstr(", ");
  outstr(s);
  nl();
}
func cd_init(*scode:this)
{
  this->code=0;
  this->arg=0;
  this->reg=RG_A;
  this->promid=0;
  this->str=0;
}
func cd_done(this:*scode)
{
  if(this->str)
  free(this->str);
  this->code=0;
  this->arg=0;
  this->reg=RG_A;
  this->str=0;
}
func strdyn(*char:s)
{
  var int :l;
  var *char:res;
  l=strlen(s);
  chkmem(res=calloc(l+1,sizeof(char)));
  strcp(res,s);
  return res;
}
func mulreg(k:int,int s)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_MULREG;
  cd->arg=k;
  cd->reg=s;
}
func increg(k:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_INCREG;
  cd->arg=k;
}
func decreg(k:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_DECREG;
  cd->arg=k;
}
func mult()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_MUL2REGS;
}
func div()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_DIV2REGS;
}
func zmod()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_MOD2REGS;
}
func udiv()   /* M6 unsigned: left/right (unsigned) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_UDIV2REGS;
}
func umod()   /* M6 unsigned: left%right (unsigned) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_UMOD2REGS;
}
func zpop()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_POP;
  Zsp=Zsp+target.stackslot;   /* ==wordsize except arm64 (16) */
}
func zpush()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_PUSH;
  Zsp=Zsp-target.stackslot;
}
func zret()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_RET;
}
func divconst(int k)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_DIVCONST;
  cd->arg=k;
}
func zadd()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ADD2REGS;
}
func zsub()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_SUB2REGS;
}
/* i386-only 64-bit (long long) emitters -- see codegen.he. Only called when
   target.arch==ARCH_I386 && is64(type); the opcodes are lowered only in
   cd_write_i386. The 8-byte push/read models the operand stack in Zsp bytes. */
func zldn64(k:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_LDN64;cd->arg=k;}
func zldlw64(off:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_LDLW64;cd->arg=off;}
func zstlw64(off:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_STLW64;cd->arg=off;}
func zldw64(name:*char,off:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_LDW64;cd->str=strdyn(name);cd->arg=off;}
func zstow64(name:*char,off:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_STOW64;cd->str=strdyn(name);cd->arg=off;}
func zpush64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_PUSH64;Zsp=Zsp-8;}
func zadd64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_ADD64;Zsp=Zsp+8;}
func zsub64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_SUB64;Zsp=Zsp+8;}
func zmul64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_MUL64;Zsp=Zsp+8;}
func zdivmod64(name:*char){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_DIVMOD64;cd->str=strdyn(name);Zsp=Zsp+8;}
func zshl64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_SHL64;Zsp=Zsp+8;}
func zshr64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_SHR64;Zsp=Zsp+8;}
func zsar64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_SAR64;Zsp=Zsp+8;}
func zneg64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_NEG64;}
func i2ll(sgn:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_I2LL;cd->arg=sgn;}
func zcmp64(op:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=op;Zsp=Zsp+8;}
func zlbrw64(offset:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_LBRW64;cd->arg=offset;}
func zstow264(offset:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_STOW264;cd->arg=offset;Zsp=Zsp+target.stackslot;}
func lnot64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_LNOT64;}
func bnot64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_BNOT64;}
func zbor64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_BOR64;Zsp=Zsp+8;}
func zxor64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_BXOR64;Zsp=Zsp+8;}
func zand64(){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_BAND64;Zsp=Zsp+8;}
func increg64(k:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_INC64;cd->arg=k;}
func decreg64(k:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_DEC64;cd->arg=k;}
func testjump64(label:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_TESTJUMP64;cd->arg=label;}
func testnejump64(label:int){var *scode:cd;cd=cg_getitem(ccg);cd->code=CD_TESTNEJUMP64;cd->arg=label;}
func neg()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_NEG;
}
func zeq()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_EQ;
}
func zne()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_NEQ;
}
func zge()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ZGE;
}
func uge()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_UGE;
}
func ule()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ULE;
}
func zle()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ZLE;
}
func ult()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ULT;
}
func zlt()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ZLT;
}
func ugt()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_UGT;
}
func zgt()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ZGT;
}
func zor()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_BOR2REGS;
}
func zxor()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_BXOR2REGS;
}
func zand()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_BAND2REGS;
}
func byteconv(sign:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_BYTECONV;
  cd->arg=sign;
}
func asr()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ASR;
}
func shr()   /* M6: logical (unsigned) right shift; CD_SHR is already lowered on every backend */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_SHR;
}
func asl()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_SHL;
}
func lnot()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LNOT;
}
func bnot()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_BNOT;
}
func testjump(label:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_TESTJUMP;
  cd->arg=label;
}
func testnejump(label:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_TESTNEJUMP;
  cd->arg=label;
}
func jump(label:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_JUMP;
  cd->arg=label;
}
func zcall(sname:*char,alval:int)   /* alval = #vector regs for %al (SysV varargs) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ZCALL;
  cd->str=strdyn(sname);
  cd->arg=alval;
}
func margint(slot:int,reg:int)   /* M4: load int arg from stack into arg register */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_MARGINT;
  cd->arg=slot;
  cd->reg=reg;
}
func margfp(slot:int,reg:int)    /* M4: load double arg from stack into %xmm<reg> */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_MARGFP;
  cd->arg=slot;
  cd->reg=reg;
}
func sargint(slot:int,reg:int)   /* M4: spill an int arg register to a param slot */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_SARGINT;
  cd->arg=slot;
  cd->reg=reg;
}
func sargfp(slot:int,reg:int)    /* M4: spill %xmm<reg> to a double param slot */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_SARGFP;
  cd->arg=slot;
  cd->reg=reg;
}
func spillargs(n:int)   /* x86_64 SysV: spill n arg registers to param slots */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_SPILLARGS;
  cd->arg=n;
}
func marshal(n:int)     /* x86_64 SysV: load n pushed args into arg registers */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_MARSHAL;
  cd->arg=n;
}
func icall(off:int)     /* indirect call through the function address at off(sp) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ICALL;
  cd->arg=off;
}
func cloadflit(idx:int) /* M4: load float literal .LF<idx> into the FP accum */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FLDLIT;
  cd->arg=idx;
}
func zf2i()             /* M4: convert FP accumulator to int accumulator */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_F2I;
}
func zf2ll()            /* i386: double -> signed 64-bit %edx:%eax (chop) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_F2LL;
}
func ll2f()             /* i386: signed 64-bit %edx:%eax -> x87 double */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LL2F;
}
func ll2f1()            /* i386: signed 64-bit left(stack) -> x87 (2nd operand) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LL2F1;
  Zsp=Zsp+8;
}
func ull2f()            /* i386: unsigned 64-bit %edx:%eax -> x87 double */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ULL2F;
}
func ull2f1()           /* i386: unsigned 64-bit left(stack) -> x87 (2nd operand) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_ULL2F1;
  Zsp=Zsp+8;
}
func cfldloc(offset:int)   /* M4: load local double */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FLDLOC;
  cd->arg=offset;
}
func cfldglb(name:*char,offset:int)   /* M4: load global double */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FLDGLB;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func cfstloc(offset:int)   /* M4: store to local double */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FSTLOC;
  cd->arg=offset;
}
func cfstglb(name:*char,offset:int)   /* M4: store to global double */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FSTGLB;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func cfldlocs(offset:int)   /* M4 slice 5: load local float (widen to double) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FLDLOCS;
  cd->arg=offset;
}
func cfldglbs(name:*char,offset:int)   /* M4 slice 5: load global float */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FLDGLBS;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func cfstlocs(offset:int)   /* M4 slice 5: narrow & store to local float */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FSTLOCS;
  cd->arg=offset;
}
func cfstglbs(name:*char,offset:int)   /* M4 slice 5: narrow & store to global float */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FSTGLBS;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func cfldbre(offset:int)   /* M4: load double through the pointer in %rax */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FLBR;
  cd->arg=offset;
}
func cfldbres(offset:int)  /* M4: load float through %rax, widen to double */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FLBRS;
  cd->arg=offset;
}
func cfstbre2(offset:int)  /* M4: store double through the popped address in %rdx */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FSTBR2;
  cd->arg=offset;
}
func cfstbre2s(offset:int) /* M4: narrow & store float through %rdx */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FSTBR2S;
  cd->arg=offset;
}
func fpslot()   /* bytes a pushed double occupies: 8, but 16 on arm64 (align) */
{
  var int:s;
  s=target.stackslot;
  if(s<8)s=8;   /* i386: a double is 8 bytes even though the word is 4 */
  return s;
}
func fpush()            /* M4: push the FP accumulator */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FPUSH;
  Zsp=Zsp-fpslot();
}
func fpop()             /* M4: pop into the 2nd FP register */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FPOP;
  Zsp=Zsp+fpslot();
}
func fbinop(op:int)     /* M4: emit one FP arithmetic opcode */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=op;
}
func i2f()              /* M4: promote int accumulator -> FP accumulator */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_I2F;
}
func i2f1()             /* M4: promote %rdx (popped left int) -> %xmm1 */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_I2F1;
}
func u2f()              /* promote unsigned accumulator -> FP accumulator */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_U2F;
}
func u2f1()             /* promote unsigned 2nd register -> 2nd FP register */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_U2F1;
}
func fcmp(cc:int)       /* FP compare -> int accumulator 0/1 (arg selects the test) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FCMP;
  cd->arg=cc;
}
func fbool()            /* FP truthiness: int accum = (FP accum != 0.0) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FBOOL;
}
func fneg()             /* FP negate in place */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FNEG;
}
func finc()             /* FP accumulator += 1.0 */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FINC;
}
func fdec()             /* FP accumulator -= 1.0 */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FDEC;
}
func fdup()             /* i386 x87: duplicate st0 (so the popping store keeps it) */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FDUP;
}
func fdrop()            /* i386 x87: pop st0, a value nobody uses */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_FDROP;
}
func savecsr(off:int)   /* x86: save the callee-saved spill regs to frame slots */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_SAVECSR;
  cd->arg=off;
}
func restcsr(off:int)   /* x86: restore them before a return */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_RESTCSR;
  cd->arg=off;
}
func cmodstk(k:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_MODSTK;
  cd->arg=k;
}
func ccallpadstk(k:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_CALLPAD;
  cd->arg=k;
}
func zenter()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_STKENTER;
}
func zleave()
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_STKLEAVE;
}
func clab(int label)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LAB;
  cd->arg=label;
}
func clooplab(label:int) /* label that starts a real source-language loop */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LAB;
  cd->arg=label;
  cd->promid=1;
}
func cloadlita(offs:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDLIT;
  cd->arg=offs;
}
func zldn(k:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDN;
  cd->arg=k;
}
/* -g: record a source location in the op stream so it lands between the right
   instructions after the per-function flush (comments stream during parsing
   and bunch up before the code, so they cannot carry line info). */
func zloc(line:int,fname:*char)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LOC;
  cd->arg=line;
  cd->str=strdyn(fname);
}
func zpromstart(fnum:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_PROMSTART;
  cd->arg=fnum;
}
func zldnw(idx:int,s:*char)  /* wide 64-bit literal: pool index + its text */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDNW;
  cd->arg=idx;
  cd->str=strdyn(s);
}
func zlda(*char:name,int offset)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDA;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func zlea(offset:int,promid:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LEA;
  cd->arg=offset;
  cd->promid=promid;
}
func zstow(*char:name,offset:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_STOW;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func zstob(*char:name,offset:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_STOB;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func zstlw(offset:int,promid:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_STLW;
  cd->arg=offset;
  cd->promid=promid;
}
func zstlb(int offset)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_STLB;
  cd->arg=offset;
}
func zlbrw(offset:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LBRW;
  cd->arg=offset;
}
func zlbrb(offset:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LBRB;
  cd->arg=offset;
}
func zlbra(offset:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LBRA;
  cd->arg=offset;
}
func zldw(*char:name,int offset)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDW;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func zldb(*char:name,int offset)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDB;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func zldlw(offset:int,promid:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDLW;
  cd->arg=offset;
  cd->promid=promid;
}
func zldlb(int offset)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDLB;
  cd->arg=offset;
}
/* unsigned char loads: zero-extended twins of zldb/zldlb/zlbrb. Deliberately
   NOT in ispureload -- they always target the accumulator, so the arm64
   lowering can use the w-register form of ldrb without a rename helper. */
func zldbu(*char:name,int offset)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDBU;
  cd->str=strdyn(name);
  cd->arg=offset;
}
func zldlbu(int offset)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LDLBU;
  cd->arg=offset;
}
func zlbrbu(offset:int)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LBRBU;
  cd->arg=offset;
}
func zlocal(offset:int,promid:int) /* mark a word-size scalar body local */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_LOCAL;
  cd->arg=offset;
  cd->promid=promid;
}
func zparam(offset:int,promid:int) /* mark a promotable parameter; the marker
                                      doubles as its entry-load site */
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_PARAM;
  cd->arg=offset;
  cd->promid=promid;
}
func zstow2(int offset)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_STOW2;
  cd->arg=offset;
}
func zstob2(int offset)
{
  var *scode:cd;
  cd=cg_getitem(ccg);
  cd->code=CD_STOB2;
  cd->arg=offset;
}

func tstcg()
{
  var scodegen:cg;
  cg_init(&cg);
  var *scode:cd;
  cd=cg_getitem(&cg);
  cd->code=CD_LAB;
  cd->arg=19;
  cd=cg_getitem(&cg);
  cd->code=CD_ZCALL;
  cd->str=strdyn("function2");
  cd=cg_getitem(&cg);
  cd->code=CD_TESTJUMP;
  cd->arg=19;
  cd=cg_getitem(&cg);
  cd->code=CD_TESTNEJUMP;
  cd->arg=20;
  cg_print(&cg);
  cg_done(&cg);
}
var **char:regnames;
var *scodegen:ccg;
var scodegen:cgglb;
func icodegen()
{
  /*fprintf(stderr,"icodegen()\n");*/
  locfname=0;nlocf=0;locfmax=0;
  chkmem(regnames=calloc(13,sizeof(*char)));
  if(target.arch==ARCH_ARM64)
  {
    /* x0 = accumulator (RG_A), x1 = 2nd operand (RG_D); x2/x3/x4 = the regspill
       saves (RG_B/RG_C/RG_E) -- x9/x10 are this backend's scratch, not these. */
    regnames[RG_A]="x0";
    regnames[RG_B]="x2";
    regnames[RG_C]="x3";
    regnames[RG_D]="x1";
    regnames[RG_E]="x4";
    regnames[RG_L0]="x11";   /* promoted locals (leaf): free caller-saved */
    regnames[RG_L1]="x12";
    regnames[RG_L2]="x13";
    regnames[RG_L3]="x14";
    regnames[RG_N0]="x19";   /* promoted locals (non-leaf): callee-saved */
    regnames[RG_N1]="x20";
    regnames[RG_N2]="x21";
    regnames[RG_N3]="x22";
  }
  else if(target.arch==ARCH_RISCV)
  {
    /* a0 = accumulator (RG_A), a1 = 2nd operand (RG_D), t0 = address scratch
       (the helpers hardcode t0); t1/t2/t3 = the regspill saves (RG_B/RG_C/RG_E),
       kept clear of t0 so a held save survives an address computation. */
    regnames[RG_A]="a0";
    regnames[RG_B]="t1";
    regnames[RG_C]="t2";
    regnames[RG_D]="a1";
    regnames[RG_E]="t3";
    regnames[RG_L0]="t4";    /* promoted locals (leaf): free caller-saved */
    regnames[RG_L1]="t5";
    regnames[RG_L2]="t6";
    regnames[RG_L3]="a7";    /* dead after the entry spill in a leaf */
    regnames[RG_N0]="s1";    /* promoted locals (non-leaf): callee-saved */
    regnames[RG_N1]="s2";
    regnames[RG_N2]="s3";
    regnames[RG_N3]="s4";
  }
  else if(target.arch==ARCH_MIPS)
  {
    /* $2 = accumulator (RG_A), $3 = 2nd operand (RG_D), $12/$13 = address+imm
       scratch (the helpers hardcode them); $14/$15/$24 = the regspill saves
       (RG_B/RG_C/RG_E), clear of $12/$13. N64 args go in $4..$11, $25 is $t9. */
    regnames[RG_A]="$2";
    regnames[RG_B]="$14";
    regnames[RG_C]="$15";
    regnames[RG_D]="$3";
    regnames[RG_E]="$24";
    regnames[RG_L0]="$8";    /* promoted locals (leaf): N64 $a4..$a7, dead */
    regnames[RG_L1]="$9";    /* after the entry spill (a leaf makes no calls */
    regnames[RG_L2]="$10";   /* and params are only read from their slots) */
    regnames[RG_L3]="$11";
    regnames[RG_N0]="$16";   /* promoted locals (non-leaf): callee-saved */
    regnames[RG_N1]="$17";
    regnames[RG_N2]="$18";
    regnames[RG_N3]="$19";
  }
  else if(target.arch==ARCH_PPC64)
  {
    /* r3 = accumulator (RG_A), r4 = 2nd operand (RG_D); r8/r9/r10 = the
       regspill saves (RG_B/RG_C/RG_E) -- caller-saved, clear of the r11/r12
       scratch (the helpers hardcode those) and of r13 (TLS, glibc-owned).
       r5/r6/r7 = leaf promotion: dead arg registers, caller-saved, no
       save/restore needed in a leaf (nlocalreg=3; the 4th would not fit --
       r5..r10 is the whole free caller-saved pool and the saves take three).
       r29/r30 = non-leaf promotion: callee-saved, saved/restored by
       CD_STKENTER/LEAVE in their frame slots. r31 is the frame pointer. */
    regnames[RG_A]="3";
    regnames[RG_B]="8";
    regnames[RG_C]="9";
    regnames[RG_D]="4";
    regnames[RG_E]="10";
    regnames[RG_L0]="5";     /* promoted locals (leaf): free caller-saved */
    regnames[RG_L1]="6";     /* (dead arg regs after the entry spill) */
    regnames[RG_L2]="7";
    regnames[RG_N0]="29";    /* promoted locals (non-leaf): callee-saved */
    regnames[RG_N1]="30";
    regnames[RG_N2]="31";    /* wired but unused, see arm64 note */
    regnames[RG_N3]="31";
  }
  else if(target.arch==ARCH_X86_64)
  {
    regnames[RG_A]="%rax";
    regnames[RG_B]="%rbx";
    /* The save registers must survive every operation in their (call-free) span.
       %rcx is clobbered by shifts (need %cl) and div/mod (divisor temp), so
       RG_C/RG_E use %r12/%r13 -- callee-saved and otherwise unused. They are
       never used by an op lowering (those keep hardcoding %rcx/%rdx). */
    regnames[RG_C]="%r12";
    regnames[RG_D]="%rdx";
    regnames[RG_E]="%r13";
    regnames[RG_L0]="%r10";  /* promoted locals (leaf): free caller-saved */
    regnames[RG_L1]="%r11";
    regnames[RG_L2]="%r8";   /* dead after the entry spill in a leaf; never */
    regnames[RG_L3]="%r9";   /* touched by any op lowering */
    regnames[RG_N0]="%r14";  /* promoted locals (non-leaf): callee-saved */
    regnames[RG_N1]="%r15";  /* (no more free callee-saved: rbx/r12/r13 are
                                the regspill saves + the C-caller CSR set) */
  }
  else
  {
    regnames[RG_A]="%eax";
    regnames[RG_B]="%ebx";
    regnames[RG_C]="%esi";  /* not %ecx: shifts/div clobber it (see x86_64) */
    regnames[RG_D]="%edx";
    regnames[RG_E]="%edi";  /* the only other free callee-saved GPR on i386 */
  }
  ccg=&cgglb;
  cg_init(ccg);
  /*fprintf(stderr,"ccg=%d\n",ccg);*/
}
func dcodegen()
{
  var int:i;
  /*fprintf(stderr,"dcodegen()\n");*/
  /*fprintf(stderr,"ccg=%d\n",ccg);*/
  /*fprintf(stderr,"ccg.codeptr=%d\n",ccg->codeptr);*/
  cg_print(ccg);
  cg_done(ccg);
  if(regnames)
  free(regnames);
  for(i=0;i<nlocf;i++)free(locfname[i]);
  if(locfname)free(locfname);
  locfname=0;nlocf=0;locfmax=0;
}

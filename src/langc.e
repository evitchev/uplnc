/*                    -*- C -*-                                            */
/*            The language compiler by E.V., (C) 2003                        */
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
#include "tlangc.he"
#include "codegen.he"


var starget:target;
var archsel:int;   /* target arch selected by -march (default ARCH_I386=0) */
/* M4 float-literal pool: literals are kept as text and emitted as `.double
   <text>` so the assembler computes the IEEE-754 bits. Wide (64-bit) integer
   literals share the pool (fpoolkind=1) and are emitted as `.quad <text>` --
   the assembler computes the 64-bit value, so the compiler never needs an int
   wider than its own host word (it may itself be running on i386). */
var fpoolbuf:[4000]char;
var fpooloff:[200]int;
var fpoolkind:[200]int;
var fpoolptr:int;
var fpoolbp:int;
var errcnt:int;
var wcnt:int;   /* warnings: reported, but never fail the compile */
var ncmp:int;
var nfunc:int;
var nvars:int;
var lastst:int;
var argstk:int;
var argtop:int;
var Zsp:int;
var curfunc:*ssym;   /* M4 slice 4b: the function being compiled (for its return type) */
var cursret:*ssym;   /* M6 2b: the hidden sret pointer param of a struct-returning
                        function (0 if the current function returns a scalar) */
var g_sretp:*elval;  /* M6 2b: while a struct-returning call is being emitted for
                        `s = f()`, points at the destination lvalue s so ct_FUNC
                        passes &s as the sret pointer (0 otherwise) */
var csrslot:int;     /* frame offset where the current function saved the callee-
                        saved spill regs (x86); used to restore them at return */
method snamenode.done()
{
  if(next)
  {
    next->done();
    free(next);
  }
}
method snamenode.init(){next=0;name[0]=0;}
method snamelist.dump()
{
  var *snamenode:p;
  for(p=lst;p;p=p->next)
  {
    fprintf(stderr,"%s\n",p->name);
  }
}
method snamelist.addm(*char:s)/*add(merge)*/
{
  if(!this)return;
  var *snamenode:p;
  if(p=find(s))
  return;
  chkmem(*front=calloc(1,sizeof(snamenode)));
  (*front)->init();
  strncpy((*front)->name,s,NAMESIZE);
  front=&(*front)->next;
}
method snamelist.find(*char:s)
{
  var *snamenode:p;
  for(p=lst;p;p=p->next)
  if(strid(p->name,s))
  return p;
  return 0;
}
method snamelist.init(){lst=0;front=&lst;}
method snamelist.done()
{
  front=&lst;
  if(lst)
  {
    lst->done();   /* frees lst->next onward -- snamenode.done never frees self */
    free(lst);     /* ...so the owner frees the head node too (else it leaks) */
    lst=0;
  }
}
var *snamelist :cnmlst;
method ssym.init()
{
  chkmem(nmlst=calloc(1,sizeof(snamelist)));
  nmlst->init();
}
method ssym.done()
{
  if(nmlst)
  {
    nmlst->done();
    free(nmlst);
  }
}
var glbsymtab,locsymtab:ssymtab;
func ssymtabinit(p:*ssymtab)
{
  p->lst=0;
  p->front=&p->lst;
}
func ssymtaballoc(p:*ssymtab)
{
  var *ssym:res;
  (*p->front)=chkmem(calloc(1,sizeof(ssymlist)));
  (*p->front)->next=0;
  res=&(*p->front)->sym;
  p->front=&(*p->front)->next;
  return res;
}
func ssymtabfind(p:*ssymtab,name:*char)
{
  var *ssymlist:q;
  for(q=p->lst;q;q=q->next)
  {
    if(strid(name,q->sym.name))
    return &q->sym;
  }
  return 0;
}
func findglb(name:*char)
{
  return ssymtabfind(&glbsymtab,name);
}
func findloc(name:*char)
{
  return ssymtabfind(&locsymtab,name);
}
func ssymtabadd(p:*ssymtab,sname:*char,sort:int,dfd:int,offset:int,type:int)
{
  var *ssym:sym;
  sym=ssymtaballoc(p);
  sym->init();
  sym->sort=sort;
  sym->dfd=dfd;
  sym->offset=offset;
  sym->type=type;
  strcp(sym->name,sname);
  return sym;
}
func addloc(sname:*char,sort:int,dfd:int,offset:int,type:int)
{
  return ssymtabadd(&locsymtab,sname,sort,dfd,offset,type);
}
var extern cline:int;
func addglb(sname:*char,sort:int,dfd:int,offset:int,type:int)
{
  var *ssym:res;
  res=ssymtabadd(&glbsymtab,sname,sort,dfd,offset,type);
  res->line=cline;
  return res;
}
var extern g_debug:int;   /* defined below, needed by ssymtabcut's -g harvest */
func ssymtabcut(p:*ssymtab,w:**ssymlist)
{
  var *ssymlist:i,n;
  for(i=*w;i;i=n)
  {
    n=i->next;
    /* -g: the DWARF variable DIEs are written at function end, but this local
       dies with its block scope -- harvest what the DIE needs first. */
    if(g_debug&&(i->sym.sort==S_VARL))
    dbglocadd(i->sym.name,i->sym.type,i->sym.offset,i->sym.promid);
    warnunused(&i->sym);   /* its last chance: no reference can follow */
    i->sym.done();   /* release the symbol's nmlst, as ssymtabfree does */
    free(i);
  }
  *w=0;
  p->front=w;
}
func ssymtabfree(p:*ssymtab)
{
  var *ssymlist:q;
  var *ssymlist:t;
  for(q=p->lst;q;q=t)
  {
    t=q->next;
    q->sym.done();
    free(q);
  }
  p->lst=0;
  p->front=&p->lst;
}
func ssymtabfindsym(symtab:*ssymtab,sname:*char)
{
  var *ssymlist:p;
  for(p=symtab->lst;p;p=p->next)
  if(strid(sname,p->sym.name))
  return p;
  return 0;
}
var typtab:*styp;
var numtyp:int;
/*var typnames:[TYPNMTBS]char;*/
/*var typsort:[NUMTYP]int;*/
/*var typtype:[NUMTYP]int;*/
/*var typdim:[NUMTYP]int;*/
/*var typsize:[NUMTYP]int;*/
var typptr:int;
var nmstrele:int;
var fieldtab:*sfield;
/*var strnames:[STRNMTBS]char;*/
/*var strtyp:[NMSTRELE]int;*/
/*var stroffse:[NMSTRELE]int;*/
/*var strnext:[NMSTRELE]int;*/
var strptr:int;
var tolitstk:int;
var litstk:[litstksz]char;
var litstk2:[litstksz]char;
var litstkle:[litstknu]int;
var litstkpt:[litstknu]int;
var line:[linesize]char;
var cline:int;
var cfile:[FILESIZE]char; /* current file, from lpp1's `# <n> "<file>"` markers */
var g_debug:int;      /* -g: emit .file/.loc line info at statement boundaries */
var dbgmain:[FILESIZE]char; /* -g: the unit's first marker file = DWARF CU name */
var g_cu:int;         /* -g: CU header + abbrev table already emitted */
var dbgloclst:*sdbgloc; /* -g: block locals harvested at scope exit (per fn) */
var ndbgloc,adbgloc:int;
var undecl:*sundecl;  /* value uses of undeclared names, one per name (chkundecl) */
var nundecl,aundecl:int;
var g_implfn:int;     /* primary() resolved its name to an implicit function */
var g_promid:int;    /* unique identity for each promotable local in a function */
var g_infok:int;     /* a `[]` dimension may be inferred in this declaration */
var g_infarr:int;    /* ... and gettypen consumed one (outermost constructor) */
var itreelst:**enode; /* `[]` local init: element trees held until the slot exists */
var nitree,aitree:int;
var g_vaoff:int;      /* varargs: frame offset of this function's va area (0 = not variadic) */
var g_stmtexp:int;    /* set by statemen for a bare expression statement (no-effect warning) */
var g_discard:int;    /* set by expdiscard: expressi's value is dropped */
var g_stmtclosed:int; /* the current statement consumed its ; or closing } */
var g_fnbody:int;     /* the next statement is a function's own body (dofunc) */
var lptr:int;
var nextlab:int;
func getlabel()
{
  return ++nextlab;
}
var stlab:int;
/* the global-array element table: for each GI_ARR symbol, sym.offset indexes
   a run [count, kind0, val0, kind1, val1, ...] here */
var gainit:*int;
var ngai,agai:int;
var stptr:int;
var litq:*char;    /* the per-unit string-literal pool; grows on demand */
var litcap:int;
var wqsym:[WQNUM]int;
var wqsp:[WQNUM]int;
var wqloop:[WQNUM]int;
var wqlab:[WQNUM]int;
var wqptr:int;



func putlitst(c:char)
{
  if(litstkpt[tolitstk]+litstkle[tolitstk]>=litstksz-1){
    error("too large code from function arguments");
    return 0;
  }
  litstk[litstkpt[tolitstk]+litstkle[tolitstk]]=c;
  litstkle[tolitstk]=litstkle[tolitstk]+1;
  return c;
}
func getlitst()
{
  if(tolitstk>=litstknu-1){
    error("too many function arguments");
    return 0;
  }
  ++tolitstk;
  litstkle[tolitstk]=0;
  litstkpt[tolitstk]=litstkpt[tolitstk-1]+litstkle[tolitstk-1];
  return tolitstk;
}
func dumpltst(tl:int)
{
  var int:i;
  var int:p;
  var *char:q;
  var *char:pp;
  q=litstk2;
  while(tolitstk>=tl){
    i=litstkle[tolitstk];
    p=litstkpt[tolitstk];
    while(i--){
      *q++=litstk[p++];
    }
    tolitstk--;
  }
  pp=q;
  q=litstk2;
  while(q<pp){
    outbyte(*q);
    ++q;
  }
}
var iseof:int;
var isinp:int;
var quote:[2]char;
var tlcomp:[NAMESIZE]char;
var trcomp:[NAMESIZE]char;
var tlarg:[NAMESIZE]char;
var trarg:[NAMESIZE]char;
var tlsub:[NAMESIZE]char;
var trsub:[NAMESIZE]char;
var tfunc:[NAMESIZE]char;
func inittoke()
{
  strcp(tlcomp,"{");
  strcp(trcomp,"}");
  strcp(tlarg,"(");
  strcp(trarg,")");
  strcp(tlsub,"[");
  strcp(trsub,"]");
  strcp(tfunc,"func");
}
func dotakeof()
{
  var *char:token;
  var int:k,c;
  if(amatch("lcomp",5))token=tlcomp;
  else if(amatch("rcomp",5))token=trcomp;
  else if(amatch("larg",4))token=tlarg;
  else if(amatch("rarg",4))token=trarg;
  else if(amatch("lsub",4))token=tlsub;
  else if(amatch("rsub",4))token=trsub;
  else if(amatch("tfunc",5))token=tfunc;
  else
  {
    error("token name expected");
    return;
  }
  blanks();
  if(ch()!='"')
  {error("qstr expected");return;}
  gch();
  k=0;
  while(ch()!='"')
  {
    if(!ch())break;
    c=gch();
    if(c==92)
    {
      c=gch();
      if(!c)break;
      if(c=='n')c=10;
      else if(c=='t')c=9;
      else if(c=='b')c=8;
      else if(c=='f')c=12;
    }
    if(k<NAMEMAX)
    token[k++]=c;
  }
  if(ch()=='"')gch();
  token[k]=0;
  comment();outstr("new token:");outstr(token);nl();
  ns();
}
var int:tomap;
var *char:mapname;
var int:tograph;
var *char:graphname;
func parseopt(argc:int,argv:**char)
{
  tomap=0;
  mapname="tlmap.map";
  tograph=0;
  graphname="tlgraph.dat";
  g_debug=0;
  /*fprintf(stderr,"parseopt()\n");*/
  var int:i;
  for(i=1;i<argc;i++)
  {
    if(strid(argv[i],"-g"))
    {g_debug=1;}
    else if(strid(argv[i],"-march=x86_64"))
    {archsel=ARCH_X86_64;}
    else if(strid(argv[i],"-march=i386"))
    {archsel=ARCH_I386;}
    else if(strid(argv[i],"-march=arm64"))
    {archsel=ARCH_ARM64;}
    else if(strid(argv[i],"-march=riscv64"))
    {archsel=ARCH_RISCV;}
    else if(strid(argv[i],"-march=mips64"))
    {archsel=ARCH_MIPS;}
    else if(strid(argv[i],"-march=ppc64le"))
    {archsel=ARCH_PPC64;}
    else if(*argv[i]=='-')
    {
      fprintf(stderr,"option:\n");
      var k:int;
      for(k=1;argv[i][k];k++)
      if(argv[i][k]=='m')
      {
        tomap=1;
        if(argv[i][k+1]=='-')
        {tomap=0;k++;}
        fprintf(stderr," tomap=%d\n",tomap);
      }
      else if(argv[i][k]=='g')
      {
        tograph=1;
        if(argv[i][k+1]=='-')
        {tograph=0;k++;}
        fprintf(stderr," tograph=%d\n",tograph);
      }
      else if(argv[i][k]=='M')
      {
        if(argv[i][k+1])
        {
          mapname=argv[i]+k+1;
          while(argv[i][k])++k;
          k=k-1;
        }
        else if(i>=argc-1)
        {
          fprintf(stderr,"needs more arguments\n");
        }
        else
        {
          mapname=argv[++i];
          break;   /* value taken as a separate arg; stop scanning it as flags */
        }
        fprintf(stderr," mapname=%s\n",mapname);
      }
      else if(argv[i][k]=='G')
      {
        if(argv[i][k+1])
        {
          graphname=argv[i]+k+1;
          while(argv[i][k])++k;
          k=k-1;
        }
        else if(i>=argc-1)
        {
          fprintf(stderr,"needs more arguments\n");
        }
        else
        {
          graphname=argv[++i];
          break;   /* value taken as a separate arg; stop scanning it as flags */
        }
        fprintf(stderr," graphname=%s\n",graphname);
      }
    }
  }
}
var methodcls:int;/*whether we are in a method*/
var methodidx:int;
/*var methodths:*ssym;*/
/*var methodstr:int;*//*it's a type!*/
func main(argc:int,argv:**char)
{
  tolitstk=litstkpt[0]=litstkle[0]=ncmp=lastst=nextlab=
  lptr=iseof=strptr=stptr=errcnt=argstk=wqptr=line[0]=quote[1]=0;
  nfunc=0;nvars=0;cline=0;wcnt=0;
  typptr=F_TYPE;
  strptr++;
  isinp=1;
  cnmlst=0;
  /*glbptr++;*/
  *quote='"';
  methodcls=0;methodidx=0;/*methodstr=0;*/
  initdyn();
  var *char:pp,pp2;pp=autodynstr("Hello ");pp2=autodynstr("world\n");
  stlab=getlabel();
  parseopt(argc,argv);
  inittarget();   /* after parseopt so -march has been seen */
  initsyms();
  inittoke();
  inittypes();
  initfields();
  initst();
  icodegen();
  header();
  parse();
  chkundecl();
  dumplits();
  dumpfloats();
  dumpglbs();
  if(g_debug&&dbgmain[0])
  {
    if(!g_cu){dumpdbghdr(0);g_cu=1;} /* global-only unit: no line table */
    dumpdbgtail();
  }
  if(tomap)
  printmap();
  if(tograph)
  printgraph();
  trailer();
  dcodegen();
  errorsum();
  freefields();
  freetypes();
  freesyms();
  if(gainit)free(gainit);
  if(litq)free(litq);
  if(itreelst)free(itreelst);
  if(undecl)free(undecl);
  /*fprintf(stderr,"(%d)(%d)%s%s",pp,pp2,pp,pp2);*/
  donedyn();
  if(errcnt)return 1;
  return 0;
}
func initsyms()
{
  ssymtabinit(&glbsymtab);
  ssymtabinit(&locsymtab);
}
func freesyms()
{
  ssymtabfree(&locsymtab);
  ssymtabfree(&glbsymtab);
}
func chkmem(p:*int)
{
  /*fprintf(stderr,"chkmem(%d)\n",p);*/
  if(!p)
  {
    error("out of memory");
    exit(2);
  }
  else
  return p;
}
func errorsum()
{
  if(ncmp)error("missing '}'");
  if(wcnt)
  {
    /* only when nonzero, so warning-free compiles stay byte-identical */
    comment();
    outstr(" ");
    outdec(wcnt);
    outstr(" warning(s)");
    nl();
  }
  comment();
  outstr(" ");
  outdec(errcnt);
  outstr(" error(s)");
  nl();
  comment();
  outstr(" ");
  outdec(nfunc);
  outstr(" function(s), ");
  outdec(nvars);outstr(" global variables");
  nl();
}
func header()
{
  comment();
  outstr("The Test Compiler");
  nl();
  /* -g: route CFI to the strippable .debug_frame (never .eh_frame, which is
     loaded at run time) -- must precede every .cfi_startproc. .Ltext0 marks
     the unit's code start for the compile-unit DIE's low_pc. */
  if(g_debug)
  {
    ot(".cfi_sections .debug_frame");nl();
    ol(target.dir_text);
    outstr(".Ltext0");col();nl();
  }
}
func parse()
{
  while(!iseof)
  {
    if(match("#define"))addmac();
    else if(amatch("%%takeoff",9))
    {
      comment();
      outstr(">>>>");
      nl();
      dotakeof();
    }
    else if(amatch("var",3))dovar();
    else if(amatch("enum",4))doenum();
    else if(amatch("struct",6))prstrct(dostruct());
    else if(amatch(tfunc/*"func"*/,4))dofunc();
    else if(amatch("method",6))domethod();
    else
    {
      error("wrong declaration- top level");
      reset();
    }
    blanks();
  }
}
/* parse a constant integer expression (an enum value or an array dimension):
   one expression below the comma operator, folded; if it does not collapse to a
   literal, report <what> and return 0. hier1() consumes its tokens, so this also
   makes a bad value fail cleanly instead of looping (unlike a bare number()). */
func constexpr(what:*char)
{
  var *enode:vnode;
  var int:v;
  v=0;
  vnode=hier1();
  foldtree(vnode);
  if(vnode&&(vnode->op==OP_LEAF)&&(vnode->leaf.vid==L_NUM))v=vnode->leaf.val;
  else error(what);
  delenode(vnode);
  return v;
}
/* enum { NAME [= constexpr], NAME, ... };  -- introduce named integer constants.
   Values run sequentially from 0 (or from the last explicit value + 1). An
   explicit value is any constant integer expression, including a prior enum
   constant (registered as we go, so `enum{X=10,Y=X+5}` works). The names become
   global S_CONST symbols; primary() resolves a reference to an L_NUM literal. */
func doenum()
{
  var [NAMESIZE]char:nm;
  var int:val;
  val=0;
  needbrac(tlcomp/*"{"*/);
  while(1)
  {
    blanks();
    if(streq(line+lptr,trcomp))break;   /* allow an empty list / trailing comma */
    if(!symname(nm)){error("enum constant name expected");break;}
    if(match("="))val=constexpr("enum value must be a constant integer");
    addglb(nm,S_CONST,1,val,T_INT);
    val=val+1;
    if(!match(","))break;
  }
  needbrac(trcomp/*"}"*/);
  ns();
}
func findtyp(sname:*char)
{
  var int:res;
  var *char:p;
  res=1;
  while(res<typptr){
    p=typtab[res].name;
    if(astreq(sname,p,NAMEMAX))return res;
    res++;
  }
  return 0;
}
func dostruct()
{
  var [NAMESIZE]char:sname;
  var [NAMESIZE]char:fname;
  var int:t;
  var int:sz;
  /*var *int:top;*/
  var int:ttop;
  var int:offs;
  var int:res;
  if(typptr>=numtyp){
    /*fprintf(stderr,"reallocating types\n");*/
    numtyp=numtyp+NUMTYP;
    chkmem(typtab=realloc(typtab,sizeof(styp)*numtyp));
  }
  res=typptr++;
  if(!symname(sname))error("structure name exected");
  if(findtyp(sname))error("multidef type");
  comment();
  outstr("name of struct:");
  outstr(sname);
  nl();
  comment();
  outstr("1typptr=");
  outdec(typptr);
  nl();
  strcp(typtab[res].name,sname);
  typtab[res].sort=V_STR;
  needbrac(tlcomp/*"{"*/);
  ttop=0;/*top=&typtab[res].type*//*typtype+res*/;
  /* *top=0;*/typtab[res].type=0;
  offs=0;
  while(1){
    blanks();
    if(iseof)break;
    /*if(ch()=='}')break;*/
    if(streq(line+lptr,trcomp))break;
    if(amatch(tfunc/*func*/,4))
    {
      /* method slot: `func name;` returns int; a return type may come first
       (`func double area;`, the original grammar) or trail like a function
       declaration (`func area:double;`). The slot is the method's DECLARATION,
       so the type recorded here is what call sites use -- the definition
       must agree (checked in dofunc). */
      var int:slottyped;
      slottyped=0;
      if(cbtype())
      {t=gettypen();slottyped=1;}
      else t=T_INT;
      if(!symname(fname))
      error("method name expected");
      if(match(":"))
      {
        if(slottyped)error("method return type given twice");
        t=gettypen();
      }
      if(t==T_FLOAT)
      error("float method return not supported yet -- use double");
      if(typtab[t].sort==V_STR)
      error("a struct-returning method is not supported yet");
      if(typtab[t].sort==V_ARR)
      error("an array-returning method is not supported yet");
      t=getfnctype(t);
      ns();
      if(!ttop)
      {
        comment();outstr("BEGINNING\n");
        typtab[res].type=afield(t,fname,offs);
        ttop=typtab[res].type;
      }
      else
      {
        comment();outstr("assigning");
        fieldtab[ttop].next=afield(t,fname,offs);
        nl();
        ttop=fieldtab[ttop].next;
      }
      /**top=afield(t,fname,offs);*/
      /*top=&fieldtab[*top].next;*/
      /*sz=gettsize(t);
    if(sz&3)sz=sz+4-(sz&3);
    offs=offs+sz;*/
      continue;
    }
    var int:istyp;
    istyp=0;
    if(cbtype())
    {
      t=gettypen();
      istyp=1;
      if(match(":"));
    }
    var *ssymlist:lst,lsptr;
    var **ssymlist:lpom;
    lst=lsptr=0;
    lpom=&lst;
    while(symname(fname))
    {
      chkmem((*lpom)=calloc(1,sizeof(ssymlist)));
      strcp((*lpom)->sym.name,fname);
      lpom=&(*lpom)->next;
      (*lpom)=0;
      blanks();
      if(istyp)
      {if(streq(line+lptr,";"))break;}
      else
      {if(streq(line+lptr,":"))break;}
      if(endst())break;
      if(!match(","))
      {
        error("',' or ':'|';' expected");
        junk();
        break;
      }
    }
    if(!istyp)
    {
      if(!match(":"))
      error("':' expected for Pascal-style declaration");
      t=gettypen();
      istyp=1;
    }
    ns();
    /*if(!symname(fname)){
    error("field name expected");
    reset();
    }*/
    for(lsptr=lst;lsptr;lsptr=lsptr->next)
    {
      comment();outstr("adding ");outstr(lsptr->sym.name);
      outstr(":");outdec(t);nl();
      if(!ttop)
      {
        typtab[res].type=afield(t,lsptr->sym.name,offs);
        ttop=typtab[res].type;
      }
      else
      {
        var int:alpha;
        comment();outstr("ttop=");outdec(ttop);nl();
        alpha=afield(t,lsptr->sym.name,offs);
        fieldtab[ttop].next=gggg();
        comment();outstr("fieldtab[ttop].next=");
        outdec(fieldtab[ttop].next);nl();
        fieldtab[ttop].next=alpha;
        /*fieldtab[ttop].next=afield(t,lsptr->sym.name,offs);*/
        comment();outstr("fieldtab[ttop].next=");
        outdec(fieldtab[ttop].next);
        ttop=fieldtab[ttop].next;
      }
      comment();outstr("ttop=");outdec(ttop);nl();
      prstrct(res);
      /**top=afield(t,lsptr->sym.name,offs);
    comment();outstr("*top=");outdec(*top);nl();
    top=&fieldtab[*top].next;*/
      sz=roundup(gettsize(t));
      offs=offs+sz;
    }
    delsymlist(lst);
  }
  comment();
  outstr("2typptr=");
  outdec(typptr);
  nl();
  typtab[res].size=offs;
  needbrac(trcomp/*"}"*/);
  ns();
  comment();
  outstr("typptr=");
  outdec(typptr);
  nl();
  return res;
}
func freefields()
{
  if(fieldtab)
  free(fieldtab);
}
func initfields()
{
  nmstrele=NMSTRELE;
  chkmem(fieldtab=calloc(nmstrele,sizeof(sfield)));
}
func freetypes()
{
  if(typtab)
  free(typtab);
}
func inittypes()
{
  numtyp=NUMTYP;
  chkmem(typtab=calloc(numtyp,sizeof(styp)));
  strcp(typtab[T_INT].name,"int");
  typtab[T_INT].sort=V_FND;
  typtab[T_INT].size=target.wordsize;
  strcp(typtab[T_CHAR].name,"char");
  typtab[T_CHAR].sort=V_FND;
  typtab[T_CHAR].size=BYTESIZE;
  typtab[T_INTP].name[0]=0;
  typtab[T_INTP].sort=V_PTR;
  typtab[T_INTP].type=T_INT;
  typtab[T_INTP].size=target.wordsize;
  typtab[T_CHARP].name[0]=0;
  typtab[T_CHARP].sort=V_PTR;
  typtab[T_CHARP].type=T_CHAR;
  typtab[T_CHARP].size=target.wordsize;
  strcp(typtab[T_DOUBLE].name,"double");
  typtab[T_DOUBLE].sort=V_FND;
  typtab[T_DOUBLE].size=8;
  strcp(typtab[T_FLOAT].name,"float");
  typtab[T_FLOAT].sort=V_FND;
  typtab[T_FLOAT].size=4;
  strcp(typtab[T_UINT].name,"unsigned");
  typtab[T_UINT].sort=V_FND;
  typtab[T_UINT].size=target.wordsize;
  /* named "long" so cbtype()/findtyp recognize the type-starter keyword (gettypen
     decides `long` -> int vs `long long` -> this 64-bit type). Parallels how
     T_UINT is named "unsigned". */
  strcp(typtab[T_LLONG].name,"long");
  typtab[T_LLONG].sort=V_FND;
  typtab[T_LLONG].size=8;
  strcp(typtab[T_ULLONG].name,"ullong");
  typtab[T_ULLONG].sort=V_FND;
  typtab[T_ULLONG].size=8;
  /* "uchar" is never matched from source (gettypen decides `unsigned char`
     explicitly); the entry just needs a unique name for findtyp */
  strcp(typtab[T_UCHAR].name,"uchar");
  typtab[T_UCHAR].sort=V_FND;
  typtab[T_UCHAR].size=BYTESIZE;
}
/* M4: a value of floating-point class (held in %xmm as a double once loaded). */
func isfp(t:int){return (t==T_DOUBLE)||(t==T_FLOAT);}
func is64(t:int){return (t==T_LLONG)||(t==T_ULLONG);}   /* always-64-bit integer types */
func isunsigned(t:int){return (t==T_UINT)||(t==T_ULLONG);}
/* a 64-bit value on i386 (32-bit word) -- needs %edx:%eax pair codegen. On the
   64-bit backends is64 values use the normal word path, so ll32 is false there. */
func ll32(t:int){return (target.arch==ARCH_I386)&&is64(t);}
/* i386 64-bit binary-op helpers. wide64: is this a 64-bit *integer* op on i386?
   (false when either operand is FP -- that goes through fparith/fcompare, which
   convert a 64-bit operand to double.) cpush64: push the left operand as 8 bytes
   whenever it is 64-bit (so its full value survives into either the integer path
   or the FP conversion), widening a narrow int for a 64-bit integer result.
   ccmp64: after the right operand, widen it and emit the signed/unsigned compare. */
func wide64(l1:int,rn:*enode)
{return (target.arch==ARCH_I386)&&!isfp(l1)&&!isfp(cttype(rn))&&(is64(l1)||is64(cttype(rn)));}
func cpush64(l1:*elval,w:int)
{
  if(isfp(l1->typ))fpush();
  else if(ll32(l1->typ))zpush64();      /* left already 64-bit: push 8 bytes */
  else if(w){if(!is64(l1->typ))i2ll(issigned(l1->typ));zpush64();}  /* narrow -> widen */
  else zpush();
}
func ccmp64(l1:*elval,l2:*elval,sop:int,uop:int)
{
  if(!is64(l2->typ))i2ll(issigned(l2->typ));
  if(isunsigned(l1->typ)||isunsigned(l2->typ))zcmp64(uop);
  else zcmp64(sop);
}
func fpconv(t:int)
{
  if(ll32(t)){if(isunsigned(t))ull2f();else ll2f();}   /* i386 64-bit -> double via fildll */
  else if(isunsigned(t))u2f();else i2f();
}
func fpconv1(t:int)
{
  if(isunsigned(t))u2f1();else i2f1();
}
func convto(dst:int,src:int)
{
  if(isfp(dst)&&!isfp(src))fpconv(src);
  else if(!isfp(dst)&&isfp(src))
  {if(ll32(dst))zf2ll();else zf2i();}
  else if(ll32(dst)&&!is64(src))i2ll(issigned(src));
  if(dst==T_CHAR)byteconv(1);
  else if(dst==T_UCHAR)byteconv(0);
}
func condtype(t1:int,t2:int)
{
  if(isfp(t1)||isfp(t2))return T_DOUBLE;
  if(is64(t1)||is64(t2))return uresult(t1,t2);
  return t1;
}
func branchzero(t:int,label:int)
{
  if(isfp(t)){fbool();testjump(label);}
  else if(ll32(t))testjump64(label);
  else testjump(label);
}
func branchnonzero(t:int,label:int)
{
  if(isfp(t)){fbool();testnejump(label);}
  else if(ll32(t))testnejump64(label);
  else testnejump(label);
}
func initst()
{
}
func prstrct(s:int)
{
  var int:k;
  comment();
  outstr("structn ");
  outdec(s);
  outstr(" sz:");
  outdec(typtab[s].size);
  outstr(" name ");
  outstr(typtab[s].name);
  nl();
  k=typtab[s].type;
  while(k){
    comment();
    outstr("type ");
    outdec(fieldtab[k].type);
    outstr(" ");
    outstr(fieldtab[k].name);
    nl();
    k=fieldtab[k].next;
  }
}
func findfiel(nm:*char,s:int)
{
  var int:k;
  comment();
  outstr("typsort[");
  outdec(s);
  outstr("]=");
  outdec(typtab[s].sort);
  nl();
  if(typtab[s].sort!=V_STR){
    error("cannot find a field in a non-struct");
    return 0;
  }
  k=typtab[s].type;
  while(k){
    if(strid(nm,fieldtab[k].name))return k;
    k=fieldtab[k].next;
  }
  return 0;
}
func afield(t:int,fname:*char,offs:int)
{
  /*fprintf(stderr,"strptr=%d\n",strptr);*/
  comment();outstr("strptr=");outdec(strptr);nl();
  if(strptr>=nmstrele)
  {
    /*fprintf(stderr,"reallocating field table\n");*/
    comment();outstr("reallocating field table");nl();
    nmstrele=nmstrele+NMSTRELE;
    comment();outstr("nmstrele=");outdec(nmstrele);nl();
    chkmem(fieldtab=realloc(fieldtab,nmstrele*sizeof(sfield)));
  }
  strcp(fieldtab[strptr].name,fname);
  fieldtab[strptr].type=t;
  fieldtab[strptr].offset=offs;
  fieldtab[strptr].next=0;
  comment();outstr("++,strptr=");outdec(strptr);nl();
  return strptr++;
}
func gggg(){return 209;}
func endst()
{
  blanks();
  return ((ch()==';')||(ch()==0));
}
func delsymlist(p:*ssymlist)
{
  if(!p)return;
  delsymlist(p->next);
  free(p);
}
func dovar()
{
  var int:typ,istyp,wdfd,wcnst,hasinit,infarr,priortyp;
  var *ssymlist:lst,lptr;
  var **ssymlist:lpom;
  var *ssym:idx;
  var [NAMESIZE]char:sname;
  istyp=0;
  lst=lptr=0;
  lpom=&lst;
  wdfd=1;wcnst=0;hasinit=0;idx=0;   /* idx stays 0 if no name parsed (malformed) */
  g_infok=1;g_infarr=0;   /* a file-scope declaration may infer a [] dimension */
  while(1)
  {
    if(amatch("extern",6))wdfd=0;
    else if(amatch("const",5))wcnst=1;   /* M6: var const TYPE:name */
    else break;
  }
  if(cbtype())
  {
    istyp=1;
    typ=gettypen();
    while(1)
    {
      if(amatch("extern",6))wdfd=0;
      else break;
    }
    if(!match(":"))
    error("':' expected");
    while(1)
    {
      if(amatch("extern",6))wdfd=0;
      else break;
    }
  }
  blanks();
  if(!an(ch()))error("expected name of variable");
  while(symname(sname))
  {
    chkmem((*lpom)=calloc(1,sizeof(ssymlist)));
    strcp((*lpom)->sym.name,sname);
    lpom=&(*lpom)->next;
    (*lpom)=0;
    if(istyp)
    {if(match(";"))break;
      if(match("=")){hasinit=1;break;}}  /* var TYPE:name = constexpr; (global) */
    else
    {if(match(":"))break;}
    if(endst())break;
    if(!match(","))
    {
      error("',' or ':'|';' expected");
      junk();
      break;
    }
  }
  if(!istyp)
  {
    while(1)
    {
      if(amatch("extern",6))wdfd=0;
      else
      break;
    }
    typ=gettypen();
    while(1)
    {
      if(amatch("extern",6))wdfd=0;
      else
      break;
    }
    if(match("="))hasinit=1;  /* var name:TYPE = constexpr; (init block ends with ns) */
    else ns();
  }
  /* the inferred dimension belongs to this declaration only: read and clear it
     before any nested parse (an initializer expression can call gettypen via
     sizeof) can see a stale flag */
  infarr=g_infarr;g_infok=0;g_infarr=0;
  priortyp=0;
  for(lptr=lst;lptr;lptr=lptr->next)
  {
    idx=findglb(lptr->sym.name);
    if(idx)
    {
      if(idx->sort!=S_VARG)
      {
        error("multidef global var");
        break;
      }
      else if(idx->dfd)
      {
        error("multidef global var, was defined");
        break;
      }
      /* an inferred type is still the provisional [1] here: remember what the
         earlier declaration said and compare once the dimension is known */
      else if(infarr)priortyp=idx->type;
      else if(typ!=idx->type)
      {
        error("conflicting types!");
        break;
      }
    }
    idx=addglb(lptr->sym.name,S_VARG,wdfd,0,typ);
    if(wcnst)idx->cnst=1;   /* M6 const */
    if(wdfd)++nvars;
  }
  if(infarr)
  {
    if(!hasinit)error("[] needs an initializer to infer its dimension");
    /* the initializer only attaches to the last declarator, so the others
       would silently keep the provisional [1] */
    if(lst&&lst->next)error("an inferred [] dimension needs a single declarator");
  }
  if(hasinit)
  {
    /* var TYPE:name = constexpr;  -- a *static* initializer: the value is laid
       down in .data (.rodata if const) by dumpglbs, no code runs. idx is the
       (single/last) declared variable, like the local-initializer rule. */
    if(!wdfd)error("an extern declaration cannot have an initializer");
    else
    {
      doginit(idx,typ,infarr);
      /* only now is an inferred type final: an earlier declaration of this
         name has to match the inferred dimension, not the provisional [1] */
      if(infarr&&priortyp&&idx&&(idx->type!=priortyp))
      error("conflicting types!");
    }
    blanks();
    if(ch()==',')
    {
      error("an initializer must be on the last declarator; split the declaration");
      junk();
    }
    ns();
  }
  delsymlist(lst);
}
/* parse + validate a global initializer for idx (of type typ). Must fold to a
   constant leaf: an integer (GI_VAL, value in sym.offset), a wide 64-bit
   literal (GI_WIDE, float-pool index -- the assembler computes the value), or a
   float literal (GI_FLT, float-pool index, emitted .double/.float). A unary
   minus on a float literal is folded here textually (foldtree never folds FP). */
func gaiadd(v:int)
{
  if(ngai>=agai)
  {
    agai=agai+256;
    chkmem(gainit=realloc(gainit,agai*sizeof(int)));
  }
  gainit[ngai++]=v;
}
/* parse one constant initializer element into (kind, val): an integer
   (GI_VAL), a wide 64-bit literal (GI_WIDE), a float literal (GI_FLT, with a
   unary minus folded textually -- foldtree never folds FP), or a string
   literal (GI_SLIT, string-pool offset: the address is the constant). */
var gickind,gicval:int;
func giconst()
{
  var *enode:inode;var *enode:leaf;
  var [52]char:nbuf;var int:i;var *char:s;
  inode=hier1();
  foldtree(inode);
  leaf=inode;
  gickind=GI_NONE;gicval=0;
  if(leaf&&(leaf->op==OP_UMINUS)&&leaf->r&&(leaf->r->op==OP_LEAF)
  &&(leaf->r->leaf.vid==L_FNUM))
  {
    /* -3.14: prepend the sign to the literal's pool text */
    s=fpoolbuf+fpooloff[leaf->r->leaf.val];
    i=0;nbuf[i++]='-';
    while(*s&&(i<51))nbuf[i++]=*s++;
    nbuf[i]=0;
    gickind=GI_FLT;gicval=addfloat(nbuf);
  }
  else if(leaf&&(leaf->op==OP_LEAF))
  {
    if(leaf->leaf.vid==L_NUM){gickind=GI_VAL;gicval=leaf->leaf.val;}
    else if(leaf->leaf.vid==L_WNUM){gickind=GI_WIDE;gicval=leaf->leaf.val;}
    else if(leaf->leaf.vid==L_FNUM){gickind=GI_FLT;gicval=leaf->leaf.val;}
    else if(leaf->leaf.vid==L_STR){gickind=GI_SLIT;gicval=leaf->leaf.val;}
  }
  delenode(inode);
  return gickind!=GI_NONE;
}
/* (kind, val) agree with a scalar of type typ? diagnoses and returns 0 if not.
   Pointers accept an integer (normally 0) or a string literal's address. */
func gichk(typ:int)
{
  if(typtab[typ].sort==V_PTR)
  {
    if((gickind==GI_VAL)||(gickind==GI_SLIT))return 1;
    if(gickind==GI_WIDE)
    {
      if(target.wordsize==8)return 1;
      error("pointer initializer does not fit the target word");
      return 0;
    }
    error("a pointer initializer needs an integer or a string literal");
    return 0;
  }
  if(gickind==GI_SLIT)
  {error("a string literal initializes a pointer or a char array");return 0;}
  if(isfp(typ))
  {if(gickind!=GI_FLT){error("a float global needs a float literal initializer (e.g. 1.0)");return 0;}}
  else if(gickind==GI_FLT)
  {error("a float initializer on an integer global");return 0;}
  else if((gickind==GI_WIDE)&&!is64(typ)&&(target.wordsize<8))
  {error("initializer does not fit a 32-bit int");return 0;}
  else if(((typ==T_CHAR)||(typ==T_UCHAR))
  &&((gickind==GI_WIDE)||(gicval<(0-128))||(gicval>255)))
  {error("initializer does not fit a char");return 0;}
  return 1;
}
func doginit(idx:*ssym,typ:int,inf:int)
{
  var int:elem,dim,count,start,slen;
  var [4]int:sval;
  blanks();
  if(typtab[typ].sort==V_ARR)
  {
    elem=typtab[typ].type;dim=typtab[typ].dim;
    if(ch()=='"')
    {
      /* var [N]char:s = "text";  -- the array holds a copy of the bytes */
      if((elem!=T_CHAR)&&(elem!=T_UCHAR))
      {error("a string initializes a char array");junk();return;}
      if(!qstr(sval))return;
      slen=strlen1(litq+sval[0])+1;   /* bytes including the NUL */
      if(inf)dim=slen;                /* var []char:s = "text"; */
      if(slen>dim)
      {error("string initializer does not fit the array");return;}
      if(idx)
      {
        idx->ginit=GI_STR;idx->offset=sval[0];
        if(inf)idx->type=getarrty(elem,slen);
      }
      return;
    }
    if(!match("{"))
    {error("an array initializer needs { } or a string literal");junk();return;}
    if((typtab[elem].sort==V_ARR)||(typtab[elem].sort==V_STR))
    {error("nested array and struct initializers are not supported");junk();return;}
    if(match("}")){error("an empty initializer list");return;}
    start=ngai;gaiadd(0);
    count=0;
    while(1)
    {
      if(!giconst())
      {error("a global initializer must be a constant expression");junk();return;}
      if(!gichk(elem)){junk();return;}
      if((!inf)&&(count>=dim))
      {error("too many initializer elements for the array");junk();return;}
      gaiadd(gickind);gaiadd(gicval);
      count++;
      if(match("}"))break;
      if(!match(","))
      {error("',' or '}' expected in the initializer list");junk();return;}
      blanks();
      if(match("}"))break;   /* allow a trailing comma */
    }
    gainit[start]=count;    /* remaining elements are zero-filled at emission */
    if(idx)
    {
      idx->ginit=GI_ARR;idx->offset=start;
      if(inf)idx->type=getarrty(elem,count);   /* var []T:a = {...}; */
    }
    return;
  }
  if(typtab[typ].sort==V_STR)
  {error("structs cannot be initialized yet");junk();return;}
  if(!giconst())
  {error("a global initializer must be a constant expression");return;}
  if(!gichk(typ))return;
  /* idx is 0 when the declarator had no valid name (malformed input already
     reported): the initializer expression above was still parsed to keep the
     token stream in sync, but there is no symbol to record it on. */
  if(idx){idx->ginit=gickind;idx->offset=gicval;}
}
func addmac()
{
  comment();
  ol(".mac");
}
func match(lit:*char)
{
  var int:k;
  blanks();
  if(k=streq(line+lptr,lit)){
    lptr=lptr+k;
    return 1;
  }
  return 0;
}
func streq(str1:*char,str2:*char)
{
  var int:k;
  k=0;
  while(str2[k]){
    if(str1[k]!=str2[k])return 0;
    ++k;
  }
  return k;
}
func strid(str1:*char,str2:*char)
{
  var int:k;
  k=0;
  while(str2[k]){
    if(str1[k]!=str2[k])return 0;
    ++k;
  }
  if(str1[k])return 0;
  return 1;
}
func amatch(lit:*char,len:int)
{
  var int:k;
  blanks();
  if(k=astreq(line+lptr,lit,len)){
    lptr=lptr+k;
    return 1;
  }
  return 0;
}
func blanks()
{
  while(1)
  {
    while(!ch())
    {
      insline();
      preproce();
      if(iseof)break;
    }
    if(ch()==' ')gch();
    else
    if(ch()==9)gch();
    else
    return ;
  }
}
func an(c:char)
{
  /*return ((alpha(c))||(numeric(c)));*/
  return ((c>='a')&&(c<='z'))||((c>='A')&&(c<='Z'))||
  ((c>='0')&&(c<='9'))||(c=='_');
}
func numeric(c:char)
{
  return ((c>='0')&&(c<='9'));
}
func alpha(c:char)
{
  return (((c>='a')&&(c<='z'))||((c>='A')&&(c<='Z'))||(c=='_'));
}
func gch()
{
  if(!ch())return 0;
  return line[lptr++];
}
func ch()
{
  return line[lptr];
}
func insline()
{
  var int:k;
  var int:n,i,longline;
  while(1)
  {
    if(!isinp)iseof=1;
    if(iseof)return ;
    lptr=0;
    line[0]=0;
    longline=0;
    while((k=getchar())>0){
      if(k==10)break;
      if(lptr>=linemax)
      {
        /* only raw input gets here (lpp1 diagnoses its own long lines):
           drop the rest rather than split it into a bogus next line */
        longline=1;
        while((k=getchar())>0)if(k==10)break;
        break;
      }
      line[lptr++]=k;
    }
    line[lptr]=0;
    if(k<0)isinp=0;
    /* lpp1 line marker `# <n> "<file>"`: resync the error location (the next
       counted line becomes n) and swallow the marker -- not code, not echoed. */
    if((line[0]=='#')&&(line[1]==' ')&&numeric(line[2]))
    {
      n=0;i=2;
      while(numeric(line[i]))n=n*10+(line[i++]-'0');
      cline=n-1;
      while(line[i]&&(line[i]!='"'))i++;
      if(line[i]=='"')
      {
        i++;k=0;
        while(line[i]&&(line[i]!='"')&&(k<FILESIZE-1))cfile[k++]=line[i++];
        cfile[k]=0;
        /* -g: the first marker names the unit's main source = the DWARF CU */
        if(!dbgmain[0])strcp(dbgmain,cfile);
      }
      lptr=0;
      continue;
    }
    if(lptr){
      comment();
      outstr(line);
      nl();
      lptr=0;
    }
    cline++;
    if(longline)error("input line too long");
    return ;
  }
}
func preproce()
{
}
func astreq(str1:*char,str2:*char,len:int)
{
  var int:k;
  k=0;
  while(k<len){
    if((str1[k])!=(str2[k]))break;
    if(!str1[k])break;
    if(!str2[k])break;
    ++k;
  }
  if(an(str1[k]))return 0;
  if(an(str2[k]))return 0;
  return k;
}
func domethod()
{
  methodcls=1;
  var [NAMESIZE]char:tname,mname;
  if(!symname(tname))
  {error("symbol name expected");methodcls=0;return;}
  if(!(match(".")||match("::")))
  {error("'.' or '::' expected");methodcls=0;return;}
  if(!symname(mname))
  {error("method name expected");methodcls=0;return;}
  var int:stridx;
  stridx=findtyp(tname);
  if(!stridx)
  {error("no such type");methodcls=0;return;}
  if(typtab[stridx].sort!=V_STR)
  {error("must be a structure to have a method");methodcls=0;return;}
  var int:k;
  if(!(k=findfiel(mname,stridx)))
  {error("no such method");methodcls=0;return;}
  if(typtab[fieldtab[k].type].sort!=V_FNC)
  {error("method must be a function");methodcls=0;return;}
  methodcls=stridx;/*the type in which the method is*/
  methodidx=k;/*the index of the method in fieldtab*/
  dofunc();
  methodcls=0;
  methodidx=0;
}
/* ---- -g DWARF .debug_info / .debug_abbrev emission (M6 debug part 2) ----
   Hand-written DWARF 4 DIEs, emitted as assembler directives so gas computes
   every length and offset via label arithmetic (.4byte .Lx-.Ly) and the
   result is correct on either endianness. Layout: one compile unit; its
   children are the subprogram DIEs (streamed after each function, while the
   local symbol table is still alive) followed by one DIE per typtab entry
   (emitted by dumpdbgtail, when all types are known). Variables use
   DW_OP_fbreg against a frame base of DW_OP_breg<frame reg>, i.e. the same
   frame-pointer-relative offsets the generated code uses; register-promoted
   locals get a DW_OP_reg location naming their register (debug part 3).
   Promotion identities distinguish block locals whose lifetimes reuse the
   same frame offset; outer-frame reads recover saved non-leaf registers
   through the prologue's .cfi_offset. Block-scoped locals are
   harvested by
   ssymtabcut into dbgloclst; they get plain variable DIEs, not lexical
   blocks, so two block locals sharing one name are both listed. */
func dbglocadd(nm:*char,typ:int,off:int,promid:int)
{
  if(ndbgloc>=adbgloc)
  {
    adbgloc=adbgloc+64;
    chkmem(dbgloclst=realloc(dbgloclst,adbgloc*sizeof(sdbgloc)));
  }
  strcp(dbgloclst[ndbgloc].name,nm);
  dbgloclst[ndbgloc].typ=typ;
  dbgloclst[ndbgloc].off=off;
  dbgloclst[ndbgloc].promid=promid;
  ndbgloc++;
}
func dbyte(n:int){ot(".byte ");outdec(n);nl();}
func duleb(n:int){ot(".uleb128 ");outdec(n);nl();}
func dsleb(n:int){ot(".sleb128 ");outdec(n);nl();}
func d4byte(n:int){ot(".4byte ");outdec(n);nl();}
func dstrz(s:*char){ot(".asciz \"");outgasstr(s);outstr("\"");nl();}
func dref(t:int){ot(".4byte .LT");outdec(t);outstr("-.Lcu0");nl();}
/* length in bytes of the SLEB128 encoding of v (for exprloc lengths) */
func sleblen(v:int)
{
  var int:n,b;
  n=0;
  while(1)
  {
    b=v&127;
    v=v>>7;              /* arithmetic shift: v converges to 0 or -1 */
    n++;
    if((v==0)&&(!(b&64)))break;
    if((v==(0-1))&&(b&64))break;
  }
  return n;
}
/* one abbrev attribute pair */
func dab(at:int,form:int){duleb(at);duleb(form);}
/* the fixed abbreviation table + the compile-unit header and DIE. Called once,
   lazily, before the first subprogram DIE (the CU name -- the unit's first
   line-marker file -- is only known once parsing has started). */
func dumpdbghdr(hasline:int)
{
  var [4096]char:cwd;
  ot(".section .debug_abbrev");nl();
  outstr(".Ldebug_abbrev0");col();nl();
  duleb(1);duleb(17);dbyte(1);            /* compile_unit, has children */
  dab(37,8);                              /* producer, string */
  dab(19,11);                             /* language, data1 */
  dab(3,8);                               /* name, string */
  dab(27,8);                              /* comp_dir, string */
  dab(17,1);                              /* low_pc, addr */
  dab(18,6);                              /* high_pc, data4 length */
  dab(16,23);                             /* stmt_list, sec_offset */
  dbyte(0);dbyte(0);
  duleb(2);duleb(46);dbyte(1);            /* subprogram, has children */
  dab(63,25);                             /* external, flag_present */
  dab(3,8);dab(17,1);dab(18,6);
  dab(64,24);                             /* frame_base, exprloc */
  dab(73,19);                             /* type, ref4 */
  dbyte(0);dbyte(0);
  duleb(3);duleb(5);dbyte(0);             /* formal_parameter */
  dab(3,8);dab(73,19);dab(2,24);          /* name, type, location exprloc */
  dbyte(0);dbyte(0);
  duleb(4);duleb(52);dbyte(0);            /* variable with location */
  dab(3,8);dab(73,19);dab(2,24);
  dbyte(0);dbyte(0);
  duleb(5);duleb(52);dbyte(0);            /* variable without location */
  dab(3,8);dab(73,19);
  dbyte(0);dbyte(0);
  duleb(6);duleb(36);dbyte(0);            /* base_type */
  dab(3,8);dab(62,11);dab(11,11);         /* name, encoding, byte_size */
  dbyte(0);dbyte(0);
  duleb(7);duleb(15);dbyte(0);            /* pointer_type -> type */
  dab(73,19);
  dbyte(0);dbyte(0);
  duleb(8);duleb(15);dbyte(0);            /* bare pointer (void*, fallback) */
  dbyte(0);dbyte(0);
  duleb(9);duleb(19);dbyte(1);            /* structure_type, has children */
  dab(3,8);dab(11,6);                     /* name, byte_size data4 */
  dbyte(0);dbyte(0);
  duleb(10);duleb(13);dbyte(0);           /* member */
  dab(3,8);dab(73,19);dab(56,6);          /* name, type, member offset data4 */
  dbyte(0);dbyte(0);
  duleb(11);duleb(1);dbyte(1);            /* array_type, has children */
  dab(73,19);
  dbyte(0);dbyte(0);
  duleb(12);duleb(33);dbyte(0);           /* subrange_type */
  dab(55,6);                              /* count, data4 */
  dbyte(0);dbyte(0);
  duleb(13);duleb(52);dbyte(0);            /* global variable */
  dab(63,25);                             /* external, flag_present */
  dab(3,8);dab(73,19);dab(2,24);          /* name, type, location exprloc */
  dbyte(0);dbyte(0);
  duleb(14);duleb(24);dbyte(0);            /* unspecified_parameters (...) */
  dbyte(0);dbyte(0);
  duleb(15);duleb(17);dbyte(1);            /* compile_unit without stmt_list */
  dab(37,8);dab(19,11);dab(3,8);dab(27,8);
  dab(17,1);dab(18,6);
  dbyte(0);dbyte(0);
  duleb(16);duleb(5);dbyte(0);             /* formal_parameter after prologue */
  dab(3,8);dab(73,19);dab(2,24);
  dab(44,6);                               /* start_scope, data4 */
  dbyte(0);dbyte(0);
  dbyte(0);                               /* end of abbreviations */
  ot(".section .debug_info");nl();
  outstr(".Lcu0");col();nl();
  ot(".4byte .Lcu_end0-.Lcu_start0");nl();
  outstr(".Lcu_start0");col();nl();
  ot(".2byte 4");nl();                    /* DWARF version */
  ot(".4byte .Ldebug_abbrev0");nl();
  dbyte(target.wordsize);                 /* address size */
  if(hasline)duleb(1);else duleb(15);     /* the compile-unit DIE */
  dstrz("UPLNC langc");
  dbyte(1);                               /* DW_LANG_C89 */
  dstrz(dbgmain);
  /* comp_dir lets the debugger resolve relative source names in .debug_line
     and the CU name from any working directory */
  if(!getcwd(cwd,4096))cwd[0]=0;
  dstrz(cwd);
  if(target.wordsize==8){ot(".8byte .Ltext0");nl();}
  else{ot(".4byte .Ltext0");nl();}
  ot(".4byte .Letext0-.Ltext0");nl();
  if(hasline){ot(".4byte .Ldebug_line0");nl();} /* this unit's line table */
  ol(target.dir_text);
}
/* Subprogram + parameter/variable DIEs for the function just flushed. gp is
   its symbol and fnum its .LFB/.LFE label number. Called while locsymtab still
   holds the function-scope names; block locals come from dbgloclst. */
func dbgvar(nm:*char,typ:int,off:int,ispar:int,promid:int,fnum:int)
{
  var int:shifted,r;
  if(!an(nm[0]))return 0;                 /* internal names like `0sret` */
  r=dbgpromreg(promid);
  if(r>=0)
  {
    if(ispar)duleb(16);else duleb(4);
    dstrz(nm);
    dref(typ);
    duleb(1);dbyte(80+r);                 /* exprloc: DW_OP_reg0+r */
    if(ispar)
    {
      ot(".4byte .LPS");outdec(fnum);outstr("-.LFB");outdec(fnum);nl();
    }
    return 0;
  }
  shifted=off;
  if(off<0)shifted=off+dbgpromshift();    /* non-leaf save area moved us down */
  if(ispar)duleb(16);else duleb(4);
  dstrz(nm);
  dref(typ);
  duleb(1+sleblen(shifted));              /* exprloc: DW_OP_fbreg <sleb> */
  dbyte(145);
  dsleb(shifted);
  if(ispar)
  {
    ot(".4byte .LPS");outdec(fnum);outstr("-.LFB");outdec(fnum);nl();
  }
  return 0;
}
func dumpfndbg(gp:*ssym,fnum:int)
{
  var *ssymlist:q;
  var int:i;
  if(!dbgmain[0])return 0;                /* no marker file: line info absent */
  if(!g_cu){dumpdbghdr(1);g_cu=1;}
  ot(".section .debug_info");nl();
  duleb(2);                               /* subprogram, children follow */
  dstrz(gp->name);
  if(target.wordsize==8){ot(".8byte .LFB");outdec(fnum);nl();}
  else{ot(".4byte .LFB");outdec(fnum);nl();}
  ot(".4byte .LFE");outdec(fnum);outstr("-.LFB");outdec(fnum);nl();
  duleb(2);dbyte(112+dwframe());dbyte(0); /* frame_base: DW_OP_breg<fp> 0 */
  dref(gp->type);
  /* Keep the function signature contiguous and exact: explicit metadata also
     covers stack-passed parameters, whose positive offsets look like locals. */
  for(q=locsymtab.lst;q;q=q->next)
  if((q->sym.sort==S_VARL)&&q->sym.ispar)
  dbgvar(q->sym.name,q->sym.type,q->sym.offset,1,q->sym.promid,fnum);
  if(gp->isva)duleb(14);                  /* DW_TAG_unspecified_parameters */
  for(q=locsymtab.lst;q;q=q->next)
  if((q->sym.sort==S_VARL)&&(!q->sym.ispar))
  dbgvar(q->sym.name,q->sym.type,q->sym.offset,0,q->sym.promid,fnum);
  for(i=0;i<ndbgloc;i++)                  /* block locals live here now */
  dbgvar(dbgloclst[i].name,dbgloclst[i].typ,dbgloclst[i].off,0,dbgloclst[i].promid,fnum);
  dbyte(0);                               /* end of subprogram children */
  ol(target.dir_text);
  return 0;
}
/* A defined global variable. Its location is DW_OP_addr followed by a
   target-sized relocatable address, so it works for .comm, .data and .rodata. */
func dbgglob(sym:*ssym)
{
  duleb(13);
  dstrz(sym->name);
  dref(sym->type);
  duleb(1+target.wordsize);dbyte(3);       /* exprloc: DW_OP_addr <address> */
  if(target.wordsize==8)ot(".8byte ");else ot(".4byte ");
  outname(sym->name);nl();
}
/* the DIE for typtab entry i (label .LT<i>); structs get member children */
func dbgtype(i:int)
{
  var int:k,enc;
  var *char:nm;
  outstr(".LT");outdec(i);col();nl();
  if(typtab[i].sort==V_PTR)
  {
    k=typtab[i].type;
    if((k>0)&&(k<typptr)){duleb(7);dref(k);}
    else duleb(8);
    return 0;
  }
  if(typtab[i].sort==V_ARR)
  {
    duleb(11);dref(typtab[i].type);
    duleb(12);d4byte(typtab[i].dim);
    dbyte(0);
    return 0;
  }
  if(typtab[i].sort==V_STR)
  {
    duleb(9);
    dstrz(typtab[i].name);
    d4byte(typtab[i].size);
    for(k=typtab[i].type;k;k=fieldtab[k].next)
    {
      if(typtab[fieldtab[k].type].sort==V_FNC)continue;   /* method slot */
      duleb(10);
      dstrz(fieldtab[k].name);
      dref(fieldtab[k].type);
      d4byte(fieldtab[k].offset);
    }
    dbyte(0);
    return 0;
  }
  if(typtab[i].sort==V_FND)
  {
    nm="int";enc=5;
    if(i==T_CHAR){nm="char";enc=6;}
    else if(i==T_DOUBLE){nm="double";enc=4;}
    else if(i==T_FLOAT){nm="float";enc=4;}
    else if(i==T_UINT){nm="unsigned";enc=7;}
    else if(i==T_LLONG){nm="long long";enc=5;}
    else if(i==T_ULLONG){nm="unsigned long long";enc=7;}
    else if(i==T_UCHAR){nm="unsigned char";enc=8;}
    duleb(6);
    dstrz(nm);
    dbyte(enc);
    dbyte(gettsize(i));
    return 0;
  }
  duleb(8);                               /* V_FNC and anything else: void* */
  return 0;
}
/* close the debug info: code-end label, the type DIEs, the CU terminator, and
   the empty labelled .debug_line section that gas fills with the line table
   generated from the .loc directives (label = this unit's table start). */
func dumpdbgtail()
{
  var int:i;
  var *ssymlist:q;
  ol(target.dir_text);
  outstr(".Letext0");col();nl();
  ot(".section .debug_info");nl();
  for(q=glbsymtab.lst;q;q=q->next)
  if((q->sym.sort==S_VARG)&&q->sym.dfd)dbgglob(&q->sym);
  for(i=1;i<typptr;i++)dbgtype(i);
  dbyte(0);                               /* end of compile-unit children */
  outstr(".Lcu_end0");col();nl();
  ot(".section .debug_line");nl();
  outstr(".Ldebug_line0");col();nl();
  ol(target.dir_text);   /* leave the assembler in .text for the trailer */
}
func dofunc()
{
  var [NAMESIZE]char:n;
  var [NAMESIZE]char:argn;
  var int:argtype;
  var *ssym:gp;
  var int:k;
  var [32]int:paramtyp;  /* parameter types, by source position */
  var int:nfpparam;      /* M4 slice 4b: how many params are doubles */
  var int:nintparam;     /* x86_64/arm64 integer-class parameter count */
  var int:nstackparam;   /* parameters assigned to positive stack slots */
  var int:isva;          /* varargs: the parameter list ended with `...` */
  var int:nfixed;        /* number of named parameters before `...` */
  var int:pcnst;         /* current parameter is const */
  var *ssym:pidxsym;     /* its symbol (to set the cnst flag) */
  nfpparam=0;
  nintparam=0;
  nstackparam=0;
  isva=0;
  nfixed=0;
  g_vaoff=0;
  comment();
  ol(".fnc");
  if(methodcls&&methodidx)
  {
    makemethodname(n,typtab[methodcls].name,fieldtab[methodidx].name);
  }
  else if(!symname(n))
  {
    error("wrong function declaration");
    reset();
    return ;
  }
  comment();
  outstr(">> ");
  outstr(n);
  nl();
  gp=findglb(n);
  /*comment();
  outstr("gp:");
  outdec(gp);
  nl();*/
  if(gp){
    if(gp->sort!=S_FUNC)error("multidef");
  }
  else
  {
    gp=addglb(n,S_FUNC,0,0,T_INT);
  }
  curfunc=gp;
  cursret=0;   /* M6 2b: set below if this function returns a struct */
  if(!match(tlarg/*"("*/))error("missing '('");
  argstk=0;
  Zsp=0;
  /*locptr=STARTLOC;*/
  ssymtabfree(&locsymtab);
  if(methodcls&&methodidx)
  {
    if(target.arch!=ARCH_I386)
    {pidxsym=addloc("this",S_VARL,1,-(argstk+target.wordsize),getptrty(methodcls));pidxsym->wused=1;}
    else
    {pidxsym=addloc("this",S_VARL,1,argstk+2*target.wordsize,getptrty(methodcls));pidxsym->wused=1;}
    pidxsym->ispar=1;
    paramtyp[0]=T_INTP;   /* 'this' is a pointer (integer class), never a double */
    nintparam=1;
    argstk=argstk+target.wordsize;
  }
  while(!match(trarg/*")"*/))
  {
    if(match("..."))
    {
      /* varargs: `...` must close the list; the loop condition eats the ')' */
      isva=1;
      continue;
    }
    if(isva)
    {
      error("')' expected after '...'");
      junk();
      break;
    }
    pcnst=0;
    while(amatch("const",5))pcnst=1;   /* const parameter: read-only in the body */
    if(cbtype())
    {
      argtype=gettypen();
      if(match(":"));
      if(!symname(argn))
      {
        error("parameter name expected");
        junk();
      }
      /*if(endst())break;*/
    }
    else
    {
      if(!symname(argn))
      {
        error("parameter name expected");
        junk();
      }
      if(endst())break;
      if(!match(":"))error("':' expected");
      argtype=gettypen();
    }
    /* aggregate parameters would be laid out by value here while the caller
       passes a pointer (the argument decay) -- an accepted-but-miscompiled
       mismatch (a struct param read garbage: found in review of PR #86).
       Reject both until a callee-copy convention exists (see ROADMAP). */
    if(typtab[argtype].sort==V_STR)
    error("struct parameters are not supported yet: declare *TYPE and pass a pointer");
    if(typtab[argtype].sort==V_ARR)
    error("array parameters are not supported yet: declare *TYPE (arrays decay to pointers)");
    k=gettsize(argtype);
    nfixed=nfixed+1;
    /* round arg slot up to a target word (i386: 4, x86_64: 8) */
    if(k&(target.wordsize-1))k=k+target.wordsize-(k&(target.wordsize-1));
    if(target.arch!=ARCH_I386)
    {
      /* Register parameters are spilled to -(slot)(fp); supported overflow
         parameters remain in caller-provided positive stack slots. */
      var int:pidx;var int:boff;var int:inreg;
      pidx=argstk/target.wordsize;
      if(argtype==T_FLOAT)   /* slice 5: float at the ABI boundary is single-prec */
      error("float parameter not supported yet -- use double");
      if(pidx<32)paramtyp[pidx]=argtype;
      else error("too many function parameters");
      /* x86_64/arm64 allocate integer and FP argument registers independently.
         RISC-V/MIPS keep the existing positional integer-register convention. */
      inreg=0;
      if((target.arch==ARCH_X86_64)||(target.arch==ARCH_ARM64))
      {
        if(argtype==T_DOUBLE)
        {
          if(nfpparam<8)inreg=1;
          nfpparam=nfpparam+1;
        }
        else
        {
          if(nintparam<target.nargreg)inreg=1;
          nintparam=nintparam+1;
        }
      }
      else
      {
        if(pidx<target.nargreg)inreg=1;
        if(argtype==T_DOUBLE)nfpparam=nfpparam+1;
      }
      /* Big-endian: a sub-word param (char) is passed/spilled inside a full word,
         so its byte lives at the *high* end of the slot. Shift the symbol offset
         to that byte; reads/writes/address-of then all hit the right byte. */
      boff=0;
      if(target.bigendian&&(gettsize(argtype)<target.wordsize))
      boff=target.wordsize-gettsize(argtype);
      if(inreg)
      pidxsym=addloc(argn,S_VARL,1,-(argstk+target.wordsize)+boff,argtype);
      else
      /* stack params sit above the 16-byte frame record at a per-slot stride
         (==wordsize, but 16 on arm64 where each pushed arg is a 16-byte slot) */
      {
        pidxsym=addloc(argn,S_VARL,1,2*target.wordsize+nstackparam*target.stackslot+boff,argtype);
        nstackparam=nstackparam+1;
      }
      argstk=argstk+target.wordsize;
    }
    else
    {
      pidxsym=addloc(argn,S_VARL,1,argstk+2*target.wordsize,argtype);
      argstk=argstk+k;
    }
    pidxsym->ispar=1;
    if(pcnst)pidxsym->cnst=1;   /* const: rejected in ct_ASSIGN and ++/-- */
    pidxsym->wused=1;           /* parameters are exempt from the unused warning */
    if(!match(","))if(ch()!=')')
    {
      error("comma or ')' expected");
      break;
    }
    if(endst())break;
  }
  if((nfpparam>0)&&((target.arch==ARCH_X86_64)||(target.arch==ARCH_ARM64)))
  {
    if(nintparam>target.nargreg)error(">6 integer parameters alongside floats");
    if(nfpparam>8)error(">8 floating-point parameters");
  }
  /* optional return-type annotation:  func f(...) : double  (M4 slice 4b).
     Absent -> int (unchanged); set on gp so forward declarations carry it too. */
  {
    var int:sawann;
    sawann=0;
    if(match(":"))
    {
      sawann=1;
      gp->type=gettypen();
      if(gp->type==T_FLOAT)   /* slice 5: float return is single-prec at the ABI */
      error("float return not supported yet -- use double");
    }
    /* a method's return type lives on its SLOT in the struct declaration
       (call sites read it from there, so it is always visible before any
       call). A definition may repeat it, but must agree; without an
       annotation it inherits the slot type. */
    if(methodcls&&methodidx)
    {
      var int:mslot;
      mslot=typtab[fieldtab[methodidx].type].type;
      if(sawann&&(gp->type!=mslot))
      error("method return type conflicts with its struct declaration");
      if(!sawann)gp->type=mslot;
      if(typtab[gp->type].sort==V_STR)
      error("a struct-returning method is not supported yet");
      if(typtab[gp->type].sort==V_ARR)
      error("an array-returning method is not supported yet");
    }
  }
  if(isva)
  {
    /* varargs restrictions (all error cleanly rather than miscompile):
       methods and struct returns use the last-parameter slot themselves; FP
       named params would shift the integer register numbering under the flat
       va-area model; and on the register targets every arg must arrive in a
       register for the va area to be contiguous. */
    if(methodcls&&methodidx)error("a variadic method is not supported yet");
    if(typtab[gp->type].sort==V_STR)error("a variadic struct-returning function is not supported yet");
    if(nfpparam)error("floating-point parameters in a variadic function are not supported yet");
    if((target.arch!=ARCH_I386)&&(argstk/target.wordsize>=target.nargreg))
    error("this many named parameters in a variadic function are not supported yet");
  }
  if(gp->isva&&(!isva))
  error("conflicting variadic function declaration");
  if(gp->isva&&isva&&(gp->nfixed!=nfixed))
  error("conflicting variadic function declaration");
  gp->isva=isva;
  gp->nfixed=nfixed;
  if(match(";"))return ;
  nfunc++;
  var *snamelist:savenmlst;
  savenmlst=cnmlst;
  cnmlst=gp->nmlst;
  var *scodegen:savecg;
  /*fprintf(stderr,"dofunc:ccg=%d\n",ccg);*/
  savecg=ccg;
  /*fprintf(stderr,"dofunc:savecg=%d\n",savecg);*/
  var scodegen:codeg;
  cg_init(&codeg);
  ccg=&codeg;
  ndbgloc=0;   /* -g: fresh block-local harvest for this function */
  g_promid=0;
  if(gp->dfd)error("this function was already defined");
  gp->dfd=1;
  ol(target.dir_text);
  ol(target.dir_align);
  outasm(target.dir_globl);
  outname(n);
  nl();
  ot(target.dir_type);
  tab();
  outname(n);
  outasm(target.dir_func);
  nl();
  outname(n);
  col();
  nl();
  /* -g: open the CFI frame and place the subprogram's low-pc label (.LFB<n>,
     paired with .LFE<n> after the code flush; both feed the DWARF DIEs). */
  if(g_debug)
  {
    outstr(".LFB");outdec(nfunc);col();nl();
    ot(".cfi_startproc");nl();
  }
  /*ol("pushl %ebp");
  ol("movl %esp, %ebp");*/
  /* M6 2b: a struct-returning function takes a hidden pointer to the caller's
     result location as its LAST parameter (added after the explicit params, so
     at the call site it is pushed first and lands in the last argument register /
     stack slot). doreturn copies the returned struct through it. A method (which
     already has a hidden 'this') returning a struct is not supported yet. */
  if((typtab[gp->type].sort==V_STR)&&!(methodcls&&methodidx))
  {
    /* the sret pointer is the last param; on the register targets it must land in
       a free argument register, i.e. the explicit params must leave one. A struct
       return alongside >= nargreg explicit params (sret would spill to the stack)
       is not supported yet -- reject cleanly rather than miscompile. i386 passes
       every param on the stack, so it has no such limit. */
    if((target.arch!=ARCH_I386)&&(argstk/target.wordsize>=target.nargreg))
    error("a struct-returning function with this many parameters is not supported yet");
    if(target.arch!=ARCH_I386)
    cursret=addloc("0sret",S_VARL,1,-(argstk+target.wordsize),T_INTP);
    else
    cursret=addloc("0sret",S_VARL,1,argstk+2*target.wordsize,T_INTP);
    cursret->ispar=1;
    if(argstk/target.wordsize<32)paramtyp[argstk/target.wordsize]=T_INTP;
    else error("too many function parameters");
    nintparam=nintparam+1;
    argstk=argstk+target.wordsize;
  }
  /* -g: attribute the prologue to the function-header line, so a breakpoint on
     the function stops with the frame already set up at the first statement. */
  if(g_debug&&cfile[0])zloc(cline,cfile);
  zenter();
  if(target.arch!=ARCH_I386)
  {
    /* Reserve slots for register parameters. Mixed x86_64/arm64 signatures
       classify integer and FP registers independently, so as many as fourteen
       source positions can arrive in registers; the other targets retain the
       positional integer-register convention. */
    var int:nsp;
    nsp=argstk/target.wordsize;
    if((nfpparam>0)&&((target.arch==ARCH_X86_64)||(target.arch==ARCH_ARM64)))
    {
      var int:pi;var int:ireg;var int:freg;
      if(nsp>32)nsp=32;  /* the parser has already diagnosed this case */
      if(nsp>0)Zsp=modstk(Zsp-nsp*target.wordsize);
      ireg=0;freg=0;
      for(pi=0;pi<nsp;pi++)
      {
        if(paramtyp[pi]==T_DOUBLE)
        {
          if(freg<8)sargfp(-(pi+1)*target.wordsize,freg);
          freg=freg+1;
        }
        else
        {
          if(ireg<target.nargreg)sargint(-(pi+1)*target.wordsize,ireg);
          ireg=ireg+1;
        }
      }
    }
    else
    {
      if(nsp>target.nargreg)nsp=target.nargreg;
      if(nsp>0)
      {
        Zsp=modstk(Zsp-nsp*target.wordsize);
        /* riscv and mips pass FP args in integer registers, so a double param
           arrives in an integer arg register too -- spill it (its bits) with
           plain integer stores, then read it back as a double. */
        spillargs(nsp);
      }
    }
    if(isva)
    {
      /* varargs: spill the remaining arg registers just below the named params,
         in REVERSE register order, so the variadic tail is contiguous and walks
         upward -- vararg j (register nsp+j-1) lands at -(nsp+kv-j+1)*ws, and
         vastart() = fp - nargreg*ws points at vararg 1. */
      var int:kv;var int:jv;
      kv=target.nargreg-nsp;
      if(kv>0)
      {
        Zsp=modstk(Zsp-kv*target.wordsize);
        for(jv=1;jv<=kv;jv++)
        sargint(0-((nsp+kv-jv+1)*target.wordsize),nsp+jv-1);
      }
      g_vaoff=0-(target.nargreg*target.wordsize);
    }
  }
  else if(isva)
  {
    /* i386 cdecl: the caller's stack is already the va area -- the first
       variadic arg sits right above the named params. */
    g_vaoff=argstk+2*target.wordsize;
  }
  if(target.csrsave)
  {
    /* reserve frame slots for the callee-saved spill regs and save them, so a C
       caller's values in rbx/r12/r13 (i386 ebx/esi/edi) survive a call into this
       function; restored before every return. */
    Zsp=modstk(Zsp-target.nsavereg*target.wordsize);
    csrslot=Zsp;
    savecsr(csrslot);
  }
  /* Word-scalar parameters (the receiver included) are promotion candidates,
     like body locals. The marker sits after every argument spill above, so a
     promoted parameter's entry load reads its already-written slot -- also
     what makes reusing dead argument registers as leaf registers safe. A
     variadic function's named params stay in memory: they anchor the register
     save area that vastart() walks. Internal names (`0sret`) stay put too. */
  if(!isva)
  {
    var *ssymlist:pq;
    for(pq=locsymtab.lst;pq;pq=pq->next)
    if((pq->sym.sort==S_VARL)&&pq->sym.ispar&&an(pq->sym.name[0])
    &&((pq->sym.type==T_INT)||(pq->sym.type==T_UINT)||is64(pq->sym.type)
    ||(typtab[pq->sym.type].sort==V_PTR)))
    {
      pq->sym.promid=++g_promid;
      zparam(pq->sym.offset,pq->sym.promid);
    }
  }
  /* Parameter frame/register locations become valid only after the frame,
     argument spills, and any promoted-parameter entry loads are complete. */
  if(g_debug)zpromstart(nfunc);
  g_fnbody=1;
  statemen();
  /* unused-variable warnings for the locals still open at the function end;
     block-scoped ones were checked when their scope closed (ssymtabcut) */
  {
    var *ssymlist:wl;
    for(wl=locsymtab.lst;wl;wl=wl->next)warnunused(&wl->sym);
  }
  /*ol("movl %ebp, %esp");
  ol("popl %ebp");*/
  if(target.csrsave)restcsr(csrslot);
  zleave();
  zret();
  cg_print(&codeg);
  cg_done(&codeg);
  /* -g: close the CFI frame and the subprogram's address range, then write
     the subprogram + variable DIEs while locsymtab still holds the names */
  if(g_debug)
  {
    outstr(".LFE");outdec(nfunc);col();nl();
    ot(".cfi_endproc");nl();
    dumpfndbg(gp,nfunc);
  }
  /*fprintf(stderr,"dofunc:savecg=%d\n",savecg);*/
  ccg=savecg;
  cnmlst=savenmlst;
  /*fprintf(stderr,"dofunc:ccg=%d\n",ccg);*/
}
/* unused-variable warning: a body local never referenced after declaration.
   Parameters and 'this' are pre-marked used; hidden temps/sret start with a
   digit. The warning is located at the declaration file and line. */
func warnunused(s:*ssym)
{
  if((s->sort!=S_VARL)||s->wused||((s->name[0]>='0')&&(s->name[0]<='9')))
  return 0;
  warnat("unused variable '",s->name,"'",s->line,s->wfile);
  return 0;
}
/* warning() located at a recorded line and file rather than the current one;
   the message is pre, the name, then post. */
func warnat(pre:*char,nm:*char,post:*char,ln:int,fl:*char)
{
  var [WMSGSIZE]char:wmsg;
  var [FILESIZE]char:savecf;
  var int:wk,savecl;
  wk=0;
  while(*pre&&(wk<WMSGSIZE-1))wmsg[wk++]=*pre++;
  while(*nm&&(wk<WMSGSIZE-1))wmsg[wk++]=*nm++;
  while(*post&&(wk<WMSGSIZE-1))wmsg[wk++]=*post++;
  wmsg[wk]=0;
  savecl=cline;
  strcp(savecf,cfile);
  cline=ln;
  strcp(cfile,fl);
  warning(wmsg);
  cline=savecl;
  strcp(cfile,savecf);
}
/* Undeclared identifiers (LANGUAGE.md section 5). A name with no visible
   declaration compiles to the address of an external symbol of that name:
   right for a function defined later or elsewhere, but a stray name -- a
   block local used after its block, a typo, a global used before its
   declaration -- links silently whenever some symbol of that name exists
   (libc's `time`, say). A direct call stays quiet (an old-style external
   call); any other use is noted here, once per name, at the name's own line,
   and judged by chkundecl at the end of the unit, once every later
   definition is known. */
func noteundecl(nm:*char)
{
  var int:i;
  for(i=0;i<nundecl;i++)if(strid(undecl[i].name,nm))return 0;
  if(nundecl>=aundecl)
  {
    aundecl=aundecl+16;
    chkmem(undecl=realloc(undecl,aundecl*sizeof(sundecl)));
  }
  strcp(undecl[nundecl].name,nm);
  undecl[nundecl].line=cline;
  strcp(undecl[nundecl].wfile,cfile);
  nundecl++;
  return 1;
}
func chkundecl()
{
  var int:i;
  var *ssym:k;
  for(i=0;i<nundecl;i++)
  {
    k=findglb(undecl[i].name);
    if(!k)
    warnat("undeclared identifier '",undecl[i].name,
    "' (taken as the address of an external symbol)",undecl[i].line,undecl[i].wfile);
    else if(k->sort!=S_FUNC)   /* the use took its address, not its value */
    warnat("'",undecl[i].name,"' used before its declaration",
    undecl[i].line,undecl[i].wfile);
  }
}
func _zret()
{
  ol("ret");
}
func statemen()
{
  var int:fnbody;
  /*fprintf(stderr,"statemen():ccg=%d\n",ccg);*/
  /* Only the function's own statement sees the mark, whatever it is; brace
     depth can't tell, as a body need not be braced (`func f() switch ...`). */
  fnbody=g_fnbody;
  g_fnbody=0;
  g_stmtclosed=0;
  blanks();
  if((!ch())&&iseof)return 0;
  /* -g: mark this statement's source line in the op stream. After blanks()
     cline/cfile are synced to the statement's first token (lpp1 markers
     included); without markers (raw stdin) there is no file to name, so skip. */
  if(g_debug&&cfile[0])zloc(cline,cfile);
  if(amatch("var",3))dolocvar();
  else if(match(tlcomp/*"{"*/))
  {
    if(fnbody)compound();  /* the function body: dofunc reads its locals after */
    else doblock();        /* any other block is a name scope */
  }
  else if(amatch("if",2))
  {
    doif();
    lastst=stif;
  }
  else if(amatch("while",5))
  {
    dowhile();
    lastst=stwhile;
  }
  else if(amatch("for",3))
  {
    dofor();
    lastst=stfor;
  }
  else if(amatch("do",2))
  {
    dodo();
    lastst=stdo;
  }
  else if(amatch("switch",6))
  {
    doswitch();
    lastst=stswitch;
  }
  else if(amatch("return",6))
  {
    doreturn();
    ns();
    lastst=streturn;
  }
  else if(amatch("break",5))
  {
    dobreak();
    ns();
    lastst=stbreak;
  }
  else if(amatch("continue",8))
  {
    docont();
    ns();
    lastst=stcont;
  }
  else if(match(";"))g_stmtclosed=1;
  else
  {
    g_stmtexp=1;   /* expressi warns if the whole statement is a comparison */
    expdiscard();
    ns();
    lastst=stexp;
  }
  return lastst;
}
/* M6 2b: copy a struct (the lvalue `src`) through the pointer held in the local
   `sretsym` -- i.e. *sretsym = src. Word-by-word (byte tail if any): load the
   pointer, push it, load the source word, store it through the popped pointer at
   the running offset. Used by doreturn to write the result into the caller's
   sret location. */
func copystructp(sretsym:*ssym,src:*elval)
{
  var elval:pw,sw,dp;
  var int:n,off,ws;
  n=typtab[src->typ].size;
  ws=target.wordsize;
  off=0;
  while(off+ws<=n)
  {
    pw.sort=L_ID;pw.idx=sretsym;pw.offset=0;pw.typ=T_INTP;getmem(&pw);
    zpush();
    sw.sort=L_ID;sw.idx=src->idx;strcp(sw.name,src->name);sw.offset=src->offset+off;sw.typ=T_INT;getmem(&sw);
    dp.sort=L_SP;dp.offset=off;dp.typ=T_INT;store(&dp);
    off=off+ws;
  }
  while(off<n)
  {
    pw.sort=L_ID;pw.idx=sretsym;pw.offset=0;pw.typ=T_INTP;getmem(&pw);
    zpush();
    sw.sort=L_ID;sw.idx=src->idx;strcp(sw.name,src->name);sw.offset=src->offset+off;sw.typ=T_CHAR;getmem(&sw);
    dp.sort=L_SP;dp.offset=off;dp.typ=T_CHAR;store(&dp);
    off=off+1;
  }
}
var g_tmpn:int;
/* hidden frame temp for an UNCAPTURED struct-returning call: the call writes
   its result here through the sret pointer, and the call expression then IS
   this temp -- an ordinary named struct lvalue -- so f().m, s = f().sub,
   return f() and a discarded f() all work with the existing struct machinery.
   Allocated like a local (block exit / loop restore releases it); the name
   starts with a digit, so user code can never collide with it. */
func mkstemp(typ:int)
{
  var [NAMESIZE]char:nm;
  var int:k,n;
  var *ssym:sym;
  strcp(nm,"0tmp");
  n=++g_tmpn;
  k=4;
  if(n>=1000)nm[k++]='0'+((n/1000)%10);
  if(n>=100)nm[k++]='0'+((n/100)%10);
  if(n>=10)nm[k++]='0'+((n/10)%10);
  nm[k++]='0'+(n%10);
  nm[k]=0;
  k=gettsize(typ);
  k=roundup(k);k=slotup(k);
  sym=addloc(nm,S_VARL,1,Zsp-k,typ);
  Zsp=modstk(Zsp-k);
  return sym;
}
/* pre-allocate the struct temps of a statement's expression tree BEFORE any
   code is emitted: mkstemp moves sp, so allocating mid-expression (while an
   operand sits pushed on the stack) would make the later pop grab the temp
   instead of the operand. Walked after foldtree at every statement-level
   entry; the temp is stashed on the OP_FUNC node (leaf.idx is unused there --
   getenode callocs, so it is null unless set here). A captured s=f() wastes
   its (unused) temp slot until block exit -- harmless. */
func prestemps(node:*enode)
{
  if(!node)return;
  prestemps(node->l);
  prestemps(node->r);
  prestemps(node->third);
  if((node->op==OP_FUNC)&&node->l&&(node->l->op==OP_LEAF)
  &&node->l->leaf.idx&&(node->l->leaf.idx->sort==S_FUNC)
  &&(typtab[node->l->leaf.idx->type].sort==V_STR))
  node->leaf.idx=mkstemp(node->l->leaf.idx->type);
}
/* M6 2b: compute the address of a (named local or global) lvalue into the
   accumulator and push it -- used to pass &dst as a struct-return sret pointer. */
func pushaddr(lval:*elval)
{
  if(lval->idx&&(lval->idx->sort==S_VARL))
  zlea(lval->idx->offset+lval->offset,lval->idx->promid);
  else if(lval->idx&&(lval->idx->sort==S_VARG))zlda(lval->idx->name,lval->offset);
  else error("cannot take the address of the struct-return target");
  zpush();
}
func doreturn()
{
  if(!endst())
  {
    if(cursret)
    {
      /* M6 2b: struct-returning function -- the return expression is a struct
         lvalue; copy it through the hidden sret pointer (do NOT rvalue it). */
      var *enode:rn;var elval:rlv;
      rn=bexptree();
      foldtree(rn);
      prestemps(rn);   /* return f(): the chained call needs its temp */
      treetocode(rn,&rlv);
      if(typtab[rlv.typ].sort!=V_STR)
      error("a struct-returning function must return a struct");
      else if((rlv.sort!=L_ID)||(!rlv.idx))
      error("the returned struct must be a named struct variable (returning *p or a struct through a pointer is not supported yet)");
      else if(typtab[rlv.typ].size!=typtab[curfunc->type].size)
      error("returned struct has the wrong size");
      else copystructp(cursret,&rlv);
      delenode(rn);
    }
    else
    {
      var int:rt;
      rt=expressi();
      /* convert the return value to the function's return type. A long long return
       on i386 must leave the full %edx:%eax pair, not just the low word. */
      if(curfunc)convto(curfunc->type,rt);
      else if(rt==T_DOUBLE)zf2i();
    }
  }
  if(target.csrsave)restcsr(csrslot);
  zleave();
  /*ol("movl %ebp, %esp");
  ol("popl %ebp");*/
  zret();
}
/* panic-mode recovery: after an error inside a statement, skip to the next
   statement boundary (`;` consumed, `}` left for the block logic), so one
   mistake yields one message -- and the parser always makes progress, where an
   unrecognized token used to re-enter statemen forever. */
func syncstmt()
{
  while(1)
  {
    blanks();
    if(iseof)return 0;
    if(ch()==';'){gch();g_stmtclosed=1;return 0;}
    if(ch()=='}'){g_stmtclosed=1;return 0;}
    gch();
  }
}
func compound()
{
  var int:pe;
  ++ncmp;
  while(!match(trcomp/*"}"*/))
  {
    pe=errcnt;
    statemen();
    if((errcnt>pe)&&(!g_stmtclosed))syncstmt();
    if(iseof)
    {
      error("missing '}'");
      --ncmp;
      return;
    }
  }
  --ncmp;
  g_stmtclosed=1;
}
/* A nested { } block is a name scope, like a control-flow body: its locals
   die at the closing brace and their frame slots are reused. */
func doblock()
{
  var **ssymlist:blev;
  var int:bsp;
  blev=locsymtab.front;
  bsp=Zsp;
  compound();
  Zsp=modstk(bsp);
  ssymtabcut(&locsymtab,blev);
}
/* Stack padding before a call's argument pushes. The usual job is keeping sp
   16-byte aligned at the call boundary; nslots is the number of stack slots
   the call will push. PPC64/ELFv2 needs 96, not just alignment, for TWO
   reasons. (1) The callee saves its link register 16 bytes ABOVE its entry
   sp -- at [bl_sp+16, bl_sp+24) -- and our frame packs locals down to sp, so
   that slot would land on the two locals nearest sp (calc.e readline:
   getchar's LR clobbered `over`, ferror's clobbered `nul`). (2) A VARIADIC
   callee (fprintf, printf, ...) may spill r3-r10 into the caller's Parameter
   Save Area, which the ABI places at [bl_sp+32, bl_sp+96) -- 32-byte header
   plus at least 8 doublewords (ELFv2-ABI "Parameter Save Area ... shall be
   at least 8 doublewords"; the area always starts at SP+32). A 32-byte dip
   only covers the LR slot, so fprintf's spills of r7/r8/r9 landed on the
   caller's own ofil/node/r29save slots (pretree: node became the old r8
   value, 0x123e79be, and the compiler recursed on that garbage pointer
   forever -- the s2/langc.pp SIGSEGV). 96 bytes covers the header AND the
   whole save area, so nothing live sits in [bl_sp, bl_sp+96). 96 is a
   multiple of 16, so sp stays aligned; the dip and the pushed args are all
   released by the single Zsp=modstk(savezsp) after the call, so the
   bookkeeping stays symmetric. */
func callpad(nslots:int)
{
  if(target.arch==ARCH_PPC64)return 96;
  return (((Zsp-nslots*target.stackslot)%16)+16)%16;
}
func modstk(newsp:int)
{
  var int:k;
  k=newsp-Zsp;
  if(!k)return newsp;
  cmodstk(k);
  return newsp;
  if(k>0){
    ot("addl $");
    outdec(k);
    outasm(", %esp");
    nl();
    return newsp;
  }
  else
  {
    ot("subl $");
    outdec(-k);
    outasm(", %esp");
    nl();
    return newsp;
  }
}
/* Stack-pointer adjustment for the callpad dip/restore around a call site.
   On ppc64 these lower as CD_CALLPAD instead of CD_MODSTK: peephole rule C
   merges adjacent CD_MODSTK pairs, and a call's post-call restore sits right
   before the next call's pre-call dip -- merged, the two +/-32 cancel and the
   32-byte ELFv2 LR dead zone disappears, so every callee's `std 0,16(1)`
   lands on the caller's live frame (the matmul bench: a second call to
   matmul() corrupted the caller's global `a[0]`). CD_CALLPAD lowers exactly
   like CD_MODSTK on ppc64 but rule C never touches it. Other targets keep the
   plain CD_MODSTK: their pads are alignment-only and merging is harmless. */
func modstkpad(newsp:int)
{
  var int:k;
  k=newsp-Zsp;
  if(!k)return newsp;
  if(target.arch==ARCH_PPC64)ccallpadstk(k);
  else cmodstk(k);
  return newsp;
}
/* `[]` local init: hold one element's parsed tree until the count (and so the
   frame slot) is known. A declaration cannot nest inside an initializer, so a
   single buffer is enough. */
func itreeadd(p:*enode)
{
  if(nitree>=aitree)
  {
    aitree=aitree+64;
    chkmem(itreelst=realloc(itreelst,aitree*sizeof(*enode)));
  }
  itreelst[nitree++]=p;
  return 0;
}
/* An inferred local becomes visible at its declaration like every other local
   (LANGUAGE.md 6.1), so it is created BEFORE its initializer is parsed, with
   the provisional type and a placeholder offset. Parsing emits no code, and
   fixlocslot below fixes the type and offset before the first store goes out,
   so a self-reference in the initializer resolves to this local rather than
   silently binding an outer name. Creating it here also dates the symbol at
   the declaration line, not at the initializer's closing line. */
func addlocpre(nm:*char,t:int,iscnst:int)
{
  var *ssym:idx;
  idx=addloc(nm,S_VARL,1,Zsp,t);
  idx->line=cline;
  strcp(idx->wfile,cfile);
  if(iscnst)idx->cnst=1;
  return idx;
}
/* give an inferred local its final type and frame slot, the way the declarator
   loop in dolocvar does. Arrays are never promotion candidates, so no promid. */
func fixlocslot(idx:*ssym,t:int)
{
  var int:k;
  k=gettsize(t);k=roundup(k);k=slotup(k);
  idx->type=t;
  idx->offset=Zsp-k;
  Zsp=modstk(Zsp-k);
  return 0;
}
func dolocvar()
{
  var [NAMESIZE]char:sname;
  var int:typ,istyp,wcnst,hasinit,irt;
  var int:ielem,iesz,icnt,islen;   /* array-initializer element bookkeeping */
  var int:infarr;                  /* this declaration infers its [] dimension */
  var [4]int:isval;                /* string-literal pool offset from qstr */
  var *ssym:idx;
  var int:k;
  var *ssymlist:lst,lptr;
  var **ssymlist:lpom;
  var *enode:inode;
  var elval:ilv;
  lst=lptr=0;
  lpom=&lst;
  istyp=0;
  wcnst=0;hasinit=0;idx=0;
  g_infok=1;g_infarr=0;   /* a local declaration may infer a [] dimension too */
  while(amatch("const",5))wcnst=1;   /* M6: var const TYPE:name (local) */
  if(cbtype())
  {
    /*fprintf(stderr,"line=%s\n",line);
    fprintf(stderr,"can be type\n");*/
    istyp=1;
    typ=gettypen();
    if(!match(":"))error("':' expected");
    k=gettsize(typ);
    comment();
    outstr("size:");
    outdec(k);
    nl();
    k=roundup(k);k=slotup(k);
    comment();
    outdec(k);
    nl();
  }
  blanks();
  if(!an(ch()))error("expected name of variable");
  /*p1=locptr;*/
  while(symname(sname))
  {
    chkmem((*lpom)=calloc(1,sizeof(ssymlist)));
    strcp((*lpom)->sym.name,sname);
    lpom=&(*lpom)->next;
    (*lpom)=0;
    if(istyp)
    {if(match(";")){g_stmtclosed=1;break;}
      if(match("=")){hasinit=1;break;}}   /* M6: var TYPE:name = expr; (initializer) */
    else
    {if(match(":"))break;}
    if(endst())break;
    if(!match(","))
    {
      /* broken declarator list: report once and bail out -- the statement-
         level panic recovery (syncstmt) skips the rest, where misparsing the
         wreck here produced a cascade of follow-on errors. */
      error("',' or ':'|';' expected");
      delsymlist(lst);
      return 0;
    }
  }
  if(!istyp)
  {
    typ=gettypen();
    if(match("="))hasinit=1;  /* var name:TYPE = expr; (the init block ends with ns) */
    else ns();
    k=gettsize(typ);
    comment();
    outstr("size:");
    outdec(k);
    nl();
    k=roundup(k);k=slotup(k);
    comment();
    outdec(k);
    nl();
  }
  /* read and clear before any nested parse (a sizeof in the initializer calls
     gettypen) can see a stale flag */
  infarr=g_infarr;g_infok=0;g_infarr=0;
  if(infarr)
  {
    /* The frame slot cannot be sized until the initializer has been counted,
       but the name must already be visible while that initializer is parsed:
       create the symbol now with the provisional type, and let fixlocslot
       give it its real type and offset before any store is emitted. */
    if(!hasinit)error("[] needs an initializer to infer its dimension");
    if(lst&&lst->next)error("an inferred [] dimension needs a single declarator");
    idx=0;
    if(lst)
    {
      if(findloc(lst->sym.name))error("local multidef");
      else idx=addlocpre(lst->sym.name,typ,wcnst);
    }
  }
  else
  for(lptr=lst;lptr;lptr=lptr->next)
  {
    idx=findloc(lptr->sym.name);
    /*fprintf(stderr,"adding %s\n",lptr->sym.name);*/
    if(idx)
    {
      error("local multidef");
    }
    idx=addloc(lptr->sym.name,S_VARL,1,Zsp-k,typ);
    idx->line=cline;        /* the unused-variable warning cites this line */
    strcp(idx->wfile,cfile);
    if(wcnst)idx->cnst=1;   /* M6 const */
    /* Give every promotable scalar a stable identity. Frame offsets are reused
       across block scopes, so offset alone cannot identify later accesses. */
    if((typ==T_INT)||(typ==T_UINT)||is64(typ)||(typtab[typ].sort==V_PTR))
    {
      idx->promid=++g_promid;
      zlocal(Zsp-k,idx->promid);
    }
    Zsp=modstk(Zsp-k);
  }
  /*  while(symname(sname))
  {
    idx=findloc(sname);
    if(idx){
    error("local multidef");
    }
    addloc(sname,S_VARL,1,Zsp-k,typ);
    Zsp=modstk(Zsp-k);
    if(match(";"))break;
    if(endst())break;
    if(!match(","))
    {
      error("',' or ';' expected");
      junk();
      break;
    }
    }*/
  if(hasinit)
  {
    /* M6: var TYPE:name = expr;  -- emit the initializer as direct stores to
       the (last) declared variable. Below the comma operator so it stops at
       ';'. Stored directly (not via ct_ASSIGN), so a const local is
       initialized once here and rejected on any later assignment. idx is that
       last variable. Arrays take a { } element list (each element any
       expression, stored in order) or, for char arrays, a string literal
       (bytes plus the NUL stored). Unlisted local elements stay uninitialized
       -- a local initializer costs exactly the stores it writes. */
    blanks();
    if(typtab[typ].sort==V_ARR)
    {
      ielem=typtab[typ].type;
      iesz=gettsize(ielem);
      if(ch()=='"')
      {
        if((ielem!=T_CHAR)&&(ielem!=T_UCHAR))
        error("a string initializes a char array");
        else if(qstr(isval))
        {
          islen=strlen1(litq+isval[0])+1;   /* bytes including the NUL */
          /* var []char:s = "text";  -- the string's length is the dimension,
             so the slot can only be sized now */
          if(infarr)
          {
            typ=getarrty(ielem,islen);
            if(idx)fixlocslot(idx,typ);
          }
          if(islen>typtab[typ].dim)
          error("string initializer does not fit the array");
          else if(idx)
          for(icnt=0;icnt<islen;icnt++)
          {
            zldn(litq[isval[0]+icnt]);
            ilv.sort=L_ID;ilv.idx=idx;ilv.offset=icnt;ilv.typ=ielem;
            strcp(ilv.name,idx->name);
            store(&ilv);
          }
        }
      }
      else if((typtab[ielem].sort==V_ARR)||(typtab[ielem].sort==V_STR))
      {
        error("nested array and struct initializers are not supported");
        junk();
      }
      else if(!match("{"))
      {
        error("an array initializer needs { } or a string literal");
        junk();
      }
      else
      {
        if(match("}"))error("an empty initializer list");
        else
        {
          icnt=0;nitree=0;
          while(1)
          {
            inode=hier1();
            foldtree(inode);
            if(infarr)
            {
              /* the slot does not exist yet: hold the tree and emit its store
                 below, once the element count has fixed the type */
              itreeadd(inode);
              icnt++;
            }
            else
            {
              if(icnt>=typtab[typ].dim)
              {
                error("too many initializer elements for the array");
                delenode(inode);
                junk();
                break;
              }
              if(idx&&inode)
              {
                prestemps(inode);
                if(treetocode(inode,&ilv))rvalue(&ilv);
                irt=ilv.typ;
                convto(ielem,irt);
                ilv.sort=L_ID;ilv.idx=idx;ilv.offset=icnt*iesz;ilv.typ=ielem;
                strcp(ilv.name,idx->name);
                store(&ilv);
              }
              delenode(inode);
              icnt++;
            }
            if(match("}"))break;
            if(!match(","))
            {
              error("',' or '}' expected in the initializer list");
              junk();
              break;
            }
            blanks();
            if(match("}"))break;   /* allow a trailing comma */
          }
          if(infarr)
          {
            /* the count is final: fix the type and the slot (always, so the
               frame stays accounted for even on the error paths that collected
               nothing), then emit the held elements in source order */
            if(nitree)typ=getarrty(ielem,nitree);
            if(idx)fixlocslot(idx,typ);
            for(icnt=0;icnt<nitree;icnt++)
            {
              inode=itreelst[icnt];
              if(idx&&inode)
              {
                prestemps(inode);
                if(treetocode(inode,&ilv))rvalue(&ilv);
                irt=ilv.typ;
                convto(ielem,irt);
                ilv.sort=L_ID;ilv.idx=idx;ilv.offset=icnt*iesz;ilv.typ=ielem;
                strcp(ilv.name,idx->name);
                store(&ilv);
              }
              delenode(inode);
            }
            nitree=0;
          }
        }
      }
    }
    else if(typtab[typ].sort==V_STR)
    {
      error("structs cannot be initialized yet");
      junk();
    }
    else
    {
      inode=hier1();
      foldtree(inode);
      /* A malformed name-first declaration (for example `var == 1`) has no
         symbol. Parse its initializer to stay synchronized, but emit no store. */
      if(idx)
      {
        prestemps(inode);
        if(treetocode(inode,&ilv))rvalue(&ilv);
        irt=ilv.typ;
        convto(typ,irt);
        ilv.sort=L_ID;ilv.idx=idx;ilv.offset=0;ilv.typ=typ;strcp(ilv.name,idx->name);
        store(&ilv);
      }
      delenode(inode);
    }
    blanks();
    if(ch()==',')
    {
      /* var TYPE:a=expr,b;  -- an initializer only attaches to the last
         declarator here; diagnose it once and skip to ';' (no error cascade). */
      error("an initializer must be on the last declarator; write 'var TYPE:a,b=expr' or split the declaration");
      while(ch()&&(ch()!=';'))gch();
    }
    ns();
  }
  delsymlist(lst);
}
func doif()
{
  /*var int:flev;*/
  var **ssymlist:flev;
  var int:fsp;
  var int:flab1;
  var int:flab2;
  flev=locsymtab.front;
  /*flev=locptr;*/
  fsp=Zsp;
  flab1=getlabel();
  test(flab1);
  statemen();
  Zsp=modstk(fsp);
  /*locptr=flev;*/
  ssymtabcut(&locsymtab,flev);
  if(!amatch("else",4)){
    /*printlab(flab1);
  col();
  nl();*/
    clab(flab1);
    return ;
  }
  jump(flab2=getlabel());
  /*printlab(flab1);
  col();
  nl();*/
  clab(flab1);
  statemen();
  Zsp=modstk(fsp);
  /*locptr=flev;*/
  ssymtabcut(&locsymtab,flev);
  /*printlab(flab2);
  col();
  nl();
  */
  clab(flab2);
}
func test(label:int)
{
  var int:t;
  needbrac(tlarg/*"("*/);
  t=expressi();
  needbrac(trarg/*")"*/);
  branchzero(t,label);
}
func dobreak()
{
  var int:ptr;
  if(!wqptr)return ;
  ptr=readwhil();
  modstk(wqsp[ptr]);
  jump(wqlab[ptr]);
}
func docont()
{
  var int:ptr;
  if(!wqptr)return ;
  ptr=readwhil();
  modstk(wqsp[ptr]);
  jump(wqloop[ptr]);
}
func dofor()
{
  var **ssymlist:thesym;
  var int:thesp;
  var int:theloop,thecont;
  var int:thelab;
  var int:tl;var int:ct;
  /*thesym=locptr;*/
  thesym=locsymtab.front;
  thesp=Zsp;
  theloop=getlabel();
  thelab=getlabel();
  thecont=getlabel();
  addwhile(thesym,thesp,thecont,thelab);
  needbrac(tlarg/*"("*/);
  expdiscard();/* i=0 */
  ns();
  /*printlab(theloop);
  col();
  nl();*/
  clooplab(theloop);
  ct=expressi();/* i<N */
  branchzero(ct,thelab);
  ns();
  /*fprintf(stderr,"dofor:ccg=%d\n",ccg);*/
  var *scodegen:savecg;
  savecg=ccg;
  /*fprintf(stderr,"dofor:savecg=%d\n",savecg);*/
  var scodegen:cg1;
  cg_init(&cg1);
  ccg=&cg1;
  tl=getlitst();
  /*printlab(thecont);col();nl();*/
  clab(thecont);
  blanks();
  if(!streq(line+lptr,trarg)/*ch()!=')'*/)
  expdiscard();/* i++ */
  var scodegen:cg2;
  cg_init(&cg2);
  ccg=&cg2;
  getlitst();
  needbrac(trarg/*")"*/);
  statemen();
  Zsp=modstk(thesp);
  /*cg_print(&cg2);*/
  cg_transfer(&cg2,savecg);
  cg_done(&cg2);
  /*cg_print(&cg1);*/
  cg_transfer(&cg1,savecg);
  cg_done(&cg1);
  ccg=savecg;
  dumpltst(tl);
  jump(theloop);
  /*printlab(thelab);
  col();
  nl();*/
  clab(thelab);
  /*locptr=thesym;*/
  ssymtabcut(&locsymtab,thesym);
  delwhile();
}
func dodo()
{
  var *ssymlist:thesym;
  var int:thesp;
  var int:theloop;
  var int:thecont;
  var int:thelab;
  var int:ct;
  /*thesym=locptr;*/
  thesym=locsymtab.front;
  thesp=Zsp;
  theloop=getlabel();
  thecont=getlabel();
  thelab=getlabel();
  /* continue in a do-while re-tests the condition (thecont), not the body top */
  addwhile(thesym,thesp,thecont,thelab);
  /*printlab(theloop);
  col();
  nl();*/
  clooplab(theloop);
  statemen();
  Zsp=modstk(thesp);
  if(!amatch("while",5)){
    error("'while' expected");
  }
  needbrac(tlarg/*"("*/);
  clab(thecont);
  ct=expressi();
  /*ol("testl %eax, %eax");
  ot("jne");
  tab();
  printlab(theloop);
  nl();*/
  branchnonzero(ct,theloop);
  /*printlab(thelab);
  col();
  nl();*/
  clab(thelab);
  needbrac(trarg/*")"*/);
  ns();
  /*locptr=thesym;*/
  ssymtabcut(&locsymtab,thesym);
  delwhile();
}
func dowhile()
{
  var **ssymlist:thesym;
  var int:thesp;
  var int:theloop;
  var int:thelab;
  /*thesym=locptr;*/
  thesym=locsymtab.front;
  thesp=Zsp;
  theloop=getlabel();
  thelab=getlabel();
  addwhile(thesym,thesp,theloop,thelab);
  /*printlab(theloop);
  col();
  nl();*/
  clooplab(theloop);
  test(thelab);
  statemen();
  Zsp=modstk(thesp);
  jump(theloop);
  /*printlab(thelab);
  col();
  nl();*/
  clab(thelab);
  /*locptr=thesym;*/
  ssymtabcut(&locsymtab,thesym);
  delwhile();
}
/* switch(expr){ case C: ... break; ... default: ... }  -- C semantics including
   fall-through. Layout is dispatch-first: the switch value is evaluated once into
   a temp frame slot, then on entry we jump over the case bodies to a dispatch that
   compares the saved value against each (constant-expression) case label and jumps
   to the matching body; bodies fall through to one another and `break` jumps to the
   end. The compares reuse the ordinary `==` codegen (load/push/load/pop/eq), so the
   peephole and regspill passes treat them like any expression. break/continue use
   the existing loop queue (break -> end; continue -> enclosing loop). */
#define SWMAX 256
func doswitch()
{
  var **ssymlist:thesym;
  var int:thesp;
  var int:voff;var int:k;var int:rt;
  var int:endlab;var int:disp;var int:deflab;
  var int:i;var int:cont;var int:pe;
  var [SWMAX]int:cval;
  var [SWMAX]int:clb;
  var int:ncase;
  thesym=locsymtab.front;
  thesp=Zsp;
  endlab=getlabel();
  disp=getlabel();
  deflab=0;
  ncase=0;
  /* evaluate the controlling expression once, save it in a temp frame slot */
  needbrac(tlarg/*"("*/);
  rt=expressi();
  needbrac(trarg/*")"*/);
  if(rt==T_DOUBLE)zf2i();   /* switch on a double: truncate to int */
  k=roundup(gettsize(T_INT));k=slotup(k);
  voff=Zsp-k;
  zstlw(voff,0);
  Zsp=modstk(voff);
  /* break -> endlab (restores sp to thesp); continue -> enclosing loop's continue */
  if(wqptr>0)cont=wqloop[wqptr-1];
  else cont=endlab;
  addwhile(thesym,thesp,cont,endlab);
  jump(disp);               /* on entry, skip the bodies; run the dispatch */
  /* parse the body: emit case/default labels + statements, record (value,label) */
  needbrac(tlcomp/*"{"*/);
  while(!match(trcomp/*"}"*/))
  {
    blanks();
    if((!ch())&&iseof){error("unterminated switch");break;}
    if(amatch("case",4))
    {
      var int:cv;var int:j;
      cv=constexpr("case value must be a constant integer");
      if(!match(":"))error("':' expected after case value");
      for(j=0;j<ncase;j=j+1)if(cval[j]==cv)error("duplicate case value");
      if(ncase>=SWMAX)error("too many case labels");
      else{cval[ncase]=cv;clb[ncase]=getlabel();clab(clb[ncase]);ncase=ncase+1;}
    }
    else if(amatch("default",7))
    {
      if(!match(":"))error("':' expected after default");
      if(deflab)error("duplicate default");
      else{deflab=getlabel();clab(deflab);}
    }
    else
    {
      pe=errcnt;
      statemen();
      if((errcnt>pe)&&(!g_stmtclosed))syncstmt();
    }
  }
  Zsp=modstk(thesp);        /* end of body: restore sp, fall through to the end */
  jump(endlab);
  /* dispatch -- the saved value is at voff(%rbp); compares are balanced push/pops */
  clab(disp);
  Zsp=voff;                 /* runtime sp here is voff (entry subtracted to it) */
  for(i=0;i<ncase;i=i+1)
  {
    zldlw(voff,0);
    zpush();
    zldn(cval[i]);
    zpop();
    zeq();
    testnejump(clb[i]);
  }
  if(deflab)jump(deflab);
  else{Zsp=modstk(thesp);jump(endlab);}   /* no match, no default -> restore + exit */
  clab(endlab);
  Zsp=thesp;                /* every path reaches here with sp restored to thesp */
  ssymtabcut(&locsymtab,thesym);
  delwhile();
  g_stmtclosed=1;
}
func addwhile(sym:int,sp:int,loop:int,lab:int)
{
  if(wqptr>=WQMAX){
    error("too many nested loops");
    return ;
  }
  wqsym[wqptr]=sym;
  wqsp[wqptr]=sp;
  wqloop[wqptr]=loop;
  wqlab[wqptr]=lab;
  wqptr++;
}
func readwhil()
{
  if(!wqptr){
    error("no active loops");
    return 0;
  }
  return wqptr-1;
}
func delwhile()
{
  if(wqptr>0)wqptr--;
}
func _zpush()
{
  ol("pushl %eax");
  Zsp=Zsp-4;
}
func _mult()
{
  ol("imull %edx");
}
func _zpop()
{
  ol("popl %edx");
  Zsp=Zsp+4;
}
func _zmod()
{
  div();
  ol("movl %edx, %eax");
}
func _div()
{
  ol("xchgl %eax, %edx");
  ol("movl %edx, %ecx");
  ol("cltd");
  ol("idivl %ecx");
}
func _increg(k:int)
{
  if(!k)return ;
  if(k<3)while(k--)ol("incl %eax");
  else
  {
    ot("addl $");
    outdec(k);
    outstr(", %eax");
    nl();
  }
}
func _decreg(k:int)
{
  if(!k)return ;
  if(k<3)while(k--)ol("decl %eax");
  else
  {
    ot("subl $");
    outdec(k);
    outstr(", %eax");
    nl();
  }
}
func _mulreg(k:int,s:*char)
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
func _divconst(k:int)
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
  ot("divl $");
  outdec(k);
  nl();
}
func _zadd()
{
  ol("addl %edx, %eax");
}
func _zsub()
{
  ol("subl %eax, %edx");
  ol("movl %edx, %eax");
}
func _neg()
{
  ol("negl %eax");
}
func _zeq()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("sete");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _zne()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("setne");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _zge()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("setge");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _uge()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("setae");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _ule()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("setbe");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _zle()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("setle");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _ult()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("setb");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _zlt()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("setl");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _ugt()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("seta");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _zgt()
{
  ot("cmpl");
  ot("%eax, %edx");
  nl();
  ot("setg");
  ot("%al");
  nl();
  ot("movzbl");
  ot("%al, %eax");
  nl();
}
func _zor()
{
  ol("orl %edx, %eax");
}
func _zxor()
{
  ol("xorl %edx, %eax");
}
func _zand()
{
  ol("andl %edx, %eax");
}
func _asr()
{
  ol("movl %eax, %ecx");
  ol("movl %edx, %eax");
  ol("sarl %cl, %eax");
}
func _asl()
{
  ol("movl %eax, %ecx");
  ol("movl %edx, %eax");
  ol("sall %cl, %eax");
}
func _lnot()
{
  ol("testl %eax,%eax");
  ol("sete %al");
  ol("movzbl %al, %eax");
}
func _bnot()
{
  ol("notl %eax");
}
func _testjump(label:int)
{
  ol("testl %eax, %eax");
  ot("je");
  tab();
  printlab(label);
  nl();
}
func _testnejump(label:int)
{
  ol("testl %eax, %eax");
  ot("jne");
  tab();
  printlab(label);
  nl();
}
func _jump(label:int)
{
  ot("jmp ");
  printlab(label);
  nl();
}
func _zcall(sname:*char)
{
  ot("call ");
  outname(sname);
  nl();
}
func inittarget()
{
  if(archsel==ARCH_X86_64)inittgt_x86_64();
  else if(archsel==ARCH_ARM64)inittgt_arm64();
  else if(archsel==ARCH_RISCV)inittgt_riscv();
  else if(archsel==ARCH_MIPS)inittarget_mips();
  else if(archsel==ARCH_PPC64)inittgt_ppc64();
  else inittarget_i386();
}
/* ELF/GAS directives are shared by i386 and x86_64; only arch + word size
   (and, in icodegen, the register names) differ. */
func inittarget_elf()
{
  target.label_prefix=".L";
  target.sym_prefix="";
  target.dir_text=".text";
  target.dir_align=".align 16";
  target.dir_globl=".globl ";
  target.dir_type=".type";
  target.dir_func=",@function";
  target.dir_section=".section";
  target.dir_rodata=".rodata";
  target.bigendian=0;   /* little-endian default; mips overrides */
  target.strictalign=0; /* x86/arm64/riscv tolerate unaligned; mips overrides */
  target.nsavereg=3;    /* RG_B/RG_C/RG_E free for spills (i386 ebx/esi/edi) */
  target.csrsave=0;     /* default: save regs are caller-saved (arm64/riscv/mips) */
  target.directop=0;    /* backends opt in once their op lowerings use r2nd() */
  target.nlocalreg=0;   /* register-rich targets override; i386 has none */
  target.nnonleafreg=0; /* 64-bit targets override with free callee-saved regs */
}
/* round a data size/offset up to the alignment unit: a word on strict-alignment
   targets (mips faults on an unaligned ld/sd), else 4 as the i386 heritage. */
func roundup(n:int)
{
  var int:a;
  a=4;
  if(target.strictalign)a=target.wordsize;
  if(n&(a-1))n=n+a-(n&(a-1));
  return n;
}
/* round a stack-frame allocation up to the target's sp slot (16 on arm64, 8
   elsewhere). CD_MODSTK on arm64 rounds each adjustment to 16 to keep sp
   aligned, so an 8-byte local allocated with modstk(-8) costs 16 but a scope
   exit releases the ceil16 of the *sum* -- two locals leak 16 bytes per entry.
   Allocating locals in whole slots makes alloc and release round identically. */
func slotup(n:int)
{
  if(target.stackslot&&(n%target.stackslot))
  n=n+target.stackslot-(n%target.stackslot);
  return n;
}
func inittarget_i386()
{
  inittarget_elf();
  target.arch=ARCH_I386;
  target.wordsize=WORDSIZE;
  target.stackslot=WORDSIZE;
  target.nargreg=6;    /* i386 is cdecl (stack args); unused */
  target.directop=1;   /* op lowerings read the 2nd operand via r2nd() */
  target.csrsave=1;    /* %ebx/%esi/%edi are callee-saved -> save/restore them */
}
func inittgt_x86_64()
{
  inittarget_elf();
  target.arch=ARCH_X86_64;
  target.wordsize=8;   /* int==pointer==8 bytes (UPLNC's word model) */
  target.stackslot=8;
  target.nargreg=6;    /* SysV: %rdi..%r9 */
  target.directop=1;   /* op lowerings read the 2nd operand via r2nd() */
  target.nlocalreg=4;  /* %r10/%r11/%r8/%r9: caller-saved (leaf promotion) */
  target.nnonleafreg=2;/* %r14/%r15: free callee-saved (non-leaf promotion) */
  target.csrsave=1;    /* %rbx/%r12/%r13 are callee-saved -> save/restore them */
}
func inittgt_arm64()
{
  inittarget_elf();
  target.arch=ARCH_ARM64;
  target.wordsize=8;   /* AArch64 LP64: int==pointer==8 bytes */
  target.stackslot=16; /* sp must stay 16-byte aligned -> push 16 per word */
  target.nargreg=6;    /* AAPCS64 has x0..x7, but we use 6 (as on x86_64) */
  target.directop=1;   /* op lowerings read the 2nd operand via r2nd() */
  target.nlocalreg=4;  /* x11..x14: free caller-saved (leaf promotion) */
  target.nnonleafreg=2;/* x19/x20 (x21/x22 wired but unused: the 3rd/4th
                          promotions measured as static cost, no timing win) */
}
func inittgt_riscv()
{
  inittarget_elf();
  target.arch=ARCH_RISCV;
  target.wordsize=8;   /* RV64 LP64: int==pointer==8 bytes */
  target.stackslot=8;  /* RISC-V doesn't fault on 8-byte sp pushes; the
                          pad-to-16-at-calls logic keeps the ABI alignment */
  target.nargreg=8;    /* a0..a7 -- FP args share these, so 6 isn't enough */
  target.nsavereg=3;   /* RG_B/RG_C/RG_E are t1/t2/t3, distinct from t0 scratch */
  target.directop=1;   /* op lowerings read the 2nd operand via r2nd() */
  target.nlocalreg=4;  /* t4/t5/t6 + a7 (dead in a leaf): leaf promotion */
  target.nnonleafreg=2;/* s1/s2 (s3/s4 wired but unused, see arm64 note) */
}
func inittarget_mips()
{
  inittarget_elf();
  target.arch=ARCH_MIPS;
  target.wordsize=8;   /* MIPS64 N64 LP64: int==pointer==8 bytes (big-endian) */
  target.stackslot=8;  /* like riscv: no sp-alignment fault; pad at calls */
  target.nargreg=8;    /* N64: $a0..$a7 ($4..$11) */
  target.dir_align=".align 3";  /* MIPS .align is power-of-2: 2^3 = 8-byte */
  target.bigendian=1;  /* MSB-first: shifts sub-word param offsets (see dofunc) */
  target.strictalign=1;/* ld/sd fault unless 8-aligned -> align all data to word */
  target.nsavereg=3;   /* RG_B/RG_C/RG_E are $14/$15/$24, distinct from scratch */
  target.directop=1;   /* op lowerings read the 2nd operand via r2nd() */
  target.nlocalreg=4;  /* $8..$11 ($a4..$a7, dead in a leaf): leaf promotion */
  target.nnonleafreg=2;/* $16/$17 ($18/$19 wired but unused, see arm64 note) */
}
func inittgt_ppc64()
{
  inittarget_elf();
  target.arch=ARCH_PPC64;
  target.wordsize=8;   /* PPC64 ELFv2 LP64: int==pointer==8 bytes (little-endian) */
  target.stackslot=16; /* ELFv2 requires sp 16-byte aligned at every call boundary,
                          so every operand-stack slot is 16 bytes like on arm64 */
  target.nargreg=8;    /* r3..r10; FP args travel as raw bits in these (the
                          variadic convention -- what printf reads), so 8 is
                          needed just like on riscv/mips */
  target.nsavereg=3;   /* RG_B/RG_C/RG_E are r8/r9/r10: caller-saved (csrsave=0),
                          clear of the r11/r12 scratch and of r13 (TLS) */
  target.directop=1;   /* op lowerings read the 2nd operand via r2nd() */
  target.nlocalreg=3;  /* r5..r7 (dead arg regs in a leaf, caller-saved):
                          leaf promotion. Only 3 -- the free caller-saved pool
                          is r5..r10 and the regspill saves take r8..r10; a
                          4th promotion register would not fit (arm64 precedent:
                          unused promotions measured as static cost, no win) */
  target.nnonleafreg=2;/* r29/r30 (r31 is the frame pointer, unused for promotion) */
}
func printlab(label:int)
{
  outasm(target.label_prefix);
  outdec(label);
}
func indirect(lval:*int)
{
}

func pretree(node:*enode,ofil:*int)
{
  if(!node)
  return;
  fprintf(ofil,"(");
  pretree(node->l,ofil);
  if(node->op==OP_LEAF)
  {
    if(node->leaf.vid==L_NUM)
    fprintf(ofil,"%d",node->leaf.val);
    else if(node->leaf.vid==L_FNUM)
    fprintf(ofil,"%s",fpoolbuf+fpooloff[node->leaf.val]);
    else if(node->leaf.vid==L_WNUM)
    fprintf(ofil,"%s",fpoolbuf+fpooloff[node->leaf.val]);
    else if(node->leaf.vid==L_STR)
    fprintf(ofil,"\"\"",litq+node->leaf.val);
    else if(node->leaf.vid==L_ID)
    fprintf(ofil,"%s",node->name);
    else if(node->leaf.vid==L_VAST)
    fprintf(ofil,"vastart()");
    else if(node->leaf.vid==L_CUR)
    fprintf(ofil,"@");
    else
    error("unknown leaf");
  }
  else if(node->op==OP_LIST)
  {
    fprintf(ofil,"[]");
  }
  else if(node->op==OP_FUNC)
  {
    fprintf(ofil,"$");
  }
  else if(node->op==OP_COMMA)
  {
    fprintf(ofil,",");
  }
  else if(node->op==OP_COND)
  {
    fprintf(ofil,"?");
  }
  else if(node->op==OP_ASSIGN)
  {
    fprintf(ofil,"=");
  }
  else if(node->op==OP_CASSIGN)   /* a op= b echoes as (a=(@ op b)) */
  {
    fprintf(ofil,"=");
  }
  else if(node->op==OP_EQ)
  {
    fprintf(ofil,"==");
  }
  else if(node->op==OP_NEQ)
  {
    fprintf(ofil,"!=");
  }
  else if(node->op==OP_GT)
  {
    fprintf(ofil,">");
  }
  else if(node->op==OP_LT)
  {
    fprintf(ofil,"<");
  }
  else if(node->op==OP_GE)
  {
    fprintf(ofil,">=");
  }
  else if(node->op==OP_LE)
  {
    fprintf(ofil,"<=");
  }
  else if(node->op==OP_SHL)
  {
    fprintf(ofil,"<<");
  }
  else if(node->op==OP_SHR)
  {
    fprintf(ofil,">>");
  }
  else if(node->op==OP_BAND)
  {
    fprintf(ofil,"&");
  }
  else if(node->op==OP_BOR)
  {
    fprintf(ofil,"|");
  }
  else if(node->op==OP_BXOR)
  {
    fprintf(ofil,"^");
  }
  else if(node->op==OP_LAND)
  {
    fprintf(ofil,"&&");
  }
  else if(node->op==OP_LOR)
  {
    fprintf(ofil,"||");
  }
  else if(node->op==OP_PLUS)
  {
    fprintf(ofil,"+");
  }
  else if(node->op==OP_MINUS)
  {
    fprintf(ofil,"-");
  }
  else if(node->op==OP_MUL)
  {
    fprintf(ofil,"*");
  }
  else if(node->op==OP_DIV)
  {
    fprintf(ofil,"/");
  }
  else if(node->op==OP_REM)
  {
    fprintf(ofil,"%");
  }
  else if(node->op==OP_1PP)
  {
    fprintf(ofil,"++@");
  }
  else if(node->op==OP_1MM)
  {
    fprintf(ofil,"--@");
  }
  else if(node->op==OP_UMINUS)
  {
    fprintf(ofil,"u-");
  }
  else if(node->op==OP_2PP)
  {
    fprintf(ofil,"@++");
  }
  else if(node->op==OP_2MM)
  {
    fprintf(ofil,"@--");
  }
  else if(node->op==OP_STAR)
  {
    fprintf(ofil,"*@");
  }
  else if(node->op==OP_ADDR)
  {
    fprintf(ofil,"&@");
  }
  else if(node->op==OP_BNOT)
  {
    fprintf(ofil,"~");
  }
  else if(node->op==OP_LNOT)
  {
    fprintf(ofil,"!");
  }
  else if(node->op==OP_DOT)
  {
    fprintf(ofil,".%s",node->name);
  }
  else error("unknown op");
  pretree(node->r,ofil);
  if(node->op==OP_COND)
  {
    fprintf(ofil,":");
    pretree(node->third,ofil);
  }
  fprintf(ofil,")");
}

func cttype(node:*enode)
{
  if(!node)return T_INT;
  if(node->op==OP_LEAF)
  {
    if(node->leaf.vid==L_NUM)
    return T_INT;
    else if(node->leaf.vid==L_FNUM)
    return T_DOUBLE;
    else if(node->leaf.vid==L_WNUM)
    {if(target.arch==ARCH_I386)return T_LLONG;return T_INT;}
    else if(node->leaf.vid==L_VAST)
    return T_INTP;
    else if(node->leaf.vid==L_CUR)
    return node->leaf.val;
    else if(node->leaf.vid==L_ID)
    return node->leaf.idx->type;
    else if(node->leaf.vid==L_STR)
    return T_CHARP;
  }
  else if(node->op==OP_STAR)
  {
    /* dereference / index: yield the element type of a ptr or array.
       cttype is a pure type oracle (no error(), no side effects) -- it is
       walked over arbitrary call-argument trees, so it must be total. */
    var int:t;
    t=cttype(node->r);
    if(typtab[t].sort==V_PTR||typtab[t].sort==V_ARR)
    return typtab[t].type;
    return T_INT;
  }
  else if(node->op==OP_ADDR)
  /* address-of yields a pointer -- never a double; T_INTP suffices for the
     only consumer (the FP-argument counter). Avoid getptrty (it mutates the
     type table and can error). */
  return T_INTP;
  else if(node->op==OP_FUNC)
  {
    /* a call yields the callee's return type, so a double-returning call used
       as an argument is itself routed through the FP path (slice 4b). */
    if(node->l&&(node->l->op==OP_LEAF)&&node->l->leaf.idx
    &&(node->l->leaf.idx->sort==S_FUNC))
    return node->l->leaf.idx->type;
    /* a method call yields its slot's declared return type. Stay a pure,
       total oracle: resolve quietly and fall back to int on anything odd. */
    if(node->l&&(node->l->op==OP_DOT))
    {
      var int:st,f;
      st=cttype(node->l->l);
      if(typtab[st].sort==V_STR)
      {
        f=findfiel(node->l->name,st);
        if(f&&(typtab[fieldtab[f].type].sort==V_FNC))
        return typtab[fieldtab[f].type].type;
      }
    }
    return T_INT;
  }
  else if(node->op==OP_PLUS||node->op==OP_MINUS||node->op==OP_MUL
  ||node->op==OP_DIV||node->op==OP_REM)
  {
    var int:t1,t2;
    t1=cttype(node->l);
    t2=cttype(node->r);
    if((t1==T_DOUBLE)||(t2==T_DOUBLE))return T_DOUBLE;
    if((typtab[t1].sort==V_PTR)||(typtab[t1].sort==V_ARR))return t1;
    if((typtab[t2].sort==V_PTR)||(typtab[t2].sort==V_ARR))return t2;
    return uresult(t1,t2);
  }
  else if(node->op==OP_BOR||node->op==OP_BXOR||node->op==OP_BAND)
  {
    return uresult(cttype(node->l),cttype(node->r));
  }
  else if(node->op==OP_SHL||node->op==OP_SHR)
  {
    var int:t1;
    t1=cttype(node->l);
    return uresult(t1,t1);
  }
  else if(node->op==OP_UMINUS||node->op==OP_BNOT
  ||node->op==OP_1PP||node->op==OP_1MM
  ||node->op==OP_2PP||node->op==OP_2MM)
  {
    return cttype(node->r);
  }
  else if(node->op==OP_COND)
  {
    var int:t1,t2;
    t1=cttype(node->r);
    t2=cttype(node->third);
    return condtype(t1,t2);
  }
  else if((node->op==OP_ASSIGN)||(node->op==OP_CASSIGN))
  return cttype(node->l);
  return T_INT;   /* default: treat as int (e.g. call results) */
}
func treetocode(node:*enode,lval:*elval)
{
  /* default the result to a harmless scalar before dispatch: every ct_ handler
     shares this lval, so on any error-recovery path that falls through without
     setting it (an unhandled node, `how to code a leaf?`, a handler bailing out
     after error()), lval->typ stays a valid type instead of uninitialised stack
     -- a garbage typ indexes typtab out of bounds in the caller. Valid input
     overwrites these fields, so code for well-formed programs is unchanged.
     (found by the sanitizer fuzz pass: SEGV in ct_PLUS on typtab[lval2.typ]). */
  lval->sort=L_NUM;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;
  lval->val=0;
  if(!node)return 0;
  if(node->op==OP_LEAF)
  {
    if(node->leaf.vid==L_NUM)
    {
      lval->sort=L_NUM;
      lval->idx=0;
      lval->offset=0;
      lval->typ=T_INT;
      lval->val=node->leaf.val;
      return 1;
    }
    else if(node->leaf.vid==L_FNUM)
    {
      lval->sort=L_FNUM;
      lval->idx=0;
      lval->offset=0;
      lval->typ=T_DOUBLE;
      lval->val=node->leaf.val;   /* float-pool index */
      return 1;
    }
    else if(node->leaf.vid==L_WNUM)
    {
      lval->sort=L_WNUM;
      lval->idx=0;
      lval->offset=0;
      /* a 64-bit value: plain int on the 64-bit targets, long long on i386 */
      if(target.arch==ARCH_I386)lval->typ=T_LLONG;else lval->typ=T_INT;
      lval->val=node->leaf.val;   /* pool index of the literal text */
      return 1;
    }
    else if(node->leaf.vid==L_VAST)
    {
      if(!g_vaoff)error("vastart() outside a variadic function");
      zlea(g_vaoff,0);            /* address of the first variadic argument */
      lval->sort=L_ONREG;
      lval->idx=0;
      lval->offset=0;
      lval->typ=T_INTP;
      lval->val=0;
      return 0;
    }
    else if(node->leaf.vid==L_CUR)
    {
      /* a op= b: a's value, already in the accumulator (ct_CASSIGN) */
      lval->sort=L_ONREG;
      lval->idx=0;
      lval->offset=0;
      lval->typ=node->leaf.val;
      lval->val=0;
      return 0;
    }
    else if(node->leaf.vid==L_ID)
    {
      lval->sort=L_ID;
      lval->idx=node->leaf.idx;
      lval->offset=0;
      lval->typ=node->leaf.idx->type;
      strcp(lval->name,node->name);
      return 1;
    }
    else if(node->leaf.vid==L_STR)
    {
      lval->sort=L_STR;
      lval->idx=0;
      lval->offset=node->leaf.val;
      lval->typ=T_CHARP;
      return 1;
    }
    else
    {error("how to code a leaf?");return 0;}
  }
  else if(node->op==OP_COMMA)
  return ct_COMMA(node,lval);
  else if(node->op==OP_LOR)
  return ct_LOR(node,lval);
  else if(node->op==OP_LAND)
  return ct_LAND(node,lval);
  else if(node->op==OP_BOR)
  return ct_BOR(node,lval);
  else if(node->op==OP_BXOR)
  return ct_BXOR(node,lval);
  else if(node->op==OP_BAND)
  return ct_BAND(node,lval);
  else if(node->op==OP_EQ)
  return ct_EQ(node,lval);
  else if(node->op==OP_NEQ)
  return ct_NEQ(node,lval);
  else if(node->op==OP_GT)
  return ct_GT(node,lval);
  else if(node->op==OP_LT)
  return ct_LT(node,lval);
  else if(node->op==OP_GE)
  return ct_GE(node,lval);
  else if(node->op==OP_LE)
  return ct_LE(node,lval);
  else if(node->op==OP_SHL)
  return ct_SHL(node,lval);
  else if(node->op==OP_SHR)
  return ct_SHR(node,lval);
  else if(node->op==OP_PLUS)
  return ct_PLUS(node,lval);
  else if(node->op==OP_MINUS)
  return ct_MINUS(node,lval);
  else if(node->op==OP_ASSIGN)
  return ct_ASSIGN(node,lval);
  else if(node->op==OP_CASSIGN)
  return ct_CASSIGN(node,lval);
  else if(node->op==OP_MUL)
  return ct_MUL(node,lval);
  else if(node->op==OP_DIV)
  return ct_DIV(node,lval);
  else if(node->op==OP_REM)
  return ct_REM(node,lval);
  else if(node->op==OP_1PP)
  return ct_1PP(node,lval);
  else if(node->op==OP_1MM)
  return ct_1MM(node,lval);
  else if(node->op==OP_2PP)
  return ct_2PP(node,lval);
  else if(node->op==OP_2MM)
  return ct_2MM(node,lval);
  else if(node->op==OP_UMINUS)
  return ct_UMINUS(node,lval);
  else if(node->op==OP_STAR)
  return ct_STAR(node,lval);
  else if(node->op==OP_ADDR)
  return ct_ADDR(node,lval);
  else if(node->op==OP_LNOT)
  return ct_LNOT(node,lval);
  else if(node->op==OP_BNOT)
  return ct_BNOT(node,lval);
  else if(node->op==OP_FUNC)
  return ct_FUNC(node,lval);
  else if(node->op==OP_DOT)
  return ct_DOT(node,lval);
  else if(node->op==OP_COND)
  return ct_COND(node,lval);
  else {error("to be implemented");return 0;}
}
func ct_COND(node:*enode,lval:*elval)
{
  /* c ? a : b  -- node->l = c, node->r = a, node->third = b */
  var elval:lc,la,lb;
  var int:elselab,exitlab;
  var int:tr,tt,res;
  tr=cttype(node->r);        /* then-branch type (pure oracle, emits no code) */
  tt=cttype(node->third);    /* else-branch type */
  res=condtype(tr,tt);
  elselab=getlabel();
  exitlab=getlabel();
  if(treetocode(node->l,&lc))rvalue(&lc);   /* condition -> accumulator */
  branchzero(lc.typ,elselab);               /* if zero, take the else branch */
  if(treetocode(node->r,&la))rvalue(&la);   /* then  -> accumulator */
  convto(res,la.typ);
  jump(exitlab);
  clab(elselab);
  if(treetocode(node->third,&lb))rvalue(&lb);/* else -> accumulator */
  convto(res,lb.typ);
  clab(exitlab);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=res;
  return 0;
}
func ct_COMMA(node:*enode,lval:*elval)
{
  var *enode:cnode;
  var int:k;
  var elval:lval1;
  for(cnode=node;cnode;cnode=cnode->r)
  {
    if(cnode->l)cnode->l->novalue=1;
    k=treetocode(cnode->l,&lval1);
    if(k)rvalue(&lval1);
    fpdiscard(cnode->l,lval1.typ);
    if(cnode->r&&cnode->r->op!=OP_COMMA)
    return treetocode(cnode->r,lval);
  }
}
/* whole-struct assignment  s1 = s2  (M6 2a). Both sides are struct lvalues --
   always an address (named struct variable or a struct sub-field). Copy the
   bytes word-by-word (byte tail if any) by reusing getmem/store on constructed
   scalar lvals at incrementing offsets, so no new opcode or pointer juggling is
   needed and it works on every backend. Through-pointer struct operands (L_POI)
   are left for later -- a clean error, not a miscompile. The result is the
   destination struct lvalue (so `s3 = s1 = s2` chains); return 0 so a statement
   does not try to rvalue a struct. */
func ct_structasgn(node:*enode,dst:*elval,lval:*elval)
{
  var elval:src;
  var elval:sw,dw;
  var int:n,off,ws;
  if((dst->sort!=L_ID)||(!dst->idx))
  {error("struct assignment target must be a named struct variable");return 0;}
  /* M6 2b: s = f(...) where f returns a struct -- have the callee write straight
     into s through its sret pointer (no temporary, no second copy). */
  if(node->r&&(node->r->op==OP_FUNC)&&node->r->l
  &&(node->r->l->op==OP_LEAF)&&node->r->l->leaf.idx
  &&(node->r->l->leaf.idx->sort==S_FUNC)
  &&(typtab[node->r->l->leaf.idx->type].sort==V_STR))
  {
    var elval:dummy;
    g_sretp=dst;
    treetocode(node->r,&dummy);   /* ct_FUNC sees g_sretp and writes into *dst */
    g_sretp=0;
    lval->sort=L_ID;lval->idx=dst->idx;lval->offset=dst->offset;lval->typ=dst->typ;
    return 0;
  }
  treetocode(node->r,&src);
  if(typtab[src.typ].sort!=V_STR)
  {error("struct assignment needs a struct on the right-hand side");return 0;}
  if((src.sort!=L_ID)||(!src.idx))
  {error("struct assignment source must be a named struct variable");return 0;}
  if(typtab[dst->typ].size!=typtab[src.typ].size)
  error("struct assignment between different-sized structs");
  n=typtab[dst->typ].size;
  ws=target.wordsize;
  off=0;
  /* a global load reads the symbol name from elval.name, a store from
     idx->name (existing asymmetry), so copy both into each word lval. */
  while(off+ws<=n)
  {
    sw.sort=L_ID;sw.idx=src.idx;strcp(sw.name,src.name);sw.offset=src.offset+off;sw.typ=T_INT;
    dw.sort=L_ID;dw.idx=dst->idx;strcp(dw.name,dst->name);dw.offset=dst->offset+off;dw.typ=T_INT;
    getmem(&sw);store(&dw);
    off=off+ws;
  }
  while(off<n)
  {
    sw.sort=L_ID;sw.idx=src.idx;strcp(sw.name,src.name);sw.offset=src.offset+off;sw.typ=T_CHAR;
    dw.sort=L_ID;dw.idx=dst->idx;strcp(dw.name,dst->name);dw.offset=dst->offset+off;dw.typ=T_CHAR;
    getmem(&sw);store(&dw);
    off=off+1;
  }
  lval->sort=L_ID;lval->idx=dst->idx;lval->offset=dst->offset;lval->typ=dst->typ;
  return 0;
}
func ct_ASSIGN(node:*enode,lval:*elval)
{
  var int:k;
  var elval:lval1,lval2;
  k=treetocode(node->l,&lval1);
  if(!k){needlval();return 0;}
  /* M6 const: reject assigning to a const variable (directly, by name -- a write
     *through* a const pointer, `*p = x`, is L_POI and stays allowed). */
  if((lval1.sort==L_ID)&&lval1.idx&&lval1.idx->cnst)
  error("assignment to a const variable");
  if(constarr(node->l))error("assignment to a const array element");
  if(typtab[lval1.typ].sort==V_STR)
  return ct_structasgn(node,&lval1,lval);   /* M6 2a: whole-struct copy */
  if(lval1.sort==L_POI)
  {
    zpush();
    lval1.sort=L_SP;
  }
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  /* convert the RHS (in the accumulator) to the target's class (M4). A float
     destination wants a double in %xmm0 here -- the store then narrows it. */
  convto(lval1.typ,lval2.typ);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=fpdecay(lval1.typ);   /* the assigned value, as held (a float as a double) */
  if(fpkeep(node,lval1.typ))fdup();
  store(&lval1);
  return 0;
}
/* a op= b (OP_CASSIGN, built by hier1): a is evaluated once. When a is reached
   through a pointer its address is pushed for the final store, as for ++; then
   a's value is loaded and stands for the L_CUR leaf on the left of node->r,
   the ordinary binary op (@ op b), so every operand rule of op -- pointer
   scaling, FP, unsigned, 64-bit -- applies as in a = a op b. The result is
   converted and stored as by `=`. */
func ct_CASSIGN(node:*enode,lval:*elval)
{
  var int:k;
  var elval:lval1,lval2;
  k=treetocode(node->l,&lval1);
  if(!k){needlval();return 0;}
  if((lval1.sort==L_ID)&&lval1.idx&&lval1.idx->cnst)
  error("assignment to a const variable");
  if(constarr(node->l))error("assignment to a const array element");
  if((typtab[lval1.typ].sort==V_STR)||(typtab[lval1.typ].sort==V_ARR))
  {error("compound assignment to a struct or an array");return 0;}
  lval2=lval1;
  if(lval1.sort==L_POI)
  {
    zpush();
    lval1.sort=L_SP;
  }
  rvalue(&lval2);   /* lval2 decays a float to double; lval1 keeps its width */
  node->r->l->leaf.val=lval2.typ;
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  convto(lval1.typ,lval2.typ);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=fpdecay(lval1.typ);
  if(fpkeep(node,lval1.typ))fdup();
  store(&lval1);
  return 0;
}
/* the type of a loaded or assigned value: a float is held as a double */
func fpdecay(t:int)
{
  if(t==T_FLOAT)return T_DOUBLE;
  return t;
}
/* i386 x87: must an assignment-like node (=, op=, ++, --) keep a copy of its
   FP result past the popping store? Only when its value is used; a discarded
   one (novalue) leaves nothing behind. Other targets keep FP values in a
   register that the store does not consume. */
func fpkeep(node:*enode,t:int)
{
  return (target.arch==ARCH_I386)&&isfp(t)&&!node->novalue;
}
/* i386 x87: a discarded FP value is still on the x87 stack, which holds only
   eight -- pop it, unless node is an assignment-like node that kept nothing
   (fpkeep). */
func fpdiscard(node:*enode,t:int)
{
  if((target.arch!=ARCH_I386)||!isfp(t)||!node)return;
  if((node->op==OP_ASSIGN)||(node->op==OP_CASSIGN)||(node->op==OP_1PP)
  ||(node->op==OP_1MM)||(node->op==OP_2PP)||(node->op==OP_2MM))return;
  fdrop();
}
func ct_LOR(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;
  var *enode:cnode;
  var int:onelab,exitlab;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  onelab=getlabel();
  exitlab=getlabel();
  branchnonzero(lval1.typ,onelab);
  cnode=node->r;
  while(cnode&&(cnode->op==OP_LOR))   /* node->r is 0 on a malformed `x ||` */
  {
    if(treetocode(cnode->l,&lval1))rvalue(&lval1);
    branchnonzero(lval1.typ,onelab);
    cnode=cnode->r;
  }
  if(treetocode(cnode,&lval2))rvalue(&lval2);
  branchnonzero(lval2.typ,onelab);
  /*ol("xorl %eax, %eax");*/
  zldn(0);
  jump(exitlab);
  /*printlab(onelab);col();nl();*/
  clab(onelab);
  /*ol("movl $1, %eax");*/
  zldn(1);
  /*printlab(exitlab);col();nl();*/
  clab(exitlab);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;
  return 0;
}
func ct_LAND(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;
  var *enode:cnode;
  var int:zerolab,exitlab;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  zerolab=getlabel();
  exitlab=getlabel();
  branchzero(lval1.typ,zerolab);
  cnode=node->r;
  while(cnode&&(cnode->op==OP_LAND))   /* node->r is 0 on a malformed `x &&` */
  {
    if(treetocode(cnode->l,&lval1))rvalue(&lval1);
    branchzero(lval1.typ,zerolab);
    cnode=cnode->r;
  }
  if(treetocode(cnode,&lval2))rvalue(&lval2);
  branchzero(lval2.typ,zerolab);
  /*ol("movl $1, %eax");*/
  zldn(1);
  jump(exitlab);
  /*printlab(zerolab);col();nl();*/
  clab(zerolab);
  /*ol("xorl %eax, %eax");*/
  zldn(0);
  /*printlab(exitlab);col();nl();*/
  clab(exitlab);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;
  return 0;
}
func ct_BOR(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:w;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  w=wide64(lval1.typ,node->r);
  cpush64(&lval1,w);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=uresult(lval1.typ,lval2.typ);
  if(w){if(!is64(lval2.typ))i2ll(issigned(lval2.typ));zbor64();return 0;}
  zpop();
  zor();
  return 0;
}
func ct_BXOR(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:w;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  w=wide64(lval1.typ,node->r);
  cpush64(&lval1,w);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=uresult(lval1.typ,lval2.typ);
  if(w){if(!is64(lval2.typ))i2ll(issigned(lval2.typ));zxor64();return 0;}
  zpop();
  zxor();
  return 0;
}
func ct_BAND(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:w;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  w=wide64(lval1.typ,node->r);
  cpush64(&lval1,w);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=uresult(lval1.typ,lval2.typ);
  if(w){if(!is64(lval2.typ))i2ll(issigned(lval2.typ));zand64();return 0;}
  zpop();
  zand();
  return 0;
}
func ct_EQ(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:w;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  w=wide64(lval1.typ,node->r);
  cpush64(&lval1,w);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;
  if(fcompare(&lval1,&lval2,FCMP_EQ))return 0;
  if(w){ccmp64(&lval1,&lval2,CD_EQ64,CD_EQ64);return 0;}
  zpop();
  zeq();
  return 0;
}
func ct_NEQ(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:w;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  w=wide64(lval1.typ,node->r);
  cpush64(&lval1,w);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;
  if(fcompare(&lval1,&lval2,FCMP_NE))return 0;
  if(w){ccmp64(&lval1,&lval2,CD_NEQ64,CD_NEQ64);return 0;}
  zpop();
  zne();
  return 0;
}
func ct_GT(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:w;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  w=wide64(lval1.typ,node->r);
  cpush64(&lval1,w);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;
  if(fcompare(&lval1,&lval2,FCMP_GT))return 0;
  if(w){ccmp64(&lval1,&lval2,CD_ZGT64,CD_UGT64);return 0;}
  zpop();
  if(!issigned(lval1.typ)||!issigned(lval2.typ))
  ugt();
  else
  zgt();
  return 0;
}
func ct_LT(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:w;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  w=wide64(lval1.typ,node->r);
  cpush64(&lval1,w);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;
  if(fcompare(&lval1,&lval2,FCMP_LT))return 0;
  if(w){ccmp64(&lval1,&lval2,CD_ZLT64,CD_ULT64);return 0;}
  zpop();
  if(!issigned(lval1.typ)||!issigned(lval2.typ))
  ult();
  else
  zlt();
  return 0;
}
func ct_GE(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:w;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  w=wide64(lval1.typ,node->r);
  cpush64(&lval1,w);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;
  if(fcompare(&lval1,&lval2,FCMP_GE))return 0;
  if(w){ccmp64(&lval1,&lval2,CD_ZGE64,CD_UGE64);return 0;}
  zpop();
  if(!issigned(lval1.typ)||!issigned(lval2.typ))
  uge();
  else
  zge();
  return 0;
}
func ct_LE(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:w;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  w=wide64(lval1.typ,node->r);
  cpush64(&lval1,w);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;
  if(fcompare(&lval1,&lval2,FCMP_LE))return 0;
  if(w){ccmp64(&lval1,&lval2,CD_ZLE64,CD_ULE64);return 0;}
  zpop();
  if(!issigned(lval1.typ)||!issigned(lval2.typ))
  ule();
  else
  zle();
  return 0;
}
func ct_SHL(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:wide;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  wide=ll32(lval1.typ);          /* the shifted value is 64-bit on i386 */
  if(wide)zpush64();else zpush();
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=uresult(lval1.typ,lval1.typ);   /* result keeps the shifted value's type/signedness */
  if(wide){zshl64();return 0;}
  zpop();
  asl();
  return 0;
}
func ct_SHR(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:wide;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  wide=ll32(lval1.typ);
  if(wide)zpush64();else zpush();
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=uresult(lval1.typ,lval1.typ);
  if(wide)
  {
    if(isunsigned(lval1.typ))zshr64();   /* logical shift for an unsigned value */
    else zsar64();                       /* arithmetic shift (signed) */
    return 0;
  }
  zpop();
  if(isunsigned(lval1.typ))shr();
  else asr();
  return 0;
}
func ct_MINUS(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;
  var int:isptr;var int:wide;
  isptr=0;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  wide=wide64(lval1.typ,node->r);
  cpush64(&lval1,wide);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  if(fparith(&lval1,&lval2,CD_FSUB))
  {lval->sort=L_ONREG;lval->idx=0;lval->offset=0;lval->typ=T_DOUBLE;return 0;}
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=uresult(lval1.typ,lval2.typ);
  if(wide){if(!is64(lval2.typ))i2ll(issigned(lval2.typ));zsub64();return 0;}
  zpop();
  if(typtab[lval1.typ].sort==V_PTR||
  typtab[lval1.typ].sort==V_ARR)
  {
    if(typtab[lval2.typ].sort==V_PTR||
    typtab[lval2.typ].sort==V_ARR)
    {
      zsub();
      if(typtab[lval1.typ].type!=typtab[lval2.typ].type)
      error("subtracting pointers of different types");
      divconst(gettsize(typtab[lval1.typ].type));
      isptr=0;/*?*/
      lval->typ=T_INT;/*?*/
    }
    else
    {
      mulreg(gettsize(typtab[lval1.typ].type),/*"%eax"*/RG_A);
      zsub();
      lval->typ=lval1.typ;
    }
  }
  else
  {
    if(typtab[lval2.typ].sort==V_PTR||
    typtab[lval2.typ].sort==V_ARR)
    error("subtracting a pointer");
    zsub();
  }
  return 0;/*on register*/
}
func ct_PLUS(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;
  var int:isptr;var int:wide;
  isptr=0;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  /* i386 64-bit: push the left as 8 bytes (widening a narrow operand) so the
     add reads it from the stack with carry. `wide` also covers int+ll. */
  wide=wide64(lval1.typ,node->r);
  cpush64(&lval1,wide);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  if(fparith(&lval1,&lval2,CD_FADD)){lval->typ=T_DOUBLE;return 0;}
  lval->typ=uresult(lval1.typ,lval2.typ);
  if(wide){if(!is64(lval2.typ))i2ll(issigned(lval2.typ));zadd64();return 0;}
  if(typtab[lval1.typ].sort==V_PTR||
  typtab[lval1.typ].sort==V_ARR)
  {
    mulreg(gettsize(typtab[lval1.typ].type),/*"%eax"*/RG_A);
    isptr=1;
    lval->typ=lval1.typ;
  }
  zpop();
  if(typtab[lval2.typ].sort==V_PTR||
  typtab[lval2.typ].sort==V_ARR)
  {
    if(isptr)error("cannot add pointer to pointer");
    mulreg(gettsize(typtab[lval2.typ].type),/*"%edx"*/RG_D);
    isptr=1;/*legacy?*/
    lval->typ=lval2.typ;
  }
  zadd();
  return 0;/*on register*/
}
/* M4: if either operand is double, finish a binary op as FP (xmm) and return 1;
   else return 0 (the caller does the integer path). The left operand must
   already have been pushed with fpush when it is double (see callers). */
func fparith(l1:*elval,l2:*elval,op:int)
{
  if((l1->typ==T_DOUBLE)||(l2->typ==T_DOUBLE))
  {
    /* right operand is in the accumulator: promote it if it is an int */
    if(l2->typ!=T_DOUBLE)fpconv(l2->typ); /* (double)%rax -> %xmm0 */
    /* left operand is on the stack (fpush if double, zpush/zpush64 if int) */
    if(l1->typ==T_DOUBLE)fpop();       /* double -> %xmm1 */
    else if(ll32(l1->typ)){if(isunsigned(l1->typ))ull2f1();else ll2f1();}  /* i386 64-bit left -> x87 */
    else{zpop();fpconv1(l1->typ);}     /* int -> %rdx -> (double)%xmm1 */
    fbinop(op);
    return 1;
  }
  return 0;
}
/* FP comparison analogue of fparith: if either operand is FP, finish the compare
   as an FP compare (integer 0/1 in the accumulator) and return 1; else return 0
   so the caller does the integer path. The left operand was pushed by the caller
   (fpush if it is FP, else zpush) exactly as fparith's callers do. */
func fcompare(l1:*elval,l2:*elval,cc:int)
{
  if(isfp(l1->typ)||isfp(l2->typ))
  {
    if(!isfp(l2->typ))fpconv(l2->typ); /* right operand (in accum) int -> double */
    if(isfp(l1->typ))fpop();        /* left double from stack -> 2nd FP reg */
    else if(ll32(l1->typ)){if(isunsigned(l1->typ))ull2f1();else ll2f1();}  /* i386 64-bit left -> x87 */
    else{zpop();fpconv1(l1->typ);}  /* left int -> 2nd int reg -> 2nd FP reg */
    fcmp(cc);
    return 1;
  }
  return 0;
}
func ct_MUL(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:wide;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  wide=wide64(lval1.typ,node->r);
  cpush64(&lval1,wide);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  if(fparith(&lval1,&lval2,CD_FMUL)){lval->typ=T_DOUBLE;return 0;}
  lval->typ=uresult(lval1.typ,lval2.typ);
  if(wide){if(!is64(lval2.typ))i2ll(issigned(lval2.typ));zmul64();return 0;}
  zpop();
  mult();
  return 0;
}
func ct_DIV(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:wide;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  wide=wide64(lval1.typ,node->r);
  cpush64(&lval1,wide);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  if(fparith(&lval1,&lval2,CD_FDIV)){lval->typ=T_DOUBLE;return 0;}
  lval->typ=uresult(lval1.typ,lval2.typ);
  if(wide)
  {
    if(!is64(lval2.typ))i2ll(issigned(lval2.typ));
    if(isunsigned(lval1.typ)||isunsigned(lval2.typ))zdivmod64("__udivdi3");
    else zdivmod64("__divdi3");
    return 0;
  }
  zpop();
  if(isunsigned(lval1.typ)||isunsigned(lval2.typ))udiv();
  else div();
  return 0;
}
func ct_REM(node:*enode,lval:*elval)
{
  var elval:lval1,lval2;var int:wide;
  if(treetocode(node->l,&lval1))rvalue(&lval1);
  wide=wide64(lval1.typ,node->r);
  cpush64(&lval1,wide);
  if(treetocode(node->r,&lval2))rvalue(&lval2);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=uresult(lval1.typ,lval2.typ);
  if(wide)
  {
    if(!is64(lval2.typ))i2ll(issigned(lval2.typ));
    if(isunsigned(lval1.typ)||isunsigned(lval2.typ))zdivmod64("__umoddi3");
    else zdivmod64("__moddi3");
    return 0;
  }
  zpop();
  if(isunsigned(lval1.typ)||isunsigned(lval2.typ))umod();
  else zmod();
  return 0;
}
/* a[i] on a const *array* (not a const pointer) writes a const element -- reject
   it. a[i] lowers to *(a+i) = OP_STAR(OP_PLUS(a,i)); reach the base leaf and check
   it is a const array. A write *through* a const pointer (V_PTR) stays allowed,
   matching the *p=x rule. */
func constarr(n:*enode)
{
  var *enode:base;
  if(n&&(n->op==OP_STAR)&&n->r&&(n->r->op==OP_PLUS))
  {
    base=n->r->l;
    if(base&&(base->op==OP_LEAF)&&(base->leaf.vid==L_ID)&&base->leaf.idx
    &&base->leaf.idx->cnst&&(typtab[base->leaf.idx->type].sort==V_ARR))
    return 1;
  }
  return 0;
}
/* M6 const: reject ++/-- that targets a const variable by name (a const pointer
   may still be dereferenced-and-modified, *p++ etc., since that is L_POI). */
func chkconst(lval:*elval)
{
  if((lval->sort==L_ID)&&lval->idx&&lval->idx->cnst)
  error("modifying a const variable");
}
func ct_1PP(node:*enode,lval:*elval)
{
  var int:k,sz,t;
  k=treetocode(node->r,lval);
  if(!k){needlval();return 0;}
  chkconst(lval);
  t=lval->typ;   /* rvalue decays a float to double; store it as a float */
  if(constarr(node->r))error("modifying a const array element");
  if(lval->sort==L_POI)
  {
    zpush();
    rvalue(lval);
    lval->sort=L_SP;
  }
  else rvalue(lval);
  if(typtab[lval->typ].sort==V_PTR)
  sz=gettsize(typtab[lval->typ].type);
  else sz=1;
  if(isfp(lval->typ))finc();else if(ll32(lval->typ))increg64(sz);else increg(sz);
  if(fpkeep(node,lval->typ))fdup();
  lval->typ=t;
  store(lval);
  lval->typ=fpdecay(t);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  return 0;
}
func ct_1MM(node:*enode,lval:*elval)
{
  var int:k,sz,t;
  k=treetocode(node->r,lval);
  if(!k){needlval();return 0;}
  chkconst(lval);
  t=lval->typ;   /* rvalue decays a float to double; store it as a float */
  if(constarr(node->r))error("modifying a const array element");
  if(lval->sort==L_POI)
  {
    zpush();
    rvalue(lval);
    lval->sort=L_SP;
  }
  else rvalue(lval);
  if(typtab[lval->typ].sort==V_PTR)
  sz=gettsize(typtab[lval->typ].type);
  else sz=1;
  if(isfp(lval->typ))fdec();else if(ll32(lval->typ))decreg64(sz);else decreg(sz);
  if(fpkeep(node,lval->typ))fdup();
  lval->typ=t;
  store(lval);
  lval->typ=fpdecay(t);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  return 0;
}
func ct_2PP(node:*enode,lval:*elval)
{
  var int:k,sz,t;
  k=treetocode(node->r,lval);
  if(!k){needlval();return 0;}
  chkconst(lval);
  t=lval->typ;   /* rvalue decays a float to double; store it as a float */
  if(constarr(node->r))error("modifying a const array element");
  if(lval->sort==L_POI)
  {
    zpush();
    rvalue(lval);
    lval->sort=L_SP;
  }
  else rvalue(lval);
  if(typtab[lval->typ].sort==V_PTR)
  sz=gettsize(typtab[lval->typ].type);
  else sz=1;
  if(isfp(lval->typ))finc();else if(ll32(lval->typ))increg64(sz);else increg(sz);
  if(fpkeep(node,lval->typ))fdup();
  lval->typ=t;
  store(lval);
  lval->typ=fpdecay(t);
  if(isfp(lval->typ)){if((target.arch!=ARCH_I386)||fpkeep(node,lval->typ))fdec();}
  else if(ll32(lval->typ))decreg64(sz);else decreg(sz);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  return 0;
}
func ct_2MM(node:*enode,lval:*elval)
{
  var int:k,sz,t;
  k=treetocode(node->r,lval);
  if(!k){needlval();return 0;}
  chkconst(lval);
  t=lval->typ;   /* rvalue decays a float to double; store it as a float */
  if(constarr(node->r))error("modifying a const array element");
  if(lval->sort==L_POI)
  {
    zpush();
    rvalue(lval);
    lval->sort=L_SP;
  }
  else rvalue(lval);
  if(typtab[lval->typ].sort==V_PTR)
  sz=gettsize(typtab[lval->typ].type);
  else sz=1;
  if(isfp(lval->typ))fdec();else if(ll32(lval->typ))decreg64(sz);else decreg(sz);
  if(fpkeep(node,lval->typ))fdup();
  lval->typ=t;
  store(lval);
  lval->typ=fpdecay(t);
  if(isfp(lval->typ)){if((target.arch!=ARCH_I386)||fpkeep(node,lval->typ))finc();}
  else if(ll32(lval->typ))increg64(sz);else increg(sz);
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  return 0;
}
func ct_UMINUS(node:*enode,lval:*elval)
{
  var int:k;
  k=treetocode(node->r,lval);
  if(k)rvalue(lval);
  if(isfp(lval->typ))fneg();else if(ll32(lval->typ))zneg64();else neg();
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  return 0;
}
func ct_STAR(node:*enode,lval:*elval)
{
  var int:k;
  k=treetocode(node->r,lval);
  if(lval->sort==L_ID||lval->sort!=L_STR)
  {
    if(typtab[lval->typ].sort!=V_ARR&&typtab[lval->typ].sort!=V_PTR)
    {error("need a pointer");return k;}
    if(k)rvalue(lval);
    lval->sort=L_POI;
    lval->typ=typtab[lval->typ].type;
    lval->offset=0;
    return 1;
  }
  else if(lval->sort==L_STR)
  {
    if(k)rvalue(lval);
    lval->sort=L_POI;
    lval->typ=T_CHAR;
    lval->offset=0;
    return 1;
  }
  else{error("error with *pointe");return 0;}
}
func ct_ADDRDIR(node:*enode,lval:*elval)
{
  var int:k;
  k=treetocode(node,lval);
  if(lval->sort==L_ID&&lval->idx)
  {
    if(lval->idx->sort==S_VARG)
    {
      /*ot("movl $");
      outname(lval->idx->name);
      if(lval->offset)
      {outasm("+");outdec(lval->offset);}
      outasm(", %eax");
      nl();*/
      zlda(lval->idx->name,lval->offset);
    }
    else if(lval->idx->sort==S_VARL)
    {
      /*ot("leal ");
      outdec(lval->idx->offset+lval->offset);
      outasm("(%ebp), %eax");
      nl();*/
      zlea(lval->idx->offset+lval->offset,lval->idx->promid);
    }
    else if(lval->idx->sort==S_FUNC)
    {
      zlda(lval->idx->name,0);   /* &f: the function's address, like a global's */
    }
    else error("error taking address");
  }
  else if(lval->sort==L_NUM)
  error("how to take the address of a number?");
  else if(lval->sort==L_STR)
  {
    loadlita(lval);
  }
  else if(lval->sort==L_POI)
  {
    if(lval->offset)
    {
      increg(lval->offset);
      lval->offset=0;
    }
  }
  else error("error after &");
  lval->typ=getptrty(lval->typ);
  return 0;
}
func ct_ADDR(node:*enode,lval:*elval)
{
  var int:k;
  return ct_ADDRDIR(node->r,lval);
  k=treetocode(node->r,lval);
  if(lval->sort==L_ID&&lval->idx)
  {
    if(lval->idx->sort==S_VARG)
    {
      /*ot("movl $");
      outname(lval->idx->name);
      if(lval->offset)
      {outasm("+");outdec(lval->offset);}
      outasm(", %eax");
      nl();*/
      zlda(lval->idx->name,lval->offset);
    }
    else if(lval->idx->sort==S_VARL)
    {
      /*ot("leal ");
      outdec(lval->idx->offset+lval->offset);
      outasm("(%ebp), %eax");
      nl();*/
      zlea(lval->idx->offset+lval->offset,lval->idx->promid);
    }
    else if(lval->idx->sort==S_FUNC)
    {
      zlda(lval->idx->name,0);   /* &f: the function's address, like a global's */
    }
    else error("error taking address");
  }
  else if(lval->sort==L_NUM)
  error("how to take the address of a number?");
  else if(lval->sort==L_STR)
  {
    loadlita(lval);
  }
  else if(lval->sort==L_POI)
  {
    if(lval->offset)
    {
      increg(lval->offset);
      lval->offset=0;
    }
  }
  else error("error after &");
  lval->typ=getptrty(lval->typ);
  return 0;
}
func ct_LNOT(node:*enode,lval:*elval)
{
  var int:k;
  k=treetocode(node->r,lval);
  if(k)rvalue(lval);
  if(isfp(lval->typ)){fbool();lnot();}   /* !x on a double: (x!=0) then logical-not -> (x==0) */
  else if(ll32(lval->typ))lnot64();
  else lnot();
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;/*logical*/
  return 0;
}
func ct_BNOT(node:*enode,lval:*elval)
{
  var int:k;
  k=treetocode(node->r,lval);
  if(k)rvalue(lval);
  if(ll32(lval->typ))bnot64();else bnot();
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  return 0;
}
func chkvarcall(fn:*ssym,args:*enode,cnt:int)
{
  var *enode:rr;
  var int:pos,at;
  if(!fn)return;
  if(!fn->isva)return;
  if(cnt<fn->nfixed)
  error("too few arguments to a variadic function");
  if((target.arch!=ARCH_I386)&&(cnt>target.nargreg))
  error("this many arguments in a variadic call are not supported yet");
  /* Unsupported variadic slot shape: on i386 a long long occupies two 4-byte
     slots while vastart() exposes a word cursor, so it would misalign every
     following arg the reader does not expect. (A *double* also spans two i386
     slots, but that is the documented %f contract -- the reader knows to
     advance two words -- and FP variadic args are supported on every target:
     the call site sends their raw bits through the integer slots, see
     ct_FUNC, so the callee's ordinary va-area spill captures them.) */
  rr=args;
  pos=cnt;
  while(rr)
  {
    if(pos>fn->nfixed)
    {
      at=cttype(rr->l);
      if((target.arch==ARCH_I386)&&ll32(at))
      error("64-bit variadic arguments are not supported on i386");
    }
    pos=pos-1;
    rr=rr->r;
  }
}
func ct_FUNC(node:*enode,lval:*elval)
{
  var int:k;
  var elval:lval2;
  var *enode:l,r;
  l=node->l;
  if(l&&((l->op==OP_LEAF&&l->leaf.vid==L_ID
  &&l->leaf.idx
  &&l->leaf.idx->sort==S_FUNC)
  ))
  {
    var int:nargs;
    var int:structret;var *elval:sretp;
    var int:usetmp;var *ssym:tmpsym;var elval:tmplv;
    r=node->r;
    nargs=0;
    var int:callcnt;var *enode:crr;
    callcnt=0;crr=r;while(crr){callcnt++;crr=crr->r;}
    chkvarcall(l->leaf.idx,r,callcnt);
    /* M6 2b: struct-returning call -- pass &dst (captured in g_sretp by the
       `s = f()` handler) as a hidden sret pointer, pushed first so it lands in
       the last argument slot, matching the callee's last (sret) parameter. */
    structret=0;sretp=0;usetmp=0;
    if(l->leaf.idx&&(typtab[l->leaf.idx->type].sort==V_STR))
    {
      structret=1;
      if(g_sretp){sretp=g_sretp;g_sretp=0;}   /* s = f(): write straight into s */
      else
      {
        /* uncaptured use (f().m, return f(), an argument, a bare call):
           materialize the result into the hidden frame temp that prestemps
           allocated at statement level (mid-expression allocation would move
           sp under pushed operands). Fallback: allocate here -- only correct
           when no operand is pushed, i.e. an unscanned entry point. */
        tmpsym=node->leaf.idx;
        if(!tmpsym)tmpsym=mkstemp(l->leaf.idx->type);
        usetmp=1;
        tmplv.sort=L_ID;tmplv.idx=tmpsym;tmplv.offset=0;
        tmplv.typ=l->leaf.idx->type;
        strcp(tmplv.name,tmpsym->name);
        sretp=&tmplv;
      }
    }
    if(target.arch!=ARCH_I386)   /* x86_64 / arm64 / riscv: register convention */
    {
      var int:savezsp;var int:cnt;var *enode:rr;var int:pad;var int:nstack;
      var int:cfp;var int:cint;var int:ireg;var int:freg;var int:i;var int:j;
      var [32]int:atypes;
      savezsp=Zsp;
      cnt=callcnt;
      cfp=0;rr=r;while(rr){if(isfp(cttype(rr->l)))cfp=cfp+1;rr=rr->r;}
      if(structret&&(cfp>0))error("struct return with floating-point arguments not supported yet");
      if(structret)cnt=cnt+1;   /* the hidden sret pointer is an extra argument */
      /* the sret pointer must land in a register (matching the callee's last
         param); if the args overflow past the argument registers it would spill
         to the stack at an offset the callee does not expect -- reject cleanly. */
      if(structret&&(cnt>target.nargreg))error("a struct-returning call with this many arguments is not supported yet");
      /* RISC-V, MIPS and PPC64 pass FP args as raw bits in the *integer*
         registers (the variadic convention -- what printf reads), so they take
         the integer path below; only x86_64/arm64 use the separate FP-register
         marshaling. A struct-returning call always takes the integer path. A
         call to a KNOWN VARIADIC function also takes it on x86_64/arm64: its
         FP args are all in the variadic tail (FP named params are rejected at
         the definition), and
         the callee's va-area spill only captures the integer registers -- so
         their raw bits travel in integer slots, fpush + the integer marshal.
         External C variadic interop is unchanged: without a `...` prototype the
         call cannot know, and keeps the plain SysV/AAPCS FP marshaling. */
      if((cfp>0)&&(!structret)&&(target.arch!=ARCH_RISCV)&&(target.arch!=ARCH_MIPS)
      &&(target.arch!=ARCH_PPC64)&&(!l->leaf.idx->isva))
      {
        /* FP marshaling: doubles -> %xmm0../d0.., ints/ptrs -> %rdi../x0..
           (slot offsets use stackslot: 8 on x86_64, 16 on arm64). On arm64 the
           %al count is ignored -- AAPCS64 needs no vector-register count. */
        cint=cnt-cfp;
        if(cint>6)error(">6 integer args alongside floats");
        if(cfp>8)error(">8 floating-point args");
        /* both guards firing means cnt could exceed atypes[32]; bail before the
           write loop overruns it (error() does not stop execution on its own) */
        if((cint>6)||(cfp>8)){lval->sort=L_ONREG;lval->idx=0;lval->offset=0;lval->typ=T_INT;return 0;}
        pad=callpad(cnt);
        if(pad)Zsp=modstkpad(Zsp-pad);
        j=cnt-1;rr=r;
        while(rr){k=treetocode(rr->l,&lval2);if(k)rvalue(&lval2);
          if(isfp(lval2.typ))fpush();else zpush();
          atypes[j]=lval2.typ;j=j-1;rr=rr->r;}
        ireg=0;freg=0;
        for(i=0;i<cnt;i++)
        {
          if(isfp(atypes[i])){margfp(i*target.stackslot,freg);freg=freg+1;}
          else{margint(i*target.stackslot,ireg);ireg=ireg+1;}
        }
        zcall(l->leaf.idx->name,freg);   /* %al = #xmm regs (x86_64 varargs) */
        Zsp=modstkpad(savezsp);
      }
      else
      {
        /* stackslot == wordsize except on arm64 (16), where each pushed arg
           occupies a 16-byte slot so sp stays aligned -- so the alignment pad
           is always 0 there and the marshal/cleanup byte counts match. */
        nstack=cnt-target.nargreg;if(nstack<0)nstack=0;
        if(cnt>target.nargreg)pad=callpad(nstack);
        else pad=callpad(cnt);
        if(pad)Zsp=modstkpad(Zsp-pad);
        /* push each arg; a double is fpush'd as raw bits into its (word or
           16-byte) slot so the integer marshal loads it into the arg register
           unchanged -- riscv/mips always, x86_64/arm64 for variadic callees. */
        if(structret)pushaddr(sretp);   /* sret pointer pushed first (deepest) */
        while(r){k=treetocode(r->l,&lval2);if(k)rvalue(&lval2);
          if(isfp(lval2.typ))fpush();else zpush();r=r->r;}
        if(cnt>target.nargreg){marshal(target.nargreg);Zsp=modstk(Zsp+target.nargreg*target.stackslot);}
        else marshal(cnt);
        zcall(l->leaf.idx->name,0);
        Zsp=modstkpad(savezsp);
      }
    }
    else
    {
      if(structret){pushaddr(sretp);nargs=nargs+target.wordsize;}   /* sret first (deepest) */
      while(r)
      {
        k=treetocode(r->l,&lval2);
        if(k)rvalue(&lval2);
        /* i386 cdecl: a double is passed as 8 bytes on the stack -- fpush pops the
         x87 accumulator (st0) into the slot. Ints/pointers are the usual 4-byte
         push. A float argument has already decayed to a double in st0. */
        if(isfp(lval2.typ)){fpush();nargs=nargs+8;}
        else if(ll32(lval2.typ)){zpush64();nargs=nargs+8;}  /* 64-bit arg: 8 bytes */
        else{zpush();nargs=nargs+target.wordsize;}
        r=r->r;
      }
      zcall(l->leaf.idx->name,0);
      Zsp=modstk(Zsp+nargs);
    }
    if(usetmp)
    {
      /* the callee wrote its result into the hidden temp: the call expression
         is that temp, an ordinary named struct lvalue (not on register). */
      lval->sort=L_ID;
      lval->idx=tmpsym;
      lval->offset=0;
      lval->typ=tmpsym->type;
      strcp(lval->name,tmpsym->name);
      return 1;
    }
  }
  else if(l&&l->op==OP_DOT)
  {
    /* method call. Arguments follow the same conventions as function calls
       (typed-method parity): doubles use the FP registers on x86_64/arm64 and
       travel as raw bits through the integer path on riscv/mips; on i386 a
       double or long long is an 8-byte stack push. The receiver is evaluated
       AFTER the arguments (unchanged) and marshals as the first (integer)
       argument. The call's result type comes from the method's slot in the
       struct declaration. */
    var int:nargs;
    r=node->r;
    nargs=0;
    var int:savezsp2;var int:cnt2;var *enode:rr2;var int:pad2;
    var int:mfp;var int:mfi;var int:mret;
    var [NAMESIZE]char:methodname;
    cnt2=1;rr2=r;while(rr2){cnt2++;rr2=rr2->r;}   /* explicit args + this */
    mfp=0;rr2=r;while(rr2){if(isfp(cttype(rr2->l)))mfp++;rr2=rr2->r;}
    if((mfp>0)&&((target.arch==ARCH_X86_64)||(target.arch==ARCH_ARM64)))
    {
      /* FP marshaling, mirroring the direct-call path: doubles -> %xmm0../d0..,
         ints/pointers (the receiver included) -> %rdi../x0.. by class. */
      var int:mcint;var int:mireg;var int:mfreg;var int:mi;var int:mj;
      var [32]int:matypes;
      mcint=cnt2-mfp;
      if(mcint>6)error(">6 integer args alongside floats");
      if(mfp>8)error(">8 floating-point args");
      if((mcint>6)||(mfp>8)){lval->sort=L_ONREG;lval->idx=0;lval->offset=0;lval->typ=T_INT;return 0;}
      savezsp2=Zsp;
      pad2=callpad(cnt2);
      if(pad2)Zsp=modstkpad(Zsp-pad2);
      mj=cnt2-1;rr2=r;
      while(rr2){k=treetocode(rr2->l,&lval2);if(k)rvalue(&lval2);
        if(isfp(lval2.typ))fpush();else zpush();
        matypes[mj]=lval2.typ;mj=mj-1;rr2=rr2->r;}
      k=ct_ADDRDIR(l->l,&lval2);
      if(typtab[lval2.typ].sort!=V_PTR)error("should be pointer...");
      if(typtab[typtab[lval2.typ].type].sort!=V_STR)error("methods are for structures...\n");
      if(k)rvalue(&lval2);
      zpush();
      matypes[0]=T_INTP;                       /* the receiver: integer class */
      makemethodname(methodname,typtab[typtab[lval2.typ].type].name,l->name);
      cnmlst->addm(methodname);
      mireg=0;mfreg=0;
      for(mi=0;mi<cnt2;mi++)
      {
        if(isfp(matypes[mi])){margfp(mi*target.stackslot,mfreg);mfreg=mfreg+1;}
        else{margint(mi*target.stackslot,mireg);mireg=mireg+1;}
      }
      zcall(methodname,mfreg);
      Zsp=modstkpad(savezsp2);
    }
    else
    {
      if(target.arch!=ARCH_I386)
      {
        savezsp2=Zsp;
        if(cnt2>target.nargreg)pad2=callpad(cnt2-target.nargreg);
        else pad2=callpad(cnt2);
        if(pad2)Zsp=modstkpad(Zsp-pad2);
      }
      while(r)
      {
        k=treetocode(r->l,&lval2);
        if(k)rvalue(&lval2);
        /* riscv/mips: a double travels as raw bits through its integer slot,
         exactly like the function convention on those targets. i386: 8-byte
         stack push for doubles and long long, like function calls. */
        if(isfp(lval2.typ)){fpush();nargs=nargs+8;}
        else if((target.arch==ARCH_I386)&&ll32(lval2.typ)){zpush64();nargs=nargs+8;}
        else{zpush();nargs=nargs+target.wordsize;}
        r=r->r;
      }
      k=ct_ADDRDIR(l->l,&lval2);
      if(typtab[lval2.typ].sort!=V_PTR)
      {
        error("should be pointer...");
        fprintf(stderr,"typtab[lval2.typ]=%d\n",
        typtab[lval2.typ].sort);
      }
      if(typtab[typtab[lval2.typ].type].sort!=V_STR)
      {
        error("methods are for structures...\n");
      }
      if(k)rvalue(&lval2);
      zpush();
      nargs=nargs+target.wordsize;
      makemethodname(methodname,typtab[typtab[lval2.typ].type].name,l->name);
      cnmlst->addm(methodname);
      if(target.arch!=ARCH_I386)
      {
        if(cnt2>target.nargreg){marshal(target.nargreg);Zsp=modstk(Zsp+target.nargreg*target.stackslot);}
        else marshal(cnt2);
        zcall(methodname,0);
        Zsp=modstkpad(savezsp2);
      }
      else
      {
        zcall(methodname,0);
        Zsp=modstk(Zsp+nargs);
      }
    }
    /* the slot in the struct declaration is the method's authoritative type;
       an unknown method is an error here rather than at link time */
    mret=T_INT;
    if(typtab[lval2.typ].sort==V_PTR)
    {
      mfi=findfiel(l->name,typtab[lval2.typ].type);
      if(!mfi)error("no such method");
      else if(typtab[fieldtab[mfi].type].sort!=V_FNC)error("not a method");
      else mret=typtab[fieldtab[mfi].type].type;
    }
    lval->sort=L_ONREG;
    lval->idx=0;
    lval->offset=0;
    lval->typ=mret;
    return 0;
  }
  else
  {
    /* indirect call: the callee is any expression yielding a function address
       (a variable, a parameter, an array element...). Evaluate it FIRST and
       push it as the deepest stack slot -- below the args, so the existing
       marshal offsets are unchanged -- then CD_ICALL loads it from there into a
       per-backend scratch register and calls through it. Result type is int
       (a double-returning callee cannot be called through a pointer yet). */
    var int:inargs;var int:isavezsp;var int:icnt;var *enode:irr;var int:ipad;
    r=node->r;
    if(target.arch!=ARCH_I386)
    {
      isavezsp=Zsp;
      icnt=0;irr=r;while(irr){icnt++;irr=irr->r;}
      if(icnt>target.nargreg)
      error("this many arguments in an indirect call are not supported yet");
      ipad=callpad(icnt+1);
      if(ipad)Zsp=modstkpad(Zsp-ipad);
      if(treetocode(l,&lval2))rvalue(&lval2);   /* callee address */
      zpush();
      irr=r;
      while(irr)
      {
        k=treetocode(irr->l,&lval2);
        if(k)rvalue(&lval2);
        if(isfp(lval2.typ))
        error("floating-point arguments in an indirect call are not supported yet");
        zpush();
        irr=irr->r;
      }
      marshal(icnt);
      icall(icnt*target.stackslot);
      Zsp=modstkpad(isavezsp);
    }
    else
    {
      inargs=0;
      if(treetocode(l,&lval2))rvalue(&lval2);   /* callee address, pushed deepest */
      zpush();
      while(r)
      {
        k=treetocode(r->l,&lval2);
        if(k)rvalue(&lval2);
        if(isfp(lval2.typ)){fpush();inargs=inargs+8;}
        else if(ll32(lval2.typ)){zpush64();inargs=inargs+8;}
        else{zpush();inargs=inargs+target.wordsize;}
        r=r->r;
      }
      icall(inargs);
      Zsp=modstk(Zsp+inargs+target.wordsize);   /* args + the callee slot */
    }
    lval->sort=L_ONREG;
    lval->idx=0;
    lval->offset=0;
    lval->typ=T_INT;
    return 0;
  }
  lval->sort=L_ONREG;
  lval->idx=0;
  lval->offset=0;
  lval->typ=T_INT;/*the result*/
  /* propagate the callee's declared return type to the call expression, so
     pointer- and char-returning functions are type-correct at the call site --
     *f(), f()->m, f()[i], f()+n all work, matching cttype() which already
     returns this type. A `:double` return still routes through %xmm0 (M4 slice
     4b); a plain (int) function is unchanged. Struct returns are not yet
     supported (separate work), so leave a V_STR result as int here. The compiler
     declares no return types, so its own calls all stay int and the self-host
     fixpoints are byte-identical. */
  if(l&&(l->op==OP_LEAF)&&l->leaf.idx&&(l->leaf.idx->sort==S_FUNC)
  &&(typtab[l->leaf.idx->type].sort!=V_STR))
  lval->typ=l->leaf.idx->type;
  return 0;
}
func ct_DOT(node:*enode,lval:*elval)
{
  var int:k,i;
  /*var elval:lval1,lval2;*/
  k=treetocode(node->l,lval);
  if(!k)
  {error("bizarre to '.' something on register");return k;}
  if(typtab[lval->typ].sort!=V_STR)
  {error("'.' is for structures");return k;}
  i=findfiel(node->name,lval->typ);
  if(!i)
  {error("no such field");prstrct(lval->typ);return k;}
  lval->typ=fieldtab[i].type;
  lval->offset=lval->offset+fieldtab[i].offset;
  return k;
}
func loadlita(lval:*elval)
{
  /*ot("movl $");
  printlab(stlab);
  outstr("+");
  outdec(lval->offset);
  outstr(", %eax");
  nl();*/
  cloadlita(lval->offset);
}
func store(lval:*elval)
{
  if(lval->sort==L_ID&&lval->idx)
  {
    if(lval->idx->sort==S_VARG)
    {
      if(ll32(lval->typ))
      zstow64(lval->idx->name,lval->offset);
      else if(lval->typ==T_INT||lval->typ==T_UINT||is64(lval->typ)||
      typtab[lval->typ].sort==V_PTR)
      zstow(lval->idx->name,lval->offset);
      else if((lval->typ==T_CHAR)||(lval->typ==T_UCHAR))
      /*ot("movb %al, ");*/
      zstob(lval->idx->name,lval->offset);
      else if(lval->typ==T_DOUBLE)
      cfstglb(lval->idx->name,lval->offset);
      else if(lval->typ==T_FLOAT)
      cfstglbs(lval->idx->name,lval->offset);
      else error("error in global storing");
      /*outname(lval->idx->name);
      if(lval->offset)
      {outstr("+");outdec(lval->offset);}
      nl();*/
    }
    else if(lval->idx->sort==S_VARL)
    {
      if(ll32(lval->typ))
      zstlw64(lval->idx->offset+lval->offset);
      else if(lval->typ==T_INT||lval->typ==T_UINT||is64(lval->typ)||
      typtab[lval->typ].sort==V_PTR)
      zstlw(lval->idx->offset+lval->offset,lval->idx->promid);
      else if((lval->typ==T_CHAR)||(lval->typ==T_UCHAR))
      /*ot("movb %al, ");*/
      zstlb(lval->idx->offset+lval->offset);
      else if(lval->typ==T_DOUBLE)
      cfstloc(lval->idx->offset+lval->offset);
      else if(lval->typ==T_FLOAT)
      cfstlocs(lval->idx->offset+lval->offset);
      else error("error in local storing");
      /*outdec(lval->idx->offset+lval->offset);
      outasm("(%ebp)");
      nl();*/
    }
    else error("don't know how to store");
  }
  else if(lval->sort==L_SP)
  {
    /* store through a popped address (%rdx). FP values come from %xmm0; a float
       is narrowed back to 4 bytes on the way out. */
    if(lval->typ==T_DOUBLE)
    {zpop();cfstbre2(lval->offset);}
    else if(lval->typ==T_FLOAT)
    {zpop();cfstbre2s(lval->offset);}
    else
    {
      if(ll32(lval->typ))
      zstow264(lval->offset);
      else
      {
        zpop();
        if(typtab[lval->typ].size==BYTESIZE)/*ot("movb %al, ");*/
        zstob2(lval->offset);
        else if(typtab[lval->typ].size==target.wordsize)/*ot("movl %eax, ");*/
        zstow2(lval->offset);
        else error("error storing object if strange size");
      }
      /*outdec(lval->offset);outstr("(%edx)");nl();*/
    }
  }
  else error("how to store?");
}
func rvalue(lval:*elval)
{
  if(!lval)
  {error("rvalue(0)");return;}
  if(lval->sort==L_NUM)
  loadnum(lval);
  else if(lval->sort==L_FNUM)/*float literal -> %xmm0*/
  cloadflit(lval->val);
  else if(lval->sort==L_WNUM)/*wide 64-bit literal (text)*/
  loadwnum(lval);
  else if(lval->sort==L_ID&&lval->idx&&(lval->idx->sort==S_FUNC))
  zlda(lval->idx->name,0);   /* a bare function name decays to its address */
  else if(lval->sort==L_ID&&lval->idx)/*variable...*/
  getmem(lval);
  else if(lval->sort==L_POI)
  loadbyre(lval);
  else if(lval->sort==L_STR)
  {
    loadlita(lval);
  }
  else
  {
    fprintf(stderr,"lval->sort=%d\n",lval->sort);
    error("code generator error");
  }
}
func loadbyre(lval:*elval)
{
  /* FP element/pointee: load into %xmm0 (not %rax). A float widens to a double
     and the type decays, exactly as for named float variables (slice 5). */
  if(lval->typ==T_DOUBLE)
  cfldbre(lval->offset);
  else if(lval->typ==T_FLOAT)
  {cfldbres(lval->offset);lval->typ=T_DOUBLE;}
  else if(ll32(lval->typ))
  zlbrw64(lval->offset);
  else if(lval->typ==T_UCHAR)   /* unsigned char: zero-extend */
  zlbrbu(lval->offset);
  else if(typtab[lval->typ].size==BYTESIZE)/*ot("movsbl ");*/
  zlbrb(lval->offset);
  else if(typtab[lval->typ].size==target.wordsize)/*ot("movl ");*/
  zlbrw(lval->offset);
  else if(typtab[lval->typ].sort==V_ARR)/*ot("leal ");*/
  zlbra(lval->offset);
  else error("error in loadbyreg()");
  /*outdec(lval->offset);
  outstr("(%eax), %eax");nl();*/
}
func getmem(lval:*elval)
{
  /*trc("getmem");*/
  if(lval->typ==T_CHAR)
  {
    /*ot("movsbl ");*/
    if(lval->idx->sort==S_VARG)
    {
      zldb(lval->name,lval->offset);
      /*outname(lval->name);
      if(lval->offset)
      {
        outasm("+");
        outdec(lval->offset);
      }
      outasm(", %eax");
      nl();*/
    }
    else if(lval->idx->sort==S_VARL)
    {
      zldlb(lval->idx->offset+lval->offset);
      /*outdec(lval->idx->offset+lval->offset);
      outasm("(%ebp), %eax");
      nl();*/
    }
    else error("error loading 'char' object");
  }
  else if(lval->typ==T_UCHAR)
  {
    /* unsigned char: same byte, zero-extended on load */
    if(lval->idx->sort==S_VARG)
    zldbu(lval->name,lval->offset);
    else if(lval->idx->sort==S_VARL)
    zldlbu(lval->idx->offset+lval->offset);
    else error("error loading 'unsigned char' object");
  }
  else if(lval->typ==T_DOUBLE)
  {
    if(lval->idx->sort==S_VARG)
    cfldglb(lval->name,lval->offset);
    else if(lval->idx->sort==S_VARL)
    cfldloc(lval->idx->offset+lval->offset);
    else error("error loading 'double' object");
  }
  else if(lval->typ==T_FLOAT)
  {
    /* load the 4-byte float, widening it to a double in %xmm0; from here on the
       value is an ordinary double (slice 5), so decay the type. */
    if(lval->idx->sort==S_VARG)
    cfldglbs(lval->name,lval->offset);
    else if(lval->idx->sort==S_VARL)
    cfldlocs(lval->idx->offset+lval->offset);
    else error("error loading 'float' object");
    lval->typ=T_DOUBLE;
  }
  else if(ll32(lval->typ))   /* i386 64-bit: load 8 bytes into %edx:%eax */
  {
    if(lval->idx->sort==S_VARG)zldw64(lval->name,lval->offset);
    else if(lval->idx->sort==S_VARL)zldlw64(lval->idx->offset+lval->offset);
    else error("getmem ll ?");
  }
  else if(lval->typ==T_INT||lval->typ==T_UINT||is64(lval->typ)||lval->typ==T_INTP
  ||lval->typ==T_CHARP
  ||typtab[lval->typ].sort==V_PTR)
  {
    /*ot("movl ");*/
    if(lval->idx->sort==S_VARG)
    {
      zldw(lval->name,lval->offset);
      /*outname(lval->name);
      if(lval->offset)
      {
        outasm("+");
        outdec(lval->offset);
      }
      outasm(", %eax");
      nl();*/
    }
    else if(lval->idx->sort==S_VARL)
    {
      zldlw(lval->idx->offset+lval->offset,lval->idx->promid);
      /*outdec(lval->idx->offset+lval->offset);
      outasm("(%ebp), %eax");
      nl();*/
    }
    else error("getmem ?");
  }
  else if((typtab[lval->typ].sort==V_ARR)||(typtab[lval->typ].sort==V_STR))
  {
    /* arrays -- and struct VALUES in expression position (e.g. a discarded
       struct-returning call, or a struct passed as an argument) -- decay to
       their address, like C arrays. */
    if(lval->idx->sort==S_VARG)
    {
      zlda(lval->name,lval->offset);
      /*ot("movl $");
      outname(lval->name);
      if(lval->offset)
      {
        outasm("+");
        outdec(lval->offset);
      }
      outasm(", %eax");nl();*/
    }
    else if(lval->idx->sort==S_VARL)
    {
      zlea(lval->idx->offset+lval->offset,lval->idx->promid);
      /*ot("leal ");
      outdec(lval->idx->offset+lval->offset);
      outasm("(%ebp), %eax");nl();*/
    }
    else error("still: how to getmem?");
  }
  else error("again error");
}
func loadwnum(lval:*elval)  /* wide 64-bit literal: pool index + its text */
{
  zldnw(lval->val,fpoolbuf+fpooloff[lval->val]);
}
func loadnum(lval:*elval)
{
  zldn(lval->val);
  /*ot("movl $");
  outdec(lval->val);
  outasm(", %eax");
  nl();*/
}
/* Checked arithmetic for the signed 32-bit value carried by an L_NUM leaf.
   Stage-0 C has a 32-bit int even when it emits a 64-bit target, so evaluating
   an overflowing fold in the compiler is both C undefined behaviour and wrong
   for the 64-bit target. Leave such expressions for target codegen instead. */
func foldadd(a:int,b:int,res:*int)
{
  if((b>0)&&(a>2147483647-b))return 0;
  if((b<0)&&(a<(-2147483647-1)-b))return 0;
  res[0]=a+b;
  return 1;
}
func foldsub(a:int,b:int,res:*int)
{
  if((b>0)&&(a<(-2147483647-1)+b))return 0;
  if((b<0)&&(a>2147483647+b))return 0;
  res[0]=a-b;
  return 1;
}
func foldmul(a:int,b:int,res:*int)
{
  if(!a||!b){res[0]=0;return 1;}
  if(a>0)
  {
    if((b>0)&&(a>2147483647/b))return 0;
    if((b<0)&&(b<(-2147483647-1)/a))return 0;
  }
  else
  {
    if((b>0)&&(a<(-2147483647-1)/b))return 0;
    if((b<0)&&(a<2147483647/b))return 0;
  }
  res[0]=a*b;
  return 1;
}
func folddiv(a:int,b:int,res:*int)
{
  if(!b)return 0;
  if((a==(-2147483647-1))&&(b== -1))return 0;
  res[0]=a/b;
  return 1;
}
func foldrem(a:int,b:int,res:*int)
{
  if(!b)return 0;
  if((a==(-2147483647-1))&&(b== -1))return 0;
  res[0]=a%b;
  return 1;
}
func foldshl(a:int,b:int,res:*int)
{
  if((a<0)||(b<0)||(b>=32))return 0;
  if(a>(2147483647>>b))return 0;
  res[0]=a<<b;
  return 1;
}
/* M5 constant folding: collapse a constant *integer* subtree to a single L_NUM
   literal before codegen. Target-neutral (it rewrites the expression tree), so
   every backend then emits less code. Only integer literals are folded -- never
   float literals (L_FNUM; the compiler does no float arithmetic). */
func foldtree(node:*enode)
{
  var int:a;var int:b;var int:res;var int:ok;
  if(!node)return;
  if(node->op==OP_LEAF)return;
  foldtree(node->l);
  foldtree(node->r);
  foldtree(node->third);
  ok=0;
  if(node->l&&node->r
  &&(node->l->op==OP_LEAF)&&(node->l->leaf.vid==L_NUM)
  &&(node->r->op==OP_LEAF)&&(node->r->leaf.vid==L_NUM))
  {
    a=node->l->leaf.val;b=node->r->leaf.val;ok=1;
    if(node->op==OP_PLUS)ok=foldadd(a,b,&res);
    else if(node->op==OP_MINUS)ok=foldsub(a,b,&res);
    else if(node->op==OP_MUL)ok=foldmul(a,b,&res);
    else if(node->op==OP_DIV)ok=folddiv(a,b,&res);
    else if(node->op==OP_REM)ok=foldrem(a,b,&res);
    else if(node->op==OP_BAND)res=a&b;
    else if(node->op==OP_BOR)res=a|b;
    else if(node->op==OP_BXOR)res=a^b;
    else if(node->op==OP_SHL)ok=foldshl(a,b,&res);
    else if(node->op==OP_SHR){if((b>=0)&&(b<32))res=a>>b;else ok=0;}     /* arithmetic, matches ct_SHR */
    else if(node->op==OP_EQ)res=(a==b);
    else if(node->op==OP_NEQ)res=(a!=b);
    else if(node->op==OP_LT)res=(a<b);
    else if(node->op==OP_GT)res=(a>b);
    else if(node->op==OP_LE)res=(a<=b);
    else if(node->op==OP_GE)res=(a>=b);
    else if(node->op==OP_LAND)res=(a&&b);
    else if(node->op==OP_LOR)res=(a||b);
    else ok=0;
  }
  else if((!node->l)&&node->r
  &&(node->r->op==OP_LEAF)&&(node->r->leaf.vid==L_NUM))
  {
    a=node->r->leaf.val;ok=1;
    if(node->op==OP_UMINUS)ok=foldsub(0,a,&res);
    else if(node->op==OP_BNOT)res=~a;
    else if(node->op==OP_LNOT)res=!a;
    else ok=0;
  }
  if(ok)
  {
    if(node->l)delenode(node->l);
    if(node->r)delenode(node->r);
    node->l=0;node->r=0;
    node->op=OP_LEAF;
    node->leaf.vid=L_NUM;
    node->leaf.val=res;
    node->leaf.idx=0;
  }
}
/* an expression evaluated only for its effects -- an expression statement or
   a for clause: its value is dropped (fpdiscard), and an assignment-like
   node at its top need not keep one (fpkeep) */
func expdiscard()
{
  g_discard=1;
  expressi();
}
func expressi()
{
  var *enode:node;
  var elval:lval;
  var int:rt;var int:disc;
  disc=g_discard;
  g_discard=0;
  node=bexptree();
  foldtree(node);   /* M5: fold constant integer subexpressions */
  prestemps(node);  /* struct temps allocated before any operand is pushed */
  if(disc&&node)node->novalue=1;
  if(g_stmtexp)
  {
    /* a whole statement that is just a comparison discards its result --
       almost always the '==' vs '=' typo */
    g_stmtexp=0;
    if(node&&((node->op==OP_EQ)||(node->op==OP_NEQ)||(node->op==OP_LT)
    ||(node->op==OP_GT)||(node->op==OP_LE)||(node->op==OP_GE)))
    warning("comparison result is not used ('==' where '=' was meant?)");
  }
  fprintf(stdout,"#:");pretree(node,stdout);fprintf(stdout,"\n");
  rt=T_INT;
  if(treetocode(node,&lval))rvalue(&lval);
  rt=lval.typ;   /* treetocode fills lval.typ whether or not rvalue was needed */
  if(disc)fpdiscard(node,rt);
  delenode(node);
  return rt;   /* result type, so callers can convert (M4) */
}
func bexptree()
{
  var *enode:node;
  node=hcomma();
  return node;
}
func hcomma1()
{
  var *enode:node,newnode;
  node=hier1();
  blanks();
  if(ch()!=',')
  return node;
  while(1)
  {
    if(match(","))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hier1();
      newnode->third=0;
      newnode->op=OP_COMMA;
      node=newnode;
    }
    else return node;
  }
}
func hcomma()
{
  var *enode:node,newnode;
  node=hier1();
  blanks();
  if(ch()!=',')
  return node;
  while(1)
  {
    if(match(","))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hcomma();
      newnode->third=0;
      newnode->op=OP_COMMA;
      node=newnode;
    }
    else return node;
  }
}
/* the length of the compound assignment operator (+= -= *= /= %= &= |= ^=
   <<= >>=) at the input, or 0. The binary-operator levels below hier1 stop
   at one rather than take its first character for their own operator. */
func asgnlen()
{
  var *char:p;
  blanks();
  p=line+lptr;
  if(!p[0])return 0;
  if(((p[0]=='<')||(p[0]=='>'))&&(p[1]==p[0])&&(p[2]=='='))return 3;
  if(p[1]!='=')return 0;
  if((p[0]=='+')||(p[0]=='-')||(p[0]=='*')||(p[0]=='/')||(p[0]=='%')
  ||(p[0]=='&')||(p[0]=='|')||(p[0]=='^'))return 2;
  return 0;
}
/* the binary operator of the compound assignment operator at p */
func asgnop(p:*char)
{
  if(p[0]=='+')return OP_PLUS;
  if(p[0]=='-')return OP_MINUS;
  if(p[0]=='*')return OP_MUL;
  if(p[0]=='/')return OP_DIV;
  if(p[0]=='%')return OP_REM;
  if(p[0]=='&')return OP_BAND;
  if(p[0]=='|')return OP_BOR;
  if(p[0]=='^')return OP_BXOR;
  if(p[0]=='<')return OP_SHL;
  return OP_SHR;
}
func hier1()
{
  var *enode:node,newnode,opnode,cur;
  var int:k;
  node=hcond();
  if(match("="))
  {
    newnode=getenode();
    newnode->l=node;
    newnode->r=hier1();
    newnode->third=0;
    newnode->op=OP_ASSIGN;
    node=newnode;
  }
  else if(k=asgnlen())
  {
    /* a op= b is OP_CASSIGN(a, (@ op b)): the L_CUR leaf @ stands for a's
       value, which ct_CASSIGN loads once, after a's address */
    opnode=getenode();
    opnode->op=asgnop(line+lptr);
    lptr=lptr+k;
    cur=getenode();
    cur->op=OP_LEAF;
    cur->leaf.vid=L_CUR;
    cur->leaf.val=T_INT;
    opnode->l=cur;
    opnode->r=hier1();
    opnode->third=0;
    newnode=getenode();
    newnode->l=node;
    newnode->r=opnode;
    newnode->third=0;
    newnode->op=OP_CASSIGN;
    node=newnode;
  }
  return node;
}
func hcond()
{
  var *enode:node,newnode;
  node=hlor();
  if(match("?"))
  {
    newnode=getenode();
    newnode->l=node;
    newnode->r=hcond();
    blanks();
    if(!match(":"))
    error("':' expected i conditional");
    newnode->third=hcond();
    newnode->op=OP_COND;
    node=newnode;
  }
  return node;
}
func hlor()
{
  var *enode:node,newnode;
  node=hland();
  blanks();
  if(match("||"))
  {
    newnode=getenode();
    newnode->l=node;
    newnode->r=hlor();
    newnode->third=0;
    newnode->op=OP_LOR;
    node=newnode;
  }
  return node;
}
func h1lor()
{
  var *enode:node,newnode;
  node=hland();
  blanks();
  if(!streq(line+lptr,"||"))
  return node;
  while(match("||"))
  {
    newnode=getenode();
    newnode->l=node;
    newnode->r=hland();
    newnode->third=0;
    newnode->op=OP_LOR;
    node=newnode;
  }
  return node;
}
func hland()
{
  var *enode:node,newnode;
  node=hbor();
  blanks();
  if(match("&&"))
  {
    newnode=getenode();
    newnode->l=node;
    newnode->r=hland();
    newnode->third=0;
    newnode->op=OP_LAND;
    node=newnode;
  }
  return node;
}
func h1land()
{
  var *enode:node,newnode;
  node=hbor();
  blanks();
  if(!streq(line+lptr,"&&"))
  return node;
  while(match("&&"))
  {
    newnode=getenode();
    newnode->l=node;
    newnode->r=hbor();
    newnode->third=0;
    newnode->op=OP_LAND;
    node=newnode;
  }
  return node;
}
func hbor()
{
  var *enode:node,newnode;
  node=hbxor();
  if(ch()!='|'||streq(line+lptr,"||"))
  return node;
  while(1)
  {
    blanks();
    if(asgnlen())return node;
    if(streq(line+lptr,"|")&&!streq(line+lptr,"||"))
    {
      gch();
      newnode=getenode();
      newnode->l=node;
      newnode->r=hbxor();
      newnode->third=0;
      newnode->op=OP_BOR;
      node=newnode;
    }
    else
    return node;
  }
}
func hbxor()
{
  var *enode:node,newnode;
  node=hband();
  blanks();
  if(ch()!='^'||streq(line+lptr,"^^"))
  return node;
  while(1)
  {
    blanks();
    if(asgnlen())return node;
    if(streq(line+lptr,"^")&&!streq(line+lptr,"^^"))
    {
      gch();
      newnode=getenode();
      newnode->l=node;
      newnode->r=hband();
      newnode->third=0;
      newnode->op=OP_BXOR;
      node=newnode;
    }
    else return node;
  }
}
func hband()
{
  var *enode:node,newnode;
  node=hequal();
  blanks();
  if(ch()!='&'||streq(line+lptr,"&&"))
  return node;
  while(1)
  {
    blanks();
    if(asgnlen())return node;
    if(ch()=='&'&&!streq(line+lptr,"&&"))
    {
      gch();
      newnode=getenode();
      newnode->l=node;
      newnode->r=hequal();
      newnode->third=0;
      newnode->op=OP_BAND;
      node=newnode;
    }
    else return node;
  }
}
func hequal()
{
  var *enode:node,newnode;
  node=hgt();
  blanks();
  if(!streq(line+lptr,"==")&&!streq(line+lptr,"!="))
  return node;
  while(1)
  {
    if(match("=="))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hgt();
      newnode->third=0;
      newnode->op=OP_EQ;
      node=newnode;
    }
    else if(match("!="))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hgt();
      newnode->third=0;
      newnode->op=OP_NEQ;
      node=newnode;
    }
    else return node;
  }
}
func hgt()
{
  var *enode:node,newnode;
  node=hshift();
  blanks();
  if(!streq(line+lptr,"<")
  &&!streq(line+lptr,">")
  &&!streq(line+lptr,"<=")
  &&!streq(line+lptr,">=")
  ||streq(line+lptr,"<<")
  ||streq(line+lptr,">>"))
  return node;
  while(1)
  {
    if(match("<="))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hshift();
      newnode->third=0;
      newnode->op=OP_LE;
      node=newnode;
    }
    else if(match(">="))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hshift();
      newnode->third=0;
      newnode->op=OP_GE;
      node=newnode;
    }
    else if(streq(line+lptr,"<")&&!streq(line+lptr,"<<"))
    {
      gch();
      newnode=getenode();
      newnode->l=node;
      newnode->r=hshift();
      newnode->third=0;
      newnode->op=OP_LT;
      node=newnode;
    }
    else if(streq(line+lptr,">")&&!streq(line+lptr,">>"))
    {
      gch();
      newnode=getenode();
      newnode->l=node;
      newnode->r=hshift();
      newnode->third=0;
      newnode->op=OP_GT;
      node=newnode;
    }
    else return node;
  }
}
func hshift()
{
  var *enode:node,newnode;
  node=hplusminus();
  blanks();
  if(!streq(line+lptr,"<<")&&!streq(line+lptr,">>"))
  return node;
  while(1)
  {
    if(asgnlen())return node;
    if(match("<<"))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hplusminus();
      newnode->third=0;
      newnode->op=OP_SHL;
      node=newnode;
    }
    else if(match(">>"))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hplusminus();
      newnode->third=0;
      newnode->op=OP_SHR;
      node=newnode;
    }
    else return node;
  }
}
func hplusminus()
{
  var *enode:node,newnode;
  node=hmuldiv();
  blanks();
  if((ch()!='+')&&(ch()!='-'))
  return node;
  while(1)
  {
    if(asgnlen())return node;
    if(match("+"))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hmuldiv();
      newnode->third=0;
      newnode->op=OP_PLUS;
      node=newnode;
    }
    else if(match("-"))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hmuldiv();
      newnode->third=0;
      newnode->op=OP_MINUS;
      node=newnode;
    }
    else
    return node;
  }
}
func hmuldiv()
{
  var *enode:node,newnode;
  node=hunary();
  blanks();
  if((ch()!='*')&&(ch()!='/')&&(ch()!='%'))
  return node;
  while(1)
  {
    if(asgnlen())return node;
    if(match("*"))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hunary();
      newnode->third=0;
      newnode->op=OP_MUL;
      node=newnode;
    }
    else if(match("/"))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hunary();
      newnode->third=0;
      newnode->op=OP_DIV;
      node=newnode;
    }
    else if(match("%"))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=hunary();
      newnode->third=0;
      newnode->op=OP_REM;
      node=newnode;
    }
    else
    return node;
  }
}
func hunary()
{
  var *enode:node,newnode;
  if(match("++"))
  {
    node=hunary();
    newnode=getenode();
    newnode->l=0;
    newnode->r=node;
    newnode->third=0;
    newnode->op=OP_1PP;
    node=newnode;
    return node;
  }
  else if(match("--"))
  {
    node=hunary();
    newnode=getenode();
    newnode->l=0;
    newnode->r=node;
    newnode->third=0;
    newnode->op=OP_1MM;
    node=newnode;
    return node;
  }
  else if(match("+"))
  {
    node=hunary();
    return node;
  }
  else if(ch()=='-'&&!numeric(line[lptr+1])/*match("-")*/)
  {
    gch();
    node=hunary();
    newnode=getenode();
    newnode->l=0;
    newnode->r=node;
    newnode->third=0;
    newnode->op=OP_UMINUS;
    node=newnode;
    return node;
  }
  else if(match("*"))
  {
    node=hunary();
    newnode=getenode();
    newnode->l=0;
    newnode->r=node;
    newnode->third=0;
    newnode->op=OP_STAR;
    node=newnode;
    return node;
  }
  else if(match("!"))
  {
    node=hunary();
    newnode=getenode();
    newnode->l=0;
    newnode->r=node;
    newnode->third=0;
    newnode->op=OP_LNOT;
    node=newnode;
    return node;
  }
  else if(match("~"))
  {
    node=hunary();
    newnode=getenode();
    newnode->l=0;
    newnode->r=node;
    newnode->third=0;
    newnode->op=OP_BNOT;
    node=newnode;
    return node;
  }
  else if(match("&"))
  {
    node=hunary();
    newnode=getenode();
    newnode->l=0;
    newnode->r=node;
    newnode->third=0;
    newnode->op=OP_ADDR;
    node=newnode;
    return node;
  }
  else
  {
    node=hsubscr();
    if(match("++"))
    {
      newnode=getenode();
      newnode->l=0;
      newnode->r=node;
      newnode->third=0;
      newnode->op=OP_2PP;
      node=newnode;
    }
    else if(match("--"))
    {
      newnode=getenode();
      newnode->l=0;
      newnode->r=node;
      newnode->third=0;
      newnode->op=OP_2MM;
      node=newnode;
    }
    return node;
  }
}
func hsubscr()
{
  var *enode:node,newnode;
  var int:noted;
  node=primary();
  /* an undeclared name is noted at its own line, before blanks() can move
     on; followed by ( it is a direct call, so the note is withdrawn */
  noted=0;
  if(g_implfn)noted=noteundecl(node->name);
  g_implfn=0;
  blanks();
  if(noted&&streq(line+lptr,tlarg))nundecl--;
  if((ch()=='[')||
  streq(line+lptr,tlarg)
  ||(ch()=='.')
  ||streq(line+lptr,"->"))
  while (1)
  {
    if(match("["))
    {/* a[i] --> *((a)+(i)) */
      newnode=getenode();
      newnode->l=node;
      newnode->r=hcomma();
      needbrac("]");
      newnode->third=0;
      newnode->op=OP_PLUS;
      node=getenode();
      node->l=0;
      node->r=newnode;
      node->third=0;
      node->op=OP_STAR;
    }
    else if(match(tlarg/*"("*/))
    {
      newnode=getenode();
      newnode->l=node;
      newnode->r=0;
      newnode->third=0;
      newnode->op=OP_FUNC;
      node=newnode;
      blanks();
      while(!streq(line+lptr,trarg))
      {
        if(endst())break;
        newnode=getenode();
        newnode->l=hier1();
        newnode->r=node->r;
        newnode->third=0;
        newnode->op=OP_LIST;
        node->r=newnode;
        if(!match(","))break;
      }
      needbrac(trarg/*")"*/);
    }
    else if(match("->"))
    {/* p->a (*p).a */
      var [NAMESIZE]char:nm;
      if(!symname(nm))
      error("field name expected");
      newnode=getenode();
      newnode->l=0;
      newnode->r=node;
      newnode->third=0;
      newnode->op=OP_STAR;
      node=getenode();
      node->l=newnode;
      node->r=0;
      node->third=0;
      node->op=OP_DOT;
      strcp(node->name,nm);
    }
    else if(match("."))
    {
      var [NAMESIZE]char:nm;
      if(!symname(nm))
      error("field name expected");
      newnode=getenode();
      newnode->l=node;
      newnode->r=0;
      newnode->third=0;
      newnode->op=OP_DOT;
      strcp(newnode->name,nm);
      node=newnode;
    }
    else
    return node;
  }
  return node;
}
func getenode()
{
  return chkmem(calloc(1,sizeof(enode)));
}
func delenode(node:*enode)
{
  if(!node)return;
  delenode(node->l);
  delenode(node->r);
  delenode(node->third);
  free(node);
}
func primary()
{
  var *enode:node;
  var [1]int: num;
  var [NAMESIZE]char: nm;
  if(match(tlarg))
  {
    node=bexptree();
    needbrac(trarg);
    return node;
  }
  if(amatch("sizeof",6))
  {
    var int:t,s;
    needbrac(tlarg);
    t=gettypen();
    s=gettsize(t);
    needbrac(trarg);
    node=getenode();
    node->l=node->r=node->third=0;
    node->op=OP_LEAF;
    node->leaf.vid=L_NUM;
    node->leaf.val=s;
    return node;
  }
  if(amatch("vastart",7))
  {
    /* vastart(): a *int pointing at the first variadic argument; the varargs
       are word-size values at +wordsize steps (p[0], p[1], ...). */
    needbrac(tlarg);
    needbrac(trarg);
    node=getenode();
    node->l=node->r=node->third=0;
    node->op=OP_LEAF;
    node->leaf.vid=L_VAST;
    node->leaf.val=0;
    return node;
  }
  {
    var int:nr;
    nr=number(num);
    if(nr)
    {
      node=getenode();
      node->l=node->r=node->third=0;
      node->op=OP_LEAF;
      node->leaf.vid=(nr==2)?L_FNUM:((nr==3)?L_WNUM:L_NUM); /* 2=float, 3=wide int */
      node->leaf.val=num[0];
      return node;
    }
  }
  if(pstr(num))
  {
    node=getenode();
    node->l=node->r=node->third=0;
    node->op=OP_LEAF;
    node->leaf.vid=L_NUM;
    node->leaf.val=num[0];
    return node;
  }
  if(symname(nm))
  {
    var *ssym:k;
    node=getenode();
    node->l=node->r=node->third=0;
    node->op=OP_LEAF;
    node->leaf.vid=L_ID;
    strcp(node->name,nm);
    if(methodcls&&methodidx&&(k=findfiel(nm,methodcls)))
    {
      var *enode:ths;
      var *ssym:t;
      ths=getenode();
      ths->l=ths->r=ths->third=0;
      ths->op=OP_LEAF;
      ths->leaf.vid=L_ID;
      if(!(t=findloc("this")))
      error("internal error: missing 'this'");
      ths->leaf.idx=t;
      strcp(ths->name,"this");
      node->r=ths;
      node->op=OP_STAR;
      var *enode:newnode;
      newnode=getenode();
      newnode->l=node;
      newnode->r=0;
      newnode->third=0;
      newnode->op=OP_DOT;
      strcp(newnode->name,nm);
      node=newnode;
    }
    else if(k=findloc(nm))
    {
      node->leaf.idx=k;
      k->wused=1;   /* referenced (unused-variable warning) */
      if(cnmlst)cnmlst->addm(nm);
      if(k->sort==S_FUNC)g_implfn=1;   /* made implicit by an earlier use */
    }
    else if(k=findglb(nm))
    {
      if(k->sort==S_CONST)        /* enum constant -> fold to its integer value */
      {node->leaf.vid=L_NUM;node->leaf.val=k->offset;}
      else
      {
        node->leaf.idx=k;
        k->wused=1;
        if(cnmlst)cnmlst->addm(nm);
      }
    }
    else
    {/* undeclared function */
      k=addloc(nm,S_VARL,1,0,T_INT);
      k->sort=S_FUNC;
      k->dfd=0;
      node->leaf.idx=k;
      if(cnmlst)cnmlst->addm(nm);
      g_implfn=1;
    }
    return node;
  }
  if(qstr(num))
  {
    node=getenode();
    node->l=node->r=node->third=0;
    node->op=OP_LEAF;
    node->leaf.vid=L_STR;
    node->leaf.val=num[0];
    return node;
  }
  error("wrong expression");
  return 0;
}
func pstr(val:*int)
{
  var int:k;
  var char:c;
  k=0;
  if(!match("'"))return 0;
  while(1)
  {
    c=gch();
    if(c==39)break;
    if(!c)
    {
      error("unterminated char const");
      break;
    }
    if(c!=92)
    k=((k&255)<<8)+(c&255);
    else
    {
      c=gch();
      if(!c)
      {
        error("unterminated char const");
        break;
      }
      if(c=='n')c=10;
      else if(c=='t')c=9;
      else if(c=='b')c=8;
      else if(c=='f')c=12;
      k=((k&255)<<8)+(c&255);
    }
  }
  val[0]=k;
  /*fprintf(stderr,"the character:%d\n",k);*/
  return 1;
}
/* room for need more pool bytes; the pool doubles as required, so a large
   translation unit (the planned IDE is UI-string-heavy) never hits a wall */
func litgrow(need:int)
{
  if(!litq)
  {
    litcap=4096;
    chkmem(litq=malloc(litcap));
  }
  while(stptr+need>=litcap)
  {
    litcap=litcap*2;
    chkmem(litq=realloc(litq,litcap));
  }
}
func qstr(val:*int)
{
  var int:k;
  var char:c;
  k=0;
  if(!match(quote))return 0;
  val[0]=stptr;
  while(ch()!='"')
  {
    if(!ch())break;
    litgrow(2);
    c=gch();
    if(c!=92)litq[stptr++]=c;
    else
    {
      c=gch();
      if(!c)break;
      if(c=='n')c=10;
      else if(c=='t')c=9;
      else if(c=='b')c=8;
      else if(c=='f')c=12;
      litq[stptr++]=c;
    }
  }
  if(ch()=='"')gch();
  litgrow(1);
  litq[stptr++]=0;
  return 1;
}
func addfloat(s:*char)  /* store a float-literal's text, return its pool index */
{
  var int:i,l;
  if(fpoolptr>=200){error("too many float literals");return 0;}
  l=strlen1(s);
  if(fpoolbp+l+1>=4000){error("float literal pool full");return 0;}
  i=fpoolptr++;
  fpooloff[i]=fpoolbp;
  while(*s)fpoolbuf[fpoolbp++]=*s++;
  fpoolbuf[fpoolbp++]=0;
  return i;
}
func addwide(s:*char)   /* store a wide integer literal's text (emitted as .quad) */
{
  var int:i;
  i=addfloat(s);
  fpoolkind[i]=1;
  return i;
}
func numgt(a:*char,b:*char)  /* digit-string a > b, same length, textual compare */
{
  while(*a)
  {
    if(*a!=*b)return *a>*b;
    a++;b++;
  }
  return 0;
}
func putnumbuf(buf:*char,bp:*int,c:char,bad:*int)
{
  if(bad[0])return 0;
  if(bp[0]>=47)
  {
    error("numeric literal too long");
    bad[0]=1;
    return 0;
  }
  buf[bp[0]]=c;
  bp[0]=bp[0]+1;
  return 1;
}
func dumpfloats()       /* emit .LF<i>: .double <text> for each float literal */
{
  var int:i;
  if(!fpoolptr)return ;
  ot(target.dir_section);
  ot(target.dir_rodata);
  nl();
  /* The pool follows the byte-granular string pool in .rodata, so its .double
     entries are at an arbitrary offset. On a strict-alignment target (mips)
     `ldc1` from a non-8-aligned .LF faults, so word-align the pool start; the
     8-byte .double entries then stay aligned. dir_align is the target's
     power-of-2/byte form (".align 3" == 8 bytes on mips). */
  if(target.strictalign){ot(target.dir_align);nl();}
  for(i=0;i<fpoolptr;i++)
  {
    outstr(".LF");outdec(i);col();nl();
    if(fpoolkind[i])ot(".quad ");
    else ot(".double ");
    outstr(fpoolbuf+fpooloff[i]);nl();
  }
}
func number(val:*int)
{
  var int:k;
  var int:minus;
  var char:c;
  var [48]char:buf;
  var int:bp;
  var int:dl;
  var [1]int:bad;
  k=minus=1;bp=0;
  bad[0]=0;
  if(match("0x")){
    k=0;
    putnumbuf(buf,&bp,'0',bad);
    putnumbuf(buf,&bp,'x',bad);
    while(numeric(ch())||((ch()>='a')&&(ch()<='f'))){
      c=inbyte();
      putnumbuf(buf,&bp,c,bad);
      /* shift only while the value still fits a signed 32-bit int; a hex literal
       that would overflow is >0x7fffffff and takes the wide path below, so this
       k is discarded -- skipping the overflowing shift keeps the in-range value
       exact and avoids signed-overflow UB. 134217727 = INT_MAX>>4. */
      if(numeric(c)){
        if(k<=134217727)k=(k<<4)+(c-'0');
      }
      else
      {
        if(k<=134217727)k=(k<<4)+(c-'a'+10);
      }
    }
    /* a hex value that does not fit a *signed* 32-bit int (more than 8 digits, or
     8 digits with the top bit set) is kept as text and the assembler computes
     the 64-bit value -- so 0xffffffff is 4294967295 on every target and stage
     (the old accumulate-in-int path made it -1 in a 32-bit build but positive in
     a self-hosted 64-bit build). 16 digits max. */
    dl=bp-2;
    if(bad[0]||(dl>16)){error("integer literal too large");val[0]=0;return 1;}
    if((dl>8)||((dl==8)&&(buf[2]>'7'))){buf[bp]=0;val[0]=addwide(buf);return 3;}
    val[0]=k;
    return 1;
  }
  while(k){
    k=0;
    if(match("+"))k=1;
    if(match("-")){
      minus=-1;
      k=1;
      putnumbuf(buf,&bp,'-',bad);
    }
  }
  if(!numeric(ch()))return 0;
  while(numeric(ch())){
    c=inbyte();
    putnumbuf(buf,&bp,c,bad);
    /* accumulate only while the value still fits a signed 32-bit int; a literal
     that would overflow is >2147483647 and takes the wide path below, so this
     k is discarded -- skipping the overflowing multiply keeps the in-range
     result exact and avoids signed-overflow UB. 214748364=INT_MAX/10, 7=%10. */
    if((k<214748364)||((k==214748364)&&(c<='7')))k=k*10+(c-'0');
  }
  /* a '.' or exponent makes this a floating-point literal: keep the text and
     hand it to the assembler as a .double (M4). */
  if((ch()=='.')||(ch()=='e')||(ch()=='E')){
    if(ch()=='.'){
      putnumbuf(buf,&bp,inbyte(),bad);
      while(numeric(ch()))putnumbuf(buf,&bp,inbyte(),bad);
    }
    if((ch()=='e')||(ch()=='E')){
      putnumbuf(buf,&bp,inbyte(),bad);
      if((ch()=='+')||(ch()=='-'))putnumbuf(buf,&bp,inbyte(),bad);
      while(numeric(ch()))putnumbuf(buf,&bp,inbyte(),bad);
    }
    if(bad[0])strcp(buf,"0.0");
    else
    buf[bp]=0;
    val[0]=addfloat(buf);
    return 2;
  }
  if(bad[0])
  {
    val[0]=0;
    return 1;
  }
  /* a value that does not fit a 32-bit int becomes a *wide* literal: the text is
     kept (like float literals) and the assembler computes the 64-bit value, so
     this works even when the compiler itself runs on a 32-bit host. Textual
     magnitude compare -- the accumulated k may already have wrapped. */
  buf[bp]=0;
  dl=bp;if(minus<0)dl--;
  if((dl>19)||((dl==19)&&numgt(buf+(bp-dl),"9223372036854775807")))
  {error("integer literal too large");val[0]=0;return 1;}
  if((dl>10)||((dl==10)&&numgt(buf+(bp-dl),"2147483647")))
  {val[0]=addwide(buf);return 3;}
  if(minus<0)k=(-k);
  val[0]=k;
  return 1;
}
func needbrac(p:*char)
{
  if(!match(p)){
    error("missing bracket");
    comment();
    outstr(p);
    nl();
  }
}
func needlval()
{
  error("must be lvalue");
}
func ns()
{
  if(match(";"))g_stmtclosed=1;
  else error("missing ';'");
}
func issigned(t:int)
{
  /* T_UCHAR is here deliberately: like C, unsigned char PROMOTES to a signed
     word (its zero-extended value is 0..255), so compares/shifts/division on it
     use the signed word forms -- only word-size unsigned types route unsigned. */
  return (t==T_INT)||(t==T_CHAR)||(t==T_LLONG)||(t==T_UCHAR);
}
/* M6: result type of an integer binary op -- unsigned if either operand is, so
   unsignedness propagates through arithmetic and a later compare / >> on the
   result still uses the unsigned variant. */
func uresult(t1:int,t2:int)
{
  if(is64(t1)||is64(t2))
  {if(isunsigned(t1)||isunsigned(t2))return T_ULLONG;return T_LLONG;}
  if((t1==T_UINT)||(t2==T_UINT))return T_UINT;
  return T_INT;
}
func gettsize(t:int)
{
  if(t==T_INT)return target.wordsize;
  else if(t==T_UINT)return target.wordsize;
  else if(t==T_LLONG)return 8;
  else if(t==T_ULLONG)return 8;
  else if(t==T_CHAR)return BYTESIZE;
  else if(t==T_UCHAR)return BYTESIZE;
  else if(t==T_DOUBLE)return 8;
  else if(t==T_FLOAT)return 4;
  else if(t==T_INTP)return target.wordsize;
  else if(t==T_CHARP)return target.wordsize;
  else if((t>=F_TYPE)&&(t<typptr))return typtab[t].size;
  else
  {
    error("strange type");
    return 0;
  }
}
/*returns type 'function of a type' */
func getfnctype(t:int)
{
  if(t>=typptr)
  {
    error("getfnctype:unknown type");
    return T_INTP;
  }
  var int:k;
  for(k=1;k<typptr;k++)
  if((typtab[k].sort==V_FNC)&&(typtab[k].type==t))return k;
  k=typget();
  typtab[k].name[0]=0;
  typtab[k].sort=V_FNC;
  typtab[k].type=t;
  typtab[k].size=0;/*maybe...*/
  return k;
}
func typget()
{
  if(typptr>=NUMTYP)
  {
    numtyp=numtyp+NUMTYP;
    chkmem(typtab=realloc(typtab,sizeof(styp)*numtyp));
  }
  return typptr++;
}
/*returns pointer to a type */
/* the array type [dim]t, reusing an existing entry (mirrors getptrty). Used
   by gettypen and by the `[]` inference, which rebuilds the type once the
   initializer has been counted. */
func getarrty(t:int,dim:int)
{
  var int:k;
  if(t>=typptr){
    error("unknown type");
    return T_INT;
  }
  k=1;
  while(k<typptr){
    if((typtab[k].sort==V_ARR)&&(typtab[k].type==t)
    &&(typtab[k].dim==dim))return k;
    k++;
  }
  if(typptr>=numtyp){
    numtyp=numtyp+NUMTYP;
    chkmem(typtab=realloc(typtab,sizeof(styp)*numtyp));
  }
  typtab[typptr].name[0]=0;
  typtab[typptr].sort=V_ARR;
  typtab[typptr].type=t;
  typtab[typptr].size=gettsize(t)*dim;
  typtab[typptr].dim=dim;
  return typptr++;
}
func getptrty(t:int)
{
  var int:k;
  if(t>=typptr){
    error("unknown type");
    return T_INTP;
  }
  k=1;
  while(k<typptr){
    if((typtab[k].sort==V_PTR)&&(typtab[k].type==t))return k;
    k++;
  }
  if(typptr>=numtyp){
    /*fprintf(stderr,"reallocating types\n");*/
    numtyp=numtyp+NUMTYP;
    chkmem(typtab=realloc(typtab,sizeof(styp)*numtyp));
  }
  typtab[typptr].name[0]=0;
  typtab[typptr].sort=V_PTR;
  typtab[typptr].type=t;
  typtab[typptr].size=target.wordsize;
  return typptr++;
}
func cbtype()
{
  var [NAMESIZE]char:sname;
  blanks();
  /*fprintf(stderr,"cbtype()\n");
  fprintf(stderr,"line=%s\n",line);*/
  if(ch()=='*'||ch()=='[')
  return 1;
  if(!fsymname(sname))
  return 0;
  /*fprintf(stderr,"got a name:%s\n,line=%s\n",sname,line);*/
  if(!findtyp(sname))
  return 0;
  return 1;
}
func llongtype(uns:int)
{
  if(uns)return T_ULLONG;
  return T_LLONG;
}
func gettypen()
{
  var [NAMESIZE]char:tname;
  var int:k;
  var int:l;
  var int:t;
  var int:c;
  var int:infok;
  var [1]int:dim;
  trc("gettypename");
  /* `[]` is legal only as the OUTERMOST constructor of a declaration that has
     an initializer: clearing the flag here means every recursive element/
     pointee parse (`[2][]int`, `*[]int`) rejects it. */
  infok=g_infok;
  g_infok=0;
  if(amatch("char",4))return T_CHAR;
  if(amatch("int",3))return T_INT;
  if(amatch("unsigned",8))
  {
    /* unsigned long long -> T_ULLONG; unsigned char -> byte, zero-extended;
       unsigned / unsigned long -> word unsigned */
    if(amatch("long",4)){if(amatch("long",4))return llongtype(1);return T_UINT;}
    if(amatch("char",4))return T_UCHAR;
    return T_UINT;
  }
  if(amatch("long",4))
  {
    if(amatch("long",4))return llongtype(0);   /* long long -> 64-bit */
    return T_INT;                               /* 'long' alone == word-size int */
  }
  if(amatch("double",6))return T_DOUBLE;
  if(amatch("float",5))return T_FLOAT;
  if(alpha(ch())){
    var int:too_long;
    k=l=too_long=0;
    while(an(c=line[lptr+k])){
      if(k<NAMEMAX)tname[l++]=c;
      else too_long=1;
      k++;
    }
    if(too_long)error("identifier too long");
    comment();
    outstr("l=");
    outdec(l);
    nl();
    tname[l]=0;
    comment();
    outstr("typename:");
    outstr(tname);
    nl();
    if(t=findtyp(tname)){
      lptr=lptr+k;
      comment();
      outstr("type handle:");
      outdec(t);
      nl();
      trc(line+lptr);
      return t;
    }
    else
    {
      error("unknown type");
      return T_INT;
    }
  }
  if(match("*")){
    if(!(t=gettypen()))return 0;
    k=1;
    while(k<typptr){
      if((typtab[k].sort==V_PTR)&&(typtab[k].type==t))return k;
      k++;
    }
    if(typptr>=numtyp){
      /*fprintf(stderr,"reallocating types\n");*/
      numtyp=numtyp+NUMTYP;
      chkmem(typtab=realloc(typtab,sizeof(styp)*numtyp));
    }
    typtab[typptr].name[0]=0;
    typtab[typptr].sort=V_PTR;
    typtab[typptr].type=t;
    typtab[typptr].size=target.wordsize;
    return typptr++;
  }
  if(match("[")){
    /* `[]`: the dimension comes from the initializer. The declaration parsers
       rebuild the type once they have counted the elements; the provisional
       [1] here keeps every downstream user well-formed even if the rest of
       the declaration turns out to be malformed. */
    if(match("]")){
      if(!infok)error("[] is allowed only on a declaration with an initializer");
      else g_infarr=1;
      if(!(t=gettypen()))return 0;
      return getarrty(t,1);
    }
    /* a constant integer expression (literal, enum constant, or arithmetic on
     them), not just a bare number -- so [N]int with an enum N works, and a bad
     dimension errors cleanly instead of looping. */
    dim[0]=constexpr("array dimension must be a constant integer");
    if(dim[0]<1)dim[0]=1;
    needbrac("]");
    if(!(t=gettypen()))return 0;
    return getarrty(t,dim[0]);
  }
  error("type expected");
  return T_INT;
}
func outname(n:*char)
{
  outasm(target.sym_prefix);
  outasm(n);
}
func inbyte()
{
  while(!ch()){
    if(iseof)return 0;
    insline();
    preproce();
  }
  return gch();
}
func junk()
{
  if(an(inbyte()))while(an(ch()))gch();
  else
  while(!an(ch())){
    if(!ch())break;
    gch();
  }
  blanks();
}
func strcp(d:*char,s:*char)
{
  while(*d++=*s++);
}
func strlen1(s:*char)
{
  var int:k;
  k=0;
  while(s[k])k=k+1;
  return k;
}
func makemethodname(d:*char,cls:*char,meth:*char)
{
  if(strlen1(cls)+strlen1(meth)+1>=NAMESIZE)
  {
    error("method name too long");
    strcp(d,"__bad_method");
    return 0;
  }
  strcp(d,cls);
  strcat(d,".");
  strcat(d,meth);
  return 1;
}
func findsym(sname:*char,syms:*ssym,ptr:int)
{
  var int:k;
  /*fprintf(stderr,"sname=%s,ptr=%d\n",sname,ptr);*/
  for(k=0;k<ptr;k++)
  {
    /*fprintf(stderr,"1");*/
    if(strid(sname,syms[k].name))
    {return syms+k;fprintf(stderr,"2\n");}
    /*fprintf(stderr,"2");*/
  }
  return 0;
}
func outdec(n:int)
{
  if(n<0){
    outbyte('-');
    /* INT_MIN has no positive signed-int counterpart. It is reachable when a
     checked fold leaves a target-wide expression for backend evaluation. */
    if(n==(-2147483647-1)){outasm("2147483648");return;}
    n=-n;
  }
  outint(n);
}
func outint(n:int)
{
  var int:q;
  q=n/10;
  if(q)outint(q);
  outbyte('0'+n%10);
}
func error(p:*char)
{
  var int:k;
  g_stmtclosed=0;
  comment();
  if(cfile[0]){outstr(cfile);col();outdec(cline);col();}
  outstr("Error:");
  outstr(p);
  if(cfile[0])fprintf(stderr,"%s:%d: Error:%s\n",cfile,cline,p);
  else fprintf(stderr,"---->line %d: Error:%s\n",cline,p);
  fprintf(stderr,"%s\n",line);
  for(k=lptr;k--;)fprintf(stderr," ");
  fprintf(stderr,"^\n");
  nl();
  ++errcnt;
  if(errcnt>=30)
  {
    /* error flood: the input is beyond salvage (or a recovery path is
       spinning); summarize and stop instead of drowning the user. */
    comment();
    outstr("too many errors, giving up");
    nl();
    comment();
    outstr(" ");
    outdec(errcnt);
    outstr(" error(s)");
    nl();
    fprintf(stderr,"too many errors, giving up\n");
    exit(1);
  }
}
/* a warning: located like an error, but never fails the compile (and no
   caret line -- warnings stay one-liners) */
func warning(p:*char)
{
  comment();
  if(cfile[0]){outstr(cfile);col();outdec(cline);col();}
  outstr("Warning:");
  outstr(p);
  if(cfile[0])fprintf(stderr,"%s:%d: Warning:%s\n",cfile,cline,p);
  else fprintf(stderr,"---->line %d: Warning:%s\n",cline,p);
  nl();
  ++wcnt;
}
func reset()
{
  lptr=0;
  line[0]=0;
}
func ol(p:*char)
{
  ot(p);
  nl();
}
func dumplits()
{
  var int:j;
  var int:k;
  if(!stptr)return ;
  ot(target.dir_section);
  ot(target.dir_rodata);
  nl();
  printlab(stlab);
  col();
  nl();
  k=0;
  while(k<stptr){
    defbyte();
    j=10;
    while(j--){
      outdec(litq[k++]);
      if(!j|(k>=stptr)){
        nl();
        break;
      }
      outbyte(',');
    }
  }
}
func defbyte()
{
  ot(".byte ");
}
func defstora()
{
  ot(".comm ");
}
func printmap()
{
  var of:*int;
  if(!(of=fopen(mapname,"w")))
  {
    fprintf(stderr,"can't open map file %s\n",mapname);
    return;
  }
  var *ssymlist:lst;
  for(lst=glbsymtab.lst;lst;lst=lst->next)
  {
    fprintf(of,"%-10s\t%d\t%d\n",lst->sym.name,
    lst->sym.line,
    lst->sym.sort);
  }
  fclose(of);
}
func dumpglbs()
{
  var int:s;
  var *ssymlist:lst;
  for(lst=glbsymtab.lst;lst;lst=lst->next)
  {
    if(lst->sym.sort==S_VARG)if(lst->sym.dfd)
    {
      if(lst->sym.ginit){dumpginit(&lst->sym);continue;}
      defstora();
      outname(lst->sym.name);
      comma();
      s=gettsize(lst->sym.type);
      outdec(s);
      /* .comm alignment: char stays byte-aligned; everything else gets word
         alignment on strict targets (mips ld/sd fault otherwise), else 4. */
      if(lst->sym.type==T_CHAR)outasm(",1");
      else if(target.strictalign){comma();outdec(target.wordsize);}
      else outasm(",4");
      nl();
    }
  }
}
/* one scalar element of type elem: byte types MUST emit one byte -- a .quad
   would put the value at the wrong end of the symbol on a big-endian target
   (mips). GI_SLIT lays down the string literal's pool address. */
func giemit1(elem:int,kind:int,v:int)
{
  if((elem==T_CHAR)||(elem==T_UCHAR))ot(".byte ");
  else if(elem==T_DOUBLE)ot(".double ");
  else if(elem==T_FLOAT)ot(".float ");
  else if(is64(elem)||(target.wordsize==8))ot(".quad ");
  else ot(".long ");
  if(kind==GI_VAL)outdec(v);
  else if(kind==GI_SLIT){printlab(stlab);outstr("+");outdec(v);}
  else outstr(fpoolbuf+fpooloff[v]);
  nl();
}
/* lay down one initialized global: value bytes in .data -- or .rodata when it
   is const, so a stray write through a pointer faults instead of corrupting.
   The assembler computes wide/float texts (like the .LF pool). Arrays emit
   their elements in order and zero-fill the unlisted tail. */
func dumpginit(sym:*ssym)
{
  var int:t,elem,i,count,k,v,pos,dim;
  t=sym->type;elem=t;
  if(typtab[t].sort==V_ARR)elem=typtab[t].type;
  if(sym->cnst){ot(target.dir_section);ot(target.dir_rodata);nl();}
  else ol(".data");
  if((elem!=T_CHAR)&&(elem!=T_UCHAR)){ot(target.dir_align);nl();}
  outasm(target.dir_globl);
  outname(sym->name);
  nl();
  outname(sym->name);
  col();
  nl();
  if(sym->ginit==GI_STR)
  {
    dim=typtab[t].dim;
    count=strlen1(litq+sym->offset)+1;   /* the bytes plus the NUL */
    for(i=0;i<count;i++){ot(".byte ");outdec(litq[sym->offset+i]);nl();}
    if(dim>count){ot(".zero ");outdec(dim-count);nl();}
  }
  else if(sym->ginit==GI_ARR)
  {
    dim=typtab[t].dim;
    pos=sym->offset;
    count=gainit[pos++];
    for(i=0;i<count;i++)
    {
      k=gainit[pos++];v=gainit[pos++];
      giemit1(elem,k,v);
    }
    if(dim>count){ot(".zero ");outdec((dim-count)*gettsize(elem));nl();}
  }
  else giemit1(t,sym->ginit,sym->offset);
  ol(".text");   /* back to code for whatever follows */
}
func trailer()
{
  nl();
  comment();
  outstr("<<End of compilation>>");
  nl();
  ot(".ident");
  tab();
  outstr(quote);
  outstr("T Cmplr");
  outstr(quote);
  nl();
  /*tstcg();*/
}
func nl()
{
  outbyte(10);
}
func tab()
{
  outbyte(9);
}
func col()
{
  outbyte(':');
}
func comma()
{
  outbyte(',');
}
func comment()
{
  outbyte('#');
  outbyte(':');
}
func ot(p:*char)
{
  tab();
  outasm(p);
}
func outbyte(c:char)
{
  if(!tolitstk)return outbyte1(c);
  return putlitst(c);
}
func outbyte1(c:char)
{
  if(!c)return 0;
  putchar(c);
  return c;
}
func outasm(p:*char)
{
  while(outbyte(*p++));
}
func outstr(p:*char)
{
  while(*p)outbyte(*p++);
}
func symname(sname:*char)
{
  var int:k;
  var int:l;
  var int:too_long;
  blanks();
  if(!alpha(ch()))return 0;
  k=l=too_long=0;
  while(an(ch()))
  {
    if(k<NAMEMAX)
    {
      sname[l++]=gch();
      k++;
    }
    else
    {
      too_long=1;
      k++;
      gch();
    }
  }
  if(too_long)error("identifier too long");
  sname[l]=0;
  return 1;
}
func fsymname(sname:*char)
{
  var int:k;
  var int:l;
  var int:too_long;
  var int:qptr;
  blanks();
  if(!alpha(ch()))return 0;
  k=l=too_long=0;
  qptr=lptr;
  /*fprintf(stderr,"%s\n",line);*/
  while(an(line[qptr]))
  {
    /*fprintf(stderr,"%s\n",line);*/
    if(k<NAMEMAX)
    {
      sname[l++]=line[qptr++];
      k++;
    }
    else
    {
      too_long=1;
      k++;
      qptr++;
    }
  }
  if(too_long)error("identifier too long");
  sname[l]=0;
  return 1;
}
func trc(p:*char)
{
  comment();
  outstr(p);
  nl();
}

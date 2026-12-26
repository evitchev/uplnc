/* ed.e: the IDE's editor (IDE.md phase 1) -- a Turbo-style menu bar, one
   editor window, a message pane, F9 build with error jump, and Run.

   Keys: arrows/Home/End/PgUp/PgDn move (with Shift they select), printable
   keys and Enter/Backspace/Del edit (Tab enters two spaces; typing over a
   selection replaces it), F2 saves, F3 opens, F9 builds, Ctrl-F9 builds and
   runs, Alt-F5 shows the screen the program wrote, Alt-F7/Alt-F8 step
   through the build's errors, Ctrl-L repeats the last Find or Replace,
   Shift-Del / Ctrl-Ins / Shift-Ins / Ctrl-Del cut, copy, paste and clear,
   Alt-Backspace undoes, Ctrl-F8 sets or clears a breakpoint, F7 and F8
   trace into and step over, F4 goes to the cursor, Ctrl-F2 resets the
   program, Esc closes the pane, F10 or Alt+a menu letter opens the menus
   (Alt-F, Alt-E, Alt-S, Alt-R, Alt-C, Alt-P, Alt-D), and Alt-X quits.
   Every command is also on a menu, because terminal emulators
   keep some of those keys for themselves (MATE Terminal opens its own menu
   bar on F10; many paste on Shift-Ins).

   Undo: the buffer logs every change itself (buf.he); the editor only marks
   where one undo step ends. Each command is one step, and so is a run of
   keys of one kind -- typing (up to and including an Enter), Backspaces, or
   Dels -- so Undo takes back one typed line, or one run of deletions.

   Projects: with one set -- by "ed app.prj", which also opens its first
   unit, or by Project/Open project -- F9 builds every unit app.prj lists
   into the program app (build.e has the format).

   Run: the program gets the terminal itself and writes to the shell's
   screen -- the user screen, as Turbo's was DOS's -- and the IDE takes the
   terminal back when it ends, reporting how it ended on the status line.

   Debugging (debug.he): F7, F8 and F4 -- and Ctrl-F9 once a breakpoint is
   set -- build the program, start it under gdb and move it. The line it
   stopped at is lit (the execution line), breakpoint lines are red, and
   the Output pane shows what it writes on a terminal of its own. While it
   runs, keys go to it, Ctrl-C breaking into it; Ctrl-F2 ends the session.
   A breakpoint is a flag on its line in the buffer (buf.he), so it moves
   with the text; those of files not open are kept by path (edstash).
   With no breakpoint set, Ctrl-F9 runs the program as before, on the
   IDE's own terminal, and without gdb the debugger keys say so.

   Layout: row 0 is the menu bar, row h-1 the status bar, the message pane
   (when open) sits just above the status bar, and the rows between are the
   text viewport. The viewport origin (edtop, edleft) follows the cursor:
   edshow() is the single place that decides what is visible, so every key
   handler only has to move the cursor.

   Build: perl src/langdrv.pl -o ed ide/ed.e ide/menu.e ide/build.e ide/buf.e
          ide/tui.e ide/debug.e ide/gdb.e ide/mi.e ide/tshim.c
   or, once built, open ide/ed.prj in it and press F9. */

#include "tui.he"
#include "buf.he"
#include "debug.he"

func tuiinit();
func tuidone();
func tuiuser();
func tuiresize();
func tuirows();
func tuicols();
func tuiput(x:int,y:int,c:int,attr:int);
func tuitext(x:int,y:int,s:*char,attr:int);
func tuifill(x:int,y:int,w:int,h:int,c:int,attr:int);
func tuiflush();
func tuicurs(x:int,y:int);
func tuikey(ms:int);
func mninit();
func mnbegin(t:*char);
func mnitem(label:*char,key:*char,cmd:int);
func mnsetkey(cmd:int,key:*char);
func mnbar(open:int);
func mnfind(c:int);
func mnrun(m:int);
func dlgline(t:*char,prompt:*char,buf:*char,cap:int);
func dlgask(t:*char,text:*char,hint:*char,keys:*char);
func bdrun(file:*char);
func bdspawn(args:*char);
func bdunits(prj:*char);
func bdext(s:*char,ext:*char);
func bdprjname():*char;
func bmcount();
func bmnext(d:int);
func bmshow(i:int):*char;
func malloc(n:int);
func free(p:int);
func exit(c:int);
func realpath(n:*char,resolved:*char):*char;
func tsh_pollv(fds:*int,n:int,ms:int);
var extern stderr:*int;
var extern bfgen:int;
var extern dgstate:int;
var extern dgnew:int;
var extern dgfile:*char;
var extern dgline:int;
var extern bmtext:**char;
var extern bmfile:**char;
var extern bmline:*int;
var extern bmcol:*int;
var extern bmsel:int;
var extern bmexe:*char;
var extern bdprj:*char;
var extern bdunit:**char;

enum { CM_NONE, CM_OPEN, CM_SAVE, CM_SAVEAS, CM_EXIT, CM_CUT, CM_COPY,
  CM_PASTE, CM_CLEAR, CM_FIND, CM_AGAIN, CM_GOTO, CM_PREVERR, CM_NEXTERR,
  CM_BUILD, CM_MSGS, CM_UNDO, CM_REDO, CM_REPLACE, CM_PRJOPEN, CM_PRJCLOSE,
  CM_RUN, CM_USER, CM_ARGS, CM_TRACE, CM_STEP, CM_TOCURSOR, CM_RESET,
  CM_BREAK, CM_CLRBREAK, CM_OUTPUT };

/* the undo run an editing key belongs to (see edkindof) */
enum { EK_NONE, EK_TYPE, EK_BS, EK_DEL };

#define ED_PATH 256        /* a path typed into a dialog, with its NUL */
#define ED_FIND 128        /* the search text, with its NUL */
#define ED_ARGS 256        /* Run's program arguments, with their NUL */
#define ED_PANE 8          /* message pane height, its title row included */
#define PN_MSGS 0          /* the pane shows the build's messages */
#define PN_OUT 1           /* ... or what the debugged program wrote */

var b:sbuf;
var edcy,edcx:int;         /* cursor: buffer line, column */
var edtop,edleft:int;      /* viewport origin */
var edname:*char;
var edowned:int;           /* edname is a heap copy (not argv's) */
var edmsg:*char;           /* transient status text */
var edtitle,edtext,edstat,edblock,edpanec,edpanesel:int;
var edquit,edrc:int;       /* dirty-quit confirmation and process status */
var edsel,edsy,edsx:int;   /* a selection runs from its anchor to the cursor */
var edy0,edx0,edy1,edx1:int; /* ... ordered by edselnorm */
var edclip:*char;          /* the clipboard: text with newline bytes */
var edfind:[ED_FIND]char;
var edrepl:[ED_FIND]char;  /* Replace's new text */
var edlastrep:int;         /* Search again repeats a Replace, not a Find */
var edmbuf:[80]char;       /* a status message built at run time (edfmt) */
var edargs:[ED_ARGS]char;  /* the arguments Run passes the program */
var edpane,edptop:int;     /* message pane open, and its first shown row */
var edkind:int;            /* the undo run the last key continued, or 0 */
var edpanew:int;           /* what the pane shows: PN_MSGS or PN_OUT */
var edbrk,edexec:int;      /* a breakpoint line's colours, the execution line's */
var edgen0:int;            /* bfgen when the debugged program was built */
var edbpf:**char;          /* breakpoints of files not open: the path (heap) */
var edbpl:*int;            /* ... and the line, 1-based */
var edbpn,edbpa:int;

/* the message pane's height, 0 when it is closed or the screen too short */
func edpaneh()
{
  var h:int;
  if(!edpane)return 0;
  if((edpanew==PN_MSGS)&&!bmcount())return 0;
  h=ED_PANE;
  if(h>(tuirows()-2)/2)h=(tuirows()-2)/2;
  if(h<2)return 0;
  return h;
}

func edrows(){return tuirows()-2-edpaneh();}   /* text rows */

func edisquit(k:int){return k==K_ALT+'x';}

func edlen(){return b.llen(edcy);}

func strlen2(s:*char)
{
  var i:int;
  i=0;
  while(s[i])i++;
  return i;
}

/* a heap copy of s */
func eddup(s:*char):*char
{
  var p:*char;
  var i:int;
  p=malloc(strlen2(s)+1);
  if(!p)
  {
    fprintf(stderr,"ed: out of memory\n");
    exit(2);
  }
  for(i=0;s[i];i++)p[i]=s[i];
  p[i]=0;
  return p;
}

func edcopy(d:*char,s:*char,cap:int)
{
  var i:int;
  i=0;
  while(s[i]&&(i<cap-1))
  {
    d[i]=s[i];
    i++;
  }
  d[i]=0;
  return 0;
}

/* keep the cursor inside the buffer and the viewport around the cursor */
func edshow()
{
  var rows,cols:int;
  rows=edrows();
  cols=tuicols();
  if(edcy<0)edcy=0;
  if(edcy>=b.n)edcy=b.n-1;
  if(edcx<0)edcx=0;
  if(edcx>edlen())edcx=edlen();
  if(edcy<edtop)edtop=edcy;
  if(rows>0)if(edcy>=edtop+rows)edtop=edcy-rows+1;
  if(edtop<0)edtop=0;
  if(edcx<edleft)edleft=edcx;
  if(cols>0)if(edcx>=edleft+cols)edleft=edcx-cols+1;
  if(edleft<0)edleft=0;
  return 0;
}

func ednum(x:int,y:int,v:int,attr:int)
{
  if(v>=10)x=ednum(x,y,v/10,attr);
  tuiput(x,y,'0'+v%10,attr);
  return x+1;
}

/* order the selection into edy0,edx0 .. edy1,edx1; 0 if there is none */
func edselnorm()
{
  if(!edsel)return 0;
  if((edsy<edcy)||((edsy==edcy)&&(edsx<=edcx)))
  {
    edy0=edsy;edx0=edsx;edy1=edcy;edx1=edcx;
  }
  else
  {
    edy0=edcy;edx0=edcx;edy1=edsy;edx1=edsx;
  }
  return (edy0!=edy1)||(edx0!=edx1);
}

/* is the character at y,x (x may be the line's end: its newline) selected */
func edinsel(y:int,x:int)
{
  if((y<edy0)||(y>edy1))return 0;
  if((y==edy0)&&(x<edx0))return 0;
  if((y==edy1)&&(x>=edx1))return 0;
  return 1;
}

/* the message pane: a title rule, then the build output, selection lit */
func edpanedraw(y:int,h:int)
{
  var w,i,li,a:int;
  w=tuicols();
  tuifill(0,y,w,1,ACS_HLINE,edpanec+A_ACS);
  tuitext(2,y," Messages ",edpanec);
  h=h-1;
  if(bmsel>=0)
  {
    if(bmsel<edptop)edptop=bmsel;
    if(bmsel>=edptop+h)edptop=bmsel-h+1;
  }
  if(edptop>bmcount()-h)edptop=bmcount()-h;
  if(edptop<0)edptop=0;
  tuifill(0,y+1,w,h,' ',edpanec);
  for(i=0;i<h;i++)
  {
    li=edptop+i;
    if(li>=bmcount())break;
    a=edpanec;
    if(li==bmsel)
    {
      a=edpanesel;
      tuifill(0,y+1+i,w,1,' ',a);
    }
    tuitext(1,y+1+i,bmshow(li),a);
  }
  return 0;
}

/* the Output pane: a title rule, then the last lines the program wrote */
func edoutdraw(y:int,h:int)
{
  var w,i,n,first:int;
  w=tuicols();
  tuifill(0,y,w,1,ACS_HLINE,edpanec+A_ACS);
  tuitext(2,y," Output ",edpanec);
  h=h-1;
  tuifill(0,y+1,w,h,' ',edpanec);
  n=dgcount();
  first=n-h;
  if(first<0)first=0;
  for(i=0;(i<h)&&(first+i<n);i++)tuitext(1,y+1+i,dgcline(first+i),edpanec);
  return 0;
}

/* the whole editor into the back grid, unflushed and without the caret: the
   menus and dialogs repaint it underneath themselves */
func edpaint()
{
  var w,h,rows,i,j,x,li,len,sel,a,a0,nl:int;
  var p:*char;
  w=tuicols();
  h=tuirows();
  rows=edrows();
  x=mnbar(0-1);
  /* the file name at the right of the menu bar, if it fits */
  nl=strlen2(edname)+2;
  if(b.dirty)nl=nl+2;
  if(x+4+nl<w)
  {
    tuitext(w-nl,0,edname,edtitle);
    if(b.dirty)tuitext(w-4,0," *",edtitle);
  }
  sel=edselnorm();
  tuifill(0,1,w,rows,' ',edtext);
  for(i=0;i<rows;i++)
  {
    li=edtop+i;
    if(li>=b.n)continue;
    /* a breakpoint line is red, the execution line lit, across the screen */
    a0=edtext;
    if(b.ismk(li,BM_BREAK))a0=edbrk;
    if(b.ismk(li,BM_EXEC)&&(dgstate==DG_STOPPED))a0=edexec;
    if(a0!=edtext)tuifill(0,1+i,w,1,' ',a0);
    p=b.line(li);
    len=b.llen(li);
    x=0;
    for(j=edleft;j<=len;j++)
    {
      if(x>=w)break;
      a=a0;
      if(sel&&edinsel(li,j))a=edblock;
      if(j<len)tuiput(x,1+i,p[j],a);
      else if(a==edblock)tuiput(x,1+i,' ',a);   /* a selected newline */
      x++;
    }
  }
  if(edpaneh()&&(edpanew==PN_OUT))edoutdraw(1+rows,edpaneh());
  else if(edpaneh())edpanedraw(1+rows,edpaneh());
  /* status bar: the position, then the message or the key hints */
  tuifill(0,h-1,w,1,' ',edstat);
  tuitext(1,h-1,"L",edstat);
  x=ednum(2,h-1,edcy+1,edstat);
  tuitext(x,h-1," C",edstat);
  ednum(x+2,h-1,edcx+1,edstat);
  if(edmsg)tuitext(14,h-1,edmsg,edstat);
  else if(dgstate==DG_RUNNING)tuitext(14,h-1,
  "Running: keys go to the program  Ctrl-C Break  Ctrl-F2 Reset",edstat);
  else if(dgstate!=DG_NONE)tuitext(14,h-1,
  "F7 Trace  F8 Step  F4 To cursor  Ctrl-F9 Run  Ctrl-F2 Reset",edstat);
  else tuitext(14,h-1,
  "F2 Save  F3 Open  F9 Build  Ctrl-F9 Run  F10 Menu  Alt-X Quit",edstat);
  return 0;
}

func eddraw()
{
  var rows,ph,n,first,x:int;
  rows=edrows();
  edpaint();
  ph=edpaneh();
  /* the caret: where the program's input goes while it runs, else the
     cursor's, only when it is actually on screen */
  if((dgstate==DG_RUNNING)&&ph&&(edpanew==PN_OUT))
  {
    n=dgcount();
    first=n-(ph-1);
    if(first<0)first=0;
    x=1+strlen2(dgcline(n-1));
    if(x>=tuicols())x=tuicols()-1;
    tuicurs(x,2+rows+n-1-first);
  }
  else if((edcy>=edtop)&&(edcy<edtop+rows))tuicurs(edcx-edleft,1+edcy-edtop);
  else tuicurs(0-1,0);
  tuiflush();
  return 0;
}

/* a cursor-motion key moves the cursor and returns 1; anything else 0 */
func edmove(k:int)
{
  var rows:int;
  rows=edrows();
  if(k==K_LEFT)
  {
    if(edcx>0)edcx=edcx-1;
    else if(edcy>0){edcy=edcy-1;edcx=edlen();}
  }
  else if(k==K_RIGHT)
  {
    if(edcx<edlen())edcx=edcx+1;
    else if(edcy<b.n-1){edcy=edcy+1;edcx=0;}
  }
  else if(k==K_UP)edcy=edcy-1;
  else if(k==K_DOWN)edcy=edcy+1;
  else if(k==K_HOME)edcx=0;
  else if(k==K_END)edcx=edlen();
  else if(k==K_PGUP){edcy=edcy-rows;edtop=edtop-rows;}
  else if(k==K_PGDN){edcy=edcy+rows;edtop=edtop+rows;}
  else return 0;
  /* clamp now: a selection anchored after this must not sit off the text */
  if(edcy<0)edcy=0;
  if(edcy>=b.n)edcy=b.n-1;
  if(edcx>edlen())edcx=edlen();
  return 1;
}

/* the undo run a key belongs to: typing (Enter and Tab included),
   Backspace, Del, or EK_NONE for a key that does not edit */
func edkindof(k:int)
{
  if((k==K_ENTER)||(k==K_TAB)||((k>=32)&&(k<127)))return EK_TYPE;
  if(k==K_BS)return EK_BS;
  if(k==K_DEL)return EK_DEL;
  return EK_NONE;
}

/* delete the selected text, leaving the cursor where it started */
func eddelsel()
{
  var i,n:int;
  if(!edselnorm())
  {
    edsel=0;
    return 0;
  }
  if(edy0==edy1)
  {
    for(i=edx0;i<edx1;i++)b.delch(edy0,edx0);
  }
  else
  {
    n=b.llen(edy0)-edx0;
    for(i=0;i<n;i++)b.delch(edy0,edx0);
    for(i=edy0+1;i<edy1;i++)b.delline(edy0+1);
    for(i=0;i<edx1;i++)b.delch(edy0+1,0);
    b.join(edy0);
  }
  edcy=edy0;
  edcx=edx0;
  edsel=0;
  return 1;
}

/* copy the selection to the clipboard; 0 if nothing is selected */
func edcopysel()
{
  var y,x,n,from,to:int;
  var p:*char;
  if(!edselnorm())return 0;
  n=0;
  for(y=edy0;y<=edy1;y++)
  {
    from=0;
    to=b.llen(y);
    if(y==edy0)from=edx0;
    if(y==edy1)to=edx1;
    n=n+to-from;
    if(y<edy1)n++;
  }
  if(edclip)free(edclip);
  edclip=malloc(n+1);
  if(!edclip)
  {
    fprintf(stderr,"ed: out of memory\n");
    exit(2);
  }
  n=0;
  for(y=edy0;y<=edy1;y++)
  {
    p=b.line(y);
    from=0;
    to=b.llen(y);
    if(y==edy0)from=edx0;
    if(y==edy1)to=edx1;
    for(x=from;x<to;x++)edclip[n++]=p[x];
    if(y<edy1)edclip[n++]=10;
  }
  edclip[n]=0;
  return 1;
}

/* insert text at the cursor, which ends up after it */
func edinsert(s:*char)
{
  while(*s)
  {
    if(*s==10)
    {
      b.split(edcy,edcx);
      edcy=edcy+1;
      edcx=0;
    }
    else
    {
      b.insch(edcy,edcx,*s);
      edcx=edcx+1;
    }
    s++;
  }
  return 0;
}

/* search forward from the cursor for edfind; a match is selected with the
   cursor at its end, so searching again finds the next one */
func edsearch()
{
  var y,x,i,n,len:int;
  var p:*char;
  n=strlen2(edfind);
  if(!n)return 0;
  for(y=edcy;y<b.n;y++)
  {
    p=b.line(y);
    len=b.llen(y);
    x=0;
    if(y==edcy)x=edcx;
    while(x+n<=len)
    {
      for(i=0;i<n;i++)if(p[x+i]!=edfind[i])break;
      if(i==n)
      {
        edsel=1;
        edsy=y;
        edsx=x;
        edcy=y;
        edcx=x+n;
        return 1;
      }
      x++;
    }
  }
  edmsg="Search string not found";
  return 0;
}

/* the status message pre, the decimal n, post -- built in edmbuf */
func edfmt(pre:*char,n:int,post:*char):*char
{
  var [24]char:d;
  var i,j:int;
  j=0;
  while(*pre&&(j<40))edmbuf[j++]=*pre++;
  if(n<0)
  {
    edmbuf[j++]='-';
    n=0-n;
  }
  i=0;
  d[i++]='0'+n%10;
  n=n/10;
  while(n>0)
  {
    d[i++]='0'+n%10;
    n=n/10;
  }
  while(i>0)
  {
    i--;
    edmbuf[j++]=d[i];
  }
  while(*post&&(j<79))edmbuf[j++]=*post++;
  edmbuf[j]=0;
  return edmbuf;
}

/* Wait for one of keys (lower-case letters) or Esc, with the editor drawn
   and edmsg asking the question on the status line, so whatever it is
   about stays in view: the key, K_ESC, or -1 at end of input. */
func edprompt(keys:*char)
{
  var k,i:int;
  while(1)
  {
    edshow();
    eddraw();
    k=tuikey(0-1);
    if(k==K_NONE)continue;
    if(k==K_EOF)return 0-1;
    if(k==K_RESIZE)
    {
      tuiresize();
      continue;
    }
    if(k==K_ESC)return K_ESC;
    if((k>='A')&&(k<='Z'))k=k+32;
    for(i=0;keys[i];i++)
    if(keys[i]==k)return k;
  }
}

/* Replace edfind with edrepl from the cursor on. Each match is selected and
   Y replaces it, N skips it, A replaces it and every later one without
   asking, Esc stops; returns 1 if input ended (the editor exits). One undo
   step takes back the whole command. */
func edreploop()
{
  var k,all,cnt,found:int;
  if(!edfind[0])return 0;
  edlastrep=1;
  b.mark(edcy,edcx);
  all=0;
  cnt=0;
  found=0;
  while(edsearch())
  {
    found=1;
    if(!all)
    {
      edmsg="Replace this occurrence?  Y Yes  N No  A All  Esc Stop";
      k=edprompt("yna");
      if(k<0)return edeof();
      if(k==K_ESC)break;
      if(k=='n')continue;
      if(k=='a')all=1;
    }
    eddelsel();
    edinsert(edrepl);
    cnt++;
  }
  edsel=0;
  if(!found)return 0;            /* edsearch said it was not found */
  if(cnt==1)edmsg="1 occurrence replaced";
  else edmsg=edfmt("",cnt," occurrences replaced");
  return 0;
}

func edeq(a:*char,c:*char)
{
  while(*a&&(*a==*c))
  {
    a++;
    c++;
  }
  return *a==*c;
}

/* do two paths name the same file (both resolved when they exist) */
func edsame(a:*char,c:*char)
{
  var ra,rc:*char;
  var r:int;
  ra=realpath(a,0);
  rc=realpath(c,0);
  if(ra&&rc)r=edeq(ra,rc);
  else r=edeq(a,c);
  if(ra)free(ra);
  if(rc)free(rc);
  return r;
}

/* End of input: no more keys can come, so keep the edits with the same
   atomic save F2 uses; a failure is reported after the terminal is back. */
func edeof()
{
  if(b.dirty&&!b.save(edname))edrc=1;
  return 1;
}

/* Before the buffer is replaced: 1 to go ahead, 0 to stay, -1 at end of
   input. A modified buffer asks first; Y saves, N discards. */
func edleave()
{
  var k:int;
  if(!b.dirty)return 1;
  k=dlgask("Open","The file has unsaved changes. Save it first?",
  "Y Yes  N No  Esc Cancel","yn");
  if(k<0)return 0-1;
  if(k=='n')return 1;
  if(k!='y')return 0;
  if(b.save(edname))return 1;
  edmsg="SAVE FAILED";
  return 0;
}

/* make nm the edited file. A missing path starts a new document; a path
   that exists but cannot be read is an error and the buffer stays. */
func edload(nm:*char)
{
  edstash();
  if(!b.load(nm))
  {
    if(bfexists(nm))
    {
      dlgask("Error","Cannot load that file.","Press any key","");
      return 0;
    }
    b.done();
    b.init();
  }
  if(edowned)free(edname);
  edname=eddup(nm);
  edowned=1;
  edcy=0;edcx=0;edtop=0;edleft=0;edsel=0;
  edunstash();
  if((dgstate==DG_STOPPED)&&dgfile&&edsame(dgfile,edname))
  b.setmk(dgline-1,BM_EXEC,1);
  return 1;
}

/* the execution line is y (-1: none) */
func edexecat(y:int)
{
  var i:int;
  for(i=0;i<b.n;i++)b.setmk(i,BM_EXEC,i==y);
  return 0;
}

/* a path as gdb and the breakpoint list name it (heap): resolved when the
   file exists */
func edabs(nm:*char):*char
{
  var p:*char;
  p=realpath(nm,0);
  if(p)return p;
  return eddup(nm);
}

func edbpadd(f:*char,ln:int)
{
  if(edbpn>=edbpa)
  {
    edbpa=edbpa*2;
    if(edbpa<16)edbpa=16;
    edbpf=realloc(edbpf,edbpa*sizeof(*char));
    edbpl=realloc(edbpl,edbpa*sizeof(int));
    if((!edbpf)||(!edbpl))
    {
      fprintf(stderr,"ed: out of memory\n");
      exit(2);
    }
  }
  edbpf[edbpn]=eddup(f);
  edbpl[edbpn]=ln;
  edbpn++;
  return 0;
}

/* the open file's breakpoints into the list, replacing what it had there,
   before another file takes its place */
func edstash()
{
  var f:*char;
  var i,j,y:int;
  f=edabs(edname);
  j=0;
  for(i=0;i<edbpn;i++)
  {
    if(edeq(edbpf[i],f))free(edbpf[i]);
    else
    {
      edbpf[j]=edbpf[i];
      edbpl[j]=edbpl[i];
      j++;
    }
  }
  edbpn=j;
  for(y=0;y<b.n;y++)if(b.ismk(y,BM_BREAK))edbpadd(f,y+1);
  free(f);
  return 0;
}

/* the list's breakpoints for the file just opened onto its lines; the
   buffer's flags are what counts for the open file from now on */
func edunstash()
{
  var f:*char;
  var i:int;
  f=edabs(edname);
  for(i=0;i<edbpn;i++)if(edeq(edbpf[i],f))b.setmk(edbpl[i]-1,BM_BREAK,1);
  free(f);
  return 0;
}

/* is any breakpoint set, in this file or another */
func edanybp()
{
  var f:*char;
  var i,y,r:int;
  for(y=0;y<b.n;y++)if(b.ismk(y,BM_BREAK))return 1;
  f=edabs(edname);
  r=0;
  for(i=0;i<edbpn;i++)if(!edeq(edbpf[i],f))r=1;
  free(f);
  return r;
}

/* Ctrl-F8: set or clear the breakpoint on the cursor's line -- in gdb too
   while a session is up, which may refuse a line (it says why) */
func edbreak()
{
  var f:*char;
  var on:int;
  on=!b.ismk(edcy,BM_BREAK);
  b.setmk(edcy,BM_BREAK,on);
  if(dgstate==DG_NONE)return 0;
  f=edabs(edname);
  if(!on)dgunbreak(f,edcy+1);
  else if(dgbreak(f,edcy+1)<0)
  {
    b.setmk(edcy,BM_BREAK,0);
    edmsg=dgreason();
  }
  free(f);
  return 0;
}

func edclrbreak()
{
  var y,i:int;
  for(y=0;y<b.n;y++)b.setmk(y,BM_BREAK,0);
  for(i=0;i<edbpn;i++)free(edbpf[i]);
  edbpn=0;
  if(dgstate!=DG_NONE)dgclear();
  return 0;
}

/* a new session: every breakpoint into gdb, the open file's first; a line
   gdb refuses loses its flag, and the status line says why */
func edsetbps()
{
  var f:*char;
  var i,y:int;
  f=edabs(edname);
  for(y=0;y<b.n;y++)
  if(b.ismk(y,BM_BREAK)&&(dgbreak(f,y+1)<0))
  {
    b.setmk(y,BM_BREAK,0);
    edmsg=dgreason();
  }
  for(i=0;i<edbpn;i++)if(!edeq(edbpf[i],f))dgbreak(edbpf[i],edbpl[i]);
  free(f);
  return 0;
}

/* make p the project (0 for none); Project/Open project shows its name */
func edproject(p:*char)
{
  if(bdprj)free(bdprj);
  bdprj=0;
  if(p)bdprj=eddup(p);
  mnsetkey(CM_PRJOPEN,bdprjname());
  return 0;
}

/* go to message i's location, opening its file when it is another one */
func edjump(i:int)
{
  var r:int;
  if(i<0)
  {
    edmsg="No more messages";
    return 0;
  }
  edpane=1;
  edpanew=PN_MSGS;
  if(!edsame(bmfile[i],edname))
  {
    r=edleave();
    if(r<0)return edeof();
    if(!r)return 0;
    if(!edload(bmfile[i]))return 0;
  }
  edsel=0;
  edcy=bmline[i]-1;
  edcx=0;
  /* langc's caret column, if the line it echoed is still the line here */
  if((bmcol[i]>=0)&&edeq(bmtext[i+1],b.line(edcy)))edcx=bmcol[i];
  edmsg=bmshow(i);
  return 0;
}

/* Run the program the last build made: the terminal goes to it, comes
   back when it ends, and the status line says how it ended. */
func edrun()
{
  var st:int;
  tuidone();
  st=bdspawn(edargs);
  tuiinit();
  if(st<0)edmsg="Cannot start the program";
  else if(st>=256)edmsg=edfmt("Terminated by signal ",st-256,"");
  else edmsg=edfmt("Exit code ",st,"");
  return 0;
}

/* Save and build, landing on the first error: 1 if the build made the
   program, 0 if it did not, -1 if input ended on the way. A debug session
   ends first: its program is about to be replaced. */
func edmake()
{
  var rc:int;
  edsel=0;
  if(dgstate!=DG_NONE)dgend();
  if(b.dirty&&!b.save(edname))
  {
    edmsg="SAVE FAILED";
    return 0;
  }
  edmsg="Building...";
  eddraw();
  rc=bdrun(edname);
  edpane=1;
  edpanew=PN_MSGS;
  edptop=0;
  if(rc==0)
  {
    edmsg="Build OK";
    return 1;
  }
  edmsg="Build failed";
  if((bmnext(1)>=0)&&edjump(bmsel))return 0-1;
  return 0;
}

/* F9: build; Ctrl-F9 (run=1) then runs the program a clean build made */
func edbuild(run:int)
{
  var r:int;
  r=edmake();
  if(r<0)return 1;
  if(r&&run)edrun();
  return 0;
}

/* F7, F8 and F4 -- and Ctrl-F9 with a session up or a breakpoint set:
   move the program under the debugger (how: DG_*), starting a session
   first if there is none -- build, start gdb, give it every breakpoint.
   If the source changed since the build, ask first. With no gdb, Ctrl-F9
   runs the program as it would have without breakpoints. Returns 1 when
   the editor should exit. */
func eddebug(how:int)
{
  var r,k:int;
  var f:*char;
  if(dgstate==DG_RUNNING)return 0;
  if((dgstate!=DG_NONE)&&(bfgen!=edgen0))
  {
    edmsg="Source modified, rebuild?  Y Yes  N No  Esc Cancel";
    k=edprompt("yn");
    if(k<0)return edeof();
    edmsg=0;
    if(k==K_ESC)return 0;
    if(k=='y')dgend();
    else edgen0=bfgen;    /* go on as built; ask again after another edit */
  }
  if(dgstate==DG_NONE)
  {
    r=edmake();
    if(r<0)return 1;
    if(!r)return 0;
    if(dgbegin(bmexe,edargs)<0)
    {
      if(how==DG_CONT)return edrun();
      edmsg=dgreason();
      return 0;
    }
    edgen0=bfgen;
    edmsg=0;
    edsetbps();
    edpane=1;
    edpanew=PN_OUT;
  }
  f=0;
  if(how==DG_TO)f=edabs(edname);
  if(dgrun(how,f,edcy+1)<0)edmsg=dgreason();
  if(f)free(f);
  return 0;
}

/* path p as the IDE's working directory sees it: relative when it is
   inside it (gdb names files by their full paths), else as it is */
func edrel(p:*char):*char
{
  var d:*char;
  var i:int;
  d=realpath(".",0);
  if(!d)return p;
  for(i=0;d[i]&&(d[i]==p[i]);i++);
  if((i>1)&&!d[i]&&(p[i]=='/'))p=p+i+1;
  free(d);
  return p;
}

/* show where the debugged program stopped -- opening its file when that
   is another one -- or how the session ended; 1 when input ended */
func edstopped()
{
  var r:int;
  dgnew=0;
  edexecat(0-1);
  edmsg=dgreason();
  if(!edmsg[0])edmsg=0;
  if((dgstate!=DG_STOPPED)||!dgfile)return 0;
  if(!edsame(dgfile,edname))
  {
    r=edleave();
    if(r<0)return edeof();
    if(!r)return 0;
    if(!edload(edrel(dgfile)))return 0;
  }
  edsel=0;
  edcy=dgline-1;
  edcx=0;
  edexecat(edcy);
  return 0;
}

/* a key while the debugged program runs: Ctrl-F2 resets it, Alt-X ends
   the session and quits, and a key that is a byte goes to the program
   (Backspace as DEL, as a terminal sends it) */
func edtoprog(k:int)
{
  var [2]char:c;
  if(k==K_CTRL+K_F2)return edcmd(CM_RESET);
  if(edisquit(k))
  {
    dgend();
    return edquitreq();
  }
  if(k==K_BS)k=127;
  if((k<=0)||(k>=256))return 0;
  c[0]=k;
  dgtype(c,1);
  return 0;
}

/* The next key. While a debug session is up, what gdb and the program
   send is read meanwhile, and K_NONE returned when the screen should
   change. */
func edwait()
{
  var [3]int:fds;
  var m:int;
  while(1)
  {
    if(dgstate==DG_NONE)return tuikey(0-1);
    if(dgpump()||dgnew||(dgstate==DG_NONE))return K_NONE;
    fds[0]=0;
    dgfds(&fds[1]);
    m=tsh_pollv(fds,3,0-1);
    if(m<0)return K_EOF;
    if((m&1)||!m)return tuikey(0);
  }
}

/* run one command; returns 1 when the editor should exit */
func edcmd(c:int)
{
  var [ED_PATH]char:path;
  var r,n,i:int;
  edkind=EK_NONE;           /* a command is an undo step of its own */
  if(c<0)return edeof();
  if(c==CM_EXIT)return edquitreq();
  if(c==CM_SAVE)
  {
    if(b.save(edname))edmsg="saved";
    else edmsg="SAVE FAILED";
  }
  else if(c==CM_SAVEAS)
  {
    edcopy(path,edname,ED_PATH);
    r=dlgline("Save As","Save the file as",path,ED_PATH);
    if(r<0)return edeof();
    if(r&&path[0])
    {
      if(b.save(path))
      {
        if(edowned)free(edname);
        edname=eddup(path);
        edowned=1;
        edmsg="saved";
      }
      else edmsg="SAVE FAILED";
    }
  }
  else if(c==CM_OPEN)
  {
    r=edleave();
    if(r<0)return edeof();
    if(!r)return 0;
    path[0]=0;
    r=dlgline("Open","File to open",path,ED_PATH);
    if(r<0)return edeof();
    if(r&&path[0])edload(path);
  }
  else if(c==CM_CUT)
  {
    if(edcopysel())
    {
      b.mark(edcy,edcx);
      eddelsel();
    }
  }
  else if(c==CM_COPY)edcopysel();
  else if(c==CM_PASTE)
  {
    if(edclip)
    {
      b.mark(edcy,edcx);
      eddelsel();
      edinsert(edclip);
    }
  }
  else if(c==CM_CLEAR)
  {
    b.mark(edcy,edcx);
    eddelsel();
  }
  else if((c==CM_UNDO)||(c==CM_REDO))
  {
    if(c==CM_UNDO)r=b.undo();
    else r=b.redo();
    if(r)
    {
      edsel=0;
      edcy=b.uy;
      edcx=b.ux;
    }
    else if(c==CM_UNDO)edmsg="Nothing to undo";
    else edmsg="Nothing to redo";
  }
  else if((c==CM_FIND)||((c==CM_AGAIN)&&!edfind[0]))
  {
    r=dlgline("Find","Text to find",edfind,ED_FIND);
    if(r<0)return edeof();
    if(r)
    {
      edlastrep=0;
      edsearch();
    }
  }
  else if(c==CM_REPLACE)
  {
    r=dlgline("Replace","Text to find",edfind,ED_FIND);
    if(r<0)return edeof();
    if(!r)return 0;
    r=dlgline("Replace","New text",edrepl,ED_FIND);
    if(r<0)return edeof();
    if(r)return edreploop();
  }
  else if((c==CM_AGAIN)&&edlastrep)return edreploop();
  else if(c==CM_AGAIN)edsearch();
  else if(c==CM_GOTO)
  {
    path[0]=0;
    r=dlgline("Go to Line","Line number",path,ED_PATH);
    if(r<0)return edeof();
    if(r)
    {
      n=0;
      for(i=0;(path[i]>='0')&&(path[i]<='9');i++)n=n*10+path[i]-'0';
      if(n<1)n=1;
      edsel=0;
      edcy=n-1;
      edcx=0;
    }
  }
  else if(c==CM_PRJOPEN)
  {
    /* offer the project file being edited, else the current project */
    path[0]=0;
    if(bdext(edname,".prj"))edcopy(path,edname,ED_PATH);
    else if(bdprj)edcopy(path,bdprj,ED_PATH);
    r=dlgline("Open Project","Project file",path,ED_PATH);
    if(r<0)return edeof();
    if(r&&path[0])
    {
      if(bdunits(path)>=0)
      {
        edproject(path);
        edmsg="Project opened: F9 builds it";
      }
      else
      {
        r=dlgask("Error","Cannot read that project file.","Press any key","");
        if(r<0)return edeof();
      }
    }
  }
  else if(c==CM_PRJCLOSE)
  {
    edproject(0);
    edmsg="Project closed";
  }
  else if(c==CM_BUILD)return edbuild(0);
  else if(c==CM_RUN)
  {
    if((dgstate!=DG_NONE)||edanybp())return eddebug(DG_CONT);
    return edbuild(1);
  }
  else if(c==CM_TRACE)return eddebug(DG_STEP);
  else if(c==CM_STEP)return eddebug(DG_NEXT);
  else if(c==CM_TOCURSOR)return eddebug(DG_TO);
  else if(c==CM_RESET)
  {
    if(dgstate!=DG_NONE)
    {
      dgend();
      edexecat(0-1);
      edmsg="Program reset";
    }
  }
  else if(c==CM_BREAK)edbreak();
  else if(c==CM_CLRBREAK)edclrbreak();
  else if(c==CM_OUTPUT)
  {
    edpane=1;
    edpanew=PN_OUT;
  }
  else if(c==CM_USER)
  {
    if(tuiuser()==K_EOF)return edeof();
  }
  else if(c==CM_ARGS)
  {
    r=dlgline("Arguments","Program arguments",edargs,ED_ARGS);
    if(r<0)return edeof();
  }
  else if(c==CM_NEXTERR)return edjump(bmnext(1));
  else if(c==CM_PREVERR)return edjump(bmnext(0-1));
  else if(c==CM_MSGS)
  {
    if(edpane&&(edpanew==PN_MSGS))edpane=0;
    else
    {
      edpane=1;
      edpanew=PN_MSGS;
    }
  }
  return 0;
}

/* Alt-X or File/Exit: quit at once if the buffer is clean, else ask on the
   status bar (F2 saves, Alt-X again discards, Esc cancels) */
func edquitreq()
{
  if(!b.dirty)return 1;
  edquit=1;
  edmsg="F2 Save  Alt-X Discard  Esc Cancel";
  return 0;
}

/* one key; returns 1 when the editor should exit */
func edkey(k:int)
{
  var m,base,kind:int;
  if(k==K_RESIZE){tuiresize();return 0;}
  if(k==K_EOF)return edeof();
  if(edquit)
  {
    if(edisquit(k))return 1;
    if(k==K_ESC){edquit=0;edmsg=0;return 0;}
    if(k==K_F2)
    {
      if(b.save(edname)){edquit=0;edmsg="saved";}
      else edmsg="SAVE FAILED  Alt-X Discard  Esc Cancel";
    }
    return 0;
  }
  if(dgstate==DG_RUNNING)return edtoprog(k);
  edmsg=0;
  kind=edkindof(k);
  if(!kind)edkind=EK_NONE;  /* any other key ends a run of typing */
  if(edisquit(k))return edquitreq();
  if(k==K_F10)return edcmd(mnrun(0));
  if(k==K_ALT+K_BS)return edcmd(CM_UNDO);
  if((k>K_ALT)&&(k<K_ALT+256))
  {
    m=mnfind(k-K_ALT);
    if(m>=0)return edcmd(mnrun(m));
    return 0;
  }
  if(k==K_F2)return edcmd(CM_SAVE);
  if(k==K_F3)return edcmd(CM_OPEN);
  if(k==K_F9)return edcmd(CM_BUILD);
  if(k==K_CTRL+K_F9)return edcmd(CM_RUN);
  if(k==K_F7)return edcmd(CM_TRACE);
  if(k==K_F8)return edcmd(CM_STEP);
  if(k==K_F4)return edcmd(CM_TOCURSOR);
  if(k==K_CTRL+K_F2)return edcmd(CM_RESET);
  if(k==K_CTRL+K_F8)return edcmd(CM_BREAK);
  if(k==K_ALT+K_F5)return edcmd(CM_USER);
  if(k==K_ALT+K_F8)return edcmd(CM_NEXTERR);
  if(k==K_ALT+K_F7)return edcmd(CM_PREVERR);
  if(k==12)return edcmd(CM_AGAIN);            /* Ctrl-L */
  if(k==K_SHIFT+K_DEL)return edcmd(CM_CUT);
  if(k==K_CTRL+K_INS)return edcmd(CM_COPY);
  if(k==K_SHIFT+K_INS)return edcmd(CM_PASTE);
  if(k==K_CTRL+K_DEL)return edcmd(CM_CLEAR);
  if(k==K_ESC)
  {
    if(edsel)edsel=0;
    else edpane=0;
    return 0;
  }
  /* Shift+motion extends the selection from where it started */
  base=k-K_SHIFT;
  if((base>=K_UP)&&(base<=K_PGDN))
  {
    if(!edsel)
    {
      edsel=1;
      edsy=edcy;
      edsx=edcx;
    }
    edmove(base);
    return 0;
  }
  if(edmove(k))
  {
    edsel=0;
    return 0;
  }
  if(!kind)return 0;
  /* an editing key starts a new undo step unless it continues a run of its
     own kind; replacing a selection always starts one */
  if((kind!=edkind)||edselnorm())b.mark(edcy,edcx);
  edkind=kind;
  if(k==K_ENTER)edkind=EK_NONE;   /* each typed line undoes on its own */
  if((k==K_BS)||(k==K_DEL))
  {
    if(edsel&&eddelsel())return 0;
    edsel=0;
  }
  if(k==K_BS)
  {
    if(edcx>0)
    {
      b.delch(edcy,edcx-1);
      edcx=edcx-1;
    }
    else if(edcy>0)
    {
      edcx=b.llen(edcy-1);
      b.join(edcy-1);
      edcy=edcy-1;
    }
    return 0;
  }
  if(k==K_DEL)
  {
    if(edcx<edlen())b.delch(edcy,edcx);
    else if(edcy<b.n-1)b.join(edcy);
    return 0;
  }
  if((k==K_ENTER)||(k==K_TAB)||((k>=32)&&(k<127)))eddelsel();
  if(k==K_ENTER)
  {
    b.split(edcy,edcx);
    edcy=edcy+1;
    edcx=0;
    return 0;
  }
  if(k==K_TAB)
  {
    /* a tab enters two spaces: the compositor draws only printable bytes,
       and two spaces is the canonical indent uplncfmt produces */
    b.insch(edcy,edcx,' ');edcx=edcx+1;
    b.insch(edcy,edcx,' ');edcx=edcx+1;
    return 0;
  }
  if((k>=32)&&(k<127))
  {
    b.insch(edcy,edcx,k);
    edcx=edcx+1;
    return 0;
  }
  return 0;
}

func edmenus()
{
  mninit();
  mnbegin("~F~ile");
  mnitem("~O~pen...","F3",CM_OPEN);
  mnitem("~S~ave","F2",CM_SAVE);
  mnitem("Save ~a~s...","",CM_SAVEAS);
  mnitem(0,"",0);
  mnitem("E~x~it","Alt-X",CM_EXIT);
  mnbegin("~E~dit");
  mnitem("~U~ndo","Alt-BkSp",CM_UNDO);
  mnitem("~R~edo","",CM_REDO);
  mnitem(0,"",0);
  mnitem("Cu~t~","Shift-Del",CM_CUT);
  mnitem("~C~opy","Ctrl-Ins",CM_COPY);
  mnitem("~P~aste","Shift-Ins",CM_PASTE);
  mnitem("C~l~ear","Ctrl-Del",CM_CLEAR);
  mnbegin("~S~earch");
  mnitem("~F~ind...","",CM_FIND);
  mnitem("~R~eplace...","",CM_REPLACE);
  mnitem("~S~earch again","Ctrl-L",CM_AGAIN);
  mnitem("~G~o to line...","",CM_GOTO);
  mnitem(0,"",0);
  mnitem("~P~revious error","Alt-F7",CM_PREVERR);
  mnitem("~N~ext error","Alt-F8",CM_NEXTERR);
  mnbegin("~R~un");
  mnitem("~R~un","Ctrl-F9",CM_RUN);
  mnitem("~P~rogram reset","Ctrl-F2",CM_RESET);
  mnitem("~G~o to cursor","F4",CM_TOCURSOR);
  mnitem("~T~race into","F7",CM_TRACE);
  mnitem("~S~tep over","F8",CM_STEP);
  mnitem(0,"",0);
  mnitem("~U~ser screen","Alt-F5",CM_USER);
  mnitem("~A~rguments...","",CM_ARGS);
  mnbegin("~C~ompile");
  mnitem("~B~uild","F9",CM_BUILD);
  mnitem("~M~essages","",CM_MSGS);
  mnbegin("~P~roject");
  mnitem("~O~pen project...","",CM_PRJOPEN);
  mnitem("~C~lose project","",CM_PRJCLOSE);
  mnbegin("~D~ebug");
  mnitem("~T~oggle breakpoint","Ctrl-F8",CM_BREAK);
  mnitem("~C~lear all breakpoints","",CM_CLRBREAK);
  mnitem(0,"",0);
  mnitem("~O~utput","",CM_OUTPUT);
  return 0;
}

func main(argc:int,argv:**char)
{
  var k:int;
  if(argc<2)
  {
    fprintf(stderr,"usage: ed <file>\n       ed <project>.prj\n");
    return 2;
  }
  edname=argv[1];
  edowned=0;
  edmenus();
  /* a project file opens its first unit with the project set; one that
     names no units yet opens itself, to be filled in */
  if(bdext(edname,".prj"))
  {
    edproject(edname);
    if(bdunits(edname)>0)
    {
      edname=eddup(bdunit[0]);
      edowned=1;
    }
  }
  edtitle=C_BLACK+C_WHITE*16;
  edtext=C_BWHITE+C_BLUE*16;
  edstat=C_BLACK+C_WHITE*16;
  edblock=C_BLUE+C_WHITE*16;
  edpanec=C_BLACK+C_CYAN*16;
  edpanesel=C_BWHITE+C_GREEN*16;
  edbrk=C_BWHITE+C_RED*16;
  edexec=C_BWHITE+C_CYAN*16;
  b.init();
  /* A missing path starts a new document. Any path that exists but cannot be
     read is an error, never an empty document that could later overwrite it. */
  if(!b.load(edname)&&bfexists(edname))
  {
    fprintf(stderr,"ed: cannot load %s\n",edname);
    b.done();
    return 2;
  }
  edcy=0;edcx=0;edtop=0;edleft=0;edmsg=0;edquit=0;edrc=0;
  edsel=0;edclip=0;edfind[0]=0;edpane=0;edptop=0;edkind=EK_NONE;
  edrepl[0]=0;edlastrep=0;edargs[0]=0;
  edpanew=PN_MSGS;edgen0=0;edbpf=0;edbpl=0;edbpn=0;edbpa=0;
  bmsel=0-1;
  if(tuiinit())return 2;
  edshow();
  eddraw();
  while(1)
  {
    k=edwait();
    if((k!=K_NONE)&&edkey(k))break;
    if(dgnew&&edstopped())break;
    edshow();
    eddraw();
  }
  dgend();
  tuidone();
  if(edrc)fprintf(stderr,"ed: cannot save changes to %s\n",edname);
  b.done();
  if(edclip)free(edclip);
  if(edowned)free(edname);
  edproject(0);
  for(k=0;k<edbpn;k++)free(edbpf[k]);
  if(edbpf)free(edbpf);
  if(edbpl)free(edbpl);
  return edrc;
}

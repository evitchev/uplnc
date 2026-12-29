/* debug.e: the IDE's debugger session. See debug.he for the shape.

   Starting: dgbegin starts gdb -- $UPLNC_GDB, else gdb on the PATH -- for
   the program, and gives it the program's arguments split as Run splits
   them (at blanks; a "double-quoted" stretch is one argument), each one
   quoted for the shell gdb starts the program with, so the program sees
   exactly the arguments Run would give it.

   Moving: dgrun sends one command and waits for gdb's ^running; the stop
   comes later, as *stopped, which dgpump handles. The first move starts
   the program: F7 and F8 with a temporary breakpoint on main, F4 with one
   on the cursor's line, and Ctrl-F9 plainly.

   Stops: a step that ends where there is no source here -- off the end of
   main into the C library, or into a library function that has line
   numbers but no source on this machine -- is finished out of that
   function (-exec-finish) instead of shown, as Turbo's F7 and F8 never
   stopped outside the program's own source. Any other stop without
   source (Ctrl-C during a read, a signal in the library) is shown at the
   innermost frame that has source, and says where it really is.

   The console: the program's terminal is a pty in cooked mode, so it
   echoes what is typed and ends each line with CR LF. dgconsole keeps the
   text: a CR is dropped, a backspace takes back one character, a tab goes
   to the next multiple of 8, escape sequences are skipped, and a line
   longer than DG_CONW wraps. The oldest lines go once there are
   DG_CONMAX. */

#include "gdb.he"
#include "debug.he"

func malloc(n:int);
func realloc(p:int,n:int);
func free(p:int);
func exit(c:int);
func getenv(n:*char):*char;
func bfexists(nm:*char);
func gdeq(a:*char,b:*char);
func gdlen(s:*char);
func gdcat(a:*char,s:*char):*char;
var extern stderr:*int;

#define DG_CONW 256      /* a console line wraps at this many bytes */
#define DG_CONMAX 500    /* console lines kept */
#define DG_BPS 16        /* initial breakpoint slots, doubled as needed */
#define DG_AUTO 20       /* finishes out of sourceless code after one step */

var dgs:sgdb;
var dgstate:int;
var dgfile:*char;        /* where the program stopped (heap), or 0 */
var dgline:int;          /* ... and the line there, 1-based */
var dgwhy:[DG_WHY]char;  /* why it stopped, or how it ended */
var dgnew:int;           /* a stop or an end the editor has not shown */
var dgstep:int;          /* the program is running a step (F7, F8) */
var dgauto:int;          /* finishes since that step began */
var dgbf:**char;         /* the breakpoints gdb holds: file (heap), */
var dgbl:*int;           /* line, */
var dgbn:*int;           /* and gdb's number */
var dgbc,dgba:int;
var dgcl:**char;         /* finished console lines (heap), oldest first */
var dgcn:int;
var dgcur:[DG_CONW+1]char; /* the console line being written */
var dgcw:int;            /* its length */
var dgesc:int;           /* 1 after an ESC, 2 inside ESC [ ... */

func dgoom()
{
  fprintf(stderr,"ide: out of memory\n");
  exit(2);
}

func dgdup(s:*char):*char
{
  var p:*char;
  var i,n:int;
  n=gdlen(s);
  p=malloc(n+1);
  if(!p)dgoom();
  for(i=0;i<=n;i++)p[i]=s[i];
  return p;
}

/* append s to d at k, NUL-terminated: the new length */
func dgput(d:*char,k:int,s:*char)
{
  while(*s)d[k++]=*s++;
  d[k]=0;
  return k;
}

/* the decimal n into d at k: the new length */
func dgputn(d:*char,k:int,n:int)
{
  var [24]char:t;
  var i:int;
  if(n<0)
  {
    d[k++]='-';
    n=0-n;
  }
  i=0;
  t[i++]='0'+n%10;
  n=n/10;
  while(n>0)
  {
    t[i++]='0'+n%10;
    n=n/10;
  }
  while(i>0)d[k++]=t[--i];
  d[k]=0;
  return k;
}

/* dgwhy = a, then b if there is one, cut to fit */
func dgsay(a:*char,b:*char)
{
  var i:int;
  i=0;
  while(*a&&(i<DG_WHY-1))dgwhy[i++]=*a++;
  if(b)while(*b&&(i<DG_WHY-1))dgwhy[i++]=*b++;
  dgwhy[i]=0;
  return 0;
}

/* "set args", then args split as Run splits them, each argument in single
   quotes for the shell (a quote itself as '\'') */
func dgsetargs(args:*char):*char
{
  var d:*char;
  var i,k,q:int;
  d=malloc(6*gdlen(args)+16);
  if(!d)dgoom();
  k=dgput(d,0,"set args");
  i=0;
  while(1)
  {
    while((args[i]==' ')||(args[i]==9))i++;
    if(!args[i])break;
    d[k++]=' ';
    d[k++]=39;
    q=0;
    while(args[i]&&(q||((args[i]!=' ')&&(args[i]!=9))))
    {
      if(args[i]=='"')q=!q;
      else if(args[i]==39)
      {
        d[k++]=39;
        d[k++]='\\';
        d[k++]=39;
        d[k++]=39;
      }
      else d[k++]=args[i];
      i++;
    }
    d[k++]=39;
  }
  d[k]=0;
  return d;
}

/* forget the console */
func dgconclear()
{
  var i:int;
  for(i=0;i<dgcn;i++)free(dgcl[i]);
  dgcn=0;
  dgcw=0;
  dgesc=0;
  return 0;
}

/* end the console line being written */
func dgnl()
{
  var p:*char;
  var i:int;
  if(!dgcl)
  {
    dgcl=malloc(DG_CONMAX*sizeof(*char));
    if(!dgcl)dgoom();
  }
  p=malloc(dgcw+1);
  if(!p)dgoom();
  for(i=0;i<dgcw;i++)p[i]=dgcur[i];
  p[dgcw]=0;
  if(dgcn==DG_CONMAX)
  {
    free(dgcl[0]);
    for(i=1;i<dgcn;i++)dgcl[i-1]=dgcl[i];
    dgcn--;
  }
  dgcl[dgcn++]=p;
  dgcw=0;
  return 0;
}

func dgch(c:int)
{
  if(dgcw>=DG_CONW)dgnl();
  dgcur[dgcw++]=c;
  return 0;
}

/* n bytes the program wrote, into the console */
func dgconsole(s:*char,n:int)
{
  var i,c,k:int;
  for(i=0;i<n;i++)
  {
    c=s[i];
    if(c<0)c=c+256;
    if(dgesc==1)                 /* ESC [ starts a sequence; ESC x is all */
    {
      if(c=='[')dgesc=2;
      else dgesc=0;
      continue;
    }
    if(dgesc==2)                 /* parameters, up to a final byte */
    {
      if((c>=64)&&(c<=126))dgesc=0;
      continue;
    }
    if(c==27)dgesc=1;
    else if(c==10)dgnl();
    else if(c==8)
    {
      if(dgcw>0)dgcw--;
    }
    else if(c==9)
    {
      k=8-dgcw%8;
      while(k>0)
      {
        dgch(' ');
        k--;
      }
    }
    else if((c>=32)&&(c!=127))dgch(c);
  }
  return 0;
}

func dgreason():*char{return dgwhy;}

func dgcount(){return dgcn+1;}

func dgcline(i:int):*char
{
  if((i>=0)&&(i<dgcn))return dgcl[i];
  dgcur[dgcw]=0;
  return dgcur;
}

/* what is left on the program's terminal, into the console */
func dgdrain()
{
  var [4096]char:buf;
  var n,i:int;
  for(i=0;i<64;i++)
  {
    n=dgs.ptyread(buf,4096,0);
    if(n<=0)break;
    dgconsole(buf,n);
  }
  return 0;
}

/* Start gdb for prog, with the program's arguments args: 0, or -1 with the
   reason in dgwhy. A session already up ends first. */
func dgbegin(prog:*char,args:*char)
{
  var g,cmd,sa:*char;
  var r:*mirec;
  var rc:int;
  if(dgstate!=DG_NONE)dgend();
  dgconclear();
  dgnew=0;
  dgstep=0;
  dgwhy[0]=0;
  g=getenv("UPLNC_GDB");
  if((!g)||(!g[0]))g="gdb";
  rc=dgs.start(prog,g);
  if(rc<0)
  {
    if(rc==0-1)dgsay("Cannot open a terminal for the program","");
    else if(rc>=0-3)dgsay("Cannot start gdb (set UPLNC_GDB to its path): ",g);
    else if(rc==0-6)dgsay("gdb cannot load ",prog);
    else dgsay("gdb refused its setup","");
    dgs.stop();
    return 0-1;
  }
  sa=dgsetargs(args);
  cmd=gdcat("-interpreter-exec console ",sa);
  free(sa);
  r=dgs.result(cmd,10000);
  free(cmd);
  if(r)r->done();
  dgstate=DG_IDLE;
  return 0;
}

/* cmd's result if its class is want; otherwise 0, with gdb's reason (or
   that it did not answer) in dgwhy */
func dgask(cmd:*char,want:*char):*mirec
{
  var r:*mirec;
  var m:*char;
  r=dgs.result(cmd,10000);
  if(!r)
  {
    dgsay("gdb did not answer ",cmd);
    return 0;
  }
  if(gdeq(r->cls,want))return r;
  m=r->str("msg");
  if(m)dgsay(m,0);
  else dgsay("gdb refused ",cmd);
  r->done();
  return 0;
}

/* a breakpoint at file:line (temp: one that goes once it is hit), sent as
   one MI string so a path may hold blanks: gdb's number, or -1 */
func dgbp(file:*char,line:int,temp:int)
{
  var loc,cmd:*char;
  var r:*mirec;
  var n:int;
  if(dgstate==DG_NONE)return 0-1;
  loc=malloc(gdlen(file)+24);
  if(!loc)dgoom();
  dgputn(loc,dgput(loc,dgput(loc,0,file),":"),line);
  if(temp)cmd=gdcat("-break-insert -t ",loc);
  else cmd=gdcat("-break-insert ",loc);
  free(loc);
  r=dgask(cmd,"done");
  free(cmd);
  if(!r)return 0-1;
  n=gdnum(r->str("bkpt.number"));
  r->done();
  if(temp)return n;
  if(dgbc>=dgba)
  {
    dgba=dgba*2;
    if(dgba<DG_BPS)dgba=DG_BPS;
    dgbf=realloc(dgbf,dgba*sizeof(*char));
    dgbl=realloc(dgbl,dgba*sizeof(int));
    dgbn=realloc(dgbn,dgba*sizeof(int));
    if((!dgbf)||(!dgbl)||(!dgbn))dgoom();
  }
  dgbf[dgbc]=dgdup(file);
  dgbl[dgbc]=line;
  dgbn[dgbc]=n;
  dgbc++;
  return n;
}

func dgbreak(file:*char,line:int){return dgbp(file,line,0);}

func dgunbreak(file:*char,line:int)
{
  var [40]char:cmd;
  var r:*mirec;
  var i,j:int;
  for(i=0;i<dgbc;i++)if((dgbl[i]==line)&&gdeq(dgbf[i],file))break;
  if(i==dgbc)return 0-1;
  dgputn(cmd,dgput(cmd,0,"-break-delete "),dgbn[i]);
  r=dgask(cmd,"done");
  if(r)r->done();
  free(dgbf[i]);
  for(j=i+1;j<dgbc;j++)
  {
    dgbf[j-1]=dgbf[j];
    dgbl[j-1]=dgbl[j];
    dgbn[j-1]=dgbn[j];
  }
  dgbc--;
  if(!r)return 0-1;
  return 0;
}

func dgclear()
{
  while(dgbc>0)dgunbreak(dgbf[0],dgbl[0]);
  return 0;
}

/* send a command that sets the program running */
func dggo(cmd:*char)
{
  var r:*mirec;
  r=dgask(cmd,"running");
  if(!r)return 0-1;
  r->done();
  dgstate=DG_RUNNING;
  return 0;
}

/* Move the program (how: DG_*; file and line for DG_TO): 0, or -1 with
   gdb's reason in dgwhy. */
func dgrun(how:int,file:*char,line:int)
{
  var r:*mirec;
  var cmd:*char;
  if((dgstate!=DG_IDLE)&&(dgstate!=DG_STOPPED))return 0-1;
  if((how==DG_TO)&&(dgbp(file,line,1)<0))return 0-1;
  if(dgstate==DG_IDLE)
  {
    if((how==DG_STEP)||(how==DG_NEXT))
    {
      r=dgask("-break-insert -t main","done");
      if(!r)return 0-1;
      r->done();
    }
    cmd="-exec-run";
  }
  else if(how==DG_STEP)cmd="-exec-step";
  else if(how==DG_NEXT)cmd="-exec-next";
  else cmd="-exec-continue";
  dgstep=(how==DG_STEP)||(how==DG_NEXT);
  dgauto=0;
  return dggo(cmd);
}

/* the stop is at the innermost frame that has source here, if any */
func dgframe()
{
  var r:*mirec;
  var st,fr,fv,lv:*mival;
  var i:int;
  r=dgask("-stack-list-frames","done");
  if(!r)return 0;
  st=r->get("stack");
  i=0;
  while(st)
  {
    fr=st->at(i);
    if(!fr)break;
    fv=fr->get("fullname");
    lv=fr->get("line");
    if(fv&&lv&&(fv->kind==MV_STR)&&(lv->kind==MV_STR)&&bfexists(fv->str))
    {
      dgfile=dgdup(fv->str);
      dgline=gdnum(lv->str);
      break;
    }
    i++;
  }
  r->done();
  return 0;
}

/* the program stopped (r is gdb's *stopped) */
func dgstopped(r:*mirec)
{
  var why,f,ln,fn,sig,disp:*char;
  var k:int;
  why=r->str("reason");
  if(!why)why="";
  disp=r->str("disp");
  if(!disp)disp="";
  if(gdeq(why,"exited-normally")||gdeq(why,"exited")
  ||gdeq(why,"exited-signalled"))
  {
    sig=r->str("signal-name");
    if(gdeq(why,"exited-signalled"))
    {
      if(!sig)sig="a signal";
      dgsay("Terminated by ",sig);
    }
    else
    {
      k=0;
      if(gdeq(why,"exited"))k=gdnum(r->str("exit-code"));
      dgputn(dgwhy,dgput(dgwhy,0,"Exit code "),k);
    }
    dgdrain();
    dgend();
    dgnew=1;
    return 0;
  }
  if(dgfile)free(dgfile);
  dgfile=0;
  dgline=0;
  f=r->str("frame.fullname");
  ln=r->str("frame.line");
  fn=r->str("frame.func");
  sig=r->str("signal-name");
  if(f&&ln&&bfexists(f))
  {
    dgfile=dgdup(f);
    dgline=gdnum(ln);
  }
  else
  {
    /* nothing to show here: a step is finished out of it */
    if(dgstep&&(dgauto<DG_AUTO)&&!sig&&!gdeq(why,"breakpoint-hit"))
    {
      dgauto++;
      if(!dggo("-exec-finish"))return 0;
    }
    dgframe();
  }
  dgstate=DG_STOPPED;
  dgstep=0;
  dgnew=1;
  if(sig)dgsay("Program received ",sig);
  else if(gdeq(why,"breakpoint-hit")&&!gdeq(disp,"del"))dgsay("Breakpoint",0);
  else dgwhy[0]=0;
  if((!f||!dgfile||!gdeq(f,dgfile))&&fn&&!dgwhy[0])dgsay("Stopped in ",fn);
  return 0;
}

/* Read what has come from gdb and the program, without waiting: 1 if the
   screen should change (console text, a stop, the end). */
func dgpump()
{
  var [4096]char:buf;
  var r:*mirec;
  var n,ch:int;
  ch=0;
  if(dgstate==DG_NONE)return 0;
  n=dgs.ptyread(buf,4096,0);
  if(n>0)
  {
    dgconsole(buf,n);
    ch=1;
  }
  dgs.poll(0);
  r=dgs.take();
  while(r)
  {
    if((r->type==MR_EXEC)&&gdeq(r->cls,"stopped"))
    {
      dgstopped(r);
      ch=1;
    }
    else if((r->type==MR_EXEC)&&gdeq(r->cls,"running"))dgstate=DG_RUNNING;
    r->done();
    if(dgstate==DG_NONE)return ch;
    r=dgs.take();
  }
  if(dgs.dead)
  {
    dgdrain();
    dgend();
    dgsay("The debugger (gdb) ended",0);
    dgnew=1;
    ch=1;
  }
  return ch;
}

func dgfds(fds:*int)
{
  fds[0]=dgs.out;
  fds[1]=dgs.pty;
  if(dgstate==DG_NONE)
  {
    fds[0]=0-1;
    fds[1]=0-1;
  }
  return 2;
}

func dgtype(s:*char,n:int)
{
  if(dgstate==DG_NONE)return 0-1;
  return dgs.ptywrite(s,n);
}

/* End the session: gdb exits and kills the program. The console stays. */
func dgend()
{
  var i:int;
  if(dgstate==DG_NONE)return 0;
  dgstate=DG_NONE;
  dgs.stop();
  for(i=0;i<dgbc;i++)free(dgbf[i]);
  dgbc=0;
  if(dgfile)free(dgfile);
  dgfile=0;
  dgline=0;
  return 0;
}

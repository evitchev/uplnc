/* a bare function name is its address -- an int, whatever the function
   returns -- and the same value as &f wherever it is used: stored, passed,
   compared, tested, chosen by ?:. It used to keep the function's return
   type, so a double function's address went through a double-to-int
   conversion (and down the FP argument path), and on i386 a long long
   function's name compared as a 64-bit pair. -> 42 */
struct pr { a:int; b:int; };
var [4]char:msg = "hi\n";
func dd(x:int):double{return x/2.0;}
func ll(x:int):long long{return x+3;}
func cc(x:int):char{return 65;}
func uc(x:int):unsigned char{return 200;}
func pp(x:int):*char{return &msg[x];}
func sf(x:int):pr{var pr:p; p.a=x; p.b=2; return p;}
func ii(x:int){return x+1;}
func same(a:int,b:int){return a==b;}
func mix(f:int,d:double){return (f==&dd)&&(d==2.5);}
func main()
{
  var bad:int = 0;
  var one:int = 1;
  var h:int;
  var q:*char;
  h=dd;
  if(h!=&dd)bad|=1;                /* stored */
  if(!same(dd,&dd))bad|=2;         /* passed as an int argument */
  if(dd!=&dd)bad|=4;               /* compared */
  if(!mix(dd,2.5))bad|=8;          /* the only FP argument is 2.5 */
  h=one?dd:ii;
  if((h!=&dd)||!dd)bad|=16;        /* chosen by ?:, and tested */
  h=ll;                            /* i386: one word, not a pair */
  if((h!=&ll)||(ll!=&ll)||!same(ll,&ll))bad|=32;
  if(!same(cc,&cc)||!same(uc,&uc)||!same(pp,&pp)||!same(sf,&sf)
  ||!same(ii,&ii))bad|=64;
  h=cc;                            /* still callable through the address */
  if(h(0)!=65)bad|=64;
  h=pp;
  q=h(1);
  if(q[0]!='i')bad|=64;
  h=ll;
  if(h(4)!=7)bad|=64;
  if(dd(5)!=2.5)bad|=64;           /* a direct call is still a double */
  if(bad)return 128+bad;
  return 42;
}

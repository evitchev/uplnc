struct cc{char a;char b;};
struct sd{double value;};
func main()
{
  var anchor:int;
  var c:cc;
  var d:double;
  var e,f:double;
  var pa,pc,pd,pe,pf:int;
  pa=&anchor;pc=&c;pd=&d;pe=&e;pf=&f;
  if(pd&7)return 1;
  if(pe&7)return 2;
  if(pf&7)return 3;
  d=1.5;e=2.5;f=3.5;
  if(d!=1.5||e!=2.5||f!=3.5)return 4;
  return 42;
}

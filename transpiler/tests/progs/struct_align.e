/* struct fields are naturally aligned: each field sits on a boundary for
   its own type -- char 1, float 4, int and pointer the word, double and
   long long 8 (on i386 too), a nested struct on its own alignment -- and
   the struct's size is rounded up to its largest field alignment. The old
   layout rounded every field extent up to 4 (8 on mips), so a double or a
   pointer after a char sat 4 off. -> 42 */
struct cd{char c;double d;};
struct cp{char c;*int p;};
struct dc{double d;char c;};
struct ci{char c;int i;char c2;};
struct fl{char c;float f;};
struct lg{char c;long long x;};
struct in{int a;int b;};
struct oc{char c;in n;};
struct nd{char c;double d;};
struct ot{char z;nd n;};
struct cc{char a;char b;};
var int:anchor;
func off(p:*char,b:*char)
{
  return p-b;
}
func main()
{
  var int:bad,w;
  var cd:s1;
  var cp:s2;
  var dc:s3;
  var ci:s4;
  var fl:s5;
  var lg:s6;
  var oc:s7;
  var ot:s8;
  var cc:s9;
  var nd:t;
  bad=0;
  w=sizeof(int);
  if(off(&s1.c,&s1)!=0)bad++;
  if(off(&s1.d,&s1)!=8)bad++;
  if(sizeof(cd)!=16)bad++;
  if(off(&s2.p,&s2)!=w)bad++;
  if(sizeof(cp)!=w+w)bad++;
  if(off(&s3.d,&s3)!=0)bad++;
  if(off(&s3.c,&s3)!=8)bad++;
  if(sizeof(dc)!=16)bad++;
  if(off(&s4.c,&s4)!=0)bad++;
  if(off(&s4.i,&s4)!=w)bad++;
  if(off(&s4.c2,&s4)!=w+w)bad++;
  if(sizeof(ci)!=w+w+w)bad++;
  if(off(&s5.f,&s5)!=4)bad++;
  if(sizeof(fl)!=8)bad++;
  if(off(&s6.x,&s6)!=8)bad++;
  if(sizeof(lg)!=16)bad++;
  if(off(&s7.n,&s7)!=w)bad++;
  if(sizeof(oc)!=w+w+w)bad++;
  if(off(&s8.n,&s8)!=8)bad++;
  if(sizeof(ot)!=24)bad++;
  if(off(&s9.b,&s9)!=1)bad++;
  if(sizeof(cc)!=2)bad++;
  /* the fields hold what they are given, at their new offsets */
  s1.c='a';s1.d=2.5;
  if((s1.c!='a')||(s1.d!=2.5))bad++;
  s2.p=&anchor;s2.c='b';
  if((s2.p!=&anchor)||(s2.c!='b'))bad++;
  s3.d=1.5;s3.c='c';
  if((s3.d!=1.5)||(s3.c!='c'))bad++;
  s6.x=9;s6.c='d';
  if((s6.x!=9)||(s6.c!='d'))bad++;
  s7.n.a=40;s7.n.b=2;s7.c='e';
  if((s7.n.a+s7.n.b!=42)||(s7.c!='e'))bad++;
  /* a whole-struct copy carries every field, padding included */
  t.c='x';t.d=0.5;
  s8.n=t;s8.z='y';
  if((s8.n.c!='x')||(s8.n.d!=0.5)||(s8.z!='y'))bad++;
  if(bad)return 100+bad;
  return 42;
}

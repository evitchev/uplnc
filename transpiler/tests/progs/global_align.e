/* uninitialized globals are aligned: a word or pointer to the word size, a
   double or long long to 8 (on i386 too). A char before each one leaves the
   next byte unaligned, so a .comm that asked for only 4 put an 8-byte global
   4 off. That still ran on x86, but riscv hardware may trap to emulate a
   misaligned load, and a leak checker that looks for pointers only at
   aligned addresses called what such a pointer held leaked. -> 42 */
var c1:char;
var p1:*int;
var c2:char;
var w1:int;
var c3:char;
var d1:double;
var c4:char;
var l1:long long;
var c5:char;
var [3]*int:a1;
var c6:char;
var [2]double:a2;
var c7:char;
var u1:unsigned;
var c8:char;
var [2]long long:a3;
var c9:char;
var q1:*char;
func off(p:*char,a:int)
{
  var int:n;
  n=p;
  return n%a;
}
func main()
{
  var int:bad,w;
  w=sizeof(int);
  bad=0;
  if(off(&p1,w))bad++;
  if(off(&w1,w))bad++;
  if(off(&d1,8))bad++;
  if(off(&l1,8))bad++;
  if(off(&a1[0],w))bad++;
  if(off(&a2[0],8))bad++;
  if(off(&u1,w))bad++;
  if(off(&a3[0],8))bad++;
  if(off(&q1,w))bad++;
  /* the chars are still there, and the globals hold what they are given */
  c1='a';c9='z';p1=&w1;w1=40;d1=1.5;l1=1;
  if(d1!=1.5)bad++;
  if(l1!=1)bad++;
  return *p1+(c9-c1)/25+1-bad;
}

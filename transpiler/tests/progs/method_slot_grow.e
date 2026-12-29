/* a method slot that makes the compiler grow its field table. The table
   starts with room for 50 entries and A's 48 fields take entries 1-48, so
   B's x takes 49 and its slot f is the 50th: the table grew while f was
   added, and the link to f went into the old, freed table, so B lost f and
   g ("no such method"). -> 42 */
struct A{
  int a0; int a1; int a2; int a3; int a4; int a5; int a6; int a7;
  int a8; int a9; int a10; int a11; int a12; int a13; int a14; int a15;
  int a16; int a17; int a18; int a19; int a20; int a21; int a22; int a23;
  int a24; int a25; int a26; int a27; int a28; int a29; int a30; int a31;
  int a32; int a33; int a34; int a35; int a36; int a37; int a38; int a39;
  int a40; int a41; int a42; int a43; int a44; int a45; int a46; int a47;
};
struct B{int x; func f; func g;};
method B.f(){return x+40;}
method B.g(){return 2;}
func main()
{
  var A:a;
  var B:b;
  a.a47=0;
  b.x=a.a47;
  return b.f()+b.g();
}

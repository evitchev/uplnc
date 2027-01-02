/* Struct return written straight into a field at an odd offset: the
   callee's sret copy must not do word loads/stores at base+1 on
   strict-alignment targets (mips64 faults). */
struct bytes{[9]char data;};
struct box{char tag;bytes value;};
var dst:box;
func make():bytes
{
  var b:bytes;
  var i:int;
  for(i=0;i<9;i++)b.data[i]=i+10;
  return b;
}
func main()
{
  var i:int;
  dst.tag='d';dst.value=make();
  if(dst.tag!='d')return 1;
  for(i=0;i<9;i++)if(dst.value.data[i]!=i+10)return 2;
  return 42;
}

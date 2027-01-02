/* Whole-struct assignment into a field that sits at an odd offset: the
   9-byte struct starts at offset 1 in box, so a word-wise copy would load
   and store unaligned on strict-alignment targets (mips64 faults). */
struct bytes{[9]char data;};
struct box{char tag;bytes value;};
var src,dst:box;
func main()
{
  var i:int;
  src.tag='s';dst.tag='d';
  for(i=0;i<9;i++)src.value.data[i]=i+10;
  dst.value=src.value;
  if(dst.tag!='d')return 1;
  for(i=0;i<9;i++)if(dst.value.data[i]!=i+10)return 2;
  return 42;
}

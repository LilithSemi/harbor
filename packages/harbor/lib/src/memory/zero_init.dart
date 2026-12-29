/// SystemVerilog text that zeroes `mem` over [depth] words.
///
/// Each `for` loop covers at most 1024 words because the Yosys unroll limit
/// is 4000 iterations. [prefix] goes before each loop, for example
/// `initial `. Every line starts with [indent] and ends with a newline.
String harborZeroInitLoops(
  int depth, {
  String indent = '    ',
  String prefix = '',
}) {
  const block = 1024;
  final out = StringBuffer();
  for (var lo = 0; lo < depth; lo += block) {
    final hi = lo + block < depth ? lo + block : depth;
    out.write("$indent${prefix}for (int i = $lo; i < $hi; i++) mem[i] = '0;\n");
  }
  return out.toString();
}

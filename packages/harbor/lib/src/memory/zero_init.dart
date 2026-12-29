/// SystemVerilog text that zeroes `mem` over [depth] words.
///
/// Each `for` loop covers at most 1024 words and counts from 0, because
/// Yosys stops when a loop variable reaches 4000. [prefix] goes before each
/// loop, for example `initial `. Every line starts with [indent] and ends
/// with a newline.
String harborZeroInitLoops(
  int depth, {
  String indent = '    ',
  String prefix = '',
}) {
  const block = 1024;
  final out = StringBuffer();
  for (var lo = 0; lo < depth; lo += block) {
    final n = lo + block < depth ? block : depth - lo;
    final at = lo == 0 ? 'i' : '$lo + i';
    out.write("$indent${prefix}for (int i = 0; i < $n; i++) mem[$at] = '0;\n");
  }
  return out.toString();
}

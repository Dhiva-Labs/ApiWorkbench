/// Indents JSON text without building its objects first.
///
/// `jsonDecode` followed by an indenting encoder needs several times the
/// size of the text in memory (about 650 MB for 50 MB of JSON). This walks
/// the text once and copies it out with line breaks and two-space indents,
/// so it needs the output and nothing more.
///
/// Values are kept exactly as written: number formats, escapes in strings
/// and the order and repetition of keys are the server's, not a
/// re-encoding. Returns null when [text] is not one complete JSON object
/// or array by its structure (unbalanced brackets, an unclosed string,
/// something after the end).
String? indentJson(String text) {
  final n = text.length;
  final out = StringBuffer();
  // true = object, false = array, innermost last.
  final open = <bool>[];
  var i = 0;
  var done = false;

  void newline() {
    out.write('\n');
    for (var d = 0; d < open.length; d++) {
      out.write('  ');
    }
  }

  bool space(int c) => c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09;

  while (i < n) {
    final c = text.codeUnitAt(i);
    if (space(c)) {
      i++;
      continue;
    }
    if (done) return null; // something after the closing bracket
    switch (c) {
      case 0x7B: // {
      case 0x5B: // [
        // An empty object or array stays on one line.
        var j = i + 1;
        while (j < n && space(text.codeUnitAt(j))) {
          j++;
        }
        if (j < n && text.codeUnitAt(j) == (c == 0x7B ? 0x7D : 0x5D)) {
          out.write(c == 0x7B ? '{}' : '[]');
          i = j + 1;
          if (open.isEmpty) done = true;
          continue;
        }
        out.writeCharCode(c);
        open.add(c == 0x7B);
        newline();
        i++;
      case 0x7D: // }
      case 0x5D: // ]
        if (open.isEmpty || open.last != (c == 0x7D)) return null;
        open.removeLast();
        newline();
        out.writeCharCode(c);
        if (open.isEmpty) done = true;
        i++;
      case 0x2C: // ,
        if (open.isEmpty) return null;
        out.write(',');
        newline();
        i++;
      case 0x3A: // :
        if (open.isEmpty || !open.last) return null;
        out.write(': ');
        i++;
      case 0x22: // "
        var j = i + 1;
        while (j < n) {
          final s = text.codeUnitAt(j);
          if (s == 0x5C) {
            j += 2;
          } else if (s == 0x22) {
            break;
          } else {
            j++;
          }
        }
        if (j >= n) return null; // the string never ends
        out.write(text.substring(i, j + 1));
        i = j + 1;
      default:
        // A number, true, false or null: up to the next structural mark.
        if (open.isEmpty) return null;
        var j = i + 1;
        while (j < n) {
          final s = text.codeUnitAt(j);
          if (space(s) ||
              s == 0x2C ||
              s == 0x7D ||
              s == 0x5D ||
              s == 0x3A ||
              s == 0x22 ||
              s == 0x7B ||
              s == 0x5B) {
            break;
          }
          j++;
        }
        out.write(text.substring(i, j));
        i = j;
    }
  }
  return done && open.isEmpty ? out.toString() : null;
}

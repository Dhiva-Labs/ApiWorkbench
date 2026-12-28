import 'dart:convert';

import '../models/models.dart';
import 'codegen/codegen.dart' show SnippetField, shQuote;
import 'codegen/literals.dart' show shMethod;
import 'codegen/shell.dart' show curlFormOptions;

/// Builds a cURL command from a request (after variable substitution is NOT
/// applied — the export keeps {{vars}} so it stays portable). The Code dialog
/// builds the resolved version, with every auth scheme applied.
String toCurl(RequestModel r) {
  final b = StringBuffer('curl');
  final method = r.method.toUpperCase();
  if (method != 'GET') b.write(' -X ${shMethod(method)}');

  var url = r.url.trim();
  final query = r.params
      .where((p) => p.enabled && p.key.isNotEmpty)
      .map(
        (p) =>
            '${Uri.encodeQueryComponent(p.key)}=${Uri.encodeQueryComponent(p.value)}',
      )
      .join('&');
  if (query.isNotEmpty) {
    url = url.contains('?') ? '$url&$query' : '$url?$query';
  }
  b.write(' ${shQuote(url)}');

  for (final h in r.headers.where((h) => h.enabled && h.key.isNotEmpty)) {
    b.write(" \\\n  -H ${shQuote('${h.key}: ${h.value}')}");
  }
  switch (r.authType) {
    case AuthType.bearer:
      b.write(" \\\n  -H ${shQuote('Authorization: Bearer ${r.bearerToken}')}");
    case AuthType.basic:
      b.write(" \\\n  -u ${shQuote('${r.basicUser}:${r.basicPassword}')}");
    case AuthType.apiKey:
      if (r.apiKeyInHeader && r.apiKeyName.isNotEmpty) {
        b.write(" \\\n  -H ${shQuote('${r.apiKeyName}: ${r.apiKeyValue}')}");
      }
    default:
      // Other schemes sign the final request; the Code dialog's cURL
      // snippet (built from the resolved request) carries them.
      break;
  }

  final fields = [
    for (final f in r.formFields.where((f) => f.enabled && f.key.isNotEmpty))
      if (!(f.isFile && f.value.isEmpty))
        SnippetField(f.key, f.value, isFile: f.isFile),
  ];
  if (r.bodyType == BodyType.formUrlEncoded) {
    for (final o in curlFormOptions(fields, multipart: false)) {
      b.write(" \\\n  $o");
    }
  } else if (r.bodyType == BodyType.formData) {
    for (final o in curlFormOptions(fields, multipart: true)) {
      b.write(" \\\n  $o");
    }
  } else if (r.bodyType == BodyType.binary && r.body.trim().isNotEmpty) {
    b.write(" \\\n  --data-binary ${shQuote('@${r.body.trim()}')}");
  } else if (r.bodyType == BodyType.graphql && r.body.isNotEmpty) {
    Object? gqlVars;
    try {
      if (r.graphqlVariables.trim().isNotEmpty) {
        gqlVars = jsonDecode(r.graphqlVariables);
      }
    } catch (_) {}
    final payload = jsonEncode({'query': r.body, 'variables': ?gqlVars});
    b.write(" \\\n  -d ${shQuote(payload)}");
  } else if (r.bodyType != BodyType.none && r.body.isNotEmpty) {
    b.write(" \\\n  -d ${shQuote(r.body)}");
  }
  return b.toString();
}

/// curl options that take a value this import has no use for. The value is
/// skipped with its option, so it is not taken for the URL.
final _ignoredValueOptions = <String>{
  ...'-o --output -m --max-time --connect-timeout -x --proxy -U --proxy-user '
          '--noproxy --cacert --capath -E --cert --cert-type --key --key-type '
          '--pass -w --write-out --retry --retry-delay --retry-max-time -c '
          '--cookie-jar -T --upload-file --resolve --connect-to --max-redirs '
          '--limit-rate -r --range -z --time-cond --interface -D --dump-header '
          '--trace --trace-ascii --stderr -K --config --ciphers --tls-max '
          '--unix-socket --proto --proxy-header --max-filesize --dns-servers'
      .split(' '),
};

/// Parses a (reasonably standard) cURL command into a request.
/// Supports -X/--request, -H/--header, -d/--data/--data-raw, -u/--user,
/// -b/--cookie, -A/--user-agent, -e/--referer and the bare URL, with
/// bodies quoted the way browsers copy them (`$'...'`). Returns null if no
/// URL is found.
RequestModel? fromCurl(String input) {
  final tokens = _tokenize(input.trim());
  if (tokens.isEmpty || tokens.first != 'curl') return null;

  final r = RequestModel();
  String? explicitMethod;
  var hasData = false;

  for (var i = 1; i < tokens.length; i++) {
    final t = tokens[i];
    String? next() => i + 1 < tokens.length ? tokens[++i] : null;

    switch (t) {
      case '-X' || '--request':
        explicitMethod = next()?.toUpperCase();
      case '-H' || '--header':
        final h = next();
        if (h != null) {
          final idx = h.indexOf(':');
          if (idx > 0) {
            r.headers.add(
              KV(
                key: h.substring(0, idx).trim(),
                value: h.substring(idx + 1).trim(),
              ),
            );
          }
        }
      case '-d' || '--data' || '--data-raw' || '--data-binary':
        final d = next();
        if (d != null) {
          hasData = true;
          r.body = d;
        }
      case '--data-urlencode':
        final d = next();
        if (d != null) {
          hasData = true;
          final idx = d.indexOf('=');
          if (idx > 0) {
            r.bodyType = BodyType.formUrlEncoded;
            r.formFields.add(
              KV(key: d.substring(0, idx), value: d.substring(idx + 1)),
            );
          }
        }
      case '-u' || '--user':
        final u = next();
        if (u != null) {
          final idx = u.indexOf(':');
          r.authType = AuthType.basic;
          r.basicUser = idx >= 0 ? u.substring(0, idx) : u;
          r.basicPassword = idx >= 0 ? u.substring(idx + 1) : '';
        }
      case '-b' || '--cookie':
        final c = next();
        // With "=" these are the cookies themselves; otherwise it names a
        // file to read them from, which an import has no use for.
        if (c != null && c.contains('=')) {
          r.headers.add(KV(key: 'Cookie', value: c));
        }
      case '-A' || '--user-agent':
        final a = next();
        if (a != null) r.headers.add(KV(key: 'User-Agent', value: a));
      case '-e' || '--referer':
        final e = next();
        if (e != null) r.headers.add(KV(key: 'Referer', value: e));
      case '-F' || '--form':
        next(); // multipart not supported yet; skip the value
      case '--url':
        r.url = next() ?? '';
      case '-L' ||
          '--location' ||
          '-s' ||
          '--silent' ||
          '-k' ||
          '--insecure' ||
          '--compressed':
        break; // flags without values we can ignore
      default:
        if (_ignoredValueOptions.contains(t)) {
          next();
        } else if (!t.startsWith('-') && r.url.isEmpty) {
          r.url = t;
        }
    }
  }

  if (r.url.isEmpty) return null;
  r.method = explicitMethod ?? (hasData ? 'POST' : 'GET');
  if (hasData && r.bodyType == BodyType.none) {
    final ct = r.headers.where((h) => h.key.toLowerCase() == 'content-type');
    final ctv = ct.isEmpty ? '' : ct.first.value.toLowerCase();
    r.bodyType = ctv.contains('json')
        ? BodyType.json
        : ctv.contains('x-www-form-urlencoded')
        ? BodyType.formUrlEncoded
        : BodyType.text;
    if (r.bodyType == BodyType.formUrlEncoded && r.formFields.isEmpty) {
      for (final pair in r.body.split('&')) {
        final idx = pair.indexOf('=');
        if (idx > 0) {
          r.formFields.add(
            KV(
              key: Uri.decodeQueryComponent(pair.substring(0, idx)),
              value: Uri.decodeQueryComponent(pair.substring(idx + 1)),
            ),
          );
        }
      }
      r.body = '';
    }
  }
  r.name =
      Uri.tryParse(
        r.url,
      )?.path.split('/').lastWhere((s) => s.isNotEmpty, orElse: () => r.url) ??
      r.url;
  return r;
}

/// Shell-style tokenizer handling single quotes, double quotes, `$'...'`
/// words and backslash-newline continuations.
List<String> _tokenize(String s) {
  final out = <String>[];
  final cur = StringBuffer();
  var inSingle = false, inDouble = false, hasToken = false;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (inSingle) {
      if (c == "'") {
        inSingle = false;
      } else {
        cur.write(c);
      }
    } else if (inDouble) {
      if (c == '"') {
        inDouble = false;
      } else if (c == r'\' && i + 1 < s.length && '"\\'.contains(s[i + 1])) {
        cur.write(s[++i]);
      } else {
        cur.write(c);
      }
    } else if (c == r'$' && i + 1 < s.length && s[i + 1] == "'") {
      // $'...': unlike plain single quotes, backslash escapes apply
      // inside. Browsers copy a body that way when it has quotes in it.
      i = _ansiCQuoted(s, i + 2, cur);
      hasToken = true;
    } else if (c == "'") {
      inSingle = true;
      hasToken = true;
    } else if (c == '"') {
      inDouble = true;
      hasToken = true;
    } else if (c == r'\' && i + 1 < s.length) {
      final n = s[i + 1];
      if (n == '\n') {
        i++; // line continuation
      } else {
        cur.write(n);
        i++;
        hasToken = true;
      }
    } else if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
      if (hasToken || cur.isNotEmpty) {
        out.add(cur.toString());
        cur.clear();
        hasToken = false;
      }
    } else {
      cur.write(c);
      hasToken = true;
    }
  }
  if (hasToken || cur.isNotEmpty) out.add(cur.toString());
  return out;
}

/// Reads the inside of a `$'...'` word starting at [start] into [out],
/// with the shell's backslash escapes applied, and returns the index of
/// its closing quote.
int _ansiCQuoted(String s, int start, StringBuffer out) {
  const simple = {
    'n': 0x0A,
    'r': 0x0D,
    't': 0x09,
    'a': 0x07,
    'b': 0x08,
    'e': 0x1B,
    'E': 0x1B,
    'f': 0x0C,
    'v': 0x0B,
  };
  bool isHex(int c) =>
      (c >= 0x30 && c <= 0x39) || ((c | 0x20) >= 0x61 && (c | 0x20) <= 0x66);
  var i = start;
  for (; i < s.length && s[i] != "'"; i++) {
    if (s[i] != r'\' || i + 1 >= s.length) {
      out.write(s[i]);
      continue;
    }
    final e = s[++i];
    final code = simple[e];
    if (code != null) {
      out.writeCharCode(code);
      continue;
    }
    // \xHH, \uHHHH and \UHHHHHHHH name a character by its number.
    final digits = switch (e) {
      'x' => 2,
      'u' => 4,
      'U' => 8,
      _ => 0,
    };
    var end = i + 1;
    while (end < s.length && end <= i + digits && isHex(s.codeUnitAt(end))) {
      end++;
    }
    final value = end == i + 1
        ? null
        : int.parse(s.substring(i + 1, end), radix: 16);
    if (value != null && value <= 0x10FFFF) {
      out.writeCharCode(value);
      i = end - 1;
    } else {
      // \\, \' and \" stand for the character itself, and so does
      // anything else the shell would leave alone.
      out.write(e);
    }
  }
  return i;
}

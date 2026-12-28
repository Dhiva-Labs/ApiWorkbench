import 'dart:convert';

import 'package:api_workbench/services/json_indent.dart';
import 'package:flutter_test/flutter_test.dart';

String viaObjects(String s) =>
    const JsonEncoder.withIndent('  ').convert(jsonDecode(s));

void main() {
  test('gives what parsing and re-encoding gives, for plain JSON', () {
    for (final s in [
      '{"a":1,"b":[true,false,null],"c":{"d":"x","e":[]},"f":{}}',
      '[1,2,[3,[4,{"k":"v"}]],"s"]',
      ' {\n "spaced" : [ 1 , 2 ] ,\t"t":"u" } \n',
      '[]',
      '{}',
      '[[],{},[{}]]',
      '{"text":"braces { } [ ] , : inside a string"}',
      '{"quote":"she said \\"hi\\"","slash":"a\\\\"}',
      '{"n":-12,"big":123456789012,"neg":-7}',
    ]) {
      expect(indentJson(s), viaObjects(s), reason: s);
    }
  });

  test('keeps values as the server wrote them', () {
    expect(
      indentJson(
        '{"price":1.50,"exp":1E3,"name":"caf\\u00e9","id":9007199254740993}',
      ),
      '{\n  "price": 1.50,\n  "exp": 1E3,\n  "name": "caf\\u00e9",\n  "id": 9007199254740993\n}',
    );
    expect(indentJson('{"a":1,"a":2}'), '{\n  "a": 1,\n  "a": 2\n}');
  });

  test('refuses text that is not one complete object or array', () {
    for (final s in [
      '',
      '   ',
      '{"a":1',
      '{"a":[1,2}',
      '[1,2]]',
      '{"a":"unclosed}',
      '{"a":1} trailing',
      '{"a":1}{"b":2}',
      '"just a string"',
      '42',
      ',',
      '[1:2]',
    ]) {
      expect(indentJson(s), isNull, reason: s);
    }
  });

  test('a large body is indented and still the same data', () {
    final items = [
      for (var i = 0; i < 20000; i++)
        {
          'id': i,
          'name': 'Item $i',
          'tags': ['a', 'b'],
          'stock': {'n': i % 7},
        },
    ];
    final compact = jsonEncode({'items': items});
    final out = indentJson(compact)!;
    expect(out, viaObjects(compact));
    expect(jsonDecode(out), jsonDecode(compact));
  });
}

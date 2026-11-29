import 'dart:convert';

import 'package:crypto/crypto.dart';

/// The canonical JSON text of [value]: the form a document is hashed in.
///
/// The rules, which every client that wants matching hashes must follow:
///
/// - Object keys are sorted, at every depth, by UTF-16 code unit (the
///   order of Dart's `String.compareTo`, and of RFC 8785).
/// - Array order is kept: it is part of the data.
/// - No whitespace between tokens.
/// - Strings, numbers, booleans and null are written exactly as Dart's
///   `jsonEncode` writes them. In particular an integer-valued double keeps
///   its fraction (`1.0`, not `1`), so `1` and `1.0` are different content.
///
/// Throws [ArgumentError] for an object key that is not a string and
/// [JsonUnsupportedObjectError] for a value JSON cannot carry (NaN,
/// infinities, anything that is not a map, list, string, number, boolean
/// or null).
String canonicalJson(Object? value) => jsonEncode(_sorted(value));

/// The `content_hash` of a document: the SHA-256 of the UTF-8 bytes of
/// [canonicalJson] of [content], in lower-case hex.
///
/// Two contents that differ only in key order or whitespace hash the same.
String contentHash(Map<String, Object?> content) =>
    sha256.convert(utf8.encode(canonicalJson(content))).toString();

Object? _sorted(Object? value) {
  if (value is Map) {
    final keys = <String>[];
    for (final key in value.keys) {
      if (key is! String) {
        throw ArgumentError.value(key, 'key', 'JSON object keys are strings.');
      }
      keys.add(key);
    }
    keys.sort();
    return {for (final key in keys) key: _sorted(value[key])};
  }
  if (value is List) return [for (final item in value) _sorted(item)];
  return value;
}

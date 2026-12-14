/// The schema and OpenAPI checks of the Tests tab ("Matches JSON schema",
/// "Matches the OpenAPI spec"): where their document comes from, and the
/// compiled schemas kept between responses. Pure Dart, so the command-line
/// runner uses it too.
library;

import 'openapi_contract.dart';
import 'openapi_import.dart' show decodeJsonOrYaml;

/// The OpenAPI document "Matches the OpenAPI spec" checks a response
/// against, or why there is none (then the check is skipped, neither passed
/// nor failed).
class ContractSpec {
  ContractSpec(
    OpenApiContract this.contract, {
    this.source = '',
    this.chosenFile = false,
  }) : reason = null;

  /// No document: [reason] says why and what to do about it.
  const ContractSpec.missing(String this.reason)
    : contract = null,
      source = '',
      chosenFile = false;

  final OpenApiContract? contract;

  /// Where the document came from, for messages: a file name or address.
  final String source;

  /// It is a spec file the user chose for the collection (not a copy of
  /// the spec it was imported from).
  final bool chosenFile;
  final String? reason;
}

/// Schema and contract checks keep this many problems; the result lists
/// the first [shownViolations] and counts the rest.
const maxViolations = 200;
const shownViolations = 10;

/// A schema typed into a "Matches JSON schema" check, compiled.
class InlineSchema {
  InlineSchema._(this.contract, this.schema, this.error);

  /// Validates against [schema]; its `$ref`s (`#/$defs/...`) resolve inside
  /// the schema.
  final OpenApiContract? contract;
  final Object? schema;

  /// Why the text is not a schema; null when it is.
  final String? error;

  static final _cache = <String, InlineSchema>{};
  static const _cacheSize = 32;

  /// [text] (JSON or YAML) as a JSON Schema 2020-12 schema. The same text
  /// gives the same instance, so a load test compiles a schema once.
  static InlineSchema parse(String text) {
    final hit = _cache.remove(text);
    if (hit != null) return _cache[text] = hit; // most recent last
    final made = _compile(text);
    if (_cache.length >= _cacheSize) _cache.remove(_cache.keys.first);
    return _cache[text] = made;
  }

  static InlineSchema _compile(String text) {
    if (text.trim().isEmpty) {
      return InlineSchema._(null, null, 'the schema is empty');
    }
    final Object? decoded;
    try {
      decoded = decodeJsonOrYaml(text);
    } on FormatException catch (e) {
      return InlineSchema._(null, null, _firstLine(e.message));
    }
    if (decoded is! Map && decoded is! bool) {
      return InlineSchema._(
        null,
        null,
        'a schema is a JSON object (or true or false)',
      );
    }
    // The schema is the root of a 3.1 document, so `#` and `#/$defs/x`
    // point into it. "openapi" and "paths" are not schema keywords.
    final root = <String, dynamic>{
      if (decoded is Map)
        for (final e in decoded.entries) '${e.key}': e.value,
      'openapi': '3.1.0',
      'paths': <String, dynamic>{},
    };
    try {
      return InlineSchema._(OpenApiContract(root), decoded, null);
    } on FormatException catch (e) {
      return InlineSchema._(null, null, e.message);
    }
  }

  static String _firstLine(String s) {
    final t = s.trim();
    final nl = t.indexOf('\n');
    return nl < 0 ? t : t.substring(0, nl);
  }
}

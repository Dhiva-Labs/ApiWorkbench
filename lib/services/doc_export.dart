import 'dart:convert';

import '../models/models.dart';
import 'collection_docs.dart'
    show
        isSensitiveHeader,
        maskHeaderValue,
        maskParamValue,
        maskUrlQuery,
        mdCell,
        mdCode,
        mdFence,
        mdText;
import 'curl.dart';

/// Builds a shareable Markdown document from a request + its response,
/// for API documentation. Secrets are masked: Authorization, Cookie and
/// other credential headers of the request and the response, credential
/// query parameters and form fields, and any of [secrets], the values of
/// secret variables.
///
/// Everything the request or the server supplied is escaped or fenced, so a
/// header or body holding Markdown or HTML stays text when the document is
/// rendered.
String buildMarkdownDoc(
  RequestModel r,
  ResponseData res, {
  Set<String> secrets = const {},
}) => maskSecrets(_buildMarkdownDoc(r, res), secrets);

/// [text] with every occurrence of [secrets] replaced by a mask. Values
/// shorter than 4 characters are left alone (they would mask too much).
String maskSecrets(String text, Set<String> secrets) {
  var out = text;
  final sorted = secrets.where((s) => s.length >= 4).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final s in sorted) {
    out = out.replaceAll(s, _mask);
  }
  return out;
}

String _buildMarkdownDoc(RequestModel r, ResponseData res) {
  final b = StringBuffer();
  final url = maskUrlQuery(r.url);
  final title = r.name == 'Untitled request' ? url : r.name;
  b.writeln('# ${mdText(title)}\n');
  b.writeln('**${mdText(r.method.toUpperCase())}** ${mdCode(url)}\n');
  if (res.error == null) {
    b.writeln(
      '${mdCode('${res.statusCode} ${res.statusMessage}')} · '
      '${res.durationMs} ms · ${res.sizeBytes} bytes\n',
    );
  } else {
    b.writeln('> Request failed: ${mdText(res.error!)}\n');
  }

  b.writeln('## Request\n');
  final params = r.params.where((p) => p.enabled && p.key.isNotEmpty).toList();
  if (params.isNotEmpty) {
    b.writeln('### Query parameters\n');
    b.writeln('| Name | Value |\n|---|---|');
    for (final p in params) {
      b.writeln(
        '| ${mdCell(p.key)} | ${mdCell(maskParamValue(p.key, p.value))} |',
      );
    }
    b.writeln();
  }

  final headers = r.headers
      .where((h) => h.enabled && h.key.isNotEmpty)
      .toList();
  // The header the auth helper adds: its name, and its value masked.
  final authLine = switch (r.authType) {
    AuthType.bearer => ('Authorization', 'Bearer $_mask'),
    AuthType.basic => ('Authorization', 'Basic $_mask'),
    AuthType.apiKey when r.apiKeyInHeader && r.apiKeyName.isNotEmpty => (
      r.apiKeyName,
      _mask,
    ),
    _ => null,
  };
  if (headers.isNotEmpty || authLine != null) {
    b.writeln('### Headers\n');
    b.writeln('| Name | Value |\n|---|---|');
    for (final h in headers) {
      b.writeln(
        '| ${mdCell(h.key)} | ${mdCell(_headerValue(h.key, h.value))} |',
      );
    }
    if (authLine != null) {
      b.writeln('| ${mdCell(authLine.$1)} | ${authLine.$2} |');
    }
    b.writeln();
  }

  if (r.bodyType != BodyType.none) {
    b.writeln('### Body (${r.bodyType.label})\n');
    if (r.bodyType == BodyType.formUrlEncoded) {
      b.writeln('| Field | Value |\n|---|---|');
      for (final f in r.formFields.where(
        (f) => f.enabled && f.key.isNotEmpty,
      )) {
        b.writeln(
          '| ${mdCell(f.key)} | ${mdCell(maskParamValue(f.key, f.value))} |',
        );
      }
      b.writeln();
    } else {
      final lang = switch (r.bodyType) {
        BodyType.json => 'json',
        BodyType.xml => 'xml',
        BodyType.graphql => 'graphql',
        _ => '',
      };
      b.writeln('${mdFence(r.body, lang)}\n');
      if (r.bodyType == BodyType.graphql &&
          r.graphqlVariables.trim().isNotEmpty) {
        b.writeln('GraphQL variables:\n');
        b.writeln('${mdFence(r.graphqlVariables, 'json')}\n');
      }
    }
  }

  b.writeln('### cURL\n');
  b.writeln('${mdFence(toCurl(_masked(r)), 'sh')}\n');

  if (res.error == null) {
    b.writeln('## Response\n');
    if (res.headers.isNotEmpty) {
      b.writeln('### Headers\n');
      b.writeln('| Name | Value |\n|---|---|');
      final entries = res.headers.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      for (final e in entries) {
        // Set-Cookie and token headers of the response are credentials too.
        final values = [for (final v in e.value) _headerValue(e.key, v)];
        b.writeln('| ${mdCell(e.key)} | ${mdCell(values.join(', '))} |');
      }
      b.writeln();
    }
    b.writeln('### Body\n');
    var body = res.bodyText;
    try {
      body = const JsonEncoder.withIndent('  ').convert(jsonDecode(body));
    } catch (_) {}
    const cap = 200 * 1024;
    final truncated = body.length > cap;
    if (truncated) body = body.substring(0, cap);
    final isJson = (res.contentType ?? '').contains('json');
    // The fence outgrows any run of backticks in the body, so the body
    // cannot close it and continue as Markdown or HTML.
    b.writeln(mdFence(body.isEmpty ? '(empty)' : body, isJson ? 'json' : ''));
    if (truncated) b.writeln('\n_Body truncated at 200 KB._');
  }

  b.writeln(
    '\n---\n_Generated by ApiWorkbench on '
    '${DateTime.now().toString().substring(0, 16)}._',
  );
  return b.toString();
}

const _mask = '••••••';

/// A header value as the document shows it: masked when the header carries
/// a credential (Authorization, Cookie, Set-Cookie, X-Auth-Token, API keys).
String _headerValue(String name, String value) =>
    isSensitiveHeader(name) ? maskHeaderValue(value) : value;

/// Copy of the request with secrets removed so the cURL block is shareable.
RequestModel _masked(RequestModel r) {
  final c = r.clone();
  if (c.bearerToken.isNotEmpty) c.bearerToken = _mask;
  if (c.basicPassword.isNotEmpty) c.basicPassword = _mask;
  if (c.apiKeyValue.isNotEmpty) c.apiKeyValue = _mask;
  c.url = maskUrlQuery(c.url);
  for (final h in c.headers) {
    h.value = _headerValue(h.key, h.value);
  }
  for (final p in c.params) {
    p.value = maskParamValue(p.key, p.value);
  }
  for (final f in c.formFields) {
    if (!f.isFile) f.value = maskParamValue(f.key, f.value);
  }
  return c;
}

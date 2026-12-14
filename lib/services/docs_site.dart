import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/models.dart';
import 'collection_docs.dart';

// A static, multi-page documentation site for a collection.
//
// Pure Dart (no Flutter), so the command-line runner can use it too. The
// functions return content; [writeDocsSite] and [zipDocsSite] put it on disk
// or into a .zip.
//
// Layout (flat, so every page links its neighbours with plain relative
// paths and the site works from a folder, from file:// and on any static
// host):
//
//   index.html              overview, auth, variables, environments, tree
//   folder-<name>.html      one page per folder
//   req-<name>.html         one page per request
//   style.css, site.js      shared styles and the small script
//   search-index.js         the search data (loaded with <script src>, which
//                           works from file:// where fetch() does not)

/// Builds the whole site for [c] as a map of relative path → file content.
///
/// - [secrets]: values to mask wherever they appear (`AppState.secretValues`).
/// - [environments]: only their variable names are shown, never values.
/// - [languages]: generator ids for the code samples; [defaultDocLanguages]
///   when null, [allDocLanguages] for every language, `[]` for none.
/// - [generatedAt]: shown in the footer; defaults to now.
Future<Map<String, String>> buildDocsSite(
  CollectionModel c, {
  Set<String> secrets = const {},
  List<EnvironmentModel> environments = const [],
  List<String>? languages,
  DateTime? generatedAt,
}) async {
  final samples = await buildCodeSamples(
    c,
    secrets: secrets,
    languages: languages,
  );
  final site = _Site(
    c,
    DocBuilder(c, secrets, samples: samples),
    environments,
    (generatedAt ?? DateTime.now()).toString().substring(0, 16),
  );
  return site.build();
}

/// A file-name-safe stem from [name]: lower-case ASCII letters, digits and
/// dashes; `collection` when nothing is left.
String docsStem(String name) {
  final stem = _slug(name, 60);
  return stem.isEmpty ? 'collection' : stem;
}

String _slug(String s, int max) {
  var out = s
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  if (out.length > max) {
    out = out.substring(0, max).replaceAll(RegExp(r'-+$'), '');
  }
  return out;
}

/// Writes [files] under [dir] (created when missing) and returns how many
/// were written. A path that is absolute or climbs out of [dir] throws an
/// [ArgumentError] before anything is written.
Future<int> writeDocsSite(Map<String, String> files, Directory dir) async {
  for (final path in files.keys) {
    _checkPath(path);
  }
  await dir.create(recursive: true);
  for (final e in files.entries) {
    final file = File('${dir.path}${Platform.pathSeparator}${e.key}');
    await file.parent.create(recursive: true);
    await file.writeAsString(e.value, encoding: utf8);
  }
  return files.length;
}

void _checkPath(String path) {
  final bad =
      path.isEmpty ||
      path.startsWith('/') ||
      path.contains('\\') ||
      path.contains(':') ||
      path.split('/').any((s) => s.isEmpty || s == '.' || s == '..');
  if (bad) throw ArgumentError.value(path, 'path', 'not a relative file path');
}

/// [files] as the bytes of a .zip archive. With [root] every entry sits in
/// that folder, so unpacking makes one directory. [modified] stamps the
/// entries (a fixed date by default, so the same input gives the same bytes).
Uint8List zipDocsSite(
  Map<String, String> files, {
  String? root,
  DateTime? modified,
}) {
  final when = modified ?? DateTime(2000);
  final year = (when.year.clamp(1980, 2107)) - 1980;
  final dosDate = (year << 9) | (when.month << 5) | when.day;
  final dosTime = (when.hour << 11) | (when.minute << 5) | (when.second ~/ 2);
  final out = BytesBuilder(copy: false);
  final central = BytesBuilder(copy: false);
  var count = 0;

  void u16(BytesBuilder b, int v) => b.add([v & 0xff, (v >> 8) & 0xff]);
  void u32(BytesBuilder b, int v) =>
      b.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]);

  for (final e in files.entries) {
    _checkPath(e.key);
    final name = utf8.encode(root == null ? e.key : '$root/${e.key}');
    final data = Uint8List.fromList(utf8.encode(e.value));
    final crc = _crc32(data);
    var packed = data;
    var method = 0;
    if (data.isNotEmpty) {
      final z = Uint8List.fromList(
        ZLibEncoder(raw: true, level: 6).convert(data),
      );
      if (z.length < data.length) {
        packed = z;
        method = 8;
      }
    }
    final offset = out.length;
    u32(out, 0x04034b50);
    u16(out, 20);
    u16(out, 0x0800); // names are UTF-8
    u16(out, method);
    u16(out, dosTime);
    u16(out, dosDate);
    u32(out, crc);
    u32(out, packed.length);
    u32(out, data.length);
    u16(out, name.length);
    u16(out, 0);
    out.add(name);
    out.add(packed);

    u32(central, 0x02014b50);
    u16(central, 20);
    u16(central, 20);
    u16(central, 0x0800);
    u16(central, method);
    u16(central, dosTime);
    u16(central, dosDate);
    u32(central, crc);
    u32(central, packed.length);
    u32(central, data.length);
    u16(central, name.length);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u32(central, 0);
    u32(central, offset);
    central.add(name);
    count++;
  }
  final cdOffset = out.length;
  final cd = central.takeBytes();
  out.add(cd);
  u32(out, 0x06054b50);
  u16(out, 0);
  u16(out, 0);
  u16(out, count);
  u16(out, count);
  u32(out, cd.length);
  u32(out, cdOffset);
  u16(out, 0);
  return out.takeBytes();
}

final List<int> _crcTable = () {
  final t = List<int>.filled(256, 0);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xedb88320 ^ (c >> 1) : c >> 1;
    }
    t[n] = c;
  }
  return t;
}();

int _crc32(List<int> data) {
  var c = 0xffffffff;
  for (final b in data) {
    c = _crcTable[(c ^ b) & 0xff] ^ (c >> 8);
  }
  return (c ^ 0xffffffff) & 0xffffffff;
}

// ---------------------------------------------------------------------------

class _Site {
  _Site(this.c, this.builder, this.environments, this.stamp);

  final CollectionModel c;
  final DocBuilder builder;
  final List<EnvironmentModel> environments;
  final String stamp;

  late final DocNode root = builder.tree();
  final Map<Object, String> _file = Map.identity();
  final Map<Object, DocNode> _parent = Map.identity();
  final Set<String> _used = {'index.html', 'style.css', 'site.js'};

  String m(String s) => builder.m(s);

  String _name(String prefix, String slug) {
    final base = slug.isEmpty ? 'item' : slug;
    var name = '$prefix$base.html';
    for (var i = 2; !_used.add(name.toLowerCase()); i++) {
      name = '$prefix$base-$i.html';
    }
    return name;
  }

  void _assign(DocNode node) {
    for (final child in node.children) {
      if (child is DocNode) {
        _file[child] = _name('folder-', _slug(child.path, 48));
        _parent[child] = node;
        _assign(child);
      } else if (child is RequestModel) {
        _file[child] = _name('req-', _slug(child.name, 48));
        _parent[child] = node;
      }
    }
  }

  int _count(DocNode n) =>
      n.children.fold(0, (sum, ch) => sum + (ch is DocNode ? _count(ch) : 1));

  Map<String, String> build() {
    _assign(root);
    final files = <String, String>{};
    final entries = <DocIndexEntry>[];

    void walk(DocNode node) {
      for (final child in node.children) {
        if (child is DocNode) {
          final meta = c.folders[child.path];
          entries.add(
            DocIndexEntry(
              title: m(child.name),
              url: '',
              description: _flat(meta?.description ?? ''),
              badge: '',
              folder: m(child.path),
              href: _file[child]!,
            ),
          );
          files[_file[child]!] = _folderPage(child);
          walk(child);
        } else if (child is RequestModel) {
          entries.add(builder.entryFor(child, _file[child]!));
          files[_file[child]!] = _requestPage(child);
        }
      }
    }

    walk(root);
    files['index.html'] = _indexPage();
    files['style.css'] = docCss;
    files['site.js'] = docJs;
    files['search-index.js'] =
        'window.DOCS_INDEX = ${safeScriptJson([for (final e in entries) e.toJson()])};\n';
    return files;
  }

  String _flat(String s) {
    final flat = m(s).replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.length <= 240 ? flat : '${flat.substring(0, 240)}...';
  }

  // -- pages ----------------------------------------------------------------

  String _indexPage() {
    final b = StringBuffer();
    for (final blk in builder.intro()) {
      renderDocBlockHtml(b, blk);
    }
    final envs = [
      for (final e in environments)
        if (e.variables.any((v) => v.key.isNotEmpty)) e,
    ];
    if (envs.isNotEmpty) {
      renderDocBlockHtml(
        b,
        DocTable(
          'Environments (variable names only)',
          const ['Environment', 'Variables'],
          [
            for (final e in envs)
              [
                m(e.name),
                [
                  for (final v in e.variables)
                    if (v.key.isNotEmpty) m(v.key),
                ].join(', '),
              ],
          ],
        ),
      );
    }
    b.writeln('<h2 id="contents">Contents</h2>');
    if (root.children.isEmpty) {
      b.writeln('<p class="para">This collection has no requests yet.</p>');
    } else {
      _fullTree(b, root);
    }
    return _page(
      title: m(c.name),
      current: root,
      crumbs: '',
      body: b.toString(),
    );
  }

  void _fullTree(StringBuffer b, DocNode node) {
    b.writeln('<ul class="kids">');
    for (final child in node.children) {
      if (child is DocNode) {
        b.writeln(
          '<li><strong><a href="${_file[child]}">${escapeHtml(m(child.name))}</a></strong> '
          '<span class="note">${_count(child)} request${_count(child) == 1 ? '' : 's'}</span>',
        );
        _fullTree(b, child);
        b.writeln('</li>');
      } else if (child is RequestModel) {
        b.writeln('<li>${_link(child)}${_urlNote(child)}</li>');
      }
    }
    b.writeln('</ul>');
  }

  String _urlNote(RequestModel r) {
    final url = maskUrlQuery(m(r.url));
    return url.isEmpty ? '' : ' <code class="url">${escapeHtml(url)}</code>';
  }

  String _link(RequestModel r) =>
      '<a href="${_file[r]}">${_badge(r)} ${escapeHtml(m(r.name))}</a>';

  String _badge(RequestModel r) {
    final badge = r.kind == RequestKind.http
        ? r.method.toUpperCase()
        : r.kind.badge;
    return '<span class="badge ${docBadgeClass(badge)}">${escapeHtml(badge)}</span>';
  }

  String _folderPage(DocNode node) {
    final b = StringBuffer();
    b.writeln('<h1 id="top">${escapeHtml(m(node.name))}</h1>');
    for (final blk in builder.folderBlocks(node.path)) {
      renderDocBlockHtml(b, blk);
    }
    b.writeln('<h2>In this folder</h2>');
    b.writeln('<ul class="kids">');
    for (final child in node.children) {
      if (child is DocNode) {
        b.writeln(
          '<li><strong><a href="${_file[child]}">${escapeHtml(m(child.name))}</a></strong> '
          '<span class="note">${_count(child)} request${_count(child) == 1 ? '' : 's'}</span></li>',
        );
      } else if (child is RequestModel) {
        b.writeln('<li>${_link(child)}${_urlNote(child)}</li>');
      }
    }
    b.writeln('</ul>');
    return _page(
      title: '${m(node.name)} - ${m(c.name)}',
      current: node,
      crumbs: _crumbs(node),
      body: b.toString(),
    );
  }

  String _requestPage(RequestModel r) {
    final b = StringBuffer();
    for (final blk in builder.requestBlocks(r)) {
      renderDocBlockHtml(b, blk);
    }
    return _page(
      title: '${m(r.name)} - ${m(c.name)}',
      current: r,
      crumbs: _crumbs(r),
      body: b.toString(),
    );
  }

  /// Collection › folder › folder, each linked, for [node]'s ancestors.
  String _crumbs(Object node) {
    final parts = <String>[];
    var p = _parent[node];
    while (p != null) {
      parts.insert(
        0,
        p == root
            ? '<a href="index.html">${escapeHtml(m(c.name))}</a>'
            : '<a href="${_file[p]}">${escapeHtml(m(p.name))}</a>',
      );
      p = _parent[p];
    }
    return '<p class="crumbs">${parts.join(' &rsaquo; ')}</p>';
  }

  // -- sidebar --------------------------------------------------------------

  static const _sideLimit = 60;

  String _sidebar(Object current) {
    final open = Set<Object>.identity();
    Object? at = current;
    while (at != null) {
      open.add(at);
      at = _parent[at];
    }
    open.add(root);
    final b = StringBuffer();
    b.writeln(
      '<div class="brand"><a href="index.html"${current == root ? ' aria-current="page"' : ''}>'
      '${escapeHtml(m(c.name))}</a></div>',
    );
    b.writeln(docSearchBox);
    b.writeln('<details open><summary>Browse</summary>');
    _side(b, root, open, current);
    b.writeln('</details>');
    return b.toString();
  }

  void _side(StringBuffer b, DocNode node, Set<Object> open, Object current) {
    // A long folder lists its first entries and whatever leads to the
    // current page; its own page has the rest.
    final kids = node.children;
    final shown = <Object>[];
    for (final k in kids) {
      if (shown.length < _sideLimit || open.contains(k)) shown.add(k);
    }
    b.writeln('<ul class="tree">');
    for (final k in shown) {
      if (k is DocNode) {
        final isOpen = open.contains(k);
        b.write(
          '<li class="folder"><a href="${_file[k]}"${identical(k, current) ? ' aria-current="page"' : ''}>'
          '${isOpen ? '&#9662;' : '&#9656;'} ${escapeHtml(m(k.name))}</a>',
        );
        if (isOpen) _side(b, k, open, current);
        b.writeln('</li>');
      } else if (k is RequestModel) {
        b.writeln(
          '<li><a href="${_file[k]}"${identical(k, current) ? ' aria-current="page"' : ''}>'
          '${_badge(k)} ${escapeHtml(m(k.name))}</a></li>',
        );
      }
    }
    if (shown.length < kids.length) {
      final more = node == root ? 'index.html' : _file[node];
      b.writeln(
        '<li class="note"><a href="$more">${kids.length - shown.length} more</a></li>',
      );
    }
    b.writeln('</ul>');
  }

  // -- shell ----------------------------------------------------------------

  String _page({
    required String title,
    required Object current,
    required String crumbs,
    required String body,
  }) {
    final requests = c.requests.length;
    return '''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>${escapeHtml(title)}</title>
<link rel="stylesheet" href="style.css">
<script src="search-index.js" defer></script>
<script src="site.js" defer></script>
</head>
<body>
<a class="skip" href="#content">Skip to content</a>
<div class="wrap">
<nav class="toc" aria-label="Collection">
${_sidebar(current)}</nav>
<main id="content">
$crumbs
$body<footer>$requests request${requests == 1 ? '' : 's'} &middot; generated by ApiWorkbench on ${escapeHtml(stamp)}</footer>
</main>
</div>
</body>
</html>
''';
  }
}

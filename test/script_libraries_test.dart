import 'dart:convert';
import 'dart:io';

import 'package:api_workbench/cli/cli.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/console_events.dart';
import 'package:api_workbench/services/executor.dart';
import 'package:api_workbench/services/http_service.dart';
import 'package:api_workbench/services/json_store.dart';
import 'package:api_workbench/services/scripting/engine_factory.dart';
import 'package:api_workbench/services/scripting/script_engine.dart';
import 'package:api_workbench/services/scripting/script_trust.dart';
import 'package:api_workbench/services/storage.dart';
import 'package:api_workbench/services/var_scopes.dart';
import 'package:api_workbench/services/version_history.dart';
import 'package:api_workbench/services/workspace.dart';
import 'package:api_workbench/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/temp_dir.dart';

/// `pm.require`: a collection's own script libraries.
void main() {
  late ScriptEngine engine;

  setUpAll(() {
    final e = createScriptEngine();
    expect(e, isNotNull, reason: 'the QuickJS library must load in tests');
    engine = e!;
  });
  tearDownAll(() => engine.dispose());

  Future<ScriptOutcome> run(
    String code, {
    Map<String, String> libraries = const {},
    List<ScriptSource>? scripts,
  }) => engine.run(
    scripts ?? [ScriptSource(code, 'Request R')],
    ScriptContext(
      phase: ScriptPhase.preRequest,
      request: RequestModel(name: 'R', url: 'https://api.test/x'),
      scopes: VarScopes(),
      info: const ScriptInfo(requestName: 'R', requestId: 'r1'),
      timeoutMs: 5000,
      libraries: libraries,
    ),
  );

  List<String> logs(ScriptOutcome o) => [for (final l in o.logs) l.message];

  group('pm.require', () {
    test('loads module.exports and exports.x', () async {
      final out = await run(
        '''
const math = pm.require('math');
const greet = pm.require('@team/greet');
console.log(math.add(2, 3), greet.hello('Ada'), typeof greet.default);
''',
        libraries: {
          'math': 'module.exports = { add: (a, b) => a + b };',
          '@team/greet':
              'exports.hello = (n) => "Hello " + n;\n'
              'exports.default = function () {};',
        },
      );
      expect(out.error, isNull);
      expect(logs(out), ['5 Hello Ada function']);
    });

    test('a library runs once per script run and is shared', () async {
      final out = await run(
        '',
        scripts: [
          const ScriptSource(
            'globalThis.first = pm.require("counter");',
            'Collection C',
          ),
          const ScriptSource(
            'const again = pm.require("counter");\n'
                'console.log(again === globalThis.first, again.loads);',
            'Request R',
          ),
        ],
        libraries: {
          'counter':
              'globalThis.__loads = (globalThis.__loads || 0) + 1;\n'
              'module.exports = { loads: globalThis.__loads };',
        },
      );
      expect(out.error, isNull);
      expect(logs(out), ['true 1']);
    });

    test('libraries can require each other, cycles included', () async {
      final out = await run(
        '''
const a = pm.require('a');
console.log(a.name, a.b.name, a.b.sawA);
''',
        libraries: {
          'a':
              'exports.name = "a";\n'
              'exports.b = pm.require("b");',
          'b':
              'const a = pm.require("a");\n'
              // a is half built: its exports so far, not a loop.
              'exports.name = "b";\n'
              'exports.sawA = a.name;',
        },
      );
      expect(out.error, isNull);
      expect(logs(out), ['a b a']);
    });

    test('libraries use the bundled modules through require()', () async {
      final out = await run(
        'console.log(pm.require("util").chunk([1, 2, 3, 4], 2).length);',
        libraries: {
          'util':
              'const _ = require("lodash");\n'
              'module.exports = { chunk: (l, n) => _.chunk(l, n) };',
        },
      );
      expect(out.error, isNull);
      expect(logs(out), ['2']);
    });

    test('an unknown name lists the libraries there are', () async {
      final out = await run(
        'pm.require("nope");',
        libraries: {'math': '', 'auth': ''},
      );
      expect(out.error, contains("pm.require('nope')"));
      expect(out.error, contains('Its libraries: math, auth.'));
      final none = await run('pm.require("nope");');
      expect(none.error, contains('It has no libraries'));
      expect(none.error, contains('Use require() for bundled modules'));
    });

    test('a library that does not compile or throws says so', () async {
      final bad = await run(
        'pm.require("broken");',
        libraries: {'broken': 'module.exports = {'},
      );
      expect(
        bad.error,
        contains("pm.require('broken'): the library does not compile"),
      );

      final throws = await run(
        '''
try { pm.require('boom'); } catch (e) { console.log('first: ' + e.message); }
try { pm.require('boom'); } catch (e) { console.log('again: ' + e.message); }
''',
        libraries: {'boom': 'throw new Error("not ready");'},
      );
      expect(throws.error, isNull);
      // Not cached when it throws: the second call runs it again.
      expect(logs(throws), ['first: not ready', 'again: not ready']);
    });
  });

  group('the collection holds them', () {
    test('JSON round-trip, and old or odd JSON', () {
      final c = CollectionModel(
        name: 'Libs',
        libraries: {'a': 'exports.x = 1;', '@s/b': ''},
      );
      final back = CollectionModel.fromJson(
        jsonDecode(jsonEncode(c.toJson())) as Map<String, dynamic>,
      );
      expect(back.libraries, {'a': 'exports.x = 1;', '@s/b': ''});
      expect(back.libraries.keys, ['a', '@s/b'], reason: 'order kept');

      expect(
        CollectionModel(name: 'Old').toJson(),
        isNot(contains('libraries')),
      );
      expect(CollectionModel.fromJson({'name': 'Old'}).libraries, isEmpty);
      final odd = CollectionModel.fromJson({
        'name': 'Odd',
        'libraries': {'ok': 'x', 'num': 1, ' ': 'blank', 'list': []},
      });
      expect(odd.libraries, {'ok': 'x'});
      expect(
        CollectionModel.fromJson({
          'name': 'L',
          'libraries': ['x'],
        }).libraries,
        isEmpty,
      );
    });

    test('workspace export and version history keep them', () async {
      final c = CollectionModel(name: 'Libs', libraries: {'a': 'exports.x=1;'});
      final ws = parseWorkspaceJson(buildWorkspaceJson([c], const []));
      expect(ws.collections.single.libraries, {'a': 'exports.x=1;'});
      final snap = (await CollectionHistory(_MemoryStore()).snapshotNow(c))!;
      expect(snap.toCollection().libraries, {'a': 'exports.x=1;'});
    });

    test('the consent question counts them', () {
      final c = CollectionModel(
        name: 'Imported',
        untrusted: true,
        testScript: 'pm.require("a");',
        libraries: {'a': '', 'b': ''},
        requests: [RequestModel(name: 'R')],
      );
      final q = scriptConsentQuestion(c, c.requests)!;
      expect(q.scripts, 1);
      expect(q.libraries, 2);
    });
  });

  group('trust', () {
    late HttpServer server;
    late String base;
    late HttpService http;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.write('{"ok":true}');
        await req.response.close();
      });
      http = HttpService();
    });
    tearDown(() async {
      http.dispose();
      await server.close(force: true);
    });

    CollectionModel collection({required bool untrusted}) => CollectionModel(
      name: 'Libs',
      untrusted: untrusted,
      libraries: {'flag': 'globalThis.__ran = true; module.exports = 42;'},
      requests: [
        RequestModel(
          name: 'R',
          url: '$base/x',
          testScript:
              'pm.test("library", () => pm.expect(pm.require("flag")).to.equal(42));',
        ),
      ],
    );

    test('a trusted collection runs its libraries', () async {
      final c = collection(untrusted: false);
      final res = await RequestExecutor(http, engine: engine).execute(
        c.requests.single,
        ExecContext(scopes: VarScopes(), collection: c),
      );
      expect(res.scriptError, isNull);
      expect(res.scriptTests.single.pass, isTrue);
    });

    test('an untrusted one runs no library, as no script', () async {
      final c = collection(untrusted: true);
      final res = await RequestExecutor(http, engine: engine).execute(
        c.requests.single,
        ExecContext(scopes: VarScopes(), collection: c),
      );
      expect(res.scriptTests, isEmpty);
      expect(res.logs.single.level, ConsoleLevel.warn);
      expect(res.logs.single.message, contains('Scripts were not run'));
    });

    test(
      'importing into a collection brings libraries and asks first',
      () async {
        final dir = await Directory.systemTemp.createTemp('aw_libs_state_');
        final storage = Storage(overrideDir: dir);
        final state = AppState(storage: storage);
        addTearDown(() async {
          await state.flushPending();
          await storage.flush();
          await deleteTempDir(dir);
        });
        while (!state.loaded) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        final target = state.addCollection('Mine')
          ..libraries['shared'] = 'module.exports = "mine";';
        expect(target.untrusted, isFalse);
        state.addToCollection(target, [
          CollectionModel(
            name: 'Theirs',
            libraries: {'shared': 'module.exports = "theirs";', 'extra': ''},
            requests: [RequestModel(name: 'Plain')],
          ),
        ]);
        expect(target.libraries, {
          'shared': 'module.exports = "mine";',
          'extra': '',
        });
        expect(target.untrusted, isTrue);
      },
    );
  });

  test('the CLI loads libraries from the collection file', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response.write('{"id": 7}');
      await req.response.close();
    });
    final dir = await Directory.systemTemp.createTemp('aw_libs_cli_');
    addTearDown(() async {
      await server.close(force: true);
      await deleteTempDir(dir);
    });
    final ws = File(p.join(dir.path, 'ws.json'))
      ..writeAsStringSync(
        buildWorkspaceJson([
          CollectionModel(
            name: 'Libs',
            libraries: {'check': 'module.exports = (id) => id === 7;'},
            requests: [
              RequestModel(
                name: 'R',
                url: 'http://127.0.0.1:${server.port}/x',
                testScript:
                    'pm.test("id", () => pm.expect('
                    'pm.require("check")(pm.response.json().id)).to.equal(true));',
              ),
            ],
          ),
        ], const []),
      );
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runCli(
      ['run', ws.path],
      out: out,
      err: err,
      engineFactory: createScriptEngine,
      // Unicode glyphs on every platform (Windows Terminal sets this).
      env: const {'WT_SESSION': 'test'},
      isTerminal: false,
    );
    expect(code, 0, reason: '$out\n$err');
    expect('$out', contains('✓ id'));
  });
}

class _MemoryStore implements JsonStore {
  final _docs = <String, String>{};

  @override
  Future<Object?> readJson(String name) async {
    final t = _docs[name];
    return t == null ? null : jsonDecode(t);
  }

  @override
  Future<void> writeJson(String name, Object data) async {
    _docs[name] = jsonEncode(data);
  }
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:api_workbench/models/models.dart';
import 'package:api_workbench/services/sound_service.dart';

void main() {
  group('sound rule resolution', () {
    final rules = {
      '2xx': 'tada',
      '4xx': 'fail',
      '404': 'custom404.mp3',
      '5xx': '',
      'error': 'alarm',
    };

    test('exact code beats the class rule', () {
      expect(soundIdFor(rules, 404), 'custom404.mp3');
      expect(soundIdFor(rules, 400), 'fail');
    });

    test('empty rule means silence, transport errors use error rule', () {
      expect(soundIdFor(rules, 500), isNull);
      expect(soundIdFor(rules, 0, isError: true), 'alarm');
      expect(soundIdFor(rules, 200), 'tada');
      expect(soundIdFor(rules, 301), isNull); // no 3xx rule set
    });
  });

  group('myinstants URL extraction', () {
    test('direct audio URLs pass through', () {
      expect(
        extractAudioUrl('https://x.com/a/faaak.mp3'),
        'https://x.com/a/faaak.mp3',
      );
    });

    test('instant page HTML yields the media URL', () {
      const html =
          '<html><button class="small-button" '
          "onclick=\"play('/media/sounds/fbi-open-up.mp3', ...)\">"
          '</button></html>';
      expect(
        extractAudioUrl(
          html,
          pageUrl: 'https://www.myinstants.com/en/instant/fbi',
        ),
        'https://www.myinstants.com/media/sounds/fbi-open-up.mp3',
      );
    });

    test('pages without audio return null', () {
      expect(extractAudioUrl('<html>nothing here</html>'), isNull);
    });

    test('absolute og:audio URLs are found', () {
      const html =
          '<meta property="og:audio" '
          'content="https://www.myinstants.com/media/sounds/sad-violin.mp3">';
      expect(
        extractAudioUrl(html),
        'https://www.myinstants.com/media/sounds/sad-violin.mp3',
      );
    });
  });

  group('sound library', () {
    test('import file persists and reloads; delete removes it', () async {
      final tmp = await Directory.systemTemp.createTemp('awb_sounds');
      addTearDown(() => tmp.delete(recursive: true));
      final clip = File('${tmp.path}/meme.wav');
      await clip.writeAsBytes(List.filled(64, 0));

      final lib = SoundService(overrideDir: tmp);
      final s = await lib.importFile(clip.path, name: 'Faaak');
      expect(lib.custom.single.name, 'Faaak');
      expect(await lib.resolvePath(s.id), isNotNull);

      final lib2 = SoundService(overrideDir: tmp);
      await lib2.load();
      expect(lib2.custom.single.name, 'Faaak');

      await lib2.delete(lib2.custom.single);
      expect(lib2.custom, isEmpty);
      final lib3 = SoundService(overrideDir: tmp);
      await lib3.load();
      expect(lib3.custom, isEmpty);
    });
  });

  group('settings', () {
    test('chaos mode round trip keeps rules', () {
      final s = AppSettings(chaosMode: true)..chaosRules['404'] = 'x.mp3';
      final back = AppSettings.fromJson(s.toJson());
      expect(back.chaosMode, isTrue);
      expect(back.chaosRules['404'], 'x.mp3');
      expect(back.chaosRules['2xx'], 'tada');
    });

    test('defaults: chaos mode off with the builtin rule set', () {
      final s = AppSettings.fromJson({});
      expect(s.chaosMode, isFalse);
      expect(s.chaosRules, defaultChaosRules());
    });

    test('the defaults are the sounds of our own', () {
      final r = defaultChaosRules();
      expect(r['200'], 'mission_passed');
      expect(r['404'], 'fail');
      expect(r.values.where((v) => v.startsWith('meme_')), isEmpty);
    });

    test('every default rule points at a bundled builtin', () {
      final ids = builtinSounds.map((b) => b.$1).toSet();
      for (final v in defaultChaosRules().values) {
        expect(ids, contains(v), reason: 'rule sound $v missing');
      }
    });

    test('both legacy default sets migrate; custom sets are untouched', () {
      for (final legacy in legacyChaosRuleSets) {
        final s = AppSettings.fromJson({'chaosRules': legacy});
        expect(
          s.chaosRules,
          defaultChaosRules(),
          reason: 'legacy set upgraded',
        );
      }
      final custom = {'2xx': 'mycustom.mp3'};
      final s2 = AppSettings.fromJson({'chaosRules': custom});
      expect(s2.chaosRules, custom);
    });

    test('customized settings that name a removed clip play our own sound', () {
      final ids = builtinSounds.map((b) => b.$1).toSet();
      final s = AppSettings.fromJson({
        'chaosMode': true,
        'chaosRules': {
          '404': 'meme_404',
          '500': 'meme_418', // a clip moved to another code
          '2xx': 'meme_200',
          '201': 'mycustom.mp3',
          '4xx': 'fail',
          '204': '', // silenced by the user
        },
      });
      expect(s.chaosMode, isTrue);
      expect(s.chaosRules, {
        '404': 'fail',
        '500': 'kettle',
        '2xx': 'mission_passed',
        '201': 'mycustom.mp3',
        '4xx': 'fail',
        '204': '',
      });
      expect(ids, contains(soundIdFor(s.chaosRules, 500)));
    });

    test('every removed clip has a sound of our own', () {
      final ids = builtinSounds.map((b) => b.$1).toSet();
      const codes = [
        200, 201, 204, 302, 304, 400, 401, 403, 404, 405, 408, //
        409, 410, 418, 422, 429, 500, 501, 502, 503, 504, 505,
      ];
      expect(codes, hasLength(22));
      for (final code in codes) {
        expect(ids, contains(currentSoundId('meme_$code')), reason: '$code');
        // Rules that reach playback unmigrated work the same way.
        expect(ids, contains(soundIdFor({'$code': 'meme_$code'}, code)));
      }
      // An imported sound keeps its id, whatever it is called.
      expect(currentSoundId('meme_mine'), 'meme_mine');
      expect(currentSoundId('mycustom.mp3'), 'mycustom.mp3');
    });

    test('the app bundles only the sounds it lists', () {
      final files = Directory('assets/sounds')
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path.replaceAll(r'\', '/'));
      expect(files, unorderedEquals([
        for (final (_, _, file) in builtinSounds) 'assets/sounds/$file',
      ]));
    });
  });

  test('every bundled sound asset exists with a valid header', () {
    for (final (id, _, file) in builtinSounds) {
      final f = File('assets/sounds/$file');
      expect(f.existsSync(), isTrue, reason: '$file missing');
      final head = f.openSync().readSync(3);
      if (file.endsWith('.wav')) {
        expect(
          String.fromCharCodes(f.openSync().readSync(4)),
          'RIFF',
          reason: '$file not RIFF',
        );
      } else {
        final isMp3 =
            String.fromCharCodes(head) == 'ID3' ||
            (head[0] == 0xFF && (head[1] & 0xE0) == 0xE0);
        expect(isMp3, isTrue, reason: '$file ($id) is not mp3');
      }
    }
  });
}

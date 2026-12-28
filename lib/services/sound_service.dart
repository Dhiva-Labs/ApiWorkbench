import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import 'codegen/literals.dart' show psQuote;


/// One playable sound: a bundled original or a user-imported meme clip.
class SoundInfo {
  SoundInfo({required this.id, required this.name, this.builtin = false});

  final String id;
  String name;
  final bool builtin;
}

/// (id, display name, bundled asset file under assets/sounds/). All of them
/// are made by tool/gen_sounds.dart.
const builtinSounds = [
  ('head_out', '🏃 Imma head out — 301', 'head_out.wav'),
  ('tada', 'Ta-da! (2xx)', 'tada.wav'),
  ('whoosh', 'Whoosh (3xx)', 'whoosh.wav'),
  ('fail', 'Womp womp trombone (4xx)', 'fail.wav'),
  ('dramatic', 'Dramatic strings (5xx)', 'dramatic.wav'),
  ('alarm', 'Siren (network errors)', 'alarm.wav'),
  ('mission_passed', 'Mission passed', 'mission_passed.wav'),
  ('boom_applause', 'Boom + applause', 'boom_applause.wav'),
  ('crickets', 'Crickets', 'crickets.wav'),
  ('slide_whistle', 'Slide whistle', 'slide_whistle.wav'),
  ('ding', 'Notification ding', 'ding.wav'),
  ('bruh', 'Bruh', 'bruh.wav'),
  ('access_denied', 'Access denied', 'access_denied.wav'),
  ('open_up', 'Open up knocks', 'open_up.wav'),
  ('nope', 'Nope', 'nope.wav'),
  ('thinking', 'Thinking music', 'thinking.wav'),
  ('metal_pipe', 'Metal pipe', 'metal_pipe.wav'),
  ('its_gone', 'And it\'s gone', 'its_gone.wav'),
  ('kettle', 'Tea kettle', 'kettle.wav'),
  ('task_failed', 'Task failed successfully', 'task_failed.wav'),
  ('this_is_fine', 'This is fine + boom', 'this_is_fine.wav'),
  ('construction', 'Construction', 'construction.wav'),
  ('record_scratch', 'Record scratch', 'record_scratch.wav'),
  ('flatline', 'Flatline', 'flatline.wav'),
  ('phone_ring', 'Phone ringing', 'phone_ring.wav'),
  ('retro_startup', 'Retro startup', 'retro_startup.wav'),
];

/// Resolves which sound id applies to a response. Exact code rules win,
/// then the status class ('4xx'), then 'error' for transport failures.
String? soundIdFor(Map<String, String> rules, int status, {bool isError = false}) {
  String? pick(String key) {
    final v = rules[key];
    return (v == null || v.isEmpty) ? null : currentSoundId(v);
  }

  if (isError || status <= 0) return pick('error');
  return pick('$status') ?? pick('${status ~/ 100}xx');
}

/// Extracts a direct audio URL from myinstants.com page HTML (or returns the
/// input when it already points at an audio file).
String? extractAudioUrl(String urlOrHtml, {String? pageUrl}) {
  final direct = RegExp(r'\.(mp3|wav|ogg|m4a)(\?.*)?$', caseSensitive: false);
  if (direct.hasMatch(urlOrHtml.trim()) && !urlOrHtml.contains('\n')) {
    return urlOrHtml.trim();
  }
  final m = RegExp("['\"(]/?(media/sounds/[^'\")]+\\.(?:mp3|wav|ogg|m4a))")
      .firstMatch(urlOrHtml);
  if (m != null) {
    final base = Uri.tryParse(pageUrl ?? 'https://www.myinstants.com');
    return Uri.parse(
            'https://${base?.host ?? 'www.myinstants.com'}/${m.group(1)}')
        .toString();
  }
  // Absolute audio URLs (e.g. og:audio meta tags).
  final abs = RegExp(r'https?://[^\s' '"' r"'()<>]+\.(?:mp3|wav|ogg|m4a)",
          caseSensitive: false)
      .firstMatch(urlOrHtml);
  return abs?.group(0);
}

/// The file extension to store an imported sound under: [raw] lowercased
/// when it is 1-5 letters or digits, else `mp3`. The extension becomes part
/// of the stored file name, and a URL (or a path) can put anything there.
String safeSoundExtension(String? raw) {
  final ext = (raw ?? '').trim().toLowerCase();
  return RegExp(r'^[a-z0-9]{1,5}$').hasMatch(ext) ? ext : 'mp3';
}

/// The extension after the last `.` of the last segment of [pathOrUrl]'s
/// path (null when it has none).
String? _extensionOf(String pathOrUrl) {
  final last = pathOrUrl.split(RegExp(r'[\\/]')).last;
  final dot = last.lastIndexOf('.');
  return dot < 0 ? null : last.substring(dot + 1);
}

/// The PowerShell command that plays [path] on Windows. MediaPlayer lives in
/// WPF's PresentationCore, which PowerShell does not load by default: without
/// Add-Type, New-Object fails and nothing plays. The path is quoted as a
/// PowerShell string literal ([psQuote] also handles the typographic quotes
/// PowerShell reads as quotes), so a file name cannot end the string and run
/// code.
String windowsPlayCommand(String path) =>
    'Add-Type -AssemblyName PresentationCore;'
    '\$p=New-Object System.Windows.Media.MediaPlayer;'
    '\$p.Open(${psQuote(path)});\$p.Play();Start-Sleep 4';

/// Stores user sounds on disk and plays clips with whatever the platform
/// offers (no extra native audio dependency needed).
class SoundService {
  SoundService({Directory? overrideDir}) : _override = overrideDir;

  final Directory? _override;
  Directory? _dir;
  final List<SoundInfo> custom = [];
  bool _loaded = false;

  List<SoundInfo> get all => [
        for (final (id, name, _) in builtinSounds)
          SoundInfo(id: id, name: name, builtin: true),
        ...custom,
      ];

  Future<Directory> _base() async {
    if (_dir != null) return _dir!;
    final root = _override ?? await getApplicationSupportDirectory();
    _dir = await Directory('${root.path}/apiworkbench/sounds')
        .create(recursive: true);
    return _dir!;
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final f = File('${(await _base()).path}/sounds.json');
      if (!await f.exists()) return;
      final list = jsonDecode(await f.readAsString()) as List<dynamic>;
      custom
        ..clear()
        ..addAll(list.map((e) => SoundInfo(
            id: e['id'] as String, name: e['name'] as String? ?? 'sound')));
    } catch (_) {}
  }

  Future<void> _persist() async {
    final f = File('${(await _base()).path}/sounds.json');
    await f.writeAsString(jsonEncode([
      for (final s in custom) {'id': s.id, 'name': s.name},
    ]));
  }

  /// Copies a local audio file into the library.
  Future<SoundInfo> importFile(String path, {String? name}) async {
    await load();
    final src = File(path);
    final ext = safeSoundExtension(_extensionOf(path));
    final id = 'u${DateTime.now().millisecondsSinceEpoch}.$ext';
    await src.copy('${(await _base()).path}/$id');
    final info = SoundInfo(
        id: id, name: name ?? path.split(Platform.pathSeparator).last);
    custom.add(info);
    await _persist();
    return info;
  }

  /// Downloads a sound the user pointed at — a direct audio URL or a
  /// myinstants.com page (the audio link is extracted from the HTML).
  Future<SoundInfo> importUrl(String url, {String? name}) async {
    await load();
    final dio = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 30)));
    var audioUrl = extractAudioUrl(url);
    if (audioUrl == null) {
      final page = await dio.get<String>(url,
          options: Options(responseType: ResponseType.plain));
      audioUrl = extractAudioUrl(page.data ?? '', pageUrl: url);
    }
    if (audioUrl == null) {
      throw Exception('No audio file found at that URL.');
    }
    final resp = await dio.get<List<int>>(audioUrl,
        options: Options(responseType: ResponseType.bytes));
    final bytes = resp.data ?? [];
    if (bytes.isEmpty) throw Exception('The audio download was empty.');
    if (bytes.length > 10 * 1024 * 1024) {
      throw Exception('That file is over 10 MB — pick a short clip.');
    }
    final ext = safeSoundExtension(
      _extensionOf(Uri.tryParse(audioUrl)?.path ?? audioUrl),
    );
    final id = 'u${DateTime.now().millisecondsSinceEpoch}.$ext';
    await File('${(await _base()).path}/$id').writeAsBytes(bytes);
    final fallback = Uri.parse(audioUrl).pathSegments.last;
    final info = SoundInfo(id: id, name: name ?? fallback);
    custom.add(info);
    await _persist();
    return info;
  }

  Future<void> delete(SoundInfo s) async {
    custom.remove(s);
    try {
      await File('${(await _base()).path}/${s.id}').delete();
    } catch (_) {}
    await _persist();
  }

  /// Returns a playable file path for a sound id, extracting bundled
  /// assets to disk on first use.
  Future<String?> resolvePath(String id) async {
    final dir = await _base();
    for (final (bid, _, file) in builtinSounds) {
      if (bid == id) {
        final f = File('${dir.path}/builtin_${file.split('/').last}');
        if (!await f.exists()) {
          final data = await rootBundle.load('assets/sounds/$file');
          await f.writeAsBytes(data.buffer.asUint8List());
        }
        return f.path;
      }
    }
    final f = File('${dir.path}/$id');
    return await f.exists() ? f.path : null;
  }

  Future<void> playForStatus(Map<String, String> rules, int status,
      {bool isError = false}) async {
    final id = soundIdFor(rules, status, isError: isError);
    if (id == null) return;
    await play(id);
  }

  Future<void> play(String id) async {
    try {
      final path = await resolvePath(id);
      if (path == null) return;
      await _playFile(path);
    } catch (_) {
      // Fun mode must never break a request.
    }
  }

  // ---------------- platform playback ----------------

  static const _channel = MethodChannel('apiworkbench/sound');
  String? _linuxPlayer;

  Future<void> _playFile(String path) async {
    if (Platform.isAndroid || Platform.isIOS) {
      await _channel.invokeMethod('play', {'path': path});
      return;
    }
    if (Platform.isMacOS) {
      await Process.start('afplay', [path]);
      return;
    }
    if (Platform.isWindows) {
      await Process.start('powershell', [
        '-NoProfile',
        '-c',
        windowsPlayCommand(path),
      ]);
      return;
    }
    // Linux: first available player that handles common formats.
    _linuxPlayer ??= await _detectLinuxPlayer();
    if (_linuxPlayer == null) return;
    final args = switch (_linuxPlayer!) {
      'ffplay' => ['-nodisp', '-autoexit', '-loglevel', 'quiet', path],
      'gst-play-1.0' => ['--quiet', path],
      _ => [path],
    };
    await Process.start(_linuxPlayer!, args);
  }

  Future<String?> _detectLinuxPlayer() async {
    // Order favours players that decode mp3 (imported meme clips).
    for (final p in ['gst-play-1.0', 'ffplay', 'mpv', 'pw-play', 'paplay', 'aplay']) {
      final r = await Process.run('which', [p]);
      if (r.exitCode == 0) return p;
    }
    return null;
  }
}

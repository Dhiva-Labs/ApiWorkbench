import 'dart:io';

import 'package:api_workbench/services/scripting/script_assets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/temp_dir.dart';

/// The standalone command-line archive has no Flutter bundle around it, so
/// the files the script engine reads must be in the archive, where the
/// program looks for them.
void main() {
  final sep = Platform.pathSeparator;

  test('the program looks for its script files next to its bin folder', () {
    final exe = ['opt', 'apiworkbench-cli', 'bin'].join(sep);
    final dirs = scriptAssetCandidates(
      exe,
      env: 'from-env',
      currentDir: 'work',
    );
    final packaged = [exe, '..', 'assets', 'js'].join(sep);
    expect(dirs, contains(packaged));
    expect(dirs.first, 'from-env', reason: 'the variable wins');
    expect(
      dirs.indexOf(packaged),
      lessThan(dirs.indexOf(['work', 'assets', 'js'].join(sep))),
      reason: 'what ships with the program beats the current directory',
    );
    expect(
      scriptAssetCandidates(exe, preferred: 'asked').first,
      'asked',
      reason: 'an explicit folder comes first',
    );
  });

  test(
    'tool/package_cli.sh puts the script files in the archive',
    () async {
      final dir = await Directory.systemTemp.createTemp('aw_cli_pack_');
      addTearDown(() => deleteTempDir(dir));
      // A stand-in for the compiled program: the script only packs it.
      final cli = Directory('${dir.path}/cli/bin')..createSync(recursive: true);
      File('${cli.path}/apiworkbench-cli').writeAsStringSync('#!/bin/sh\n');
      Process.runSync('chmod', ['+x', '${cli.path}/apiworkbench-cli']);
      Directory('${dir.path}/cli/lib').createSync();
      File('${dir.path}/cli/lib/libquickjs_ffi.so').writeAsStringSync('lib');

      final packed = await Process.run(
        'bash',
        ['tool/package_cli.sh', '${dir.path}/cli', '${dir.path}/out'],
        environment: {'VERSION': '0.0.0', 'ARCH': 'x64'},
      );
      expect(packed.exitCode, 0, reason: '${packed.stdout}${packed.stderr}');

      const name = 'apiworkbench-cli-0.0.0-linux-x64';
      final unpacked = await Process.run('tar', [
        '-xzf',
        '${dir.path}/out/$name.tar.gz',
        '-C',
        dir.path,
      ]);
      expect(unpacked.exitCode, 0, reason: '${unpacked.stderr}');
      final root = '${dir.path}/$name';
      for (final f in [
        'bin/apiworkbench-cli',
        'lib/libquickjs_ffi.so',
        'LICENSE',
        'README.txt',
        // The licences of the bundled libraries travel with them.
        'assets/js/LICENSES.md',
        for (final js in scriptModuleFiles.values) 'assets/js/$js',
      ]) {
        expect(File('$root/$f').existsSync(), isTrue, reason: '$f is missing');
      }
      // The folder the program looks in, seen from its bin folder.
      expect(
        scriptAssetCandidates('$root/bin'),
        contains('$root/bin/../assets/js'),
      );
      expect(
        File('$root/bin/../assets/js/sandbox.js').readAsStringSync(),
        File('assets/js/sandbox.js').readAsStringSync(),
      );
    },
    skip: Platform.isLinux ? null : 'the Linux archive is packed on Linux',
  );

  test('tool/package_cli.ps1 packs the same script files', () {
    // The Windows script cannot run here; it must at least copy the folder
    // the program reads.
    final ps1 = File('tool/package_cli.ps1').readAsStringSync();
    expect(ps1, contains(r"Join-Path $root 'assets\js'"));
    expect(ps1, contains("'*.js'"));
    expect(ps1, contains("'LICENSES.md'"));
  });
}

import 'dart:io';

import 'package:api_workbench/cli/version.dart';
import 'package:api_workbench/services/store_page.dart';
import 'package:api_workbench/ui/settings/about_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

StorePage? page(
  String os, {
  Map<String, String> env = const {},
  String exe = '/usr/bin/apiworkbench',
  String? installer,
}) => storePageFor(
  os: os,
  environment: env,
  executable: exe,
  androidInstaller: installer,
);

void main() {
  group('the right page for each way of installing', () {
    test('snap', () {
      final p = page(
        'linux',
        env: {'SNAP_NAME': 'apiworkbench', 'SNAP': '/snap/apiworkbench/12'},
      )!;
      expect(p.uri.toString(), 'https://snapcraft.io/apiworkbench');
      expect(p.label, 'Rate on the Snap Store');
    });

    test('another snap that starts the app is not our snap', () {
      expect(
        page('linux', env: {'SNAP_NAME': 'code', 'SNAP': '/snap/code/1'}),
        githubPage,
      );
    });

    test('.deb, Flatpak, tarball and self-built on Linux', () {
      expect(page('linux'), githubPage);
      expect(
        page('linux', env: {'FLATPAK_ID': 'com.dhivalabs.api_workbench'}),
        githubPage,
      );
      expect(
        page('linux', exe: '/home/u/apiworkbench/apiworkbench'),
        githubPage,
      );
    });

    test('Microsoft Store', () {
      final p = page(
        'windows',
        exe:
            r'C:\Program Files\WindowsApps\Dhiva-Labs.ApiWorkbench_1.7.0.0_x64__abcdefghjkmnp\apiworkbench.exe',
      )!;
      expect(
        p.uri.toString(),
        'ms-windows-store://review/?ProductId=9MZGQ4264T1D',
      );
      expect(p.label, 'Rate in the Microsoft Store');
    });

    test('portable and self-built on Windows', () {
      expect(
        page('windows', exe: r'C:\Tools\ApiWorkbench\apiworkbench.exe'),
        githubPage,
      );
      expect(
        page(
          'windows',
          exe:
              r'C:\Program Files\WindowsApps\Other.App_1.0.0.0_x64__abcdefghjkmnp\x.exe',
        ),
        githubPage,
        reason: 'another package\'s folder is not ours',
      );
    });

    test('Google Play, and Android from anywhere else', () {
      expect(
        page('android', installer: 'com.android.vending')!.uri.toString(),
        'https://play.google.com/store/apps/details?id=com.dhivalabs.api_workbench',
      );
      expect(page('android'), isNull, reason: 'unknown source: no link');
      expect(page('android', installer: 'com.example.files'), isNull);
    });

    test('macOS, and systems the app does not know', () {
      expect(page('macos'), githubPage);
      expect(page('ios'), isNull);
      expect(page('fuchsia'), isNull);
    });
  });

  test('the ids are the ones the packages are built with', () {
    final root = Directory.current.path;
    // Line by line: a Windows checkout ends its lines differently.
    List<String> lines(String path) => [
      for (final l in File('$root/$path').readAsLinesSync()) l.trim(),
    ];
    expect(lines('snap/snapcraft.yaml'), contains('name: $snapName'));
    expect(lines('pubspec.yaml'), contains('identity_name: $msixIdentity'));
    final gradle = Directory('$root/android/app')
        .listSync()
        .whereType<File>()
        .firstWhere((f) => f.path.contains('build.gradle'));
    expect(
      gradle.readAsStringSync(),
      contains('applicationId = "$playPackage"'),
    );
    expect(
      File('$root/README.md').readAsStringSync(),
      contains(githubPage.uri.toString()),
    );
  });

  group('in Settings', () {
    Future<List<Uri>> pump(
      WidgetTester t,
      StorePage? p, {
      bool fail = false,
    }) async {
      final opened = <Uri>[];
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AboutSection(
              page: Future.value(p),
              open: (u) async {
                opened.add(u);
                if (fail) throw const OSError('no browser');
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      return opened;
    }

    testWidgets('shows the version and one link that opens the page', (
      t,
    ) async {
      final opened = await pump(t, githubPage);
      expect(find.text('ApiWorkbench $cliVersion'), findsOneWidget);
      final link = find.widgetWithText(TextButton, 'Star on GitHub');
      expect(link, findsOneWidget);
      // Reachable and usable from the keyboard.
      final handle = t.ensureSemantics();
      expect(
        t.getSemantics(link),
        matchesSemantics(
          label: 'Star on GitHub',
          isButton: true,
          isFocusable: true,
          hasEnabledState: true,
          isEnabled: true,
          hasTapAction: true,
          hasFocusAction: true,
        ),
      );
      handle.dispose();
      await t.tap(link);
      await t.pump();
      expect(opened, [githubPage.uri]);
    });

    testWidgets('shows only the version when the source is unknown', (t) async {
      await pump(t, null);
      expect(find.text('ApiWorkbench $cliVersion'), findsOneWidget);
      expect(find.byType(TextButton), findsNothing);
    });

    testWidgets('a page that cannot be opened shows no error', (t) async {
      await pump(t, githubPage, fail: true);
      await t.tap(find.byType(TextButton));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    });
  });

  test('nothing outside Settings mentions rating or stars', () {
    final words = RegExp(r'Rate (on|in) |Star on GitHub|AboutSection\(');
    final allowed = {
      'lib/services/store_page.dart',
      'lib/ui/settings/about_section.dart',
      'lib/ui/app_menu.dart', // the Settings dialog, which holds the section
    };
    final found = <String>[];
    for (final f in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      final path = f.path.replaceAll(r'\', '/');
      if (!path.endsWith('.dart') || allowed.contains(path)) continue;
      if (words.hasMatch(f.readAsStringSync())) found.add(path);
    }
    expect(found, isEmpty);
    expect(
      'AboutSection('.allMatches(
        File('lib/ui/app_menu.dart').readAsStringSync(),
      ),
      hasLength(1),
      reason: 'once, in the Settings dialog',
    );
  });
}

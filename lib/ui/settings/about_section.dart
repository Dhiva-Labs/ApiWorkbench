import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../cli/version.dart';
import '../../services/store_page.dart';

/// The app's name and version, and one quiet link to rate it.
///
/// It lives in Settings only. Nothing reminds anyone of it: no pop-up,
/// badge or counter anywhere else, and nothing is recorded when it is
/// used.
class AboutSection extends StatefulWidget {
  const AboutSection({super.key, this.page, this.open});

  /// The page to link to; found from the running copy when null.
  final Future<StorePage?>? page;

  /// Opens the page; the system's browser or store when null.
  final Future<void> Function(Uri uri)? open;

  @override
  State<AboutSection> createState() => _AboutSectionState();
}

class _AboutSectionState extends State<AboutSection> {
  late final Future<StorePage?> _page = widget.page ?? _find();

  static Future<StorePage?> _find() async {
    String? installer;
    if (Platform.isAndroid) {
      try {
        installer = await const MethodChannel(
          'apiworkbench/app',
        ).invokeMethod<String>('installer');
      } catch (_) {
        // An older shell without this call: the source stays unknown.
      }
    }
    return storePageFor(
      os: Platform.operatingSystem,
      environment: Platform.environment,
      executable: Platform.resolvedExecutable,
      androidInstaller: installer,
    );
  }

  Future<void> _open(Uri uri) async {
    try {
      await (widget.open ??
          (u) => launchUrl(u, mode: LaunchMode.externalApplication))(uri);
    } catch (_) {
      // No browser, no store app or no network: nothing to report here.
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<StorePage?>(
      future: _page,
      builder: (context, snap) {
        final page = snap.data;
        return Wrap(
          spacing: 12,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const Text('ApiWorkbench $cliVersion'),
            if (page != null)
              TextButton.icon(
                onPressed: () => _open(page.uri),
                icon: Icon(
                  page == githubPage
                      ? Icons.star_border
                      : Icons.rate_review_outlined,
                  size: 16,
                ),
                label: Text(page.label),
              ),
          ],
        );
      },
    );
  }
}

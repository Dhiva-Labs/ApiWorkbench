/// Where "Rate ApiWorkbench" leads: the page of the store this copy was
/// installed from. Copies that did not come from a store get the project's
/// GitHub page instead, and a copy whose source cannot be told gets
/// nothing.
library;

class StorePage {
  const StorePage(this.label, this.uri);

  /// The words on the link.
  final String label;
  final Uri uri;

  @override
  String toString() => '$label → $uri';
}

/// Identifiers as the stores know this app (see snap/snapcraft.yaml,
/// android/app/build.gradle.kts and msix_config in pubspec.yaml).
const snapName = 'apiworkbench';
const playPackage = 'com.dhivalabs.api_workbench';
const msixIdentity = 'Dhiva-Labs.ApiWorkbench';

/// The app's product id in the Microsoft Store.
const microsoftStoreId = '9MZGQ4264T1D';

final githubPage = StorePage(
  'Star on GitHub',
  Uri.parse('https://github.com/Dhiva-Labs/ApiWorkbench'),
);

/// The page for a copy running on [os] (`Platform.operatingSystem`).
///
/// [environment] and [executable] are the process's own; [androidInstaller]
/// is the package that installed the app on Android, when known.
StorePage? storePageFor({
  required String os,
  required Map<String, String> environment,
  required String executable,
  String? androidInstaller,
}) {
  switch (os) {
    case 'linux':
      // snapd sets both for every program it starts from a snap.
      if (environment['SNAP_NAME'] == snapName &&
          (environment['SNAP'] ?? '').isNotEmpty) {
        return StorePage(
          'Rate on the Snap Store',
          Uri.parse('https://snapcraft.io/$snapName'),
        );
      }
      // .deb, Flatpak, the tarball and self-built copies.
      return githubPage;
    case 'windows':
      // A Store install runs from a folder named after the package:
      // ...\WindowsApps\<identity>_<version>_<arch>_<resource>_<publisher>\
      final fromStore = RegExp(
        '[\\\\/]WindowsApps[\\\\/]${RegExp.escape(msixIdentity)}_',
        caseSensitive: false,
      ).hasMatch(executable);
      if (fromStore) {
        return StorePage(
          'Rate in the Microsoft Store',
          Uri.parse('ms-windows-store://review/?ProductId=$microsoftStoreId'),
        );
      }
      // The portable zip and self-built copies.
      return githubPage;
    case 'android':
      if (androidInstaller == 'com.android.vending') {
        return StorePage(
          'Rate on Google Play',
          Uri.parse(
            'https://play.google.com/store/apps/details?id=$playPackage',
          ),
        );
      }
      // Installed some other way, or the system would not say.
      return null;
    case 'macos':
      return githubPage;
    default:
      return null;
  }
}

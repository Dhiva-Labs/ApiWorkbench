import 'dart:io';

/// Loads one bundled script file by its asset key (`assets/js/chai.js`).
/// The app passes `rootBundle.loadString`; plain Dart reads files.
typedef ScriptAssetLoader = Future<String> Function(String key);

/// Where the bundled script files live, relative to the package root.
const scriptAssetDir = 'assets/js';

/// Module name (`require('chai')`, `__awLoad('sandbox')`) to file name in
/// [scriptAssetDir]. The sandbox must load; a missing library only makes
/// its `require()` fail.
const scriptModuleFiles = {
  'sandbox': 'sandbox.js',
  'chai': 'chai.js',
  'lodash': 'lodash.min.js',
  'crypto-js': 'crypto-js.js',
  'moment': 'moment.min.js',
  'uuid': 'uuid.min.js',
  'tv4': 'tv4.js',
  'ajv': 'ajv.min.js',
  'handlebars': 'handlebars.min.js',
};

/// Environment variable naming a folder with the script files, for a CLI
/// installed away from the app bundle.
const scriptAssetsEnvironmentVariable = 'APIWORKBENCH_SCRIPT_ASSETS';

/// The first folder holding `sandbox.js`: [preferred], then
/// [scriptAssetsEnvironmentVariable], then the Flutter bundle around the
/// executable (the app itself, or the CLI in the bundle's `bin` folder),
/// then `assets/js` next to the standalone CLI's `bin` folder, then
/// `assets/js` under the current directory and above the running script (a
/// source checkout).
String? findScriptAssetDir([String? preferred]) {
  final sep = Platform.pathSeparator;
  final candidates = scriptAssetCandidates(
    File(Platform.resolvedExecutable).parent.path,
    preferred: preferred,
    env: Platform.environment[scriptAssetsEnvironmentVariable],
    currentDir: Directory.current.path,
    scriptDir: Platform.script.scheme == 'file'
        ? File.fromUri(Platform.script).parent.parent.path
        : null,
  );
  for (final dir in candidates) {
    if (File('$dir${sep}sandbox.js').existsSync()) return dir;
  }
  return null;
}

/// The folders [findScriptAssetDir] tries, in order, for an executable in
/// [exeDir]. What ships with the program comes before the current
/// directory, so an installed CLI never picks up the `assets/js` of the
/// project it is run in.
List<String> scriptAssetCandidates(
  String exeDir, {
  String? preferred,
  String? env,
  String? currentDir,
  String? scriptDir,
}) {
  final sep = Platform.pathSeparator;
  String join(List<String> parts) => parts.join(sep);
  final exe = exeDir;
  const flutterAssets = ['flutter_assets', 'assets', 'js'];
  return [
    ?preferred,
    if (env != null && env.isNotEmpty) env,
    join([exe, 'data', ...flutterAssets]), // Linux and Windows app
    join([exe, '..', 'data', ...flutterAssets]), // CLI in <bundle>/bin
    join([
      exe,
      '..',
      'Frameworks',
      'App.framework',
      'Resources',
      ...flutterAssets,
    ]),
    join([exe, 'Frameworks', 'App.framework', ...flutterAssets]), // iOS
    // The standalone CLI archive: bin/, lib/ and assets/js side by side.
    join([exe, '..', 'assets', 'js']),
    join([exe, 'assets', 'js']),
    if (currentDir != null) join([currentDir, 'assets', 'js']),
    if (scriptDir != null) join([scriptDir, 'assets', 'js']),
  ];
}

/// A loader reading `assets/js/<file>` keys from [dir].
ScriptAssetLoader fileAssetLoader(String dir) => (key) {
  final name = key.split('/').last;
  return File('$dir${Platform.pathSeparator}$name').readAsString();
};

import 'dart:io';

import 'package:path/path.dart' as p;

import '../services/assertions.dart' show wantsContract;
import '../services/contract_check.dart';
import '../services/openapi_contract.dart';
import '../services/openapi_fetch.dart';
import '../services/prepared_request.dart' show RequestBuildException;
import '../services/request_builder.dart' show FileReadPolicy;
import 'errors.dart';
import 'loader.dart';
import 'options.dart';
import 'version.dart';

/// The spec "Matches the OpenAPI spec" checks use in a run: `--openapi`,
/// else the run's own file when it is an OpenAPI document. Null when no
/// check needs one. When none can be had, the checks are skipped with the
/// reason, never passed or failed.
///
/// `--openapi` is read like a request body file: inside the working
/// directory unless `--insecure-file-read`. Warnings go to [warnings] and
/// [err]. Throws [InputError] for a file that cannot be read or is not a
/// spec.
Future<ContractSpec?> loadRunContract(
  RunOptions o,
  LoadedRun input, {
  required List<String> warnings,
  required StringSink err,
}) async {
  void warn(String w) {
    final line = 'warning: $w';
    warnings.add(line);
    err.writeln(line);
  }

  final needed = o.contract || input.requests.any(wantsContract);
  final given = o.openapi;
  if (given != null) {
    final String path;
    try {
      path =
          FileReadPolicy.current?.resolve(given, 'The OpenAPI file') ?? given;
    } on RequestBuildException catch (e) {
      throw InputError(e.message);
    }
    final spec = await _load(path, given, warn);
    if (!needed) {
      warn(
        '--openapi was given, but no request has a "Matches the OpenAPI '
        'spec" test; add --contract to check every response.',
      );
    }
    return spec;
  }
  if (!needed) return null;
  if (input.fromOpenApi) return _load(o.file, o.file, warn);
  warn(
    o.contract
        ? '--contract needs a spec: pass --openapi <file>. The contract '
              'checks are skipped.'
        : 'some requests have a "Matches the OpenAPI spec" test, but there '
              'is no spec: pass --openapi <file>. Those checks are skipped.',
  );
  return const ContractSpec.missing(
    'No OpenAPI spec: run $cliName with --openapi <file>.',
  );
}

Future<ContractSpec> _load(
  String path,
  String shown,
  void Function(String) warn,
) async {
  if (!File(path).existsSync()) {
    throw InputError('The OpenAPI file $shown does not exist.');
  }
  try {
    final bundle = await loadOpenApiFromFile(path);
    for (final n in bundle.notes) {
      warn('$shown: $n');
    }
    return ContractSpec(
      OpenApiContract(bundle.document),
      source: p.basename(path),
    );
  } on SpecFetchException catch (e) {
    throw InputError('$shown: ${e.message}');
  } on FormatException catch (e) {
    throw InputError('$shown: ${e.message}');
  }
}

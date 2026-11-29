import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

/// rw------- for files.
const _privateFile = 0x180;

/// rwx------ for directories.
const _privateDir = 0x1C0;

/// Writes [contents] to [file] so that a crash leaves either the old file
/// or the new one, never half of each, and so that on POSIX systems only
/// the owner can read it.
///
/// The bytes go to a sibling temporary file first; its permissions are
/// narrowed while it is still empty, and only then is it filled and renamed
/// over the target.
Future<void> writePrivateFile(File file, String contents) async {
  final dir = file.parent;
  if (!await dir.exists()) {
    await dir.create(recursive: true);
    _chmod(dir.path, _privateDir);
  }
  final tmp = File('${file.path}.tmp');
  await tmp.create();
  _chmod(tmp.path, _privateFile);
  await tmp.writeAsString(contents, flush: true);
  await tmp.rename(file.path);
}

/// Runs file operations one after another, so a write that is still on its
/// way to disk cannot land after the delete that was meant to follow it.
class SerialQueue {
  Future<void> _tail = Future<void>.value();

  /// Runs [job] after everything queued before it, whatever those did.
  Future<T> run<T>(Future<T> Function() job) {
    final result = _tail.then((_) => job());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }
}

/// Windows has no mode bits; files under the user's profile are already
/// private to the account by their inherited ACL.
bool _chmod(String path, int mode) {
  final libc = _libc;
  if (libc == null) return false;
  try {
    return libc.chmod(path, mode);
  } catch (_) {
    return false;
  }
}

final _Libc? _libc = _Libc.open();

/// `chmod(2)` through the C library already loaded in the process: `dart:io`
/// can read a file's mode but not set it.
class _Libc {
  _Libc._(this._chmod, this._malloc, this._free);

  final int Function(Pointer<Uint8>, int) _chmod;
  final Pointer<Uint8> Function(int) _malloc;
  final void Function(Pointer<Uint8>) _free;

  static _Libc? open() {
    if (Platform.isWindows) return null;
    try {
      final lib = DynamicLibrary.process();
      // mode_t is 16 bits on Apple platforms and 32 bits elsewhere.
      final chmod = Platform.isMacOS || Platform.isIOS
          ? lib.lookupFunction<
              Int32 Function(Pointer<Uint8>, Uint16),
              int Function(Pointer<Uint8>, int)
            >('chmod')
          : lib.lookupFunction<
              Int32 Function(Pointer<Uint8>, Uint32),
              int Function(Pointer<Uint8>, int)
            >('chmod');
      return _Libc._(
        chmod,
        lib.lookupFunction<
          Pointer<Uint8> Function(IntPtr),
          Pointer<Uint8> Function(int)
        >('malloc'),
        lib.lookupFunction<
          Void Function(Pointer<Uint8>),
          void Function(Pointer<Uint8>)
        >('free'),
      );
    } catch (_) {
      return null;
    }
  }

  bool chmod(String path, int mode) {
    final bytes = utf8.encode(path);
    final buffer = _malloc(bytes.length + 1);
    if (buffer == nullptr) return false;
    try {
      final view = buffer.asTypedList(bytes.length + 1);
      view.setAll(0, bytes);
      view[bytes.length] = 0;
      return _chmod(buffer, mode) == 0;
    } finally {
      _free(buffer);
    }
  }
}

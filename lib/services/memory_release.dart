import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

/// Asks the system's memory manager to hand unused memory back to the
/// system.
///
/// After a large response, a message flood or a load test, the memory the
/// app no longer uses mostly stays with the process: the C library keeps
/// freed blocks for reuse and never returns them by itself. On Linux one
/// call gives them back (89 MB of 470 in the measurement that led here).
///
/// Only Linux with the GNU C library is handled; everywhere else this
/// does nothing.
class MemoryRelease {
  MemoryRelease._();

  /// How long after the last [soon] the memory is released: closing five
  /// tabs in a row costs one call, not five.
  static Duration delay = const Duration(seconds: 2);

  /// Off under `flutter test`, where a timer left waiting fails the test
  /// that happened to close a tab; the tests of this class switch it on.
  static bool enabled = !Platform.environment.containsKey('FLUTTER_TEST');

  static Timer? _timer;
  static bool _running = false;

  /// How often memory was actually released; for tests.
  static int released = 0;

  /// Releases unused memory a moment from now, once, however often this
  /// is called in the meantime. Call it after something large was closed.
  static void soon() {
    if (!supported || !enabled) return;
    _timer?.cancel();
    _timer = Timer(delay, () => unawaited(now()));
  }

  /// Whether this platform can give memory back.
  static final bool supported = _find() != null;

  /// Releases unused memory now. Runs off the calling thread, because
  /// walking a large heap can take some milliseconds. Returns whether the
  /// system took any memory back.
  static Future<bool> now() async {
    _timer?.cancel();
    _timer = null;
    if (!supported || _running) return false;
    _running = true;
    try {
      final gave = await Isolate.run(_trim);
      released++;
      return gave;
    } catch (_) {
      return false;
    } finally {
      _running = false;
    }
  }

  static int Function(int)? _find() {
    if (!Platform.isLinux) return null;
    try {
      // Present in glibc; a build against another C library has no such
      // symbol, and the lookup throws.
      return DynamicLibrary.process()
          .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
            'malloc_trim',
          );
    } catch (_) {
      return null;
    }
  }

  static bool _trim() => (_find()?.call(0) ?? 0) == 1;
}

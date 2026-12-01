import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// rw------- for files.
const _privateFile = 0x180;

/// rwx------ for directories.
const _privateDir = 0x1C0;

const _permissionBits = 0x1FF;

/// The permission bits with set-user-ID, set-group-ID and sticky: what
/// chmod sets.
const _modeBits = 0xFFF;
const _groupWrite = 0x10;
const _othersWrite = 0x2;
const _sticky = 0x200;
const _typeBits = 0xF000;
const _regularFile = 0x8000;
const _directory = 0x4000;
const _link = 0xA000;
const _root = 0;

/// What `listxattr(2)` fails with on Linux for a file system that cannot
/// hold extended attributes, and so cannot hold an ACL (ENOTSUP and
/// EOPNOTSUPP are one number there).
const _notSupported = 95;

/// The most links one path may go through, as on Linux.
const _maxLinks = 40;

/// How many times a folder's mode is read with dart:io and the C library
/// before readings that disagree refuse the write. More than one, so a
/// chmod of the account's own that lands between two readings does not.
const _readAttempts = 3;

/// The moments inside [writePrivateFile] at which a test can look at what
/// is on disk.
enum PrivateWriteStep {
  /// The folder for this write exists and is still empty.
  folderCreated,

  /// The temporary file exists, empty, with whatever mode it was given.
  fileCreated,

  /// The temporary file has its final mode and is still empty.
  fileRestricted,

  /// The temporary file holds the contents and has not been renamed yet.
  fileWritten,
}

/// Writes [contents] to [file] so that a crash leaves either the old file
/// or the new one, never half of each, and so that on POSIX systems no
/// other account can read the new bytes at any moment.
///
/// On POSIX the bytes are written inside a folder made for this one write
/// next to [file], created by `mkdir(2)` with mode 0700 so it is private
/// from the instant it exists. The file in it is created exclusively, so a
/// name or link already there is never used, set to 0600 while still
/// empty, filled, and renamed over [file]; the folder sits in the same
/// directory, so the rename stays on one file system and is atomic. A file
/// created with the default umask and narrowed afterwards would not do:
/// another account could open it in between, and that handle would go on
/// reading whatever was written next.
///
/// All of that rests on nobody else being able to rename or replace the
/// write's folder. So on Linux and macOS [file]'s directory is first
/// resolved to a path with no links in it, which every later step uses,
/// and the write is refused if any link on the way belongs to an account
/// other than this one or root, since that account chooses where it
/// leads. The write is then refused unless the directory belongs to this
/// account or to root, and nobody else can write to it: not others, not a
/// group other than the account's own private one, and not anyone named
/// in a Linux ACL, unless the sticky bit stops them touching entries they
/// do not own. The owner is read through the C library: statx on Linux,
/// falling back to stat (glibc 2.33 and later, musl) and then to glibc's
/// older __xstat64 on x86-64 and ARM64. A reading must agree with the
/// mode dart:io reads; readings that keep disagreeing refuse the write.
/// Where no reader works at all, the directory's mode must let only its
/// owner write, and this account must be able to chmod it, which only its
/// owner can (and root, which is therefore refused there). Missing folders
/// are created with mode 0700. The write is also refused when the file
/// cannot be made 0600 and is not already ours and that narrow, as on a
/// file system without modes. Only the directory itself is checked, not
/// the real folders above it, and macOS ACLs are not read; keep the file
/// under folders that only you control, such as your home directory.
///
/// On Linux the directory is opened once its links are resolved, one folder
/// at a time from `/` without following a link at any of them, and the
/// checks and every later step reach it through that handle, as
/// `/proc/self/fd/<n>`. A folder on the way that was swapped for a link
/// after the path was resolved refuses the write. Whoever can write to a
/// folder above it can still rename it away and put another in its place,
/// but the write stays in the directory that was checked. macOS has no
/// `/proc`, so there the steps go by the path, and the write can land in
/// the newcomer.
///
/// On Android and iOS the directory is not checked: an app's own storage
/// is already closed to other apps, and the system's answers about owners
/// differ by version. The write's own folder, the exclusive create and
/// the 0600 mode are kept there.
///
/// Windows has no mode bits. There the bytes go to a sibling temporary
/// file that is renamed over [file], and they are as private as the
/// folder's inherited ACL makes them, which under the user's profile means
/// the account alone. None of the checks above apply there.
///
/// [observe] is for tests: on POSIX it is called at each
/// [PrivateWriteStep] with the write's folder and temporary file.
Future<void> writePrivateFile(
  File file,
  String contents, {
  void Function(PrivateWriteStep step, Directory folder, File temp)? observe,
}) async {
  final dir = file.parent;
  if (Platform.isWindows) {
    if (!await dir.exists()) await dir.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(contents, flush: true);
    await tmp.rename(file.path);
    return;
  }

  final libc = _libc;
  if (libc == null) {
    throw FileSystemException(
      'Cannot keep this file private: the C library is not available.',
      file.path,
    );
  }
  _createPrivateFolders(dir, libc);
  var real = dir;
  int? handle;
  if (!_appSandboxed) {
    // Every step from here names the folder by a path with no link in it,
    // so nobody can point the path elsewhere between two of them.
    real = _realFolder(dir, libc);
    PrivateFileTesting.folderResolved?.call(real);
    handle = _openFolder(real, libc, dir.path);
  }
  try {
    await _writeIn(file, real, handle, contents, libc, observe);
  } finally {
    if (handle != null) libc.close(handle);
  }
}

/// The steps of [writePrivateFile] from the folder check on, in [real],
/// [file]'s folder by a path with no links in it, or through [handle] when
/// that folder is open (see [_openFolder]). [observe] is told of every
/// folder and file by its path under [real], whichever way the steps reach
/// it.
Future<void> _writeIn(
  File file,
  Directory real,
  int? handle,
  String contents,
  _Libc libc,
  void Function(PrivateWriteStep step, Directory folder, File temp)? observe,
) async {
  final dir = file.parent;
  final name = file.uri.pathSegments.last;
  // /proc/self/fd/<n> is the open folder itself, wherever it has been moved
  // to since; its "." is the folder rather than the link to it.
  final at = handle == null ? real.path : '/proc/self/fd/$handle';
  if (!_appSandboxed) {
    _refuseSharedFolder(
      handle == null ? real : Directory('$at/.'),
      libc,
      dir.path,
    );
    PrivateFileTesting.folderChecked?.call(real);
  }
  final hex = _randomHex();
  final folder = Directory('$at/.$name.$hex.tmp');
  final shownFolder = Directory('${real.path}/.$name.$hex.tmp');
  // A name nobody can predict, and mkdir fails rather than reuse anything
  // already there, so a folder or link planted in advance is never used.
  if (!libc.mkdir(folder.path, _privateDir)) {
    throw FileSystemException(
      'Cannot create a private folder to write the file in. Check that '
      'this folder exists and that you can write to it.',
      dir.path,
    );
  }
  var ours = false;
  try {
    // The umask can only take bits away; put back any it took from the
    // owner. chmod works only for the owner, so it failing means the
    // folder is no longer the one mkdir made.
    final narrowed = libc.chmod(folder.path, _privateDir);
    final tmp = File('${folder.path}/$name');
    final shownTmp = File('${shownFolder.path}/$name');
    void step(PrivateWriteStep step) =>
        observe?.call(step, shownFolder, shownTmp);
    step(PrivateWriteStep.folderCreated);
    ours = narrowed && _isOurPrivateFolder(folder, libc);
    if (!ours) {
      throw FileSystemException(
        'Cannot keep this file private: the folder made for this write was '
        'replaced while it was in use. Check who else can write to this '
        'folder.',
        dir.path,
      );
    }
    // O_CREAT|O_EXCL: fails if anything has the name, a dangling link
    // included, and never follows one.
    await tmp.create(exclusive: true);
    step(PrivateWriteStep.fileCreated);
    _restrict(tmp, file, libc);
    step(PrivateWriteStep.fileRestricted);
    final raf = await tmp.open(mode: FileMode.writeOnly);
    try {
      await raf.writeString(contents);
      await raf.flush();
    } finally {
      await raf.close();
    }
    step(PrivateWriteStep.fileWritten);
    await tmp.rename('$at/$name');
  } finally {
    // Whatever replaced the folder is not ours to delete.
    if (ours) {
      try {
        await folder.delete(recursive: true);
      } on FileSystemException {
        // Left behind, but private to the owner like everything in it.
      }
    }
  }
}

/// Opens [real], a folder by a path with no links in it, so that the rest
/// of the write reaches it as `/proc/self/fd/<n>`. Renaming it, or a folder
/// above it, away and putting another in its place then no longer moves
/// the write into the newcomer. Null where that is not available (macOS,
/// which has no /proc; an architecture whose flags this package does not
/// know; a Linux without /proc), and the write goes by the path. Throws
/// when the folder cannot be opened: it was there a moment ago, so
/// something changed it, such as a folder on the way swapped for a link
/// (see [_Libc.openFolder]).
int? _openFolder(Directory real, _Libc libc, String shown) {
  if (!Platform.isLinux || !Directory('/proc/self/fd').existsSync()) {
    return null;
  }
  final handle = libc.openFolder(real.path);
  if (handle == null) return null;
  if (handle < 0) {
    throw FileSystemException(
      'Cannot keep this file private: its folder could not be opened. Try '
      'again, and check who else can rename the folders above it.',
      shown,
    );
  }
  // A sandbox can hide what an open handle leads to.
  if (!FileSystemEntity.isDirectorySync('/proc/self/fd/$handle/.')) {
    libc.close(handle);
    return null;
  }
  return handle;
}

/// Creates [dir] and every missing folder above it with mkdir(2) and mode
/// 0700, so none of them is wider than that for an instant.
void _createPrivateFolders(Directory dir, _Libc libc) {
  final missing = <Directory>[];
  for (var d = dir; !d.existsSync(); d = d.parent) {
    missing.add(d);
    if (d.parent.path == d.path) break;
  }
  for (final d in missing.reversed) {
    if (libc.mkdir(d.path, _privateDir)) {
      libc.chmod(d.path, _privateDir);
    } else if (!d.existsSync()) {
      throw FileSystemException(
        'Cannot create this folder. Check that you can write to the folder '
        'that holds it.',
        d.path,
      );
    }
  }
}

/// [dir] as an absolute path with no link, `.` or `..` left in it, which
/// the checks and every later step then use, so a link followed here
/// cannot be pointed elsewhere between two of them. Throws unless every
/// link on the way belongs to this account or to root: whoever else owns
/// one chooses where it leads when it is followed. Real folders above
/// [dir] are not checked.
Directory _realFolder(Directory dir, _Libc libc) {
  final uid = libc.uid();
  // The parts still to walk, the next one last.
  final pending = dir.absolute.path.split('/').reversed.toList();
  final resolved = <String>[];
  var links = 0;
  while (pending.isNotEmpty) {
    final part = pending.removeLast();
    if (part.isEmpty || part == '.') continue;
    // What is resolved so far has no links in it, so its parent is the
    // one its path names.
    if (part == '..') {
      if (resolved.isNotEmpty) resolved.removeLast();
      continue;
    }
    final path = '/${[...resolved, part].join('/')}';
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.link) {
      resolved.add(part);
      continue;
    }
    if (++links > _maxLinks) {
      throw FileSystemException(
        'Cannot keep this file private: the path to its folder goes through '
        "too many links, or a loop of them. Use the folder's real path.",
        dir.path,
      );
    }
    final reading = libc.stat(
      path,
      followLinks: false,
      accept: (found) => found.mode & _typeBits == _link,
    );
    final link = reading.found;
    if (link == null) {
      throw FileSystemException(
        reading.answered
            ? 'Cannot keep this file private: a link on the way to its '
                  'folder changed while it was being checked. Try again, '
                  "and use the folder's real path."
            : 'Cannot keep this file private: its folder is reached through '
                  'a link and the system cannot say who owns the link. Use '
                  "the folder's real path.",
        path,
      );
    }
    if (link.uid != uid && link.uid != _root) {
      throw FileSystemException(
        'Cannot keep this file private: its folder is reached through a '
        'link that belongs to another account, which can point it '
        "elsewhere. Use the folder's real path.",
        path,
      );
    }
    final target = Link(path).targetSync();
    if (target.startsWith('/')) resolved.clear();
    pending.addAll(target.split('/').reversed);
  }
  return Directory('/${resolved.join('/')}');
}

/// Throws unless only this account (and root) can rename or replace
/// entries in [dir], a path with no links in it. Anyone else who can could
/// swap the write's private folder for one of their own between two steps
/// and have the bytes written there. [shown] is the folder as the caller
/// named it, for messages.
void _refuseSharedFolder(Directory dir, _Libc libc, String shown) {
  final uid = libc.uid();
  var mode = 0;
  _Stat? found;
  var answered = false;
  // The C library's reading must agree with the mode dart:io reads, or it
  // was read from the wrong place or while the mode changed; either way
  // its owner cannot be trusted. The folder's owner can change the mode
  // between the two readings at will, so readings that keep disagreeing
  // refuse the write: they never count as having no reader.
  for (var attempt = 0; attempt < _readAttempts; attempt++) {
    final io = FileStat.statSync(dir.path);
    if (io.type != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Cannot keep this file private: its folder cannot be read. Check '
        'that it exists and is a folder you can open.',
        shown,
      );
    }
    mode = io.mode & 0xFFFF;
    final reading = libc.stat(
      dir.path,
      followLinks: false,
      accept: (found) => found.mode == mode,
    );
    found = reading.found;
    if (found != null || !reading.answered) break;
    answered = true;
  }
  if (found == null) {
    if (answered) {
      throw FileSystemException(
        "Cannot keep this file private: its folder's permissions changed "
        'while they were being checked. Try again, and check that no other '
        "account can change this folder's permissions.",
        shown,
      );
    }
    _refuseWithoutOwner(dir, mode, uid, libc, shown);
    return;
  }
  // The owner can change the folder's mode whenever it likes.
  if (found.uid != uid && found.uid != _root) {
    throw FileSystemException(
      'Cannot keep this file private: its folder belongs to another '
      'account, which can replace files in it. Use a folder that you own.',
      shown,
    );
  }
  if (mode & _sticky != 0) return;
  // With a Linux ACL, the group bits are its mask: group write then means
  // anyone the ACL names may have it too.
  if (mode & _othersWrite == 0 &&
      (mode & _groupWrite == 0 ||
          (libc.groupIsPrivate(found) &&
              libc.hasExtendedAcl(dir.path) == false))) {
    return;
  }
  throw FileSystemException(
    'Cannot keep this file private: other accounts can rename or replace '
    'files in its folder. Use a folder only you can write to, or remove '
    'their access with "chmod go-w" on this folder.',
    shown,
  );
}

/// The rule for a system where no reader can say who owns [dir]. Its mode
/// must let only the owner write, and that owner must be this account,
/// which chmod shows: it works only for a folder's owner and root, so
/// setting the mode the folder already has fails for a folder another
/// account owns, however that account flips its mode meanwhile. For root
/// it proves nothing, so root is refused.
void _refuseWithoutOwner(
  Directory dir,
  int mode,
  int uid,
  _Libc libc,
  String shown,
) {
  const othersMayWrite = _groupWrite | _othersWrite;
  final String? problem;
  if (mode & othersMayWrite != 0) {
    problem =
        'the folder lets others write to it. Use a folder only you can '
        'write to, or remove their access with "chmod go-w" on this folder.';
  } else if (uid == _root) {
    problem =
        'running as root this program cannot tell from the folder itself '
        'either. Run it as another account.';
  } else if (!libc.chmod(dir.path, mode & _modeBits)) {
    problem =
        'it may belong to another account, since this account cannot '
        "change its permissions. Use a folder that you own.";
  } else if (FileStat.statSync(dir.path).mode & othersMayWrite != 0) {
    // chmod worked, so the folder is ours; only a file system that
    // ignores modes leaves it wider than what was just set.
    problem =
        'the folder lets others write to it. Use a folder only you can '
        'write to, or remove their access with "chmod go-w" on this folder.';
  } else {
    problem = null;
  }
  if (problem == null) return;
  throw FileSystemException(
    'Cannot keep this file private: the system cannot say who owns its '
    'folder, and $problem',
    shown,
  );
}

/// Whether [folder] is still the 0700 folder this account made: not a link,
/// not another account's, and no wider. Called only after chmod on it
/// worked, which only its owner or root can do, so where no reader can say
/// who owns it that stands in for the owner. A reading that disagrees with
/// dart:io's means the folder changed after that chmod, and it is not used.
bool _isOurPrivateFolder(Directory folder, _Libc libc) {
  if (FileSystemEntity.typeSync(folder.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    return false;
  }
  final mode = FileStat.statSync(folder.path).mode & 0xFFFF;
  if (mode & _typeBits != _directory || mode & _permissionBits != _privateDir) {
    return false;
  }
  final reading = libc.stat(
    folder.path,
    followLinks: false,
    accept: (found) => found.mode == mode,
  );
  final found = reading.found;
  if (found != null) return found.uid == libc.uid();
  return !reading.answered;
}

/// Sets [tmp] to 0600, or throws unless it is already ours and no wider.
void _restrict(File tmp, File file, _Libc libc) {
  // chmod works only for the owner, so after it the mode is all there is
  // to check; a file system that ignores modes without failing can still
  // leave it wider. Without chmod (FAT, some network shares) the owner
  // has to be read.
  final bool private;
  if (libc.chmod(tmp.path, _privateFile)) {
    private = !_widerThanPrivate(FileStat.statSync(tmp.path).mode);
  } else {
    final mode = FileStat.statSync(tmp.path).mode & 0xFFFF;
    final found = libc
        .stat(
          tmp.path,
          followLinks: false,
          accept: (found) => found.mode == mode,
        )
        .found;
    private =
        found != null &&
        found.mode & _typeBits == _regularFile &&
        found.uid == libc.uid() &&
        !_widerThanPrivate(found.mode);
  }
  if (!private) {
    throw FileSystemException(
      'Cannot make this file readable by you alone. Keep it on a disk that '
      'supports Unix file permissions, such as one under your home folder.',
      file.path,
    );
  }
}

bool _widerThanPrivate(int mode) => mode & _permissionBits & ~_privateFile != 0;

/// The owner, group and mode of [path] as the C library reports them, or
/// null where it cannot say. With [via], only the reader of that name is
/// asked (see [posixStatReaders]). Exposed so tests can check the readings
/// the rules above depend on.
({int uid, int gid, int mode})? posixStat(
  String path, {
  bool followLinks = true,
  String? via,
}) => _libc?.stat(path, followLinks: followLinks, via: via).found;

/// The names of the ways this system's C library can read an owner, in
/// the order they are tried. Exposed for tests.
List<String> posixStatReaders() => [
  for (final reader in _libc?._readers ?? const <_StatReader>[]) reader.name,
];

/// Whether [path] has an ACL beyond its mode bits, as the rules above read
/// it, or null where that cannot be read. Exposed for tests.
bool? posixHasExtendedAcl(String path) => _libc?.hasExtendedAcl(path);

/// Changes how [writePrivateFile] sees the system, for tests only.
abstract final class PrivateFileTesting {
  /// When set, only the owner readers named here are used; empty means
  /// none works, as on a C library with no reader this package knows.
  static Set<String>? readers;

  /// When set, whether the app-storage rules of Android and iOS apply.
  static bool? appSandboxed;

  /// When set, called with the file's folder by its real path, before the
  /// folder is opened.
  static void Function(Directory folder)? folderResolved;

  /// When set, called with the file's folder once it has passed its
  /// checks, before anything is made in it.
  static void Function(Directory folder)? folderChecked;
}

bool get _appSandboxed =>
    PrivateFileTesting.appSandboxed ?? (Platform.isAndroid || Platform.isIOS);

String _randomHex() {
  final random = Random.secure();
  return [
    for (var i = 0; i < 8; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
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
final _Libc? _libc = _Libc.open();

/// The owner, group and mode of a path, as `stat(2)` reports them.
typedef _Stat = ({int uid, int gid, int mode});

/// What the owner readers made of a path: [found] is the first reading the
/// caller agreed with, and [answered] says whether any reader gave a
/// reading at all. A reader that answers with a reading the caller does
/// not agree with is no evidence that there is no reader.
typedef _Reading = ({_Stat? found, bool answered});

/// Where uid, gid and mode sit in the buffer a stat call fills.
typedef _StatLayout = ({int uid, int gid, int mode});

typedef _StatCall =
    int Function(Pointer<Uint8> path, Pointer<Uint8> buffer, bool follow);

/// One way to read a path's owner, and where its answer puts each field.
typedef _StatReader = ({String name, _StatCall call, _StatLayout layout});

typedef _PathBufferCall = int Function(Pointer<Uint8>, Pointer<Uint8>);

/// Bytes allocated for any stat buffer: statx needs 256, and the largest
/// `struct stat` read here is 144, so a reader whose layout is wrong still
/// writes inside it.
const _statBufferSize = 512;

/// `getpwuid_r` and `getgrgid_r`, which share a shape.
typedef _EntryCall =
    int Function(
      int id,
      Pointer<Uint8> entry,
      Pointer<Uint8> text,
      int size,
      Pointer<Uint8> result,
    );

/// Linux's `listxattr(2)`, which follows links.
typedef _ListCall =
    int Function(Pointer<Uint8> path, Pointer<Uint8> list, int size);

/// C library calls `dart:io` has no counterpart for: it can read a file's
/// mode but cannot set one or read its owner, and it creates folders with
/// whatever mode the umask leaves.
class _Libc {
  _Libc._(
    this._chmod,
    this._mkdir,
    this._malloc,
    this._free,
    this._getuid,
    this._getgid,
    this._getpwuid,
    this._getgrgid,
    this._readers,
    this._listxattr,
    this._errno,
    this._open,
    this._openat,
    this._close,
  );

  final int Function(Pointer<Uint8>, int) _chmod;
  final int Function(Pointer<Uint8>, int) _mkdir;
  final Pointer<Uint8> Function(int) _malloc;
  final void Function(Pointer<Uint8>) _free;
  final int Function() _getuid;
  final int Function() _getgid;
  final _EntryCall? _getpwuid;
  final _EntryCall? _getgrgid;
  final List<_StatReader> _readers;
  final _ListCall? _listxattr;
  final Pointer<Int32> Function()? _errno;
  final int Function(Pointer<Uint8>, int)? _open;
  final int Function(int, Pointer<Uint8>, int)? _openat;
  final int Function(int)? _close;

  static _Libc? open() {
    if (Platform.isWindows) return null;
    try {
      final lib = DynamicLibrary.process();
      final apple = Platform.isMacOS || Platform.isIOS;
      // mode_t is 16 bits on Apple platforms and 32 bits elsewhere.
      int Function(Pointer<Uint8>, int) withMode(String symbol) => apple
          ? lib.lookupFunction<
              Int32 Function(Pointer<Uint8>, Uint16),
              int Function(Pointer<Uint8>, int)
            >(symbol)
          : lib.lookupFunction<
              Int32 Function(Pointer<Uint8>, Uint32),
              int Function(Pointer<Uint8>, int)
            >(symbol);
      _EntryCall? entry(String symbol) => _optional(
        () =>
            lib.lookupFunction<
              Int32 Function(
                Uint32,
                Pointer<Uint8>,
                Pointer<Uint8>,
                Size,
                Pointer<Uint8>,
              ),
              _EntryCall
            >(symbol),
      );
      return _Libc._(
        withMode('chmod'),
        withMode('mkdir'),
        lib.lookupFunction<
          Pointer<Uint8> Function(IntPtr),
          Pointer<Uint8> Function(int)
        >('malloc'),
        lib.lookupFunction<
          Void Function(Pointer<Uint8>),
          void Function(Pointer<Uint8>)
        >('free'),
        lib.lookupFunction<Uint32 Function(), int Function()>('getuid'),
        lib.lookupFunction<Uint32 Function(), int Function()>('getgid'),
        entry('getpwuid_r'),
        entry('getgrgid_r'),
        apple ? _appleReaders(lib) : _linuxReaders(lib),
        // Apple's listxattr takes another argument and never shows ACLs.
        // Both are leaf calls, which skip the VM's switch into and out of
        // native code, so less of the VM's own work can run between
        // listxattr failing and errno being read.
        apple
            ? null
            : _optional(
                () =>
                    lib.lookupFunction<
                      IntPtr Function(Pointer<Uint8>, Pointer<Uint8>, Size),
                      _ListCall
                    >('listxattr', isLeaf: true),
              ),
        apple
            ? null
            : _optional(
                () =>
                    lib.lookupFunction<
                      Pointer<Int32> Function(),
                      Pointer<Int32> Function()
                    >('__errno_location', isLeaf: true),
              ),
        // open(2) is variadic, but with no mode argument a two-argument
        // call is the same on the Linux architectures [openFolder] knows.
        apple
            ? null
            : _optional(
                () =>
                    lib.lookupFunction<
                      Int32 Function(Pointer<Uint8>, Int32),
                      int Function(Pointer<Uint8>, int)
                    >('open'),
              ),
        // openat(2) likewise.
        apple
            ? null
            : _optional(
                () =>
                    lib.lookupFunction<
                      Int32 Function(Int32, Pointer<Uint8>, Int32),
                      int Function(int, Pointer<Uint8>, int)
                    >('openat'),
              ),
        apple
            ? null
            : _optional(
                () => lib
                    .lookupFunction<Int32 Function(Int32), int Function(int)>(
                      'close',
                    ),
              ),
      );
    } catch (_) {
      return null;
    }
  }

  /// The readers Linux C libraries offer, newest first.
  static List<_StatReader> _linuxReaders(DynamicLibrary lib) {
    final readers = <_StatReader>[];
    // statx's buffer has the same layout on every architecture (glibc
    // 2.28 and later, musl 1.2.5, Android 11).
    const atFdCwd = -100;
    const atSymlinkNoFollow = 0x100;
    // STATX_TYPE | STATX_MODE | STATX_UID | STATX_GID
    const wanted = 0x1 | 0x2 | 0x8 | 0x10;
    final statx = _optional(
      () =>
          lib.lookupFunction<
            Int32 Function(
              Int32,
              Pointer<Uint8>,
              Int32,
              Uint32,
              Pointer<Uint8>,
            ),
            int Function(int, Pointer<Uint8>, int, int, Pointer<Uint8>)
          >('statx'),
    );
    if (statx != null) {
      readers.add((
        name: 'statx',
        call: (path, buffer, follow) {
          final failed = statx(
            atFdCwd,
            path,
            follow ? 0 : atSymlinkNoFollow,
            wanted,
            buffer,
          );
          if (failed != 0) return failed;
          // stx_mask says which fields the file system filled in.
          return buffer.cast<Uint32>().value & wanted == wanted ? 0 : -1;
        },
        layout: (uid: 20, gid: 24, mode: 28),
      ));
    }
    // Before statx there is only `struct stat`, laid out per architecture
    // as the kernel fills it: these two are the 64-bit layouts of
    // asm/stat.h on x86-64 and asm-generic/stat.h on ARM64. Other
    // architectures get statx alone.
    final (layout, version) = switch (Abi.current()) {
      Abi.linuxX64 || Abi.androidX64 => ((uid: 28, gid: 32, mode: 24), 1),
      Abi.linuxArm64 || Abi.androidArm64 => ((uid: 24, gid: 28, mode: 16), 0),
      _ => (null, 0),
    };
    if (layout == null) return readers;
    _PathBufferCall? find(String symbol) => _optional(
      () =>
          lib.lookupFunction<
            Int32 Function(Pointer<Uint8>, Pointer<Uint8>),
            _PathBufferCall
          >(symbol),
    );
    // Exported by glibc 2.33 and later, musl and Android.
    final stat = find('stat');
    final lstat = find('lstat');
    if (stat != null && lstat != null) {
      readers.add((
        name: 'stat',
        call: (path, buffer, follow) => (follow ? stat : lstat)(path, buffer),
        layout: layout,
      ));
    }
    // glibc before 2.33 exports stat only as these, which take the
    // version of the struct they fill (_STAT_VER).
    int Function(int, Pointer<Uint8>, Pointer<Uint8>)? findVersioned(
      String symbol,
    ) => _optional(
      () =>
          lib.lookupFunction<
            Int32 Function(Int32, Pointer<Uint8>, Pointer<Uint8>),
            int Function(int, Pointer<Uint8>, Pointer<Uint8>)
          >(symbol),
    );
    final xstat = findVersioned('__xstat64');
    final lxstat = findVersioned('__lxstat64');
    if (xstat != null && lxstat != null) {
      readers.add((
        name: '__xstat64',
        call: (path, buffer, follow) =>
            (follow ? xstat : lxstat)(version, path, buffer),
        layout: layout,
      ));
    }
    return readers;
  }

  /// `stat(2)` and `lstat(2)` with 64-bit inodes, whose layout is the same
  /// on Intel and Apple silicon; Intel exports them with a suffix.
  static List<_StatReader> _appleReaders(DynamicLibrary lib) {
    _PathBufferCall? find(String symbol) {
      for (final name in ['$symbol\$INODE64', symbol]) {
        final found = _optional(
          () =>
              lib.lookupFunction<
                Int32 Function(Pointer<Uint8>, Pointer<Uint8>),
                _PathBufferCall
              >(name),
        );
        if (found != null) return found;
      }
      return null;
    }

    final stat = find('stat');
    final lstat = find('lstat');
    if (stat == null || lstat == null) return const [];
    return [
      (
        name: 'stat',
        call: (path, buffer, follow) => (follow ? stat : lstat)(path, buffer),
        layout: (uid: 16, gid: 20, mode: 4),
      ),
    ];
  }

  static T? _optional<T>(T Function() lookup) {
    try {
      return lookup();
    } on ArgumentError {
      return null;
    }
  }

  bool chmod(String path, int mode) =>
      _withPath(path, (p) => _chmod(p, mode)) == 0;

  /// A handle on the folder at [path], an absolute path with no links, `.`
  /// or `..` in it, that only names the folder (O_PATH). Each folder on the
  /// way is opened inside the one before it, from `/`, without following a
  /// link, so one that was swapped for a link after [path] was resolved
  /// fails the open instead of leading elsewhere. -1 when any of them
  /// cannot be opened, null on an architecture whose flag values are not
  /// known here.
  int? openFolder(String path) {
    final open = _open;
    final openat = _openat;
    if (open == null || openat == null) return null;
    // O_DIRECTORY | O_NOFOLLOW: asm-generic/fcntl.h, and ARM's own
    // asm/fcntl.h, which moves these two.
    final flags = switch (Abi.current()) {
      Abi.linuxX64 ||
      Abi.linuxIA32 ||
      Abi.linuxRiscv32 ||
      Abi.linuxRiscv64 => 0x10000 | 0x20000,
      Abi.linuxArm || Abi.linuxArm64 => 0x4000 | 0x8000,
      _ => null,
    };
    if (flags == null) return null;
    // O_PATH | O_CLOEXEC, the same on all of them.
    final folderFlags = flags | 0x200000 | 0x80000;
    var handle = _withPath('/', (p) => open(p, folderFlags));
    for (final part in path.split('/').where((part) => part.isNotEmpty)) {
      if (handle < 0) return -1;
      final parent = handle;
      handle = _withPath(part, (p) => openat(parent, p, folderFlags));
      close(parent);
    }
    return handle < 0 ? -1 : handle;
  }

  void close(int handle) => _close?.call(handle);

  /// Creates the folder with [mode] in the same call, so it is never seen
  /// with a wider one. Fails if anything already has that name.
  bool mkdir(String path, int mode) =>
      _withPath(path, (p) => _mkdir(p, mode)) == 0;

  int uid() => _getuid();

  /// The owner, group and mode of [path] from the first reader that
  /// answers with a reading [accept] agrees with, and whether any reader
  /// answered at all. A reader can be missing, blocked or, on a system laid
  /// out unlike the ones above, read from the wrong place; [accept] is how
  /// callers check the last against what `dart:io` reports.
  _Reading stat(
    String path, {
    required bool followLinks,
    bool Function(_Stat found)? accept,
    String? via,
  }) {
    final allowed = PrivateFileTesting.readers;
    var answered = false;
    for (final reader in _readers) {
      if (via != null && reader.name != via) continue;
      if (allowed != null && !allowed.contains(reader.name)) continue;
      final found = _read(reader, path, followLinks);
      if (found == null) continue;
      answered = true;
      if (accept == null || accept(found)) {
        return (found: found, answered: true);
      }
    }
    return (found: null, answered: answered);
  }

  _Stat? _read(_StatReader reader, String path, bool followLinks) {
    final buffer = _malloc(_statBufferSize);
    if (buffer == nullptr) return null;
    try {
      final bytes = buffer.asTypedList(_statBufferSize)
        ..fillRange(0, _statBufferSize, 0);
      if (_withPath(path, (p) => reader.call(p, buffer, followLinks)) != 0) {
        return null;
      }
      final view = ByteData.sublistView(bytes);
      final layout = reader.layout;
      return (
        uid: view.getUint32(layout.uid, Endian.host),
        gid: view.getUint32(layout.gid, Endian.host),
        mode: view.getUint16(layout.mode, Endian.host),
      );
    } finally {
      _free(buffer);
    }
  }

  /// Whether [found] belongs to this account and to its own private group:
  /// the account's primary group, named after it and listing nobody else.
  /// Systems that give each user such a group often set the umask to 002,
  /// so the account's folders are group-writable without anyone else
  /// being able to write to them. An account whose primary group is
  /// another user's private group would break that; no such system is
  /// set up that way by default.
  bool groupIsPrivate(_Stat found) {
    final uid = _getuid();
    final gid = _getgid();
    if (found.uid != uid || found.gid != gid) return false;
    // struct passwd and struct group both start with the name; struct
    // group goes on with a password pointer, the gid (padded to a
    // pointer's width) and the member list.
    final user = _lookup(_getpwuid, uid, (entry) => [_cString(entry)]);
    final group = _lookup(_getgrgid, gid, (entry) {
      final members = Pointer<Pointer<Pointer<Uint8>>>.fromAddress(
        entry.address + 3 * sizeOf<IntPtr>(),
      ).value;
      return [
        _cString(entry),
        if (members != nullptr)
          for (var i = 0; i < 4096 && members[i] != nullptr; i++)
            _cString(
              Pointer<Uint8>.fromAddress(
                members.address + i * sizeOf<IntPtr>(),
              ),
            ),
      ];
    });
    if (user == null || group == null) return false;
    final name = user.first;
    return group.first == name && group.skip(1).every((m) => m == name);
  }

  /// Whether [path] has an ACL beyond its mode bits: a POSIX ACL, or an
  /// NFSv4 one on an NFS mount. False on Apple systems, whose ACLs this
  /// does not read, and on file systems that cannot hold extended
  /// attributes at all; null when the attributes cannot be listed for any
  /// other reason.
  bool? hasExtendedAcl(String path) {
    if (Platform.isMacOS || Platform.isIOS) return false;
    final call = _listxattr;
    if (call == null) return null;
    final size = _listing(path, call, nullptr, 0);
    if (size == _unsupported) return false;
    if (size < 0) return null;
    if (size == 0) return false;
    final list = _malloc(size);
    if (list == nullptr) return null;
    try {
      final filled = _listing(path, call, list, size);
      if (filled == _unsupported) return false;
      if (filled < 0) return null;
      final names = utf8
          .decode(list.asTypedList(filled), allowMalformed: true)
          .split('\u0000');
      return names.contains('system.posix_acl_access') ||
          names.contains('system.nfs4_acl');
    } finally {
      _free(list);
    }
  }

  static const _unsupported = -1 << 32;

  /// Calls listxattr, returning [_unsupported] when it fails because the
  /// file system has no extended attributes. errno is cleared before the
  /// call and read first thing after it; if it cannot be read, the failure
  /// counts as any other and the folder is refused. Dart does not promise
  /// that errno survives from one call to the next, so the VM could in
  /// principle change it in between; only a change to exactly ENOTSUP's
  /// number would wrongly accept a folder, any other refuses it.
  int _listing(String path, _ListCall call, Pointer<Uint8> list, int size) {
    final errno = _errno;
    return _withPath(path, (p) {
      final location = errno?.call();
      if (location != null) location.value = 0;
      final result = call(p, list, size);
      final failure = location?.value ?? 0;
      if (result < 0 && location != null && failure == _notSupported) {
        return _unsupported;
      }
      return result;
    });
  }

  /// Calls `getpwuid_r` or `getgrgid_r` for [id] and reads the entry it
  /// fills with [read], or null if there is none.
  List<String>? _lookup(
    _EntryCall? call,
    int id,
    List<String> Function(Pointer<Uint8> entry) read,
  ) {
    if (call == null) return null;
    const entrySize = 256;
    const textSize = 1 << 16;
    final entry = _malloc(entrySize);
    final text = _malloc(textSize);
    final result = _malloc(sizeOf<IntPtr>());
    try {
      if (entry == nullptr || text == nullptr || result == nullptr) {
        return null;
      }
      final found = result.cast<Pointer<Uint8>>()..value = nullptr;
      if (call(id, entry, text, textSize, result) != 0 ||
          found.value == nullptr) {
        return null;
      }
      return read(entry);
    } finally {
      for (final p in [entry, text, result]) {
        if (p != nullptr) _free(p);
      }
    }
  }

  int _withPath(String path, int Function(Pointer<Uint8>) call) {
    final bytes = utf8.encode(path);
    final buffer = _malloc(bytes.length + 1);
    if (buffer == nullptr) return -1;
    try {
      final view = buffer.asTypedList(bytes.length + 1);
      view.setAll(0, bytes);
      view[bytes.length] = 0;
      return call(buffer);
    } catch (_) {
      return -1;
    } finally {
      _free(buffer);
    }
  }
}

/// The NUL-terminated string that the `char *` stored at [field] points
/// to.
String _cString(Pointer<Uint8> field) {
  final chars = field.cast<Pointer<Uint8>>().value;
  if (chars == nullptr) return '';
  var length = 0;
  while (length < 4096 && chars[length] != 0) {
    length++;
  }
  return utf8.decode(chars.asTypedList(length), allowMalformed: true);
}

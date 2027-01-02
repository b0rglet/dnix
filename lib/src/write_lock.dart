import 'dart:io';

import 'package:dnix/src/exception.dart';
import 'package:dnix/src/lock.dart';

/// Writes a package's `dnix.lock` from SHA256SUMS files of its builds:
///
///     write_lock <package-dir> <SHA256SUMS>...
///
/// Only dynamic libraries are recorded. Repeated entries must agree.
/// The caller checks target coverage. Returns the process exit code.
int writeLock(List<String> args) {
  if (args.length < 2) {
    stderr.writeln('usage: write_lock <package-dir> <SHA256SUMS>...');
    return 64;
  }
  final [dir, ...sums] = args;
  final root = Directory(dir).absolute.uri;
  final Map<String, String> files;
  try {
    files = dynamicLibraryHashes(
      sums.expand((path) => File(path).readAsLinesSync()),
    );
  } on DnixException catch (error) {
    stderr.writeln(error.message);
    return 1;
  }
  if (files.isEmpty) {
    stderr.writeln('No dynamic libraries listed in ${sums.join(', ')}.');
    return 1;
  }
  final lock = DnixLock.write(root, files);
  stdout.writeln(
    '${DnixLock.fileName}: ${files.length} libraries, release ${lock.tag}',
  );
  return 0;
}

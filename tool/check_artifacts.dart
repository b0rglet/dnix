import 'dart:io';

import 'package:dnix/dnix.dart';
import 'package:dnix/src/targets.dart';

const _hosts = ['linux-x86_64', 'linux-aarch64', 'macos-arm64', 'windows-wsl2'];

/// Check each host's own coverage before combining hashes. A missing host
/// could otherwise look like a valid lock change, especially for Apple.
Map<String, String> compareHosts(
  DnixConfig config,
  Directory artifacts,
  String prefix,
  String suffix,
) {
  final files = <String, String>{};
  for (final host in _hosts) {
    final directory = '${artifacts.path}/sums-$host$suffix/$prefix';
    for (final apple in [false, if (host == 'macos-arm64') true]) {
      final expected = <String>{
        for (final target in config.targets)
          if (isAppleTarget(target) == apple &&
              !(host == 'linux-aarch64' && target.contains('-linux-android')))
            '$target/${libraryFileName(config.library, target)}',
      };
      if (apple && expected.isEmpty) continue;
      final name = apple ? 'SHA256SUMS.apple' : 'SHA256SUMS';
      final manifest = File('$directory/$name');
      if (!manifest.existsSync()) {
        throw DnixException('Missing ${manifest.path}. Check the $host job.');
      }
      for (final line in manifest.readAsLinesSync()) {
        final match = RegExp(r'^([0-9a-f]{64})  \.\/(\S+)$').firstMatch(line);
        if (match == null) {
          throw DnixException('Malformed checksum in ${manifest.path}.');
        }
        final hash = match[1]!;
        final path = match[2]!;
        if (!expected.remove(path)) {
          throw DnixException('$host reported unexpected or duplicate $path.');
        }
        if (files.putIfAbsent(path, () => hash) != hash) {
          throw DnixException(
            '$host disagrees on $path: $hash vs ${files[path]}',
          );
        }
      }
      if (expected.isNotEmpty) {
        throw DnixException('$host omitted ${expected.join(', ')}.');
      }
    }
  }
  return files;
}

void main(List<String> args) {
  final [dir, artifacts, prefix, suffix] = args;
  final root = Directory(dir).absolute.uri;
  try {
    final files = compareHosts(
      DnixConfig.load(root),
      Directory(artifacts),
      prefix,
      suffix,
    );
    final lock = File.fromUri(root.resolve(DnixLock.fileName));
    final committed = lock.existsSync() ? lock.readAsStringSync() : null;
    final result = DnixLock.write(root, files);
    if (committed != result.encode()) {
      final message = 'Update $dir/dnix.lock with the verified build results';
      final summary = Platform.environment['GITHUB_STEP_SUMMARY'];
      if (summary != null) {
        File(summary).writeAsStringSync(
          '### $message\n```json\n${result.encode()}```\n',
          mode: FileMode.append,
        );
      }
      stdout.write(result.encode());
      throw DnixException(message);
    }
    stdout.writeln('$dir: ${files.length} libraries match ${result.tag}.');
  } on DnixException catch (error) {
    stderr.writeln('::error::${error.message}');
    exitCode = 1;
  }
}

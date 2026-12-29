import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:dnix/src/config.dart';
import 'package:dnix/src/exception.dart';
import 'package:dnix/src/lock.dart';
import 'package:dnix/src/modes.dart';
import 'package:dnix/src/nix_build.dart';
import 'package:dnix/src/targets.dart';
import 'package:hooks/hooks.dart';

/// The whole build hook of a package that uses dnix. Call it from
/// `hook/build.dart`:
///
/// ```dart
/// void main(List<String> args) => buildNativeLibrary(args);
/// ```
///
/// The mode comes from a `.dnix-build` file in the package checkout, then
/// the package's `build` user define, then defaults to `prebuilt`. Before
/// the first `dnix.lock` is written every mode falls back to `dev`. In
/// `prebuilt` mode the package's `mirror` user define, a URL template,
/// replaces the release as the download source; see [DnixLock.mirrorUrl].
Future<void> buildNativeLibrary(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    try {
      await _build(input, output);
    } on DnixException catch (error) {
      if (error.infrastructure) throw InfraError(message: error.message);
      throw BuildError(message: error.message);
    }
  });
}

Future<void> _build(BuildInput input, BuildOutputBuilder output) async {
  final root = input.packageRoot;
  // Only files that exist can be declared: hooks_runner treats a declared
  // file that is missing as modified just now and reruns every build. So a
  // `.dnix-build` created after a build is noticed once something else
  // reruns the hook, as doc/configuration.md says.
  final declared = existingFiles(root, [
    DnixConfig.fileName,
    DnixLock.fileName,
    buildModeFileName,
  ]).toSet();
  output.dependencies.addAll(declared);
  final config = DnixConfig.load(root);
  final lock = DnixLock.load(root);

  final code = input.config.code;
  final iOSSdk = code.targetOS == OS.iOS ? code.iOS.targetSdk : null;
  final String? target;
  try {
    target = targetTriple(
      code.targetOS,
      code.targetArchitecture,
      iOSSdk: iOSSdk,
      targets: config.targets,
    );
  } on UnsupportedError {
    throw DnixException(
      '${config.name} does not provide a library for ${code.targetOS}/'
      '${code.targetArchitecture}.',
    );
  }
  if (target == null) {
    // Both Windows ABIs are named, so a package that ships the GNU one is
    // not steered towards MSVC for the other architecture.
    final candidates = targetTriples(
      code.targetOS,
      code.targetArchitecture,
      iOSSdk: iOSSdk,
    );
    throw DnixException(
      '${config.name} does not provide a library for '
      '${candidates.join(' or ')}.',
    );
  }
  // Only dynamic libraries are published and built; the reference set is
  // the one Flutter links.
  if (code.linkModePreference == LinkModePreference.static) {
    throw DnixException('${config.name} provides dynamic libraries only.');
  }
  final linkMode = DynamicLoadingBundled();
  final fileName = code.targetOS.libraryFileName(config.library, linkMode);

  var mode = resolveBuildMode(root, input.userDefines['build']);
  if (mode != BuildMode.dev && lock == null) {
    // Only while developing the package itself, before the first lock.
    stderr.writeln('${config.name}: no dnix.lock yet; building in dev mode.');
    mode = BuildMode.dev;
  }
  checkFloors(code, config);

  final File file;
  switch (mode) {
    case BuildMode.prebuilt:
      final expected = pinnedHash(lock!, target, fileName);
      // The app may name a mirror for this package's libraries. It only
      // changes where the bytes come from: they are verified against the
      // same lock, and a failed download fails the build.
      final mirror = input.userDefines['mirror'];
      file = await fetchPrebuilt(
        url: mirror == null
            ? lock.assetUrl(config.repository, target, fileName)
            : lock.mirrorUrl(mirror, target, fileName),
        fileName: fileName,
        expectedHash: expected,
        cacheDirectory: input.outputDirectoryShared,
        packageName: config.name,
        mirror: mirror != null,
      );
    case BuildMode.source:
      final expected = pinnedHash(lock!, target, fileName);
      file = await buildWithNix(
        packageRoot: root,
        target: target,
        fileName: fileName,
        outputDirectory: input.outputDirectory,
        anyXcode: false,
        wslDistribution: input.userDefines['wsl_distribution'],
      );
      verifyHash(
        bytes: file.readAsBytesSync(),
        expected: expected,
        what: '$target/$fileName built with Nix',
      );
      output.dependencies.addAll(sourceFiles(root, config).where(declared.add));
    case BuildMode.dev:
      file = await buildWithNix(
        packageRoot: root,
        target: target,
        fileName: fileName,
        outputDirectory: input.outputDirectory,
        anyXcode: true,
        wslDistribution: input.userDefines['wsl_distribution'],
      );
      output.dependencies.addAll(sourceFiles(root, config).where(declared.add));
  }
  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: config.asset,
      linkMode: linkMode,
      file: file.uri,
    ),
  );
}

/// The hash the lock records for one library.
String pinnedHash(DnixLock lock, String target, String fileName) {
  final expected = lock.hashFor(target, fileName);
  if (expected == null) {
    throw DnixException(
      'dnix.lock has no $fileName for $target: the package was locked '
      'without that target, and its maintainer adds it with update_lock. '
      'Build mode "dev" builds it locally without a pinned hash, using '
      'Nix on Linux, an Apple Silicon Mac, or WSL2 on Windows.',
    );
  }
  return expected;
}

/// Fails when the consumer's deployment target is below the floor the
/// libraries are built for, since such a build could not match the release.
void checkFloors(CodeConfig code, DnixConfig config) {
  // code_assets 1.2.1 has no deploymentVersion API. Keep its integer API
  // while supporting both 1.x and 2.x; dnix's floors are integer majors.
  final (String, num, int, String)? check = switch (code.targetOS) {
    OS.macOS => (
      'macOS',
      // ignore: deprecated_member_use
      code.macOS.targetVersion,
      config.macOSFloor,
      'This build asks every native asset for macOS '
          // ignore: deprecated_member_use
          '${code.macOS.targetVersion}, whatever the application targets, so '
          '${config.name} must lower "floors.macos" in ${DnixConfig.fileName}.',
    ),
    OS.iOS => (
      'iOS',
      // ignore: deprecated_member_use
      code.iOS.targetVersion,
      config.iOSFloor,
      'This build asks every native asset for iOS '
          // ignore: deprecated_member_use
          '${code.iOS.targetVersion}, whatever the application targets, so '
          '${config.name} must lower "floors.ios" in ${DnixConfig.fileName}.',
    ),
    OS.android => (
      'Android API',
      code.android.targetNdkApi,
      config.androidApiFloor,
      "Raise the application's minSdkVersion.",
    ),
    _ => null,
  };
  if (check == null) return;
  final (platform, actual, floor, remedy) = check;
  if (actual < floor) {
    throw DnixException(
      '${config.name} libraries support $platform $floor and later; this '
      'build targets $platform $actual. $remedy',
    );
  }
}

/// Every file a build from source reads: `flake.nix`, `flake.lock`, and
/// the files under each source directory of [config]. The hook declares
/// them after building, so editing the native code reruns the build and a
/// `flake.lock` Nix just wrote is included.
///
/// In a git checkout these are the tracked files, which is what Nix builds
/// from; elsewhere every file, skipping build output (`target` at the
/// workspace root, Nix result links) and the git store. Only files that
/// exist are declared, since hooks_runner treats a declared missing file
/// as modified.
Iterable<Uri> sourceFiles(Uri packageRoot, DnixConfig config) sync* {
  yield* existingFiles(packageRoot, ['flake.nix', 'flake.lock']);
  for (final directory in config.sourceDirectories) {
    final base = Directory.fromUri(
      // The config holds a filesystem path, not an already-encoded URI.
      packageRoot.resolveUri(Uri(pathSegments: [...directory.split('/'), ''])),
    );
    if (!base.existsSync()) continue;
    yield* gitTrackedFiles(base) ??
        // `target` is where cargo builds; in C++ source it is a directory
        // like any other.
        _files(base, root: base, skipTarget: !config.usesCxx);
  }
}

/// The files git tracks under [directory] and that exist, or null when
/// [directory] is not inside a git work tree or git is not installed.
List<Uri>? gitTrackedFiles(Directory directory) {
  final ProcessResult result;
  try {
    result = Process.runSync(
      'git',
      ['-C', directory.path, 'ls-files', '-z', '--cached', '--', '.'],
      // Git emits UTF-8 paths with -z, including on Windows where the
      // system encoding may otherwise turn them into nonexistent names.
      stdoutEncoding: utf8,
      stderrEncoding: systemEncoding,
    );
  } on ProcessException {
    return null;
  }
  if (result.exitCode != 0) return null;
  // Dart's own tool directory is written during a build, so even if it is
  // tracked it must not be an input.
  final files = <Uri>[];
  for (final name in (result.stdout as String).split('\u0000')) {
    if (name.isEmpty || name.startsWith('.dart_tool/')) continue;
    final file = File.fromUri(
      directory.uri.resolveUri(Uri(pathSegments: name.split('/'))),
    );
    if (file.existsSync()) files.add(file.uri);
  }
  return files;
}

Iterable<Uri> _files(
  Directory directory, {
  required Directory root,
  required bool skipTarget,
}) sync* {
  for (final entry in directory.listSync(followLinks: false)) {
    final name = entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
    if (entry is Directory) {
      if (name == '.git' || name == '.dart_tool') continue;
      if (directory.path == root.path &&
          ((skipTarget && name == 'target') || name.startsWith('result'))) {
        continue;
      }
      yield* _files(entry, root: root, skipTarget: skipTarget);
    } else if (entry is File) {
      yield entry.uri;
    }
  }
}

/// The files among [names] under [root] that exist.
Iterable<Uri> existingFiles(Uri root, List<String> names) sync* {
  for (final name in names) {
    final uri = root.resolve(name);
    if (File.fromUri(uri).existsSync()) yield uri;
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dnix/src/exception.dart';
import 'package:dnix/src/targets.dart';

/// The package's `dnix.lock`: the hashes of every library the package's
/// current native source builds to, and the name of the release that
/// carries those bytes.
///
/// The lock is a source file. Whoever changes the native code rebuilds and
/// rewrites it in the same change, and CI fails when the source no longer
/// builds to what the lock says. The release name is derived from the
/// hashes, so it changes exactly when the bytes change.
///
/// `files` maps `<target triple>/<library file name>` to a SHA-256 hex
/// digest, the same keys as the SHA256SUMS the builds produce.
class DnixLock {
  /// A lock holding [files] for [release], written on [date].
  DnixLock({required this.release, required this.date, required this.files});

  /// The file name in the package root.
  static const fileName = 'dnix.lock';

  /// Content-derived name of the release holding these bytes, without the
  /// `native-` prefix.
  final String release;

  /// The day the lock was written, for people reading the file.
  final String date;

  /// SHA-256 hex digest by `<target triple>/<library file name>`.
  final Map<String, String> files;

  /// The committed lock, or null before the first one is written. A lock
  /// that is unreadable, or whose release does not match its hashes, is a
  /// [DnixException].
  static DnixLock? load(Uri packageRoot) {
    final file = File.fromUri(packageRoot.resolve(fileName));
    if (!file.existsSync()) return null;
    final Object? json;
    try {
      json = jsonDecode(file.readAsStringSync());
    } on FormatException catch (error) {
      throw DnixException('${file.path} is not valid JSON: ${error.message}');
    }
    if (json is! Map<String, Object?> ||
        json['release'] is! String ||
        json['date'] is! String ||
        json['files'] is! Map<String, Object?>) {
      throw DnixException(
        '${file.path} is not a dnix lock: it needs release, date, and files. '
        'Regenerate it with update_lock.',
      );
    }
    final files = <String, String>{};
    for (final MapEntry(:key, :value)
        in (json['files'] as Map<String, Object?>).entries) {
      files[key] = _checkedHash(file.path, key, value);
    }
    final release = json['release'] as String;
    if (release != releaseFor(files)) {
      throw DnixException(
        '${file.path}: release $release does not match its hashes, which '
        'name ${releaseFor(files)}. Regenerate it with update_lock.',
      );
    }
    return DnixLock(
      release: release,
      date: json['date'] as String,
      files: files,
    );
  }

  /// The release name for a set of hashes: the first twelve hex digits of
  /// the SHA-256 over the sorted `<key>  <hash>` lines.
  static String releaseFor(Map<String, String> files) {
    final keys = files.keys.toList()..sort();
    final lines = keys.map((key) => '$key  ${files[key]}\n').join();
    return sha256.convert(utf8.encode(lines)).toString().substring(0, 12);
  }

  /// The git tag and GitHub release name.
  String get tag => 'native-$release';

  /// The pinned hash for a library, or null when the package does not build
  /// it.
  String? hashFor(String target, String fileName) => files['$target/$fileName'];

  /// Release assets are flat, so the target triple prefixes the file name.
  static String assetName(String target, String fileName) =>
      '$target-$fileName';

  /// Where a library of this release is downloaded from, given the package
  /// repository's URL as [DnixConfig.repository] normalizes it.
  Uri assetUrl(String repository, String target, String fileName) => Uri.parse(
    '${repository.replaceAll(RegExp(r'/+$'), '')}'
    '/releases/download/$tag/${assetName(target, fileName)}',
  );

  /// Where a library of this release is downloaded from when the app names
  /// a mirror: the `mirror` user define, a URL [template] in which
  /// `{release}`, `{tag}`, `{target}`, `{file}` and `{asset}` stand for
  /// [release], [tag], the target triple, the library file name and the
  /// flat release asset name. The template must name the release and the
  /// file, so every library of every release has a URL of its own. The
  /// download is verified against this lock like any other.
  Uri mirrorUrl(Object? template, String target, String fileName) {
    const define = 'The "mirror" user define';
    const example = 'like https://mirror.example/pkg/{tag}/{asset}';
    if (template is! String || template.isEmpty) {
      throw DnixException('$define must be a URL template string, $example.');
    }
    final placeholder = RegExp(r'\{([^{}]*)\}');
    final names = {for (final m in placeholder.allMatches(template)) m[1]!};
    final unknown = names.difference(_mirrorPlaceholders);
    if (unknown.isNotEmpty) {
      throw DnixException(
        '$define has unknown placeholder {${unknown.first}}. Known: '
        '${_mirrorPlaceholders.map((name) => '{$name}').join(', ')}.',
      );
    }
    final namesRelease = names.contains('release') || names.contains('tag');
    final namesFile =
        names.contains('asset') ||
        (names.contains('target') && names.contains('file'));
    if (!namesRelease || !namesFile) {
      throw DnixException(
        '$define must name the release ({tag} or {release}) and the file '
        '({asset}, or {target} and {file}), $example.',
      );
    }
    final expanded = template.replaceAllMapped(
      placeholder,
      (match) => switch (match[1]) {
        'release' => release,
        'tag' => tag,
        'target' => target,
        'file' => fileName,
        _ => assetName(target, fileName),
      },
    );
    final url = Uri.tryParse(expanded);
    final fileUrl = url != null && url.scheme == 'file';
    if (url == null ||
        !url.isAbsolute ||
        !(fileUrl || url.scheme == 'https' || url.scheme == 'http') ||
        (!fileUrl && url.host.isEmpty)) {
      throw DnixException(
        '$define must be an http, https or file URL, $example; '
        'it gave "$expanded".',
      );
    }
    return url;
  }

  static const _mirrorPlaceholders = {
    'release',
    'tag',
    'target',
    'file',
    'asset',
  };

  /// The file contents, with the files in a stable order.
  String encode() {
    final keys = files.keys.toList()..sort();
    final json = const JsonEncoder.withIndent('  ').convert({
      'release': release,
      'date': date,
      'files': {for (final key in keys) key: files[key]!},
    });
    return '$json\n';
  }

  /// Writes the lock, keeping the existing date when the hashes are
  /// unchanged so a rewrite is byte-identical.
  static DnixLock write(Uri packageRoot, Map<String, String> files) {
    final release = releaseFor(files);
    DnixLock? existing;
    try {
      existing = load(packageRoot);
    } on DnixException {
      existing = null; // An old or broken lock is simply replaced.
    }
    final date = existing != null && existing.release == release
        ? existing.date
        : DateTime.now().toUtc().toIso8601String().substring(0, 10);
    final lock = DnixLock(release: release, date: date, files: files);
    File.fromUri(packageRoot.resolve(fileName))
        .writeAsStringSync(lock.encode());
    return lock;
  }
}

const _dynamicLibrarySuffixes = ['.so', '.dylib', '.dll'];

String _checkedHash(String source, String key, Object? value) {
  final parts = key.split('/');
  if (parts.length != 2 ||
      !supportedTargets.contains(parts[0]) ||
      parts[1].isEmpty) {
    throw DnixException(
      '$source: "$key" is not <target triple>/<library file>.',
    );
  }
  if (value is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
    throw DnixException(
      '$source: the hash of $key is not a SHA-256 hex digest.',
    );
  }
  return value;
}

/// The dynamic libraries listed in `sha256sum` output, keyed by path without
/// a leading `./` or the binary-mode `*` marker, so
/// `./x86_64-unknown-linux-gnu/libhrf_api.so` becomes
/// `x86_64-unknown-linux-gnu/libhrf_api.so`.
Map<String, String> dynamicLibraryHashes(Iterable<String> sha256sumLines) {
  final files = <String, String>{};
  for (final line in sha256sumLines) {
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length != 2) continue;
    var name = parts[1];
    if (name.startsWith('*')) name = name.substring(1);
    if (name.startsWith('./')) name = name.substring(2);
    if (!_dynamicLibrarySuffixes.any(name.endsWith)) continue;
    final digest = _checkedHash('SHA256SUMS', name, parts[0]);
    final previous = files.putIfAbsent(name, () => digest);
    if (previous != digest) {
      throw DnixException('Conflicting hashes for $name: $previous vs $digest');
    }
  }
  return files;
}

/// The SHA-256 of [bytes] as lowercase hex.
String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// Fails unless [bytes] hash to [expected].
void verifyHash({
  required List<int> bytes,
  required String expected,
  required String what,
}) {
  final actual = sha256Hex(bytes);
  if (actual != expected) {
    throw DnixException(
      'Hash mismatch for $what.\n'
      '  expected $expected\n'
      '  actual   $actual\n'
      'The file is not the one dnix.lock records. Build mode "dev" skips '
      'this check for local development.',
    );
  }
}

/// A response with a status other than 200.
class HttpStatusException extends HttpException {
  /// An exception for [statusCode] received from [uri].
  HttpStatusException(this.statusCode, Uri uri)
    : super('HTTP $statusCode from $uri', uri: uri);

  /// The status the server sent.
  final int statusCode;
}

bool _isLoopback(String host) =>
    host == 'localhost' ||
    (InternetAddress.tryParse(host)?.isLoopback ?? false);

/// No response or no progress for this long fails the download, so a
/// stalled connection cannot hang the build.
const _stall = Duration(seconds: 60);

/// Downloads [url] and returns its bytes, following redirects. A status
/// other than 200 is an [HttpStatusException]. A `file:` URL, from a mirror
/// in a local directory, is read directly; a missing file counts as 404.
Future<Uint8List> download(Uri url) async {
  if (url.scheme == 'file') {
    try {
      return await File.fromUri(url).readAsBytes();
    } on PathNotFoundException {
      throw HttpStatusException(HttpStatus.notFound, url);
    }
  }
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  // Loopback never goes through a proxy; everything else follows the
  // environment, which hooks receive.
  client.findProxy = (uri) => _isLoopback(uri.host)
      ? 'DIRECT'
      : HttpClient.findProxyFromEnvironment(uri);
  try {
    final request = await client.getUrl(url);
    final response = await request.close().timeout(_stall);
    if (response.statusCode != HttpStatus.ok) {
      throw HttpStatusException(response.statusCode, url);
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(_stall)) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  } finally {
    client.close(force: true);
  }
}

/// Returns the cached copy of a verified library, downloading it when the
/// cache has no copy with the pinned hash. The cache is keyed by hash, so a
/// new release never reuses an old file.
///
/// [mirror] says [url] comes from the app's `mirror` user define rather
/// than the package's release. Either way a failed download fails the
/// build; nothing falls back to another source.
Future<File> fetchPrebuilt({
  required Uri url,
  required String fileName,
  required String expectedHash,
  required Uri cacheDirectory,
  required String packageName,
  bool mirror = false,
}) async {
  // A prefix of the hash keeps the path short for Windows; the content is
  // verified in full on every use.
  final cached = File.fromUri(
    cacheDirectory.resolve(
      'prebuilt/${expectedHash.substring(0, 16)}/$fileName',
    ),
  );
  if (cached.existsSync() &&
      sha256Hex(cached.readAsBytesSync()) == expectedHash) {
    return cached;
  }
  stderr.writeln('$packageName: downloading $url');
  const locally =
      'Build mode "source" or "dev" builds the library locally instead.';
  final Uint8List bytes;
  try {
    bytes = await download(url);
  } on HttpStatusException catch (error) {
    if (error.statusCode == HttpStatus.notFound && mirror) {
      throw DnixException(
        '$url does not exist.\n'
        'The mirror that the "mirror" user define for $packageName names has '
        "no copy of this library. Copy it there from the package's release, "
        'or remove the user define to download from the release itself. '
        '$locally',
      );
    }
    if (error.statusCode == HttpStatus.notFound) {
      throw DnixException(
        '$url does not exist.\n'
        'Either the release is not published yet (that happens when a '
        "dnix.lock naming it reaches the repository's default branch), the "
        '"repository" in dnix.json is wrong or private, or the release was '
        'deleted. $locally',
      );
    }
    throw DnixException.infrastructure(
      'Downloading failed: ${error.message}. Retry later. $locally',
    );
  } on IOException catch (error) {
    if (url.scheme == 'file') {
      throw DnixException('Reading $url failed: $error. $locally');
    }
    throw DnixException.infrastructure(
      'Downloading $url failed: $error. Check the network and retry. $locally',
    );
  } on TimeoutException {
    throw DnixException.infrastructure(
      'Downloading $url stalled for ${_stall.inSeconds} seconds. Check the '
      'network and retry. $locally',
    );
  }
  verifyHash(bytes: bytes, expected: expectedHash, what: url.toString());
  cached.parent.createSync(recursive: true);
  final temporary = File('${cached.path}.part');
  temporary.writeAsBytesSync(bytes, flush: true);
  temporary.renameSync(cached.path);
  return cached;
}

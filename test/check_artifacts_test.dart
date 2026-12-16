import 'dart:convert';
import 'dart:io';

import 'package:dnix/dnix.dart';
import 'package:test/test.dart';

import '../tool/check_artifacts.dart' as ci;

void main() {
  late Directory artifacts;
  late DnixConfig config;
  const linux = 'x86_64-unknown-linux-gnu/libhello.so';
  const android = 'aarch64-linux-android/libhello.so';
  const mac = 'aarch64-apple-darwin/libhello.dylib';
  final hash = 'a' * 64;

  File sums(String host, {bool apple = false}) => File(
    '${artifacts.path}/sums-$host-ci/test-/SHA256SUMS${apple ? '.apple' : ''}',
  );
  Map<String, String> compare() =>
      ci.compareHosts(config, artifacts, 'test-', '-ci');

  setUp(() {
    artifacts = Directory.systemTemp.createTempSync('dnix-artifacts-');
    addTearDown(() => artifacts.deleteSync(recursive: true));
    File.fromUri(artifacts.uri.resolve('dnix.json')).writeAsStringSync(
      jsonEncode({
        'library': 'hello',
        'targets': [
          for (final path in [linux, android, mac]) path.split('/').first,
        ],
      }),
    );
    config = DnixConfig.load(artifacts.uri);
    for (final host in [
      'linux-x86_64',
      'linux-aarch64',
      'windows-wsl2',
      'macos-arm64',
    ]) {
      sums(host)
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '$hash  ./$linux\n${host == 'linux-aarch64' ? '' : '$hash  ./$android\n'}',
        );
    }
    sums('macos-arm64', apple: true).writeAsStringSync('$hash  ./$mac\n');
  });

  test('the Linux arm64 host omits Android and only macOS builds Apple', () {
    expect(compare(), {linux: hash, android: hash, mac: hash});
  });

  test('packages without Apple targets need no Apple manifest', () {
    File.fromUri(artifacts.uri.resolve('dnix.json')).writeAsStringSync(
      jsonEncode({
        'library': 'hello',
        'targets': [linux.split('/').first, android.split('/').first],
      }),
    );
    config = DnixConfig.load(artifacts.uri);
    sums('macos-arm64', apple: true).deleteSync();
    expect(compare(), {linux: hash, android: hash});
  });

  test('a missing host cannot produce a partial lock', () {
    sums('macos-arm64').parent.deleteSync(recursive: true);
    expect(compare, throwsA(isA<DnixException>()));
  });

  test('a missing Apple manifest cannot remove Apple targets', () {
    sums('macos-arm64', apple: true).deleteSync();
    expect(compare, throwsA(isA<DnixException>()));
  });

  test('a target must be present on every applicable host', () {
    sums('windows-wsl2').writeAsStringSync('$hash  ./$linux\n');
    expect(compare, throwsA(isA<DnixException>()));
  });

  test('a checksum mismatch fails before lock generation', () {
    sums('linux-aarch64').writeAsStringSync('${'b' * 64}  ./$linux\n');
    expect(compare, throwsA(isA<DnixException>()));
  });

  test('duplicate or malformed checksums fail', () {
    for (final line in ['$hash  ./$linux', 'invalid']) {
      sums('linux-aarch64').writeAsStringSync('$hash  ./$linux\n$line\n');
      expect(compare, throwsA(isA<DnixException>()));
    }
  });
}

import 'dart:io';

import 'package:dnix/dnix.dart';
import 'package:dnix/src/lock.dart';
import 'package:test/test.dart';

void main() {
  late HttpServer server;
  late Directory cache;
  final library = List<int>.generate(1000, (i) => i % 251);
  final hash = sha256Hex(library);
  var requests = 0;
  late void Function(HttpRequest) handler;

  setUp(() async {
    cache = await Directory.systemTemp.createTemp('dnix-cache-');
    requests = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) {
      requests++;
      handler(request);
    });
  });
  tearDown(() async {
    await server.close(force: true);
    await cache.delete(recursive: true);
  });

  Uri url(String path) =>
      Uri.parse('http://127.0.0.1:${server.port}/releases/download/$path');

  Future<File> fetch(String path) => fetchPrebuilt(
    url: url(path),
    fileName: 'libx.so',
    expectedHash: hash,
    cacheDirectory: cache.uri,
    packageName: 'x',
  );

  Matcher fails({required bool infrastructure, required String saying}) =>
      throwsA(
        isA<DnixException>()
            .having((e) => e.infrastructure, 'infrastructure', infrastructure)
            .having((e) => e.message, 'message', contains(saying)),
      );

  test('a verified download is cached and served from the cache', () async {
    handler = (request) {
      request.response
        ..add(library)
        ..close();
    };
    final file = await fetch('native-abc/libx.so');
    expect(file.readAsBytesSync(), library);
    expect(file.path, startsWith(cache.path));
    expect(Directory(file.parent.path).listSync(), hasLength(1));
    await fetch('native-abc/libx.so');
    expect(requests, 1);
  });

  test('a corrupt cache entry is replaced', () async {
    handler = (request) {
      request.response
        ..add(library)
        ..close();
    };
    final file = await fetch('native-abc/libx.so');
    file.writeAsBytesSync([0]);
    expect((await fetch('native-abc/libx.so')).readAsBytesSync(), library);
    expect(requests, 2);
  });

  test('wrong bytes leave nothing in the cache', () async {
    handler = (request) {
      request.response
        ..add([...library, 0])
        ..close();
    };
    await expectLater(
      fetch('native-abc/libx.so'),
      fails(infrastructure: false, saying: 'Hash mismatch'),
    );
    expect(Directory('${cache.path}/prebuilt').existsSync(), isFalse);
  });

  test('a missing release explains how releases appear', () async {
    handler = (request) {
      request.response
        ..statusCode = HttpStatus.notFound
        ..close();
    };
    await expectLater(
      fetch('native-abc/libx.so'),
      fails(infrastructure: false, saying: 'default branch'),
    );
  });

  group('a mirror', () {
    final lock = DnixLock(release: 'abc', date: '2026-12-15', files: {});
    const target = 'x86_64-unknown-linux-gnu';

    String mirrored(Object? template) =>
        lock.mirrorUrl(template, target, 'libx.so').toString();

    test('expands every placeholder', () {
      expect(
        mirrored('https://mirror.example/pkg/{tag}/{asset}'),
        'https://mirror.example/pkg/native-abc/$target-libx.so',
      );
      expect(
        mirrored('http://10.0.0.1:8080/{release}/{target}/{file}'),
        'http://10.0.0.1:8080/abc/$target/libx.so',
      );
      expect(
        mirrored('file:///srv/prebuilts/pkg/{tag}/{asset}'),
        'file:///srv/prebuilts/pkg/native-abc/$target-libx.so',
      );
    });

    test('must be a template that names one file of one release', () {
      for (final (template, saying) in [
        (42, 'must be a URL template string'),
        ('', 'must be a URL template string'),
        ('https://m.example/{version}/{asset}', 'unknown placeholder'),
        ('https://m.example/{}/{tag}/{asset}', 'unknown placeholder {}'),
        ('https://m.example/{asset}', 'must name the release'),
        ('https://m.example/{tag}/{target}', 'must name the release'),
        ('https://m.example/{tag}/{file}', 'must name the release'),
        ('mirror/{tag}/{asset}', 'must be an http, https or file URL'),
        ('ftp://m.example/{tag}/{asset}', 'must be an http, https or file'),
        ('https:///{tag}/{asset}', 'must be an http, https or file URL'),
      ]) {
        expect(
          () => mirrored(template),
          throwsA(
            isA<DnixException>().having(
              (e) => e.message,
              'message',
              contains(saying),
            ),
          ),
          reason: '$template',
        );
      }
    });

    test('in a local directory is read and verified', () async {
      final directory = await Directory.systemTemp.createTemp('dnix-mirror-');
      addTearDown(() => directory.delete(recursive: true));
      final source = File('${directory.path}/native-abc/$target-libx.so')
        ..createSync(recursive: true)
        ..writeAsBytesSync(library);
      final url = lock.mirrorUrl(
        '${directory.uri}{tag}/{asset}',
        target,
        'libx.so',
      );
      Future<File> fetchMirrored() => fetchPrebuilt(
        url: url,
        fileName: 'libx.so',
        expectedHash: hash,
        cacheDirectory: cache.uri,
        packageName: 'x',
        mirror: true,
      );
      expect((await fetchMirrored()).readAsBytesSync(), library);

      source.writeAsBytesSync([...library, 0]);
      cache.deleteSync(recursive: true);
      cache.createSync();
      await expectLater(
        fetchMirrored(),
        fails(infrastructure: false, saying: 'Hash mismatch'),
      );

      source.deleteSync();
      await expectLater(
        fetchMirrored(),
        fails(infrastructure: false, saying: 'has no copy of this library'),
      );
    });

    test('that lacks the file fails and names the user define', () async {
      handler = (request) {
        request.response
          ..statusCode = HttpStatus.notFound
          ..close();
      };
      await expectLater(
        fetchPrebuilt(
          url: url('native-abc/libx.so'),
          fileName: 'libx.so',
          expectedHash: hash,
          cacheDirectory: cache.uri,
          packageName: 'x',
          mirror: true,
        ),
        fails(infrastructure: false, saying: '"mirror" user define for x'),
      );
      expect(requests, 1);
    });
  });

  test('server and network failures are infrastructure', () async {
    handler = (request) {
      request.response
        ..statusCode = HttpStatus.serviceUnavailable
        ..close();
    };
    await expectLater(
      fetch('native-abc/libx.so'),
      fails(infrastructure: true, saying: 'HTTP 503'),
    );
    handler = (request) async {
      // Promise the whole file, send a piece, then drop every connection.
      request.response.contentLength = library.length;
      request.response.add(library.sublist(0, 10));
      await request.response.flush();
      await server.close(force: true);
    };
    await expectLater(
      fetch('native-abc/libx.so'),
      fails(infrastructure: true, saying: 'Check the network'),
    );
  });
}

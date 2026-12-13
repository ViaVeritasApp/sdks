import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:viaveritas_sdk/src/core/http.dart' show send;
import 'package:viaveritas_sdk/viaveritas_sdk.dart';

/// The default transport against a local server that answers as each test needs.
void main() {
  late HttpServer server;
  late Future<void> Function(HttpRequest request) answer;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) => answer(request));
  });

  tearDown(() => server.close(force: true));

  TransportRequest get(Duration timeout) => TransportRequest('GET', Uri.parse('http://127.0.0.1:${server.port}/'), const {}, null, timeout);

  test('an answer is read whole', () async {
    answer = (request) async {
      request.response.headers.set('ETag', '"v1"');
      request.response.write('{"ok":true}');
      await request.response.close();
    };
    final response = await httpTransport(get(const Duration(seconds: 5)));
    expect(response.status, 200);
    expect(response.body, '{"ok":true}');
    expect(response.headers['etag'], '"v1"');
  });

  test('the timeout covers the body: a stalled answer fails as the network', () async {
    final stalled = Completer<void>();
    answer = (request) async {
      request.response.bufferOutput = false;
      request.response.contentLength = 100;
      request.response.write('{"ok":');
      await request.response.flush();
      await stalled.future;
    };
    final started = DateTime.now();
    await expectLater(httpTransport(get(const Duration(milliseconds: 300))), throwsA(isA<TimeoutException>()));
    expect(DateTime.now().difference(started), lessThan(const Duration(seconds: 3)));
    stalled.complete();

    await expectLater(
      send(httpTransport, get(const Duration(milliseconds: 300))),
      throwsA(isA<ViaVeritasException>().having((it) => it.status, 'status', 0)),
    );
  });

  test('an answer over 10 MB is not read further', () async {
    answer = (request) async {
      final chunk = List.filled(1024 * 1024, 0x20);
      for (var i = 0; i < 11; i++) {
        request.response.add(chunk);
        await request.response.flush();
      }
      await request.response.close();
    };
    await expectLater(httpTransport(get(const Duration(seconds: 10))), throwsA(isA<StateError>()));

    answer = (request) async {
      request.response.contentLength = 11 * 1024 * 1024;
      request.response.add(List.filled(1024, 0x20));
      await request.response.flush();
      await Future<void>.delayed(const Duration(seconds: 1));
      await request.response.close();
    };
    await expectLater(httpTransport(get(const Duration(seconds: 10))), throwsA(isA<StateError>()));
  });
}

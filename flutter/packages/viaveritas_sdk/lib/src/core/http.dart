import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// A refusal from the API, or the network failing: its status (0 for the network), its `message_code`, and the wait it
/// asked for when throttled.
///
/// Only `ViaVeritas.request` throws it. Features catch it, log it and keep the values they hold.
class ViaVeritasException implements Exception {
  /// Makes an exception from its [message], [status], [code] and [retryAfter].
  ViaVeritasException(this.message, this.status, this.code, this.retryAfter);

  /// The API's `message`, or what went wrong (`network: …`, `HTTP 502`).
  final String message;

  /// The HTTP status, or 0 when no answer came (the network, a timeout).
  final int status;

  /// The API's `message_code` (`app.key-invalid`, `app.key-restricted`, `auth.insufficient-perk`…), or null.
  final String? code;

  /// How long the API asked to wait, from `Retry-After` (at most an hour); null when it didn't, or not in seconds.
  final Duration? retryAfter;

  /// Whether it is worth sending again later: the network, a throttle (429), a timeout (408) or the server's own
  /// failure (5xx). A refusal isn't.
  bool get retryable => status == 0 || status == 408 || status == 429 || status >= 500;

  @override
  String toString() => 'ViaVeritasException($status, ${code ?? '-'}): $message';
}

/// One request as a [Transport] sends it.
class TransportRequest {
  /// Makes a request from its [method], [url], [headers], [body] and [timeout].
  TransportRequest(this.method, this.url, this.headers, this.body, this.timeout);

  /// `GET` or `POST`.
  final String method;

  /// The whole URL.
  final Uri url;

  /// Every header to send: the key, the SDK's version, and any the app gave.
  final Map<String, String> headers;

  /// The JSON body, or null.
  final String? body;

  /// How long the whole exchange may take, the answer's body included.
  final Duration timeout;
}

/// What a [Transport] answers, whatever the status.
class TransportResponse {
  /// Makes a response from its [status], [body] and [headers].
  TransportResponse(this.status, this.body, this.headers);

  /// The HTTP status.
  final int status;

  /// The body as text; empty when there is none.
  final String body;

  /// The headers, with lowercase names.
  final Map<String, String> headers;
}

/// What `ViaVeritas.request` completes with for a 2xx or a `304`.
class HttpResult {
  /// Makes a result from its [status], [body] and [etag].
  HttpResult(this.status, this.body, this.etag);

  /// The HTTP status.
  final int status;

  /// The body parsed as JSON; null for a `304`, an empty body, or one that isn't JSON.
  final Object? body;

  /// The `ETag` header, or null.
  final String? etag;
}

/// Sends one request: what the client calls with, and what tests replace. It answers whatever the status, and throws
/// only when no answer came (the client turns that into a [ViaVeritasException] with status 0).
typedef Transport = Future<TransportResponse> Function(TransportRequest request);

/// The largest answer read: a longer one fails as the network does.
const maxResponseBytes = 10 * 1024 * 1024;

const _maxRetryAfterSeconds = 3600;

/// `package:http`, on every platform Flutter runs on: the client's default [Transport]. The request is aborted once its
/// timeout passes, the answer's body included, and an answer over 10 MB isn't read further.
Future<TransportResponse> httpTransport(TransportRequest request) {
  final abort = Completer<void>();
  final message = http.AbortableRequest(request.method, request.url, abortTrigger: abort.future)..headers.addAll(request.headers);
  if (request.body != null) message.body = request.body!;

  Future<TransportResponse> exchange() async {
    final response = await message.send();
    final declared = response.contentLength;
    if (declared != null && declared > maxResponseBytes) throw StateError('the answer is over 10 MB');
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > maxResponseBytes) throw StateError('the answer is over 10 MB');
      bytes.add(chunk);
    }
    return TransportResponse(
        response.statusCode, utf8.decode(bytes.takeBytes()), response.headers.map((key, value) => MapEntry(key.toLowerCase(), value)));
  }

  return exchange().timeout(request.timeout, onTimeout: () {
    throw TimeoutException('no whole answer within ${request.timeout.inMilliseconds} ms', request.timeout);
  }).whenComplete(() {
    if (!abort.isCompleted) abort.complete();
  });
}

Future<HttpResult> send(Transport transport, TransportRequest request) async {
  final TransportResponse response;
  try {
    response = await transport(request);
  } catch (error) {
    throw ViaVeritasException('network: $error', 0, null, null);
  }
  final etag = response.headers['etag'];
  if (response.status == 304) return HttpResult(304, null, etag);
  Object? body;
  if (response.body.isNotEmpty) {
    try {
      body = jsonDecode(response.body);
    } catch (_) {
      body = null;
    }
  }
  if (response.status >= 200 && response.status < 300) return HttpResult(response.status, body, etag);
  final error = body is Map ? body : const {};
  final retry = double.tryParse(response.headers['retry-after']?.trim() ?? '');
  throw ViaVeritasException(
    error['message'] is String ? error['message'] as String : 'HTTP ${response.status}',
    response.status,
    error['message_code'] is String ? error['message_code'] as String : null,
    retry != null && retry.isFinite && retry > 0 ? Duration(milliseconds: (min(retry, _maxRetryAfterSeconds) * 1000).round()) : null,
  );
}
